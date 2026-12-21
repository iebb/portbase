import Foundation
import NIOCore
import NIOPosix
import NIOSSH

enum SSHTerminalError: LocalizedError {
    case rejectedPTY, rejectedShell, timedOut, closedEarly, outputOverflow

    var errorDescription: String? {
        switch self {
        case .rejectedPTY: L10n.text("The SSH server refused to allocate a terminal.")
        case .rejectedShell: L10n.text("The SSH server refused to start a shell.")
        case .timedOut: L10n.text("The SSH server did not open a shell in time.")
        case .closedEarly: L10n.text("The SSH session closed before the shell started.")
        case .outputOverflow: L10n.text("The SSH terminal disconnected because output arrived too quickly.")
        }
    }
}

struct SSHTerminalSize: Equatable, Sendable {
    let columns: Int
    let rows: Int

    init(columns: Int = 80, rows: Int = 24) {
        self.columns = max(1, min(columns, 1000))
        self.rows = max(1, min(rows, 1000))
    }
}

struct SSHTerminalSession: Sendable {
    private let parent: Channel
    private let child: Channel
    let output: AsyncThrowingStream<[UInt8], Error>

    static func open(
        _ login: SSHLogin,
        size: SSHTerminalSize,
        sftp: Bool = false,
        service: SSHTunnelService = .shared,
        eventLoopGroup: EventLoopGroup = MultiThreadedEventLoopGroup.singleton
    ) async throws -> Self {
        let parent = try await service.authenticate(login, eventLoopGroup: eventLoopGroup)
        let (output, continuation) = AsyncThrowingStream<[UInt8], Error>.makeStream(bufferingPolicy: .bufferingOldest(256))
        let ready = parent.eventLoop.makePromise(of: Void.self)
        let opened = parent.eventLoop.makePromise(of: Channel.self)
        let timeout = parent.eventLoop.scheduleTask(in: .seconds(10)) {
            opened.fail(SSHTerminalError.timedOut)
            ready.fail(SSHTerminalError.timedOut)
            parent.close(promise: nil)
        }
        defer { timeout.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                parent.eventLoop.execute {
                    do {
                        let handler = try parent.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                        handler.createChannel(opened, channelType: .session) { channel, _ in
                            channel.eventLoop.makeCompletedFuture {
                                try channel.pipeline.syncOperations.addHandler(
                                    SSHTerminalHandler(size: size, sftp: sftp, ready: ready, output: continuation)
                                )
                            }
                        }
                    } catch {
                        opened.fail(error)
                    }
                }
                let child = try await opened.futureResult.get()
                try await ready.futureResult.get()
                try Task.checkCancellation()
                return Self(parent: parent, child: child, output: output)
            } onCancel: {
                opened.fail(CancellationError())
                ready.fail(CancellationError())
                parent.close(promise: nil)
            }
        } catch {
            opened.fail(error)
            ready.fail(error)
            parent.close(promise: nil)
            continuation.finish()
            try Task.checkCancellation()
            throw error
        }
    }

    func closeAfterTimeout() -> Scheduled<Void> {
        let connection = parent
        return parent.eventLoop.scheduleTask(in: .seconds(30)) { connection.close(promise: nil) }
    }

    func send(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        var buffer = child.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        child.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer)), promise: nil)
    }

    func resize(_ size: SSHTerminalSize) {
        child.triggerUserOutboundEvent(SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: size.columns, terminalRowHeight: size.rows,
            terminalPixelWidth: 0, terminalPixelHeight: 0
        ), promise: nil)
    }

    func close() {
        parent.close(promise: nil)
    }
}

private final class SSHTerminalHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    private enum State { case waitingForPTY, waitingForShell, running, ended }
    private var state = State.waitingForPTY
    private let size: SSHTerminalSize
    private let sftp: Bool
    private let ready: EventLoopPromise<Void>
    private let output: AsyncThrowingStream<[UInt8], Error>.Continuation

    init(size: SSHTerminalSize, sftp: Bool, ready: EventLoopPromise<Void>, output: AsyncThrowingStream<[UInt8], Error>.Continuation) {
        self.sftp = sftp
        self.size = size
        self.ready = ready
        self.output = output
    }

    func channelActive(context: ChannelHandlerContext) {
        if sftp {
            state = .waitingForShell
            context.triggerUserOutboundEvent(SSHChannelRequestEvent.SubsystemRequest(subsystem: "sftp", wantReply: true), promise: nil)
            context.fireChannelActive()
            return
        }
        context.triggerUserOutboundEvent(SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true, term: "xterm-256color", terminalCharacterWidth: size.columns,
            terminalRowHeight: size.rows, terminalPixelWidth: 0, terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:])
        ), promise: nil)
        context.fireChannelActive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch (state, event) {
        case (.waitingForPTY, is ChannelSuccessEvent):
            state = .waitingForShell
            context.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: true), promise: nil)
        case (.waitingForShell, is ChannelSuccessEvent):
            state = .running
            ready.succeed(())
        case (.waitingForPTY, is ChannelFailureEvent):
            errorCaught(context: context, error: SSHTerminalError.rejectedPTY)
        case (.waitingForShell, is ChannelFailureEvent):
            errorCaught(context: context, error: sftp ? SFTPFailure.invalidReply : SSHTerminalError.rejectedShell)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let packet = unwrapInboundIn(data)
        guard !sftp || packet.type == .channel, case .byteBuffer(let bytes) = packet.data else { return }
        if case .dropped = output.yield(Array(bytes.readableBytesView)) {
            errorCaught(context: context, error: SSHTerminalError.outputOverflow)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finish(error)
        context.close(promise: nil)
    }

    private func finish(_ error: Error? = nil) {
        guard state != .ended else { return }
        if state != .running { ready.fail(error ?? SSHTerminalError.closedEarly) }
        state = .ended
        output.finish(throwing: error)
    }
}

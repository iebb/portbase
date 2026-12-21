import Crypto
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSH
@testable import PortSQL
import XCTest

final class SSHTunnelServiceTests: XCTestCase {
    func testSFTPUsesSubsystemAndRoundTripsFileWithoutOverwrite() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        addTeardownBlock { try await group.shutdownGracefully() }
        let server = try await makeSSHServer(group: group, authDelegate: TestPasswordDelegate()) { channel, type in
            guard case .session = type else { return channel.eventLoop.makeFailedFuture(TestTunnelError.invalidData) }
            return channel.pipeline.addHandler(TestSFTPServer())
        }.get()
        addTeardownBlock { try await server.close().get() }
        let profile = try sshProfile(for: server)
        var client = try await SFTPClient.open(SSHLogin(profile), service: SSHTunnelService(hostKeyStore: SSHTunnelMemoryHostKeyStore()))
        defer { client.close() }
        let payload = Data((0..<40000).map { UInt8(truncatingIfNeeded: $0) })
        _ = try await client.transfer("./file", upload: payload)
        let listing = try await client.list(".")
        XCTAssertEqual(listing.map(\.name), ["file"])
        do {
            _ = try await client.transfer("./file", upload: Data())
            XCTFail("Overwriting a file must fail")
        } catch SFTPFailure.status(4) {}
        let downloaded = try await client.transfer("./file")
        XCTAssertEqual(downloaded, payload)
    }

    func testTerminalNegotiatesPTYAndExchangesBytes() async throws {
        let service = SSHTunnelService(hostKeyStore: SSHTunnelMemoryHostKeyStore())
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        defer { try? group.syncShutdownGracefully() }
        let server = try await makeSSHServer(group: group, authDelegate: TestPasswordDelegate()) { channel, type in
            guard case .session = type else { return channel.eventLoop.makeFailedFuture(TestTunnelError.invalidData) }
            return channel.pipeline.addHandler(TestSSHShell())
        }.get()
        defer { try? server.close().wait() }
        let profile = try sshProfile(for: server)
        let session = try await SSHTerminalSession.open(SSHLogin(profile), size: .init(columns: 96, rows: 32),
                                                       service: service, eventLoopGroup: group)
        defer { session.close() }
        let guardTimeout = group.next().scheduleTask(in: .seconds(3)) { session.close() }
        defer { guardTimeout.cancel() }
        var output = session.output.makeAsyncIterator()
        let dimensions = try await output.next()
        XCTAssertEqual(dimensions, Array("96x32".utf8))
        session.send([0x03])
        let echoed = try await output.next()
        XCTAssertEqual(echoed, [0x03])
    }

    func testConnectionDiagnosticsReportsRefusedSSHForward() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let server = try await makeSSHServer(group: group, authDelegate: TestPasswordDelegate()) { channel, _ in
            channel.eventLoop.makeFailedFuture(TestTunnelError.invalidData)
        }.get()
        defer { try? server.close().wait() }
        do {
            _ = try await ConnectionTester.test(sshProfile(for: server))
            XCTFail("Expected SSH forwarding to fail")
        } catch let failure as ConnectionDiagnostics.Failure {
            XCTAssertEqual(failure.stage, .sshForwarding)
        }
    }

    private func sshProfile(for server: Channel) throws -> ConnectionProfile {
        ConnectionProfile(name: "Fixture", engine: .mysql, host: "db.example.invalid", port: 3306,
                          username: "reader", password: "", defaultDatabase: "", usesTLS: false,
                          usesSSHTunnel: true, sshHost: "127.0.0.1", sshPort: try XCTUnwrap(server.localAddress?.port),
                          sshUsername: "nio", sshPassword: "gottagofast")
    }

    func testPasswordTunnelForwardsBytes() async throws {
        let service = SSHTunnelService(hostKeyStore: SSHTunnelMemoryHostKeyStore())
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }

        let echoServer = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(ByteEchoHandler())
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { try? echoServer.close().wait() }

        let echoPort = try XCTUnwrap(echoServer.localAddress?.port)
        let sshServer = try await makeSSHServer(group: group, authDelegate: TestPasswordDelegate()).get()
        defer { try? sshServer.close().wait() }

        let sshPort = try XCTUnwrap(sshServer.localAddress?.port)
        let profile = ConnectionProfile(
            name: "Tunnel test",
            engine: .mysql,
            host: "127.0.0.1",
            port: echoPort,
            username: "database",
            password: "",
            database: "",
            usesTLS: false,
            usesSSHTunnel: true,
            sshHost: "127.0.0.1",
            sshPort: sshPort,
            sshUsername: "nio",
            sshPassword: "gottagofast"
        )

        let endpoint: SSHTunnelEndpoint
        do {
            endpoint = try await service.endpoint(for: profile, eventLoopGroup: group)
        } catch {
            XCTFail("Opening SSH tunnel endpoint failed: \(error)")
            return
        }

        let response: String
        do {
            response = try await send("portsql-tunnel", toHost: endpoint.host, port: endpoint.port, group: group)
        } catch {
            XCTFail("Sending bytes through SSH tunnel failed: \(error)")
            return
        }

        XCTAssertEqual(response, "portsql-tunnel")
        XCTAssertEqual(endpoint.serverHostname, "127.0.0.1")
    }

    /// MySQL greets before the client says anything, and the greeting can reach the tunnel together with the
    /// news that its channel opened.
    func testTunnelCarriesWhatAServerSaysFirst() async throws {
        let serverGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let clientGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? clientGroup.syncShutdownGracefully(); try? serverGroup.syncShutdownGracefully() }
        let greeter = try await ServerBootstrap(group: serverGroup)
            .childChannelInitializer { $0.pipeline.addHandler(GreetingHandler()) }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { try? greeter.close().wait() }
        let sshServer = try await makeSSHServer(group: serverGroup, authDelegate: TestPasswordDelegate()).get()
        defer { try? sshServer.close().wait() }
        let service = SSHTunnelService(hostKeyStore: SSHTunnelMemoryHostKeyStore())

        for attempt in 0..<20 {
            let profile = ConnectionProfile(name: "Tunnel test", engine: .mysql, host: "127.0.0.1", port: try XCTUnwrap(greeter.localAddress?.port),
                username: "database", password: "", database: "", usesTLS: false, usesSSHTunnel: true, sshHost: "127.0.0.1",
                sshPort: try XCTUnwrap(sshServer.localAddress?.port), sshUsername: "nio", sshPassword: "gottagofast")
            let endpoint = try await service.endpoint(for: profile, eventLoopGroup: clientGroup)
            let heard = clientGroup.next().makePromise(of: String.self)
            let channel = try await ClientBootstrap(group: clientGroup)
                .channelInitializer { $0.pipeline.addHandler(ListeningHandler(heard: heard)) }
                .connect(host: endpoint.host, port: endpoint.port)
                .get()
            let timeout = clientGroup.next().scheduleTask(in: .seconds(2)) { heard.fail(TestTunnelError.invalidData) }
            let greeting = try? await heard.futureResult.get()
            timeout.cancel()
            XCTAssertEqual(greeting, "hello", "Connection \(attempt)")
            try? await channel.close().get()
            await service.close(profileID: profile.id)
        }
    }

    func testPrivateKeyTunnelForwardsBytes() async throws {
        let service = SSHTunnelService(hostKeyStore: SSHTunnelMemoryHostKeyStore())
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }

        let echoServer = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(ByteEchoHandler())
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { try? echoServer.close().wait() }

        let clientKey = Curve25519.Signing.PrivateKey()
        let sshPrivateKey = makeOpenSSHEd25519PrivateKey(clientKey)
        let sshServer = try await makeSSHServer(
            group: group,
            authDelegate: TestPublicKeyDelegate(NIOSSHPrivateKey(ed25519Key: clientKey).publicKey)
        ).get()
        defer { try? sshServer.close().wait() }

        let profile = ConnectionProfile(
            name: "Private key tunnel test",
            engine: .postgresql,
            host: "127.0.0.1",
            port: try XCTUnwrap(echoServer.localAddress?.port),
            username: "database",
            password: "",
            database: "",
            usesTLS: false,
            usesSSHTunnel: true,
            sshHost: "127.0.0.1",
            sshPort: try XCTUnwrap(sshServer.localAddress?.port),
            sshUsername: "nio",
            sshPrivateKey: sshPrivateKey
        )

        let endpoint = try await service.endpoint(for: profile, eventLoopGroup: group)
        let response = try await send("portsql-private-key", toHost: endpoint.host, port: endpoint.port, group: group)

        XCTAssertEqual(response, "portsql-private-key")
        XCTAssertEqual(endpoint.serverHostname, "127.0.0.1")
    }

    func testKnownHostMismatchFailsTunnelOpen() async throws {
        let hostKeyStore = SSHTunnelMemoryHostKeyStore()
        let service = SSHTunnelService(hostKeyStore: hostKeyStore)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }

        let echoServer = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(ByteEchoHandler())
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { try? echoServer.close().wait() }

        let sshServer = try await makeSSHServer(group: group, authDelegate: TestPasswordDelegate()).get()
        defer { try? sshServer.close().wait() }

        let sshPort = try XCTUnwrap(sshServer.localAddress?.port)
        hostKeyStore.setFingerprint("SHA256:not-the-server-key", for: "127.0.0.1:\(sshPort)")

        let profile = ConnectionProfile(
            name: "Known host mismatch test",
            engine: .mysql,
            host: "127.0.0.1",
            port: try XCTUnwrap(echoServer.localAddress?.port),
            username: "database",
            password: "",
            database: "",
            usesTLS: false,
            usesSSHTunnel: true,
            sshHost: "127.0.0.1",
            sshPort: sshPort,
            sshUsername: "nio",
            sshPassword: "gottagofast"
        )

        do {
            _ = try await service.endpoint(for: profile, eventLoopGroup: group)
            XCTFail("Opening a tunnel with a changed SSH host key should fail.")
        } catch SSHTunnelError.hostKeyChanged {
            // Expected.
        } catch {
            XCTFail("Expected hostKeyChanged, got \(error).")
        }
    }

    private func makeSSHServer(
        group: EventLoopGroup,
        authDelegate: NIOSSHServerUserAuthenticationDelegate,
        childInitializer: @escaping @Sendable (Channel, SSHChannelType) -> EventLoopFuture<Void> = {
            TestSSHForwarder.handle(channel: $0, channelType: $1)
        }
    ) -> EventLoopFuture<Channel> {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        return ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOSSHHandler(
                            role: .server(.init(
                                hostKeys: [hostKey],
                                userAuthDelegate: authDelegate
                            )),
                            allocator: channel.allocator,
                            inboundChildChannelInitializer: childInitializer
                        ),
                        TestErrorHandler(),
                    ])
                }
            }
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .bind(host: "127.0.0.1", port: 0)
    }

    private func send(_ message: String, toHost host: String, port: Int, group: EventLoopGroup) async throws -> String {
        let promise = group.next().makePromise(of: String.self)
        let channel = try await ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.pipeline.addHandler(TunnelRoundTripHandler(message: message, promise: promise))
            }
            .connect(host: host, port: port)
            .get()

        let response = try await promise.futureResult.get()
        try? await channel.close().get()
        return response
    }
}

private final class TestSFTPServer: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData
    private var file: [UInt8]?
    private var listed = false
    private var buffer = ByteBuffer()

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let request = event as? SSHChannelRequestEvent.SubsystemRequest, request.subsystem == "sftp" {
            context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
        } else {
            context.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .byteBuffer(var bytes) = unwrapInboundIn(data).data else { return }
        buffer.writeBuffer(&bytes)
        guard let length = buffer.getInteger(at: buffer.readerIndex, as: UInt32.self), buffer.readableBytes >= 4 + Int(length) else { return }
        buffer.moveReaderIndex(forwardBy: 4)
        guard var packet = buffer.readSlice(length: Int(length)),
              let action = packet.readInteger(as: UInt8.self), let id = packet.readInteger(as: UInt32.self) else { return }
        var body = ByteBuffer()
        var kind: UInt8 = 101
        var status = UInt32(0)
        switch action {
        case 1:
            kind = 2
            XCTAssertEqual(id, 3)
        case 11:
            kind = 102
            body.writeInteger(UInt32(0))
        case 12 where !listed:
            listed = true
            kind = 104
            body.writeInteger(UInt32(1))
            body.writeInteger(UInt32(4))
            body.writeString("file")
            body.writeInteger(UInt64(0))
        case 12:
            status = 1
        case 3:
            guard let count = packet.readInteger(as: UInt32.self), packet.readString(length: Int(count)) == "./file",
                  let flags = packet.readInteger(as: UInt32.self) else { return }
            if flags != 1 {
                XCTAssertEqual(flags, 0x2a)
                if file != nil { status = 4; break }
                file = []
            }
            kind = 102
            body.writeInteger(UInt32(0))
        case 5, 6:
            guard packet.readInteger(as: UInt32.self) == 0, let offset = packet.readInteger(as: UInt64.self),
                  let length = packet.readInteger(as: UInt32.self) else { return }
            if action == 6 {
                XCTAssertEqual(file?.count, Int(offset))
                file?.append(contentsOf: packet.readBytes(length: Int(length)) ?? [])
            } else if let file, offset < file.count {
                let chunk = file.dropFirst(Int(offset)).prefix(Int(length))
                kind = 103
                body.writeInteger(UInt32(chunk.count))
                body.writeBytes(chunk)
            } else { status = 1 }
        case 4: break
        default: status = 8
        }
        if kind == 101 { body.writeInteger(status) }
        var response = ByteBuffer()
        response.writeInteger(UInt32(5 + body.readableBytes))
        response.writeInteger(kind)
        response.writeInteger(id)
        response.writeBuffer(&body)
        for part in [response.readSlice(length: 2)!, response] {
            let data = SSHChannelData(type: .channel, data: .byteBuffer(part))
            context.writeAndFlush(wrapOutboundOut(data), promise: nil)
        }
    }
}

private final class TestSSHShell: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData
    private var dimensions: String?

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case let request as SSHChannelRequestEvent.PseudoTerminalRequest:
            dimensions = "\(request.terminalCharacterWidth)x\(request.terminalRowHeight)"
            context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
        case is SSHChannelRequestEvent.ShellRequest:
            guard let dimensions else {
                context.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil)
                return
            }
            context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
            let data = SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(string: dimensions)))
            context.writeAndFlush(wrapOutboundOut(data), promise: nil)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.writeAndFlush(data, promise: nil)
    }
}

final class TestPasswordDelegate: NIOSSHServerUserAuthenticationDelegate {
    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .password }

    func requestReceived(
        request: NIOSSHUserAuthenticationRequest,
        responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        guard request.username == "nio", case .password(let passwordRequest) = request.request else {
            responsePromise.succeed(.failure)
            return
        }

        responsePromise.succeed(passwordRequest.password == "gottagofast" ? .success : .failure)
    }
}

private final class TestPublicKeyDelegate: NIOSSHServerUserAuthenticationDelegate {
    private let publicKey: NIOSSHPublicKey

    init(_ publicKey: NIOSSHPublicKey) {
        self.publicKey = publicKey
    }

    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .publicKey }

    func requestReceived(
        request: NIOSSHUserAuthenticationRequest,
        responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        guard request.username == "nio", case .publicKey(let keyRequest) = request.request else {
            responsePromise.succeed(.failure)
            return
        }

        responsePromise.succeed(keyRequest.publicKey == publicKey ? .success : .failure)
    }
}

private func makeOpenSSHEd25519PrivateKey(_ key: Curve25519.Signing.PrivateKey) -> String {
    let publicKey = key.publicKey.rawRepresentation
    var publicBlob = Data()
    publicBlob.appendSSHString("ssh-ed25519")
    publicBlob.appendSSHString(publicKey)

    var privateBlock = Data()
    privateBlock.appendUInt32(0x7073_716c)
    privateBlock.appendUInt32(0x7073_716c)
    privateBlock.appendSSHString("ssh-ed25519")
    privateBlock.appendSSHString(publicKey)
    privateBlock.appendSSHString(key.rawRepresentation + publicKey)
    privateBlock.appendSSHString("portsql-test")

    var padding: UInt8 = 1
    while !privateBlock.count.isMultiple(of: 8) {
        privateBlock.append(padding)
        padding += 1
    }

    var payload = Data("openssh-key-v1\0".utf8)
    payload.appendSSHString("none")
    payload.appendSSHString("none")
    payload.appendSSHString(Data())
    payload.appendUInt32(1)
    payload.appendSSHString(publicBlob)
    payload.appendSSHString(privateBlock)

    let base64 = payload.base64EncodedString()
    let wrapped = stride(from: 0, to: base64.count, by: 70).map { offset -> String in
        let start = base64.index(base64.startIndex, offsetBy: offset)
        let end = base64.index(start, offsetBy: min(70, base64.distance(from: start, to: base64.endIndex)))
        return String(base64[start..<end])
    }.joined(separator: "\n")

    return """
    -----BEGIN OPENSSH PRIVATE KEY-----
    \(wrapped)
    -----END OPENSSH PRIVATE KEY-----
    """
}

private extension Data {
    mutating func appendUInt32(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xff))
        append(UInt8((value >> 16) & 0xff))
        append(UInt8((value >> 8) & 0xff))
        append(UInt8(value & 0xff))
    }

    mutating func appendSSHString(_ value: String) {
        appendSSHString(Data(value.utf8))
    }

    mutating func appendSSHString(_ value: Data) {
        appendUInt32(UInt32(value.count))
        append(value)
    }
}

enum TestSSHForwarder {
    static func handle(channel: Channel, channelType: SSHChannelType) -> EventLoopFuture<Void> {
        forward(channel: channel, channelType: channelType, host: nil)
    }

    /// Reaches the target's port on this machine whatever host was asked for, as for a name that only the
    /// SSH server's own network knows.
    static func handleOnLoopback(channel: Channel, channelType: SSHChannelType) -> EventLoopFuture<Void> {
        forward(channel: channel, channelType: channelType, host: "127.0.0.1")
    }

    private static func forward(channel: Channel, channelType: SSHChannelType, host: String?) -> EventLoopFuture<Void> {
        switch channelType {
        case .directTCPIP(let target):
            let (sshSide, targetSide) = TestGlueHandler.matchedPair()
            return channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(TestSSHDataCodec())
                try channel.pipeline.syncOperations.addHandler(sshSide)
            }.flatMap {
                // A server that speaks first, as MySQL does, isn't read until the SSH channel is open to carry
                // what it says: that happens once this future has completed.
                ClientBootstrap(group: channel.eventLoop)
                    .channelOption(ChannelOptions.autoRead, value: false)
                    .channelInitializer { $0.pipeline.addHandler(targetSide) }
                    .connect(host: host ?? target.targetHost, port: target.targetPort)
            }.map { targetChannel in
                channel.eventLoop.execute {
                    targetChannel.setOption(ChannelOptions.autoRead, value: true).whenSuccess { targetChannel.read() }
                }
            }
        case .forwardedTCPIP, .session:
            return channel.eventLoop.makeFailedFuture(TestTunnelError.invalidChannelType)
        }
    }
}

final class TestSSHDataCodec: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let data = unwrapInboundIn(data)
        guard case .channel = data.type, case .byteBuffer(let buffer) = data.data else {
            context.fireErrorCaught(TestTunnelError.invalidData)
            return
        }
        context.fireChannelRead(wrapInboundOut(buffer))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buffer))), promise: promise)
    }
}

private final class ByteEchoHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.write(data, promise: nil)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        context.flush()
    }
}

private final class TunnelRoundTripHandler: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let message: String
    private let promise: EventLoopPromise<String>

    init(message: String, promise: EventLoopPromise<String>) {
        self.message = message
        self.promise = promise
    }

    func channelActive(context: ChannelHandlerContext) {
        var buffer = context.channel.allocator.buffer(capacity: message.utf8.count)
        buffer.writeString(message)
        context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        promise.succeed(buffer.readString(length: buffer.readableBytes) ?? "")
        context.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        promise.fail(error)
        context.close(promise: nil)
    }
}

final class TestErrorHandler: ChannelInboundHandler {
    typealias InboundIn = Any

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

final class TestGlueHandler {
    private var partner: TestGlueHandler?
    private var context: ChannelHandlerContext?
    private var pendingRead = false

    private init() {}

    static func matchedPair() -> (TestGlueHandler, TestGlueHandler) {
        let first = TestGlueHandler()
        let second = TestGlueHandler()
        first.partner = second
        second.partner = first
        return (first, second)
    }

    private func partnerWrite(_ data: NIOAny) {
        context?.write(data, promise: nil)
    }

    private func partnerFlush() {
        context?.flush()
    }

    private func partnerCloseFull() {
        context?.close(promise: nil)
    }

    private func partnerBecameWritable() {
        if pendingRead {
            pendingRead = false
            context?.read()
        }
    }

    private var partnerWritable: Bool {
        context?.channel.isWritable ?? false
    }
}

extension TestGlueHandler: ChannelDuplexHandler {
    typealias InboundIn = NIOAny
    typealias OutboundIn = NIOAny
    typealias OutboundOut = NIOAny

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        if context.channel.isWritable {
            partner?.partnerBecameWritable()
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        self.partner = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        partner?.partnerWrite(data)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        partner?.partnerFlush()
    }

    func channelInactive(context: ChannelHandlerContext) {
        partner?.partnerCloseFull()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        partner?.partnerCloseFull()
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable {
            partner?.partnerBecameWritable()
        }
    }

    func read(context: ChannelHandlerContext) {
        if let partner, partner.partnerWritable {
            context.read()
        } else {
            pendingRead = true
        }
    }
}

enum TestTunnelError: Error {
    case invalidChannelType
    case invalidData
}

private final class GreetingHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    func channelActive(context: ChannelHandlerContext) {
        context.writeAndFlush(wrapOutboundOut(context.channel.allocator.buffer(string: "hello")), promise: nil)
    }
}

private final class ListeningHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private let heard: EventLoopPromise<String>

    init(heard: EventLoopPromise<String>) { self.heard = heard }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        heard.succeed(String(buffer: unwrapInboundIn(data)))
    }
}

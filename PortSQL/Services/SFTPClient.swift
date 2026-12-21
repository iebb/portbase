import Foundation
import NIOCore

enum SFTPFailure: LocalizedError {
    case invalidReply, limit, status(UInt32)

    var errorDescription: String? {
        switch self {
        case .invalidReply: L10n.text("Invalid SFTP response.")
        case .limit: L10n.text("SFTP supports files up to 16 MiB and directories up to 10,000 entries.")
        case .status(let code): L10n.format("SFTP error %d", Int(code))
        }
    }
}

struct SFTPEntry: Identifiable, Sendable {
    var id: String { name }
    let name: String
    let directory: Bool
    let size: UInt64?

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") &&
        !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

private extension ByteBuffer {
    mutating func number<Value: FixedWidthInteger>(_ type: Value.Type) throws -> Value {
        guard let value = readInteger(as: type) else { throw SFTPFailure.invalidReply }
        return value
    }

    mutating func field() throws -> [UInt8] {
        let count = try number(UInt32.self)
        guard let value = readBytes(length: Int(count)) else { throw SFTPFailure.invalidReply }
        return value
    }

    mutating func put<Bytes: Collection>(_ bytes: Bytes) where Bytes.Element == UInt8 {
        writeInteger(UInt32(bytes.count))
        writeBytes(bytes)
    }
}

struct SFTPClient {
    static let limit = 16 * 1024 * 1024
    private let channel: SSHTerminalSession
    private var output: AsyncThrowingStream<[UInt8], Error>.Iterator
    private var buffer = ByteBuffer()
    private var sequence: UInt32 = 0

    static func open(_ login: SSHLogin, service: SSHTunnelService = .shared) async throws -> Self {
        let channel = try await SSHTerminalSession.open(login, size: .init(), sftp: true, service: service)
        var client = Self(channel: channel, output: channel.output.makeAsyncIterator())
        do {
            var response = try await client.request(1, expecting: 2)
            guard try response.number(UInt32.self) == 3 else { throw SFTPFailure.invalidReply }
            return client
        } catch {
            channel.close()
            throw error
        }
    }

    func close() { channel.close() }

    private mutating func request(_ action: UInt8, expecting expected: UInt8,
                                  write: (inout ByteBuffer) -> Void = { _ in }) async throws -> ByteBuffer {
        try Task.checkCancellation()
        let timeout = channel.closeAfterTimeout()
        defer { timeout.cancel() }
        var packet = ByteBuffer()
        packet.writeInteger(UInt32(0))
        packet.writeInteger(action)
        sequence += 1
        packet.writeInteger(action == 1 ? UInt32(3) : sequence)
        write(&packet)
        packet.setInteger(UInt32(packet.readableBytes - 4), at: 0)
        channel.send(Array(packet.readableBytesView))
        buffer.discardReadBytes()
        while true {
            if let length = buffer.getInteger(at: buffer.readerIndex, as: UInt32.self) {
                guard length >= 5, length <= 1_048_576 else { throw SFTPFailure.invalidReply }
                if buffer.readableBytes >= Int(length) + 4 { break }
            }
            guard let data = try await output.next() else { throw SSHTunnelError.sshConnectionClosed }
            buffer.writeBytes(data)
        }
        let size = try buffer.number(UInt32.self)
        guard var reply = buffer.readSlice(length: Int(size)) else { throw SFTPFailure.invalidReply }
        let kind = try reply.number(UInt8.self)
        if action != 1 {
            guard try reply.number(UInt32.self) == sequence else { throw SFTPFailure.invalidReply }
        }
        if kind == 101 {
            let status = try reply.number(UInt32.self)
            guard status == 0 else { throw SFTPFailure.status(status) }
        }
        guard kind == expected else { throw SFTPFailure.invalidReply }
        return reply
    }

    static func entries(_ packet: ByteBuffer) throws -> [SFTPEntry] {
        var reply = packet
        let count = try reply.number(UInt32.self)
        guard (1...10_000).contains(count) else { throw SFTPFailure.invalidReply }
        var entries: [SFTPEntry] = []
        for _ in 0..<count {
            let name = String(bytes: try reply.field(), encoding: .utf8)
            _ = try reply.field()
            let flags = try reply.number(UInt32.self)
            guard flags & 0x7ffffff0 == 0 else { throw SFTPFailure.invalidReply }
            let size = flags & 1 != 0 ? try reply.number(UInt64.self) : nil
            if flags & 2 != 0 { _ = try reply.number(UInt64.self) }
            let mode = flags & 4 != 0 ? try reply.number(UInt32.self) : 0
            if flags & 8 != 0 { _ = try reply.number(UInt64.self) }
            if flags & 0x80000000 != 0 {
                let extensions = try reply.number(UInt32.self)
                guard extensions <= 128 else { throw SFTPFailure.invalidReply }
                for _ in 0..<extensions { _ = try reply.field(); _ = try reply.field() }
            }
            guard let name, SFTPEntry.validName(name), [0, 0x4000, 0x8000].contains(mode & 0xf000) else { continue }
            entries.append(.init(name: name, directory: mode & 0xf000 == 0x4000, size: size))
        }
        return entries
    }

    mutating func list(_ path: String) async throws -> [SFTPEntry] {
        var response = try await request(11, expecting: 102) { $0.put(path.utf8) }
        let handle = try response.field()
        var items: [SFTPEntry] = []
        var names = Set<String>()
        for _ in 0...10_000 {
            do {
                let packet = try await request(12, expecting: 104) { $0.put(handle) }
                for entry in try Self.entries(packet) where names.insert(entry.name).inserted {
                    guard items.count < 10_000 else { throw SFTPFailure.limit }
                    items.append(entry)
                }
            } catch SFTPFailure.status(1) {
                _ = try await request(4, expecting: 101) { $0.put(handle) }
                return items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
        }
        throw SFTPFailure.limit
    }

    mutating func transfer(_ path: String, upload: Data? = nil) async throws -> Data {
        guard (upload?.count ?? 0) <= Self.limit else { throw SFTPFailure.limit }
        var response = try await request(3, expecting: 102) { packet in
            packet.put(path.utf8)
            packet.writeInteger(UInt32(upload == nil ? 1 : 0x2a))
            packet.writeInteger(UInt32(upload == nil ? 0 : 4))
            if upload != nil { packet.writeInteger(UInt32(0o600)) }
        }
        let handle = try response.field()
        var data = Data()
        let chunk = 16_384
        if let upload {
            for start in stride(from: 0, to: upload.count, by: chunk) {
                _ = try await request(6, expecting: 101) { packet in
                    packet.put(handle)
                    packet.writeInteger(UInt64(start))
                    packet.put(upload[start..<min(upload.count, start + chunk)])
                }
            }
        } else {
            while true {
                do {
                    var packet = try await request(5, expecting: 103) { packet in
                        packet.put(handle)
                        packet.writeInteger(UInt64(data.count))
                        packet.writeInteger(UInt32(chunk))
                    }
                    let bytes = try packet.field()
                    guard !bytes.isEmpty, bytes.count <= chunk else { throw SFTPFailure.invalidReply }
                    guard data.count + bytes.count <= Self.limit else { throw SFTPFailure.limit }
                    data.append(contentsOf: bytes)
                } catch SFTPFailure.status(1) { break }
            }
        }
        _ = try await request(4, expecting: 101) { $0.put(handle) }
        return data
    }
}

import Foundation

struct ShareOptions: Codable, Equatable, Sendable {
    var clipboard: Bool
    var files: Bool
    static let off = Self(clipboard: false, files: false)
    func common(with other: Self) -> Self {
        Self(clipboard: clipboard && other.clipboard, files: files && other.files)
    }
}

/// Negotiation only, on the existing authorized input socket.
enum ShareSignal: Codable, Equatable, Sendable {
    case options(UUID, ShareOptions)
    case listen(UUID, UUID, UInt16, UUID)
}

enum TransferError: String, Codable, LocalizedError, Sendable {
    case cancelled, disconnected, changed, invalid, tooBig, inaccessible, disk, interrupted, denied, busy

    var errorDescription: String? {
        switch self {
        case .cancelled: "已取消传输"
        case .disconnected: "共享连接已断开"
        case .changed: "源文件已变化，请重新复制"
        case .invalid: "文件或传输内容无效"
        case .tooBig: "内容超过共享上限"
        case .inaccessible: "无法读取源文件，检查文件权限及符号链接"
        case .disk: "无法写入目标位置，请检查空间和权限"
        case .interrupted: "传输超时，请重试"
        case .denied: "请允许 DeskBlend 访问剪贴板"
        case .busy: "传输任务过多，请稍后再试"
        }
    }
}

struct ClipFormat: Codable, Equatable, Sendable {
    let type: String
    let count: Int
}
struct ClipHeader: Codable, Equatable, Sendable {
    let id: UUID
    let revision: UInt64
    let formats: [ClipFormat]
    let files: FileOffer?
    var sender: UUID?
    var receiver: UUID?
}

struct FileEntry: Codable, Equatable, Sendable {
    let parts: [String]   // relative to a single promised root, [] for that root
    let size: Int64?     // nil denotes a directory
    let modified: Date?
}

enum SharePacket: Codable, Equatable, Sendable {
    case bind(UUID, UUID, UUID)
    case clipboard(ClipHeader)
    case fetch(UUID, UUID, Int)
    case plan(UUID, Int64, Int)
    case entry(UUID, FileEntry)
    case bytes(UUID, Data)
    case finish(UUID, Data)
    case receipt(UUID)
    case cancel(UUID, TransferError)

    static let chunkSize = 128 * 1024
    private static let headerSize = 17

    func encode() throws -> Data {
        var body = Data()
        if case .bytes(let id, let data) = self {
            guard (1...Self.chunkSize).contains(data.count) else { throw WireError.invalidSize }
            body.append(1)
            withUnsafeBytes(of: id.uuid) { body.append(contentsOf: $0) }
            body.append(data)
        } else {
            body.append(0)
            body.append(try JSONEncoder().encode(self))
            guard body.count <= WireCodec.limit else { throw WireError.invalidSize }
        }
        return withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) } + body
    }
    static func payloadSize(_ prefix: Data) throws -> Int {
        guard prefix.count == 4 else { throw WireError.invalidSize }
        let n = prefix.reduce(0) { $0 << 8 | Int($1) }
        guard (2...(chunkSize + headerSize)).contains(n) else { throw WireError.invalidSize }
        return n
    }
    static func decode(_ data: Data) throws -> Self {
        if data.first == 1 {
            guard data.count > headerSize && data.count <= headerSize + chunkSize else { throw WireError.invalidSize }
            let uuid = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: uuid_t.self) }
            return .bytes(UUID(uuid: uuid), Data(data.dropFirst(headerSize)))
        }
        guard data.first == 0, data.count <= WireCodec.limit else { throw WireError.invalidSize }
        let packet = try JSONDecoder().decode(Self.self, from: data.dropFirst())
        if case .bytes = packet { throw WireError.protocolViolation }
        return packet
    }
}

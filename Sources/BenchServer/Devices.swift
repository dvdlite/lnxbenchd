import BenchCore
import Crypto
import Foundation

/// The paired devices, one token each. Only a SHA-256 of each token is
/// kept: tokens are 256 random bits, so a hash is as good as a slow KDF
/// here, and a leaked file doesn't let anyone in.
///
/// The file is read on every check, so `lnxbenchd pair` and `lnxbenchd revoke`
/// take effect on a running server without a restart.
public struct DeviceStore: Sendable {
    public let file: URL

    public struct Device: Codable, Sendable, Equatable {
        public var name: String
        /// Lowercase hex SHA-256 of the token.
        public var tokenHash: String
        public var created: Date
        /// The key the device opens sealed notifications with, base64:
        /// derived from its token and the host name in its link, as the
        /// app derives it (`NotificationSeal.key`). Kept so notifications
        /// can be sealed without keeping the token; it can't be turned back
        /// into one. Nil for devices paired without a public host.
        public var sealKey: String?
    }

    private struct Contents: Codable {
        var devices: [Device]
    }

    public init(stateDirectory: URL) {
        file = stateDirectory.appendingPathComponent("devices.json")
    }

    public func list() throws -> [Device] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let data = try Data(contentsOf: file)
        return try Self.decoder.decode(Contents.self, from: data).devices
    }

    /// Makes a token for a new device and saves its hash. Returns the
    /// token, which is never stored and can't be shown again.
    public func pair(device name: String, replacing: Bool = false, sealHost: String? = nil, now: Date = .now) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidName(name) else { throw DeviceError.badName(name) }
        var devices = try list()
        if devices.contains(where: { $0.name == name }) {
            guard replacing else { throw DeviceError.exists(name) }
            devices.removeAll { $0.name == name }
        }
        let token = PairingInfo.makeToken()
        let sealKey = sealHost.map { NotificationSeal.key(token: token, host: $0).withUnsafeBytes { Data($0).base64EncodedString() } }
        devices.append(Device(name: name, tokenHash: Self.hash(token), created: now, sealKey: sealKey))
        try save(devices)
        return token
    }

    /// The key a device opens sealed notifications with, if it has one.
    public func sealKey(for name: String) -> SymmetricKey? {
        guard let stored = (try? list())?.first(where: { $0.name == name })?.sealKey,
            let data = Data(base64Encoded: stored), data.count == 32
        else { return nil }
        return SymmetricKey(data: data)
    }

    /// Removes a device. Its open connections are dropped by the server.
    public func revoke(device name: String) throws {
        var devices = try list()
        guard devices.contains(where: { $0.name == name }) else { throw DeviceError.unknown(name) }
        devices.removeAll { $0.name == name }
        try save(devices)
    }

    /// The device this token belongs to, or nil. Compares against every
    /// device, in constant time per comparison, without stopping early.
    public func device(for token: String) -> String? {
        guard let devices = try? list() else { return nil }
        let presented = Array(SHA256.hash(data: Data(token.utf8)))
        var found: String?
        for device in devices {
            guard let stored = Self.bytes(hex: device.tokenHash) else { continue }
            if Self.constantTimeEqual(stored, presented), found == nil { found = device.name }
        }
        return found
    }

    /// Whether this device is still paired, for dropping revoked ones.
    /// False only when the file says the device isn't there any more. A
    /// file that can't be read right now (out of descriptors, say) is no
    /// reason to drop a device that's connected.
    public func isPaired(_ name: String) -> Bool {
        guard let devices = try? list() else { return true }
        return devices.contains { $0.name == name }
    }

    // MARK: -

    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64
            && name.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || "-_. ".unicodeScalars.contains($0)
            }
    }

    static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for i in a.indices { difference |= a[i] ^ b[i] }
        return difference == 0
    }

    static func bytes(hex: String) -> [UInt8]? {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        return out
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): c - UInt8(ascii: "a") + 10
        default: nil
        }
    }

    /// Writes the list with mode 600 in a 700 directory, atomically.
    private func save(_ devices: [Device]) throws {
        let directory = file.deletingLastPathComponent()
        try StateDirectory.prepare(directory)
        let data = try Self.encoder.encode(Contents(devices: devices))
        let temporary = directory.appendingPathComponent(".devices.json.\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw DeviceError.unwritable(temporary.path)
        }
        if rename(temporary.path, file.path) != 0 {
            try? FileManager.default.removeItem(at: temporary)
            throw DeviceError.unwritable(file.path)
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

public enum DeviceError: Error, CustomStringConvertible {
    case badName(String)
    case exists(String)
    case unknown(String)
    case unwritable(String)

    public var description: String {
        switch self {
        case .badName(let name): "Device names are 1–64 letters, digits, spaces, '-', '_' or '.': \(name)"
        case .exists(let name): "A device named \(name) is already paired. Use --replace to give it a new token."
        case .unknown(let name): "No device named \(name)."
        case .unwritable(let path): "Couldn't write \(path)."
        }
    }
}

enum StateDirectory {
    /// Creates the directory with mode 700, or tightens an existing one.
    static func prepare(_ directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
}

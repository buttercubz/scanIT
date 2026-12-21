import CryptoKit
import Foundation
import Security

/// How each device proves it is who it says it is: the 6-digit code the first time, and afterwards a long key specific to
/// that iPhone and that Mac.
///
/// The code is short so that it can be typed, and therefore guessable: someone on the same Wi‑Fi posing as the Mac could
/// try the million codes against the iPhone's connection attempt. Now it is only used once; in that first connection,
/// already encrypted, the Mac gives the iPhone 32 random bytes, and from then on there is nothing to guess.
public struct LinkKey: Codable, Sendable, Equatable {
    public var identity: String
    public var secret: Data

    static let codeIdentity = "scanIT"

    /// The salt and the label tie the key to this protocol: the same code used elsewhere does not produce the same key.
    public static func code(_ pairingCode: String) -> LinkKey {
        LinkKey(identity: codeIdentity, secret: PairingTLS.key(for: pairingCode).withUnsafeBytes { Data($0) })
    }

    static func random() -> LinkKey {
        LinkKey(identity: "dev:\(UUID().uuidString)", secret: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
    }

    public var isCode: Bool { identity == Self.codeIdentity }
}

/// The keys this Mac has handed out. The receiver has to know them all before listening, so there are always a few spare
/// ones already made: pairing a new iPhone means handing it one of those, without restarting anything.
public final class LinkKeyring: @unchecked Sendable {
    private struct Entry: Codable {
        var key: LinkKey
        var issuedAt: Date?
    }

    /// iPhones that are remembered; the oldest one makes room.
    static let maximumDevices = 12
    static let spares = 3

    private let lock = NSLock()
    private var entries: [Entry]
    private let store: @Sendable (Data) -> Void

    /// - Parameters:
    ///   - saved: what was saved last time (`nil`, nothing).
    ///   - store: where to save it. They are secrets: the Keychain, not a file.
    public init(saved: Data?, store: @escaping @Sendable (Data) -> Void) {
        entries = saved.flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        self.store = store
    }

    private func save() { if let data = try? JSONEncoder().encode(entries) { store(data) } }

    /// The ones the receiver has to accept (handed out and spare).
    func accepted() -> [LinkKey] {
        lock.withLock {
            let missing = Self.spares - entries.filter { $0.issuedAt == nil }.count
            if missing > 0 {
                for _ in 0..<missing { entries.append(.init(key: .random(), issuedAt: nil)) }
                save()
            }
            return entries.map(\.key)
        }
    }

    /// Hands out a spare one. `nil` if none is left: that iPhone keeps using the code until the receiver restarts.
    func issue(now: Date = Date()) -> LinkKey? {
        lock.withLock {
            guard let i = entries.firstIndex(where: { $0.issuedAt == nil }) else { return nil }
            entries[i].issuedAt = now
            let key = entries[i].key
            let given = entries.filter { $0.issuedAt != nil }.sorted { $0.issuedAt! < $1.issuedAt! }
            let forgotten = Set(given.dropLast(Self.maximumDevices).map(\.key.identity))
            entries.removeAll { forgotten.contains($0.key.identity) }
            save()
            return key
        }
    }

    public var deviceCount: Int { lock.withLock { entries.filter { $0.issuedAt != nil }.count } }

    /// Forgets all iPhones: they will have to type the new code.
    public func revokeAll() { lock.withLock { entries = []; save() } }
}

/// Keychain, for the link keys (generic passwords of this program).
public enum LinkKeychain {
    private static func query(_ service: String, _ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    public static func load(service: String, account: String) -> Data? {
        var q = query(service, account)
        q[kSecReturnData] = true
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    @discardableResult
    public static func save(_ data: Data, service: String, account: String) -> Bool {
        let q = query(service, account)
        let change: [CFString: Any] = [kSecValueData: data]
        let status = SecItemUpdate(q as CFDictionary, change as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        // Also needed with the iPhone locked: uploading continues.
        let add = q.merging(change) { $1 }.merging([kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 }
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    #if os(macOS)
    /// The app carries the signature of a development team: the same across all its versions, and the Keychain recognizes
    /// it without asking.
    public static let isTeamSigned: Bool = {
        var me: SecCode?, code: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me, SecCodeCopyStaticCode(me, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return false }
        return (info as? [CFString: Any])?[kSecCodeInfoTeamIdentifier] != nil
    }()
    #endif

    public static func delete(service: String, account: String) { SecItemDelete(query(service, account) as CFDictionary) }
}

import CryptoKit
import Foundation
import Security

/// Con qué demuestra cada equipo que es quien dice: el código de 6 cifras la primera vez, y después una clave larga propia de ese
/// iPhone y ese Mac.
///
/// El código es corto para poder teclearlo, y por eso adivinable: alguien en la misma Wi‑Fi que se hiciera pasar por el Mac podía
/// probar el millón de códigos sobre el intento de conexión del iPhone. Ahora solo se usa una vez; en esa primera conexión, ya
/// cifrada, el Mac le da al iPhone 32 bytes al azar, y a partir de ahí no hay nada que adivinar.
public struct LinkKey: Codable, Sendable, Equatable {
    public var identity: String
    public var secret: Data

    static let codeIdentity = "scanIT"

    /// La sal y la etiqueta fijan la clave a este protocolo: el mismo código usado en otro sitio no produce la misma clave.
    public static func code(_ pairingCode: String) -> LinkKey {
        LinkKey(identity: codeIdentity, secret: PairingTLS.key(for: pairingCode).withUnsafeBytes { Data($0) })
    }

    static func random() -> LinkKey {
        LinkKey(identity: "dev:\(UUID().uuidString)", secret: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
    }

    public var isCode: Bool { identity == Self.codeIdentity }
}

/// Las claves que ha dado este Mac. El receptor tiene que conocerlas todas antes de escuchar, así que siempre hay unas cuantas de
/// reserva ya hechas: emparejar un iPhone nuevo es entregarle una de esas, sin reiniciar nada.
public final class LinkKeyring: @unchecked Sendable {
    private struct Entry: Codable {
        var key: LinkKey
        var issuedAt: Date?
    }

    /// iPhones que se recuerdan; el más antiguo deja sitio.
    static let maximumDevices = 12
    static let spares = 3

    private let lock = NSLock()
    private var entries: [Entry]
    private let store: @Sendable (Data) -> Void

    /// - Parameters:
    ///   - saved: lo que se guardó la última vez (`nil`, nada).
    ///   - store: dónde guardarlo. Son secretos: el Llavero, no un archivo.
    public init(saved: Data?, store: @escaping @Sendable (Data) -> Void) {
        entries = saved.flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        self.store = store
    }

    private func save() { if let data = try? JSONEncoder().encode(entries) { store(data) } }

    /// Las que tiene que aceptar el receptor (entregadas y de reserva).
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

    /// Entrega una de reserva. `nil` si no queda ninguna: ese iPhone sigue con el código hasta que el receptor se reinicie.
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

    /// Olvida todos los iPhones: tendrán que teclear el código nuevo.
    public func revokeAll() { lock.withLock { entries = []; save() } }
}

/// Llavero, para las claves del enlace (contraseñas genéricas de este programa).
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
        // Con el iPhone bloqueado también hace falta: se sigue subiendo.
        let add = q.merging(change) { $1 }.merging([kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 }
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    #if os(macOS)
    /// La app lleva la firma de un equipo de desarrollo: la misma en todas sus versiones, y el Llavero la reconoce sin preguntar.
    public static let isTeamSigned: Bool = {
        var me: SecCode?, code: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me, SecCodeCopyStaticCode(me, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return false }
        return (info as? [CFString: Any])?[kSecCodeInfoTeamIdentifier] != nil
    }()
    #endif

    public static func delete(service: String, account: String) { SecItemDelete(query(service, account) as CFDictionary) }
}

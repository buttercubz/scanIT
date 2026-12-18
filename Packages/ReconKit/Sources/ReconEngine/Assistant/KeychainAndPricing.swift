import Foundation
import Security

/// Claves de los proveedores en el Llavero de macOS: nunca en `session.json`, archivos ni logs.
public enum KeychainStore {
    static func service(_ provider: ProviderID) -> String { "dev.scanit.reconstudio.\(provider.rawValue)" }

    public static func save(_ key: String, for provider: ProviderID) throws {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service(provider), kSecAttrAccount: "api-key"]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData] = Data(key.utf8)
        add[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlocked
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw ProviderError.decoding("Llavero: error \(status)") }
    }

    public static func load(_ provider: ProviderID) -> String? {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service(provider), kSecAttrAccount: "api-key",
                                      kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Hay una clave guardada. No lee su contenido (la interfaz pregunta esto a menudo y no necesita la clave).
    public static func exists(_ provider: ProviderID) -> Bool {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service(provider), kSecAttrAccount: "api-key",
                                      kSecMatchLimit: kSecMatchLimitOne]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    public static func delete(_ provider: ProviderID) {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service(provider), kSecAttrAccount: "api-key"]
        SecItemDelete(query as CFDictionary)
    }
}

/// Precio por millón de tokens (USD). Editable: OpenAI y Gemini cambian de modelos y precios a menudo.
public struct ModelPrice: Codable, Sendable, Equatable {
    public var inputPerMillion: Double
    public var outputPerMillion: Double
    public var cacheReadPerMillion: Double?
}

public enum Pricing {
    /// Precios de Claude verificados en la documentación (dic. 2026).
    public static let builtIn: [String: ModelPrice] = [
        "claude-opus-5-5": ModelPrice(inputPerMillion: 4, outputPerMillion: 20, cacheReadPerMillion: 0.20),
        "claude-sonnet-5-5": ModelPrice(inputPerMillion: 2, outputPerMillion: 10, cacheReadPerMillion: 0.10),
        "claude-haiku-5-5": ModelPrice(inputPerMillion: 0.10, outputPerMillion: 0.50, cacheReadPerMillion: nil),
    ]

    static let defaultsKey = "assistantModelPrices"

    public static var custom: [String: ModelPrice] {
        get {
            guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return [:] }
            return (try? JSONDecoder().decode([String: ModelPrice].self, from: data)) ?? [:]
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: defaultsKey) }
    }

    public static func price(for model: String) -> ModelPrice? { custom[model] ?? builtIn[model] }

    /// `nil` si no se conoce el precio del modelo.
    public static func estimateCostUSD(_ usage: TokenUsage, model: String) -> Double? {
        guard let p = price(for: model) else { return nil }
        let uncached = max(0, usage.input - usage.cacheRead - usage.cacheWrite)
        return (Double(uncached) * p.inputPerMillion + Double(usage.cacheRead) * (p.cacheReadPerMillion ?? p.inputPerMillion)
            + Double(usage.cacheWrite) * p.inputPerMillion * 1.25
            + Double(usage.output) * p.outputPerMillion) / 1_000_000
    }
}

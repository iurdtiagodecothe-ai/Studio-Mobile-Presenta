import Foundation
import Security

/// Guarda as chaves de transmissão no Keychain do aparelho (não ficam em arquivo comum).
enum SecretStore {
    private static let service = "com.apresenta.estudio.live"

    static func get(_ account: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }

    static func set(_ value: String, for account: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty, let data = value.data(using: .utf8) else { return }
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

enum LiveDestination: String, CaseIterable, Identifiable {
    case youtube, facebook
    var id: String { rawValue }

    /// Destinos já disponíveis no app.
    static let enabled: [LiveDestination] = [.youtube, .facebook]

    var title: String {
        switch self {
        case .youtube: return "YouTube"
        case .facebook: return "Facebook"
        }
    }

    var defaultServer: String {
        switch self {
        case .youtube: return "rtmp://a.rtmp.youtube.com/live2"
        case .facebook: return "rtmps://live-api-s.facebook.com:443/rtmp/"
        }
    }

    var help: String {
        switch self {
        case .youtube:
            return "No YouTube Studio, toque em Criar → Transmitir ao vivo. Copie a Chave de transmissão e cole abaixo. O servidor já vem preenchido."
        case .facebook:
            return "No Facebook, abra Vídeo ao vivo → Software de transmissão. Copie a Chave de transmissão e cole abaixo."
        }
    }

    var serverKey: String { "live.server.\(rawValue)" }
    var onKey: String { "live.on.\(rawValue)" }
    var secretKey: String { "streamkey.\(rawValue)" }
}

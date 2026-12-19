import Foundation
import NetworkExtension

enum WiFiLink {
    static func join(ssid: String, password: String) async throws {
        let cleanSSID = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSSID.isEmpty else {
            throw NBError("SSID 为空，请先从车辆读取 Wi-Fi 信息")
        }
        let config: NEHotspotConfiguration
        if password.isEmpty {
            config = NEHotspotConfiguration(ssid: cleanSSID)
        } else {
            config = NEHotspotConfiguration(ssid: cleanSSID, passphrase: password, isWEP: false)
        }
        config.joinOnce = true
        do {
            try await NEHotspotConfigurationManager.shared.apply(config)
        } catch let err as NSError {
            if err.domain == NEHotspotConfigurationErrorDomain,
               err.code == NEHotspotConfigurationError.alreadyAssociated.rawValue {
                return
            }
            throw NBError("加入 Wi-Fi 失败: \(err.localizedDescription)")
        }
    }

    static func forget(ssid: String) {
        let clean = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: clean)
    }
}

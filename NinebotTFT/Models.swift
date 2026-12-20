import Foundation

struct VehicleIdentity: Equatable {
    let savedKey: Bool
    let authParameter: Data
    let serialBytes: Data
    let serial: String
}

struct TftWifiInfo: Equatable {
    let ssid: String
    let password: String
    let ip: String
    let port: Int
}

struct ThemeSlotInfo: Identifiable, Equatable {
    let slot: Int
    let used: Bool
    let flags: Int
    let size: Int
    let crc32: UInt32
    let slug: String
    let title: String

    var id: Int { slot }
}

struct ThemeCatalog: Equatable {
    let activeSlot: Int
    let activeState: Int
    let seq: UInt32
    let maxThemeBytes: Int
    let slots: [ThemeSlotInfo]
    /// 本次读取用的通道标:UDP / TCP
    let transport: String
}

struct ParsedNtm {
    let slugBytes20: Data
    let slug: String
    let title: String
    let totalBytes: Int
    let flags: Int
    let fullCrc32: UInt32
}

enum VehicleCatalog {
    static let models: [String: [String]] = [
        "2PDE": ["MzMIX 2025"],
        "2PDA": ["MzMAX 2025", "MMAX2 110P"],
        "0WDA": ["MzMIX 2024"],
        "2PDD": ["Mz110"],
        "2VDA": ["MMAX110 Mk2"],
        "1RDA": ["MMAX2 110P"],
        "1RDF": ["MMAX2 110P EVA"],
        "N4DE": ["Dz110P"],
        "N4DI": ["Dz110P Mk2"],
        "1PDB": ["Kz110"],
        "0KDK": ["F2z110 MAX"],
        "0MDA": ["Cz90"],
        "26DA": ["Fz1 60"],
        "36DC": ["Fz3 30"],
        "36DB": ["Fz3 110"],
        "3QDB": ["Fz5 110"],
        "4LDA": ["M5 / Mz3 30"],
        "4LDB": ["M5 / Mz3 30 闪骑"],
        "2HDC": ["N3 70c"]
    ]

    static func displayName(for serialOrName: String?) -> String? {
        guard let serial = serialOrName else { return nil }
        let norm = serial.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard norm.count >= 4 else { return nil }
        let key = String(norm.prefix(4))
        guard let list = models[key], !list.isEmpty else { return nil }
        var seen: [String] = []
        for name in list where !seen.contains(name) { seen.append(name) }
        return seen.joined(separator: " / ")
    }

    static func looksLikeNinebotName(_ name: String) -> Bool {
        let upper = name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !upper.isEmpty else { return false }
        if upper.hasPrefix("NB") || upper.hasPrefix("NINEBOT") || upper.hasPrefix("SEGWAY") {
            return true
        }
        if upper.count >= 4, models[String(upper.prefix(4))] != nil {
            return true
        }
        return false
    }
}

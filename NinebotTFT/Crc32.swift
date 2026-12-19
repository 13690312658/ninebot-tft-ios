import Foundation

enum CRC32 {
    private static let table: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                if c & 1 != 0 {
                    c = 0xEDB88320 ^ (c >> 1)
                } else {
                    c = c >> 1
                }
            }
            t[i] = c
        }
        return t
    }()

    static func compute(_ bytes: [UInt8], start: Int = 0, end: Int? = nil) -> UInt32 {
        let e = end ?? bytes.count
        var crc: UInt32 = 0xFFFFFFFF
        var i = start
        while i < e && i < bytes.count {
            let idx = Int((crc ^ UInt32(bytes[i])) & 0xFF)
            crc = table[idx] ^ (crc >> 8)
            i += 1
        }
        return crc ^ 0xFFFFFFFF
    }

    static func compute(_ data: Data) -> UInt32 {
        compute([UInt8](data), start: 0, end: data.count)
    }
}

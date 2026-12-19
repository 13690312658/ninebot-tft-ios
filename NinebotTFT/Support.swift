import Foundation

enum NBError: Error, LocalizedError {
    case message(String)

    init(_ msg: String) { self = .message(msg) }

    var errorDescription: String? {
        switch self {
        case .message(let m): return m
        }
    }
}

extension Data {
    init(hex: String) {
        var bytes = [UInt8]()
        let chars = Array(hex)
        var i = 0
        while i + 1 < chars.count {
            if let v = UInt8(String(chars[i...i + 1]), radix: 16) {
                bytes.append(v)
            }
            i += 2
        }
        self.init(bytes)
    }

    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

func u16le(_ b: [UInt8], _ off: Int) -> Int {
    guard off >= 0, off + 1 < b.count else { return 0 }
    return Int(b[off]) | (Int(b[off + 1]) << 8)
}

func i16le(_ b: [UInt8], _ off: Int) -> Int {
    guard off >= 0, off + 1 < b.count else { return 0 }
    let v = UInt16(b[off]) | (UInt16(b[off + 1]) << 8)
    return Int(Int16(bitPattern: v))
}

func u32le(_ b: [UInt8], _ off: Int) -> UInt32 {
    guard off >= 0, off + 3 < b.count else { return 0 }
    return UInt32(b[off])
        | (UInt32(b[off + 1]) << 8)
        | (UInt32(b[off + 2]) << 16)
        | (UInt32(b[off + 3]) << 24)
}

func i32le(_ b: [UInt8], _ off: Int) -> Int {
    Int(Int32(bitPattern: u32le(b, off)))
}

func u32be(_ b: [UInt8], _ off: Int) -> UInt32 {
    guard off >= 0, off + 3 < b.count else { return 0 }
    return (UInt32(b[off]) << 24)
        | (UInt32(b[off + 1]) << 16)
        | (UInt32(b[off + 2]) << 8)
        | UInt32(b[off + 3])
}

func appendU16LE(_ d: inout Data, _ v: Int) {
    d.append(UInt8(v & 0xFF))
    d.append(UInt8((v >> 8) & 0xFF))
}

func appendU32LE(_ d: inout Data, _ v: UInt32) {
    d.append(UInt8(v & 0xFF))
    d.append(UInt8((v >> 8) & 0xFF))
    d.append(UInt8((v >> 16) & 0xFF))
    d.append(UInt8((v >> 24) & 0xFF))
}

func formatNinebotVersion(_ raw: Int) -> String {
    let major = (raw >> 8) & 0xF
    let minor = (raw >> 4) & 0xF
    let patch = raw & 0xF
    return "\(major).\(minor).\(patch)"
}

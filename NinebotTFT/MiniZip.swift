import Foundation
import Compression

enum MiniZip {
    struct Entry {
        let name: String
        let data: Data
    }

    /// 从 `startOffset` 起按中央目录解析一个标准 ZIP。
    static func extract(_ data: Data, startOffset: Int) throws -> [Entry] {
        let bytes = [UInt8](data)
        guard startOffset >= 0, startOffset + 22 <= bytes.count else {
            throw NBError("固件包内 ZIP 结构无效")
        }

        // 从后往前找 End Of Central Directory（PK\x05\x06）
        var eocd = -1
        var i = bytes.count - 22
        let stop = max(0, bytes.count - 65557)
        while i >= stop {
            if bytes[i] == 0x50, bytes[i + 1] == 0x4B, bytes[i + 2] == 0x05, bytes[i + 3] == 0x06 {
                eocd = i
                break
            }
            i -= 1
        }
        guard eocd >= 0 else {
            throw NBError("固件包内 ZIP 结构无效（找不到目录）")
        }

        let count = u16le(bytes, eocd + 10)
        let cdOffset = Int(u32le(bytes, eocd + 16))
        var p = startOffset + cdOffset
        var entries: [Entry] = []
        entries.reserveCapacity(count)

        for _ in 0..<count {
            guard p + 46 <= bytes.count, u32le(bytes, p) == 0x02014B50 else {
                throw NBError("固件包 ZIP 中央目录损坏")
            }
            let method = u16le(bytes, p + 10)
            let compSize = Int(u32le(bytes, p + 20))
            let uncompSize = Int(u32le(bytes, p + 24))
            let nameLen = u16le(bytes, p + 28)
            let extraLen = u16le(bytes, p + 30)
            let commentLen = u16le(bytes, p + 32)
            let localOff = Int(u32le(bytes, p + 42))

            guard p + 46 + nameLen <= bytes.count else {
                throw NBError("ZIP 文件名越界")
            }
            let name = String(bytes: bytes[(p + 46)..<(p + 46 + nameLen)], encoding: .utf8) ?? ""

            let loc = startOffset + localOff
            guard loc + 30 <= bytes.count, u32le(bytes, loc) == 0x04034B50 else {
                throw NBError("ZIP 本地文件头损坏")
            }
            let lNameLen = u16le(bytes, loc + 26)
            let lExtraLen = u16le(bytes, loc + 28)
            let dataStart = loc + 30 + lNameLen + lExtraLen
            guard dataStart >= 0, compSize >= 0, dataStart + compSize <= bytes.count else {
                throw NBError("ZIP 数据越界: \(name)")
            }
            let comp = Data(bytes[dataStart..<(dataStart + compSize)])
            let fileData: Data
            if method == 0 {
                fileData = comp
            } else if method == 8 {
                fileData = try inflateRaw(comp, expected: uncompSize)
            } else {
                throw NBError("不支持的 ZIP 压缩方式 \(method)（\(name)）")
            }
            if fileData.count != uncompSize {
                throw NBError("ZIP 解压长度不符（\(name)）")
            }
            entries.append(Entry(name: name, data: fileData))
            p += 46 + nameLen + extraLen + commentLen
        }
        return entries
    }

    private static func inflateRaw(_ src: Data, expected: Int) throws -> Data {
        if expected == 0 { return Data() }
        var out = Data(count: expected)
        let written: Int = out.withUnsafeMutableBytes { dst -> Int in
            src.withUnsafeBytes { sp -> Int in
                guard let dstBase = dst.bindMemory(to: UInt8.self).baseAddress,
                      let srcBase = sp.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_decode_buffer(dstBase, expected, srcBase, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expected else {
            throw NBError("ZIP 解压失败")
        }
        return out
    }
}

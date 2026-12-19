import Foundation
import CryptoKit
import CommonCrypto

struct NBDecryptedFrame {
    let counter: Int
    let valid: Bool
    let plain: Data
}

/// Ninebot Encryption2（BLE 会话加密）的 Swift 复刻。
/// 与安卓工具的逻辑逐条对齐：SHA1 派生密钥、AES-128 ECB 单块、计数器流加密、4 字节 MAC。
final class NinebotEncryption2 {
    static let apkConstant = Data(hex: "97CFB802844143DE56002B3B34780A5D")

    private let first16: Data
    private let fallbackPassword: Data
    private var initialMask: Data
    private var sessionKey: Data?
    private var authParam: Data?

    init(bluetoothName: String) {
        let ascii = NinebotEncryption2.asciiBytes(bluetoothName)
        var f16 = Data(count: 16)
        let n = min(16, ascii.count)
        if n > 0 {
            f16.replaceSubrange(0..<n, with: ascii.subdata(in: 0..<n))
        }
        first16 = f16
        if ascii.count > 16 {
            fallbackPassword = ascii.subdata(in: (ascii.count - 16)..<ascii.count)
        } else {
            fallbackPassword = f16
        }
        let digest = NinebotEncryption2.sha1(f16 + NinebotEncryption2.apkConstant)
        let key = Data(digest.prefix(16))
        initialMask = NinebotEncryption2.aesBlock(key: key, block: NinebotEncryption2.apkConstant)
    }

    func establish(password16: Data, auth16: Data) {
        let digest = NinebotEncryption2.sha1(password16 + auth16)
        sessionKey = Data(digest.prefix(16))
        authParam = auth16
    }

    func establishPairing(auth16: Data) {
        establish(password16: fallbackPassword, auth16: auth16)
    }

    func encryptInitial(_ plain: Data) -> Data {
        let bytes = [UInt8](plain)
        guard bytes.count >= 3 else { return Data() }
        var out = Data(bytes[0..<3])
        let mask = [UInt8](initialMask)
        var sum: UInt32 = 0
        var body = [UInt8]()
        body.reserveCapacity(bytes.count - 3)
        var i = 3
        while i < bytes.count {
            let v = bytes[i]
            body.append(v ^ mask[(i - 3) & 15])
            sum = (sum + UInt32(v)) & 0xFFFF
            i += 1
        }
        out.append(contentsOf: body)
        let complemented = (~sum) & 0xFFFF
        out.append(contentsOf: [0, 0, UInt8(complemented & 0xFF), UInt8((complemented >> 8) & 0xFF), 0, 0])
        return out
    }

    func decryptInitial(_ wire: Data) -> Data {
        guard wire.count >= 9 else { return Data() }
        let bytes = [UInt8](wire)
        let bodyEnd = bytes.count - 6
        let mask = [UInt8](initialMask)
        var out = [UInt8](repeating: 0, count: bodyEnd)
        for i in 0..<min(3, bodyEnd) { out[i] = bytes[i] }
        var i = 3
        while i < bodyEnd {
            out[i] = bytes[i] ^ mask[(i - 3) & 15]
            i += 1
        }
        return Data(out)
    }

    func encryptFrame(counter: Int, plainFrame: Data) -> Data {
        let bytes = [UInt8](plainFrame)
        guard bytes.count >= 3 else { return Data() }
        let body = Data(bytes[3...])
        let encBody = counterXor(counter: counter, body: body)
        let tag = mac(counter: counter, plainFrame: plainFrame)
        var out = plainFrame.subdata(in: 0..<3)
        out.append(encBody)
        out.append(tag)
        out.append(contentsOf: [UInt8((counter >> 8) & 0xFF), UInt8(counter & 0xFF)])
        return out
    }

    func decryptFrame(_ wire: Data) -> NBDecryptedFrame {
        let bytes = [UInt8](wire)
        guard bytes.count >= 9 else {
            return NBDecryptedFrame(counter: 0, valid: false, plain: Data())
        }
        let n = bytes.count
        let counter = (Int(bytes[n - 2]) << 8) | Int(bytes[n - 1])
        let body = Data(bytes[3..<(n - 6)])
        let decBody = counterXor(counter: counter, body: body)
        var plain = wire.subdata(in: 0..<3)
        plain.append(decBody)
        let expected = mac(counter: counter, plainFrame: plain)
        let actual = Data(bytes[(n - 6)..<(n - 2)])
        return NBDecryptedFrame(counter: counter, valid: expected == actual, plain: plain)
    }

    private func nonce(_ counter: Int) -> [UInt8] {
        var nonce = [UInt8](repeating: 0, count: 13)
        nonce[2] = UInt8((counter >> 8) & 0xFF)
        nonce[3] = UInt8(counter & 0xFF)
        if let ap = authParam {
            let ab = [UInt8](ap)
            for i in 0..<min(8, ab.count) {
                nonce[4 + i] = ab[i]
            }
        }
        return nonce
    }

    private func counterXor(counter: Int, body: Data) -> Data {
        guard let key = sessionKey else { return body }
        let nc = nonce(counter)
        let bodyBytes = [UInt8](body)
        var out = [UInt8](repeating: 0, count: bodyBytes.count)
        var blockIndex = 1
        var offset = 0
        while offset < bodyBytes.count {
            var block = [UInt8](repeating: 0, count: 16)
            block[0] = 1
            for i in 0..<13 { block[1 + i] = nc[i] }
            block[15] = UInt8(blockIndex & 0xFF)
            let mask = [UInt8](NinebotEncryption2.aesBlock(key: key, block: Data(block)))
            let count = min(16, bodyBytes.count - offset)
            for i in 0..<count {
                out[offset + i] = bodyBytes[offset + i] ^ mask[i]
            }
            offset += 16
            blockIndex += 1
        }
        return Data(out)
    }

    private func mac(counter: Int, plainFrame: Data) -> Data {
        guard let key = sessionKey else { return Data(count: 4) }
        let nc = nonce(counter)
        let pb = [UInt8](plainFrame)

        var block = [UInt8](repeating: 0, count: 16)
        block[0] = 89
        for i in 0..<13 { block[1 + i] = nc[i] }
        block[15] = UInt8((pb.count - 3) & 0xFF)
        var state = [UInt8](NinebotEncryption2.aesBlock(key: key, block: Data(block)))

        var headerPad = [UInt8](repeating: 0, count: 16)
        for i in 0..<min(3, pb.count) { headerPad[i] = pb[i] }

        var x = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 { x[i] = state[i] ^ headerPad[i] }
        state = [UInt8](NinebotEncryption2.aesBlock(key: key, block: Data(x)))

        var offset = 3
        while offset < pb.count {
            var bodyBlock = [UInt8](repeating: 0, count: 16)
            let length = min(16, pb.count - offset)
            for i in 0..<length { bodyBlock[i] = pb[offset + i] }
            for i in 0..<16 { x[i] = state[i] ^ bodyBlock[i] }
            state = [UInt8](NinebotEncryption2.aesBlock(key: key, block: Data(x)))
            offset += 16
        }

        var blk2 = [UInt8](repeating: 0, count: 16)
        blk2[0] = 1
        for i in 0..<13 { blk2[1 + i] = nc[i] }
        blk2[15] = 0
        let mask = [UInt8](NinebotEncryption2.aesBlock(key: key, block: Data(blk2)))

        var tag = [UInt8](repeating: 0, count: 4)
        for i in 0..<4 { tag[i] = state[i] ^ mask[i] }
        return Data(tag)
    }

    // MARK: - Primitives

    private static func asciiBytes(_ value: String) -> Data {
        var out = [UInt8]()
        for unit in value.utf16 {
            out.append(unit <= 127 ? UInt8(unit) : 63)
        }
        return Data(out)
    }

    private static func sha1(_ data: Data) -> Data {
        var h = Insecure.SHA1()
        h.update(data: data)
        return Data(h.finalize())
    }

    static func aesBlock(key: Data, block: Data) -> Data {
        let keyArr = [UInt8](key)
        var inArr = [UInt8](block)
        while inArr.count < 16 { inArr.append(0) }
        if inArr.count > 16 { inArr = Array(inArr.prefix(16)) }
        var outArr = [UInt8](repeating: 0, count: 16)
        var moved = 0
        let status: Int32 = keyArr.withUnsafeBytes { kp in
            inArr.withUnsafeBytes { ip in
                outArr.withUnsafeMutableBytes { op in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        kp.baseAddress, 16, nil,
                        ip.baseAddress, 16,
                        op.baseAddress, 16,
                        &moved
                    )
                }
            }
        }
        if status != kCCSuccess {
            return Data(count: 16)
        }
        return Data(outArr)
    }

    static func randomBytes(_ length: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: length)
        _ = SecRandomCopyBytes(kSecRandomDefault, length, &bytes)
        return Data(bytes)
    }
}

import Foundation
import CryptoKit

struct OtaFrame {
    let src: Int
    let dst: Int
    let cmd: Int
    let index: Int
    let payload: Data
}

final class OtaFrameReader {
    private let sock: TCPSocket
    private var buffer = Data()

    init(sock: TCPSocket) {
        self.sock = sock
    }

    func readAck(timeout: TimeInterval, label: String) throws -> OtaFrame {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let f = tryPop() {
                if f.cmd == 11 || (f.cmd >= 7 && f.cmd <= 10) {
                    return f
                }
                continue
            }
            let remain = deadline.timeIntervalSinceNow
            if remain <= 0 {
                throw NBError("\(label) 等待车机应答超时 (\(Int(timeout * 1000)) ms)")
            }
            do {
                let chunk = try sock.recvSome(maxLen: 1024, timeout: min(remain, 3.0))
                buffer.append(chunk)
            } catch SocketError.timeout {
                if Date() > deadline {
                    throw NBError("\(label) 等待车机应答超时 (\(Int(timeout * 1000)) ms)")
                }
            } catch SocketError.closed {
                throw NBError("\(label) 期间车机关闭了 TCP 连接")
            } catch SocketError.failed(let m) {
                throw NBError("\(label) 读取失败: \(m)")
            }
        }
    }

    private func tryPop() -> OtaFrame? {
        let b = [UInt8](buffer)
        var pos = 0
        while pos + 2 <= b.count {
            if b[pos] == 0x5A && b[pos + 1] == 0xA5 {
                if pos + 3 > b.count { return nil }
                let payloadLen = Int(b[pos + 2])
                if payloadLen > 240 {
                    pos += 1
                    continue
                }
                let totalLen = payloadLen + 9
                if pos + totalLen > b.count { return nil }
                let ck = WifiOtaClient.checksum16(b, pos + 2, pos + 7 + payloadLen)
                let actual = Int(b[pos + 7 + payloadLen]) | (Int(b[pos + 8 + payloadLen]) << 8)
                if ck != actual {
                    pos += 1
                    continue
                }
                let src = Int(b[pos + 3])
                let dst = Int(b[pos + 4])
                let cmd = Int(b[pos + 5])
                let idx = Int(b[pos + 6])
                let payload = Data(b[(pos + 7)..<(pos + 7 + payloadLen)])
                let consumed = pos + totalLen
                buffer = consumed < b.count ? Data(b[consumed...]) : Data()
                return OtaFrame(src: src, dst: dst, cmd: cmd, index: idx, payload: payload)
            }
            pos += 1
        }
        if pos > 0 {
            buffer = pos < b.count ? Data(b[pos...]) : Data()
        }
        return nil
    }
}

enum WifiOtaClient {
    static let defaultPort = 16868
    static let tftBoard: UInt8 = 0x23

    struct FlashProgress {
        let percent: Int
        let bytesPerSec: Double
    }

    // MARK: - Frame helpers

    static func buildFrame(dst: Int, cmd: Int, index: Int, payload: Data) -> Data {
        var f = Data([
            0x5A, 0xA5,
            UInt8(payload.count & 0xFF),
            62,
            UInt8(dst & 0xFF),
            UInt8(cmd & 0xFF),
            UInt8(index & 0xFF)
        ])
        f.append(payload)
        let b = [UInt8](f)
        let ck = checksum16(b, 2, f.count)
        f.append(UInt8(ck & 0xFF))
        f.append(UInt8((ck >> 8) & 0xFF))
        return f
    }

    static func checksum16(_ b: [UInt8], _ start: Int, _ end: Int) -> Int {
        var sum = 0
        var i = start
        let e = min(end, b.count)
        while i < e {
            sum += Int(b[i])
            i += 1
        }
        return (~sum) & 0xFFFF
    }

    static func calculateIapCrc(_ data: Data) -> UInt32 {
        var sum: UInt32 = 0
        for b in data {
            sum = (sum + UInt32(b)) & 0xFFFFFFFF
        }
        return ~sum
    }

    static func statusHint(_ status: Int) -> String {
        switch status {
        case 1: return " (固件体积超限或参数错误)"
        case 4: return " (OTA 未处于就绪状态，请重试)"
        case 5: return " (包序不连续)"
        case 6: return " (CRC 校验失败)"
        case 7: return " (固件 D2X5 头部格式校验未通过)"
        case 8: return " (整包 MD5 校验失败，车机已自动删除临时包，原系统未受影响)"
        case 9: return " (车速必须为 0 且车机处于静止状态)"
        case 11: return " (设备拒绝进入 OTA 模式)"
        default: return ""
        }
    }

    private static func requireStatusZero(_ frame: OtaFrame, stage: String) throws {
        if frame.index != 0 {
            throw NBError("\(stage) 被车机拒绝, status=\(frame.index)\(statusHint(frame.index))")
        }
    }

    // MARK: - Package validation (与安卓工具同口径)

    static func validatePackage(_ data: Data) throws {
        let b = [UInt8](data)
        guard b.count >= 0x100 else { throw NBError("固件文件过小") }
        guard b.count <= 0x700000 else {
            throw NBError("固件文件过大 (\(b.count) B)")
        }
        guard b[0] == 0x44, b[1] == 0x32, b[2] == 0x58, b[3] == 0x35 else {
            throw NBError("拒绝刷入：不是 D2X5 固件包")
        }
        let expectedMagic: [UInt8] = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88]
        guard Array(b[4..<12]) == expectedMagic else {
            throw NBError("拒绝刷入加密或损坏的 D2X5 头（必须是明文 D2X5 头）")
        }
        guard b.count > 0x84 else { throw NBError("固件头部长度异常") }
        guard u32be(b, 0x10) == 0x80 else { throw NBError("D2X5 头长度不是 0x80") }
        guard b[0x80] == 0x50, b[0x81] == 0x4B, b[0x82] == 0x03, b[0x83] == 0x04 else {
            throw NBError("固件包内 ZIP 起始标记无效")
        }
        let headerVersion = u32be(b, 0x14)
        guard headerVersion == 0x02050F else {
            throw NBError(String(format: "固件头版本 0x%X 不受支持（需要 2.5.15 / 0x02050F 的完整 4 分区 A/B 包）", headerVersion))
        }

        let entries = try MiniZip.extract(data, startOffset: 0x80)
        var map: [String: Data] = [:]
        for e in entries {
            if map[e.name] != nil {
                throw NBError("固件包包含重复文件: \(e.name)")
            }
            map[e.name] = e.data
        }
        let partSpecs: [(String, Int)] = [
            ("nuttx_ota.bin", 0x80000),
            ("nuttx_ap.bin", 0x280000),
            ("nuttx_a7.bin", 0x40000),
            ("nuttx_a7_psram_xip.bin", 0x480000)
        ]
        var allowed = Set<String>()
        for (name, _) in partSpecs {
            allowed.insert(name)
            allowed.insert(name + ".md5")
        }
        for name in map.keys where !allowed.contains(name) {
            throw NBError("固件包包含额外文件: \(name)")
        }
        for (name, limit) in partSpecs {
            guard let bin = map[name] else {
                throw NBError("拒绝刷入不完整包：BES2003 A/B 切槽必须包含完整 4 分区及 .md5，缺少 \(name)")
            }
            guard let md5raw = map[name + ".md5"] else {
                throw NBError("缺少 \(name).md5")
            }
            guard bin.count >= 0x400 && bin.count <= limit else {
                throw NBError("\(name) 大小越界 (\(bin.count) B，Flash 分区上限 \(limit) B)")
            }
            guard md5raw.count == 16 else {
                throw NBError("\(name).md5 必须是 16 字节原始二进制摘要")
            }
            let digest = Data(Insecure.MD5.hash(data: bin))
            guard digest == md5raw else {
                throw NBError("\(name) 内部 MD5 校验不匹配，固件包已损坏！")
            }
        }
        // BES 尾部魔数 + ota 启动头
        for name in ["nuttx_ota.bin", "nuttx_ap.bin"] {
            guard let bin = map[name] else { continue }
            let bb = [UInt8](bin)
            let n = bb.count
            guard n >= 16, bb[n - 8] == 0x1D, bb[n - 7] == 0x34, bb[n - 6] == 0x57, bb[n - 5] == 0xBE else {
                throw NBError("\(name) BES 尾部魔数 (0xBE57341D) 无效")
            }
        }
        if let ota = map["nuttx_ota.bin"] {
            let ob = [UInt8](ota)
            guard ob.count >= 4, ob[0] == 0x1C, ob[1] == 0xEC, ob[2] == 0x57, ob[3] == 0xBE else {
                throw NBError("nuttx_ota.bin 启动头或 BES 尾部魔数无效")
            }
        }
    }

    // MARK: - Flash

    static func flash(
        host: String,
        port: Int,
        firmware: Data,
        onStage: @escaping (String) -> Void,
        onProgress: @escaping (Int, Double) -> Void,
        isCancelled: @escaping () -> Bool
    ) throws {
        try validatePackage(firmware)
        let md5 = Data(Insecure.MD5.hash(data: firmware))
        let crc = calculateIapCrc(firmware)

        onStage("正在连接车机 Wi-Fi OTA 端口 \(host):\(port) ...")
        let sock = try TCPSocket(host: host, port: port, timeout: 4.5)
        defer { sock.close() }
        sock.setNoDelay()
        sock.setSendBuffer(4500)
        let reader = OtaFrameReader(sock: sock)

        onStage(String(format: "TCP 已连接，发送 BEGIN (size=%d B, MD5=%@...)", firmware.count, String(md5.hexString.prefix(12))))

        var beginPayload = Data()
        appendU32LE(&beginPayload, UInt32(firmware.count))
        beginPayload.append(md5)

        try sock.sendAll(buildFrame(dst: Int(tftBoard), cmd: 7, index: 0, payload: beginPayload))
        let beginAck = try reader.readAck(timeout: 15, label: "TFT Wi-Fi BEGIN")
        try requireStatusZero(beginAck, stage: "TFT Wi-Fi BEGIN")

        var batchAck = 1
        if beginAck.payload.count >= 3 {
            let v = u16le([UInt8](beginAck.payload), 1)
            if v > 0 { batchAck = v }
        }
        var resumeIndex = -1
        let beginPayloadBytes = [UInt8](beginAck.payload)
        if beginPayloadBytes.count >= 7, (beginPayloadBytes[6] & 0x80) == 0 {
            resumeIndex = i32le(beginPayloadBytes, 3)
        }

        let totalPackets = (firmware.count + 127) / 128
        var packetIndex = resumeIndex >= 0 ? resumeIndex + 1 : 0
        guard packetIndex >= 0, packetIndex <= totalPackets else {
            throw NBError("TFT 断点索引异常: \(packetIndex)/\(totalPackets)")
        }

        onStage("BEGIN 握手成功 (batchAck=\(batchAck), resume=\(resumeIndex), 共 \(totalPackets) 包)，开始高速传输...")

        let fwBytes = [UInt8](firmware)
        let startMs = Date()
        let startPacket = packetIndex
        var retryCount = 0
        var lastReportedPct = -1
        var lastReportMs: TimeInterval = 0

        while packetIndex < totalPackets {
            if isCancelled() {
                sock.close()
                throw NBError("用户取消了刷机")
            }
            let offset = packetIndex * 128
            let len = min(128, firmware.count - offset)
            let chunk = Data(fwBytes[offset..<(offset + len)])
            let idxField = batchAck > 0 ? packetIndex % batchAck : 0
            var needAck = true
            if batchAck > 1 {
                needAck = ((packetIndex + 1) % batchAck == 0) || (packetIndex == totalPackets - 1)
            }

            try sock.sendAll(buildFrame(dst: Int(tftBoard), cmd: 8, index: idxField & 0xFF, payload: chunk))

            if needAck {
                let ack = try reader.readAck(timeout: 15, label: "TFT Wi-Fi WRITE #\(packetIndex)")
                let status = ack.index
                var ackedIdx = packetIndex
                if ack.payload.count >= 4 {
                    ackedIdx = i32le([UInt8](ack.payload), 0)
                }
                if status == 5 && retryCount < 10 {
                    retryCount += 1
                    let nextIdx = (ackedIdx >= -1 && ackedIdx < totalPackets) ? ackedIdx + 1 : 0
                    onStage("车机请求重传 (\(retryCount)/10): 回退至第 \(nextIdx) 包 (acked=\(ackedIdx))")
                    packetIndex = nextIdx
                    continue
                }
                if status != 0 {
                    throw NBError("TFT Wi-Fi WRITE 被拒绝, status=\(status)\(statusHint(status)) (packet=\(packetIndex))")
                }
                retryCount = 0
            }
            packetIndex += 1

            let now = Date()
            let pct = min(99, Int(Double(packetIndex) * 100.0 / Double(max(1, totalPackets))))
            let elapsed = now.timeIntervalSince(startMs)
            if pct != lastReportedPct || now.timeIntervalSince1970 - lastReportMs > 0.5 {
                let sentBytes = Double(packetIndex - startPacket) * 128.0
                let speed = sentBytes / max(elapsed, 0.1)
                onProgress(pct, speed)
                lastReportedPct = pct
                lastReportMs = now.timeIntervalSince1970
            }
        }

        let mb = Double(firmware.count) / 1048576.0
        onStage(String(format: "%.2f MB 传输完成，正在等待车机校验 MD5 与 CRC (0x%08X)...", mb, crc))

        var crcPayload = Data()
        appendU32LE(&crcPayload, crc)
        try sock.sendAll(buildFrame(dst: Int(tftBoard), cmd: 9, index: 0, payload: crcPayload))
        let crcAck = try reader.readAck(timeout: 35, label: "TFT Wi-Fi CRC")
        try requireStatusZero(crcAck, stage: "TFT Wi-Fi CRC")

        onStage("MD5 与 CRC 双校验通过！正在发送 RESET 指令重启进入 OTA 刷写界面...")
        try sock.sendAll(buildFrame(dst: Int(tftBoard), cmd: 10, index: 0, payload: Data()))
        Thread.sleep(forTimeInterval: 0.5)
        onProgress(100, 0)
        onStage("刷机指令已完成！请保持车辆通电等待仪表进度条写完全部 4 个分区并自动重启（约 30-60 秒）")
    }
}

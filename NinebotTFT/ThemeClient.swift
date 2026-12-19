import Foundation

final class ThemeClient {
    static let port = 16869
    static let maxFileBytes = 1048576
    static let maxSlots = 8
    static let slotBuiltin = 255

    struct MthStatusError: Error, LocalizedError {
        let status: Int
        let slot: Int
        let offset: Int

        var errorDescription: String? {
            ThemeClient.mapErrorStatus(status)
        }
    }

    static func mapErrorStatus(_ status: Int) -> String {
        switch status {
        case 1: return "车机返回请求错误 (status=1)"
        case 2: return "车速未归零 (>0.5 km/h)，行车安全锁已拦截主题写入"
        case 3: return "/data/mios 主题槽位已满 (最多 8 个)，请先删除旧主题"
        case 4: return "车机 /data 分区读写失败"
        case 5: return "传输 CRC32 校验失败"
        case 6: return "车机拒绝了该主题包 (NTM1 格式或指令越界校验未通过)"
        case 7: return "车机正在升级固件，暂不可上传主题"
        default: return "车机返回请求错误 (status=\(status))"
        }
    }

    // MARK: - Session

    final class Session {
        private let sock: TCPSocket
        private var reqSeq: Int
        private var cachedHello: Data?

        init(host: String) throws {
            let s = try TCPSocket(host: host, port: ThemeClient.port, timeout: 2.5)
            s.setNoDelay()
            sock = s
            reqSeq = Int.random(in: 1000...0x1FFFFFF0)
            reqSeq += 1
            let hello = try ThemeClient.tcpExchange(
                sock: s, opcode: 1, slot: 0, reqId: reqSeq,
                offset: 0, length: 0, crc: 0, payload: nil, timeout: 3.0
            )
            cachedHello = hello
        }

        func rpc(opcode: Int, slot: Int, offset: Int, length: Int, crc: UInt32, payload: Data?, timeout: TimeInterval = 3.0) throws -> Data {
            if opcode == 1, let h = cachedHello {
                cachedHello = nil
                return h
            }
            reqSeq += 1
            return try ThemeClient.tcpExchange(
                sock: sock, opcode: opcode, slot: slot, reqId: reqSeq,
                offset: offset, length: length, crc: crc, payload: payload, timeout: timeout
            )
        }

        func close() {
            sock.close()
        }
    }

    // MARK: - Packet

    static func buildPacket(opcode: Int, slot: Int, reqId: Int, offset: Int, length: Int, crc: UInt32, payload: Data?) -> Data {
        var d = Data()
        appendU32LE(&d, 0x3148544D) // "MTH1"
        d.append(1)                 // version
        d.append(UInt8(opcode & 0xFF))
        d.append(UInt8(slot & 0xFF))
        d.append(0)
        appendU32LE(&d, UInt32(bitPattern: Int32(reqId)))
        appendU32LE(&d, UInt32(bitPattern: Int32(offset)))
        appendU32LE(&d, UInt32(bitPattern: Int32(length)))
        appendU32LE(&d, crc)
        if let p = payload, !p.isEmpty {
            d.append(p)
        }
        return d
    }

    static func tcpExchange(
        sock: TCPSocket, opcode: Int, slot: Int, reqId: Int,
        offset: Int, length: Int, crc: UInt32, payload: Data?, timeout: TimeInterval
    ) throws -> Data {
        let pkt = buildPacket(opcode: opcode, slot: slot, reqId: reqId, offset: offset, length: length, crc: crc, payload: payload)
        var framed = Data()
        appendU32LE(&framed, UInt32(pkt.count))
        framed.append(pkt)
        try sock.sendAll(framed)

        let lenData = try sock.readExact(4, timeout: timeout)
        let rspLen = Int(u32le([UInt8](lenData), 0))
        guard rspLen >= 24, rspLen <= 4_000_000 else {
            throw NBError("TCP 16869 返回帧长度异常: \(rspLen)")
        }
        let rsp = try sock.readExact(rspLen, timeout: timeout)
        return try parseAndCheck(rsp, opcode: opcode, reqId: reqId)
    }

    static func parseAndCheck(_ rsp: Data, opcode: Int, reqId: Int) throws -> Data {
        let b = [UInt8](rsp)
        guard b.count >= 24 else {
            throw NBError("响应长度不足 (\(b.count) B)")
        }
        let magic = u32le(b, 0)
        let ver = Int(b[4])
        let rspOp = Int(b[5])
        let status = Int(b[7])
        let rspReq = i32le(b, 8)
        guard magic == 0x3148544D, ver == 1, rspOp == (opcode | 0x80), rspReq == reqId else {
            throw NBError(String(
                format: "响应包头校验不匹配 (magic=0x%08X, ver=%d, op=0x%02X, st=%d, req=%d/%d)",
                magic, ver, rspOp, status, rspReq, reqId
            ))
        }
        if status != 0 {
            throw MthStatusError(status: status, slot: Int(b[6]), offset: i32le(b, 12))
        }
        return rsp
    }

    // MARK: - NTM validation

    static func validateNtm1(_ data: Data) throws -> ParsedNtm {
        let b = [UInt8](data)
        guard b.count >= 128 else {
            throw NBError("文件过小，不是有效 .ntm 主题包")
        }
        guard b.count <= maxFileBytes else {
            throw NBError("主题包超过 1024 KB (1 MB) 上限")
        }
        let magic = u32le(b, 0)
        let hdrSize = u16le(b, 4)
        let abiVer = u16le(b, 6)
        let totalBytes = i32le(b, 8)
        let payloadCrcExp = u32le(b, 12)
        let hdrCrcExp = u32le(b, 16)
        let canvasW = u16le(b, 20)
        let canvasH = u16le(b, 22)
        let flags = i32le(b, 24)

        guard magic == 0x314D544E else {
            throw NBError("魔数不匹配 (非 NTM1 主题包)")
        }
        guard hdrSize == 128, abiVer == 1 else {
            throw NBError("不支持的 NTM 版本: abi=\(abiVer)")
        }
        guard totalBytes == b.count else {
            throw NBError("文件长度不匹配 (\(b.count) vs \(totalBytes))")
        }
        guard canvasW == 854, canvasH == 480 else {
            throw NBError("分辨率不匹配 (\(canvasW)x\(canvasH)，需要 854x480)")
        }

        var header = Array(b[0..<128])
        header[16] = 0
        header[17] = 0
        header[18] = 0
        header[19] = 0
        guard CRC32.compute(header, start: 0, end: 128) == hdrCrcExp else {
            throw NBError("主题包头 CRC32 校验失败")
        }
        guard CRC32.compute(b, start: 128, end: b.count) == payloadCrcExp else {
            throw NBError("主题包数据载荷 CRC32 校验失败")
        }

        let slugBytes = Array(b[28..<48])
        guard let slug = boundedCString(slugBytes, requireNonEmpty: true) else {
            throw NBError("主题 slug 缺失 NUL 结束符或为空")
        }
        var slug20 = Data(count: 20)
        let slugUtf8 = Array(slug.utf8.prefix(19))
        if !slugUtf8.isEmpty {
            slug20.replaceSubrange(0..<slugUtf8.count, with: slugUtf8)
        }
        let titleRaw = boundedCString(Array(b[48..<80]), requireNonEmpty: false) ?? ""
        let title = titleRaw.isEmpty ? slug : titleRaw
        let fullCrc = CRC32.compute(b, start: 0, end: b.count)

        return ParsedNtm(
            slugBytes20: slug20,
            slug: slug,
            title: title,
            totalBytes: b.count,
            flags: flags,
            fullCrc32: fullCrc
        )
    }

    static func boundedCString(_ bytes: [UInt8], requireNonEmpty: Bool) -> String? {
        guard let zero = bytes.firstIndex(of: 0) else { return nil }
        let s = String(bytes: bytes[0..<zero], encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if requireNonEmpty && s.isEmpty { return nil }
        return s
    }

    // MARK: - Operations

    func queryCatalog(host: String) throws -> ThemeCatalog {
        let session = try Session(host: host)
        defer { session.close() }

        let hello = try session.rpc(opcode: 1, slot: 0, offset: 0, length: 0, crc: 0, payload: nil)
        let hb = [UInt8](hello)
        let maxThemeBytes = i32le(hb, 12)
        let abi = i32le(hb, 16)
        guard abi == 1 else {
            throw NBError("车机 NTM ABI 版本不匹配: \(abi)")
        }

        let rsp = try session.rpc(opcode: 2, slot: 0, offset: 0, length: 0, crc: 0, payload: nil)
        let b = [UInt8](rsp)
        guard b.count >= 536, i32le(b, 16) >= 512 else {
            throw NBError("车机目录返回长度异常 (\(b.count) B)")
        }
        let activeSlot = Int(b[6])
        let activeState = i32le(b, 12) & 0xFF
        let seq = u32le(b, 20)
        var slots: [ThemeSlotInfo] = []
        for i in 0..<ThemeClient.maxSlots {
            let base = i * 64 + 24
            guard base + 64 <= b.count else { break }
            let used = b[base] != 0
            let flags = Int(b[base + 1])
            let size = i32le(b, base + 4)
            let crc = u32le(b, base + 8)
            let slug = Self.boundedCString(Array(b[(base + 12)..<(base + 32)]), requireNonEmpty: false) ?? ""
            let titleRaw = Self.boundedCString(Array(b[(base + 32)..<(base + 64)]), requireNonEmpty: false) ?? ""
            let title = titleRaw.isEmpty ? "slot_\(i)" : titleRaw
            slots.append(ThemeSlotInfo(slot: i, used: used, flags: flags, size: size, crc32: crc, slug: slug, title: title))
        }
        return ThemeCatalog(activeSlot: activeSlot, activeState: activeState, seq: seq, maxThemeBytes: maxThemeBytes, slots: slots)
    }

    /// 上传 .ntm 并提交，返回提交后的槽位号。activateNow = true 时上传完直接激活。
    func uploadTheme(
        host: String,
        ntm: Data,
        activateNow: Bool,
        onProgress: @escaping (Int, Int, String) -> Void
    ) throws -> Int {
        let parsed = try ThemeClient.validateNtm1(ntm)
        let session = try Session(host: host)
        defer { session.close() }

        let hello = try session.rpc(opcode: 1, slot: 0, offset: 0, length: 0, crc: 0, payload: nil)
        let hb = [UInt8](hello)
        let maxAllowed = i32le(hb, 12)
        let abi = i32le(hb, 16)
        guard abi == 1 else {
            throw NBError("车机 NTM ABI 版本不匹配: \(abi)")
        }
        if maxAllowed > 0, parsed.totalBytes > maxAllowed {
            throw NBError("主题大小 (\(parsed.totalBytes) B) 超过当前车机上限 (\(maxAllowed) B，大主题需升级至最新 MiOS v1.4.0+ 固件)")
        }

        onProgress(0, parsed.totalBytes, "分配 /data/mios 槽位...")
        let begin = try session.rpc(
            opcode: 16, slot: activateNow ? 1 : 0, offset: 0,
            length: parsed.totalBytes, crc: parsed.fullCrc32,
            payload: parsed.slugBytes20, timeout: 3.0
        )
        let slot = Int([UInt8](begin)[6])
        guard slot < ThemeClient.maxSlots else {
            throw NBError("车机分配槽位异常: slot=\(slot)")
        }

        let bytes = [UInt8](ntm)
        var off = 0
        var lastPct = -1
        while off < parsed.totalBytes {
            let n = min(384, parsed.totalBytes - off)
            let chunk = Data(bytes[off..<(off + n)])
            let chunkCrc = CRC32.compute(bytes, start: off, end: off + n)
            let rsp: Data
            do {
                rsp = try session.rpc(opcode: 17, slot: slot, offset: off, length: n, crc: chunkCrc, payload: chunk, timeout: 3.0)
            } catch let e as MthStatusError where e.status == 1 && e.slot == slot && e.offset > off && e.offset <= parsed.totalBytes {
                off = e.offset
                continue
            }
            let rb = [UInt8](rsp)
            let rspSlot = Int(rb[6])
            let nextOffset = i32le(rb, 12)
            guard rspSlot == slot else {
                throw NBError("分片确认槽位不一致 (\(rspSlot) != \(slot))")
            }
            guard nextOffset >= off + n, nextOffset <= parsed.totalBytes else {
                throw NBError("分片确认偏移不一致 (\(nextOffset) != \(off + n))")
            }
            off = nextOffset
            let pct = Int(Double(off) * 100.0 / Double(max(1, parsed.totalBytes)))
            if pct != lastPct {
                lastPct = pct
                onProgress(off, parsed.totalBytes, "上传主题 [\(parsed.title)] -> 槽位 #\(slot) (\(pct)%)")
            }
        }

        onProgress(parsed.totalBytes, parsed.totalBytes, "写入 Flash 并执行整包 CRC32 校验...")
        let commit = try session.rpc(
            opcode: 18, slot: slot, offset: 0, length: 0,
            crc: parsed.fullCrc32, payload: nil, timeout: 14.0
        )
        let cb = [UInt8](commit)
        let installed = i32le(cb, 12)
        let active = Int(cb[6])
        guard installed == slot else {
            throw NBError("车机提交槽位不一致 (期望=\(slot), installed=\(installed), active=\(active))")
        }
        if activateNow {
            guard active == slot else {
                throw NBError("车机提交槽位不一致 (期望=\(slot), active=\(active))")
            }
            return active
        }
        return installed
    }

    @discardableResult
    func selectTheme(host: String, slot: Int, seq: UInt32, slotCrc: UInt32, enforce: Bool) throws -> (activeSlot: Int, seq: UInt32) {
        let session = try Session(host: host)
        defer { session.close() }
        let rsp = try session.rpc(
            opcode: 32, slot: slot, offset: Int(Int32(bitPattern: seq)),
            length: enforce ? 1 : 0, crc: slotCrc, payload: nil, timeout: 14.0
        )
        let b = [UInt8](rsp)
        return (Int(b[6]), u32le(b, 20))
    }

    func deleteTheme(host: String, slot: Int, seq: UInt32, slotCrc: UInt32, enforce: Bool) throws {
        let session = try Session(host: host)
        defer { session.close() }
        _ = try session.rpc(
            opcode: 33, slot: slot, offset: Int(Int32(bitPattern: seq)),
            length: enforce ? 1 : 0, crc: slotCrc, payload: nil, timeout: 14.0
        )
    }
}

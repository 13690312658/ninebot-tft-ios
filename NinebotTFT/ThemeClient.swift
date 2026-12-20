import Foundation

final class ThemeClient {
    static let port = 16869
    static let maxFileBytes = 1048576
    static let maxSlots = 8
    static let slotBuiltin = 255

    static let maxChunkCrcRetries = 5
    static let maxTotalReconnects = 48
    static let maxFullRestarts = 2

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
        enum Transport {
            case tcp(TCPSocket)
            case udp(UDPSocket)
        }

        let host: String
        private var transport: Transport
        private var reqSeq: Int
        private var cachedHello: Data?

        var isTCP: Bool {
            if case .tcp = transport { return true }
            return false
        }

        var label: String { isTCP ? "TCP" : "UDP" }

        /// 优先 UDP 16869（车机对新通道支持更完整），失败自动回退 TCP
        init(host: String, preferTcp: Bool = false) throws {
            var seq = Int.random(in: 1000...0x1FFFFFF0)
            var lastErr: Error?
            let order: [Bool] = preferTcp ? [true, false] : [false, true]
            for wantTcp in order {
                if wantTcp {
                    do {
                        let s = try TCPSocket(host: host, port: ThemeClient.port, timeout: 2.5)
                        s.setNoDelay()
                        seq += 1
                        let hello: Data
                        do {
                            hello = try ThemeClient.tcpExchange(
                                sock: s, opcode: 1, slot: 0, reqId: seq,
                                offset: 0, length: 0, crc: 0, payload: nil, timeout: 3.0
                            )
                        } catch {
                            s.close()
                            throw error
                        }
                        self.host = host
                        self.transport = .tcp(s)
                        self.reqSeq = seq
                        self.cachedHello = hello
                        return
                    } catch {
                        lastErr = error
                    }
                } else {
                    do {
                        let u = try UDPSocket(host: host, port: ThemeClient.port)
                        seq += 1
                        let hello = try ThemeClient.udpExchange(
                            sock: u, opcode: 1, slot: 0, reqId: seq,
                            offset: 0, length: 0, crc: 0, payload: nil,
                            retries: 2, perAttemptTimeout: 0.6
                        )
                        self.host = host
                        self.transport = .udp(u)
                        self.reqSeq = seq
                        self.cachedHello = hello
                        return
                    } catch {
                        lastErr = error
                    }
                }
            }
            throw NBError("连不上车机 \(host):16869 (UDP/TCP 均无响应): \(lastErr?.localizedDescription ?? "超时")")
        }

        deinit { close() }

        func rpc(opcode: Int, slot: Int, offset: Int, length: Int, crc: UInt32, payload: Data?, timeout: TimeInterval = 3.0) throws -> Data {
            if opcode == 1, let h = cachedHello {
                cachedHello = nil
                return h
            }
            reqSeq += 1
            return try rpcWithReqId(
                opcode: opcode, slot: slot, reqId: reqSeq,
                offset: offset, length: length, crc: crc, payload: payload, timeout: timeout
            )
        }

        func rpcWithReqId(opcode: Int, slot: Int, reqId: Int, offset: Int, length: Int, crc: UInt32, payload: Data?, timeout: TimeInterval = 3.0) throws -> Data {
            let flashOp = (opcode == 18 || opcode == 32 || opcode == 33)
            switch transport {
            case .tcp(let sock):
                return try ThemeClient.tcpExchange(
                    sock: sock, opcode: opcode, slot: slot, reqId: reqId,
                    offset: offset, length: length, crc: crc, payload: payload,
                    timeout: flashOp ? 14.0 : timeout
                )
            case .udp(let sock):
                return try ThemeClient.udpExchange(
                    sock: sock, opcode: opcode, slot: slot, reqId: reqId,
                    offset: offset, length: length, crc: crc, payload: payload,
                    retries: 5, perAttemptTimeout: flashOp ? 2.8 : 0.75
                )
            }
        }

        /// 读取主题目录。UDP 通道分页拉取（每页 256 B 载荷），TCP 一次拉全。
        func fetchCatalogRsp() throws -> (rsp: Data, transport: String) {
            if isTCP {
                let r = try rpc(opcode: 2, slot: 0, offset: 0, length: 0, crc: 0, payload: nil)
                return (r, "TCP")
            }
            var lastErr: Error?
            for attempt in 0..<3 {
                if attempt > 0 { Thread.sleep(forTimeInterval: 0.18) }
                do {
                    reqSeq += 1
                    let page0 = try rpcWithReqId(opcode: 2, slot: 0, reqId: reqSeq, offset: 0, length: 4, crc: 0, payload: nil)
                    let b0 = [UInt8](page0)
                    // 一包能装下时车机直接整包回（≥ 536 B）
                    if b0.count >= 536, i32le(b0, 16) >= 512 {
                        return (page0, "UDP")
                    }
                    reqSeq += 1
                    let page1 = try rpcWithReqId(opcode: 2, slot: 0, reqId: reqSeq, offset: 4, length: 4, crc: 0, payload: nil)
                    let b1 = [UInt8](page1)
                    guard b0.count >= 280, b1.count >= 280,
                          i32le(b0, 16) == 256, i32le(b1, 16) == 256,
                          b0[6] == b1[6],
                          i32le(b0, 12) == i32le(b1, 12),
                          i32le(b0, 20) == i32le(b1, 20)
                    else {
                        throw NBError("目录分页返回异常 (\(b0.count)/\(b1.count) B)")
                    }
                    var full = [UInt8](repeating: 0, count: 512 + 24)
                    full.replaceSubrange(0..<24, with: b1[0..<24])
                    full[16] = 0x00
                    full[17] = 0x02
                    full[18] = 0x00
                    full[19] = 0x00
                    full.replaceSubrange(24..<280, with: b0[24..<280])
                    full.replaceSubrange(280..<536, with: b1[24..<280])
                    return (Data(full), "UDP")
                } catch {
                    lastErr = error
                }
            }
            // 分页走不通 → 回退 TCP 整包
            do {
                let tcp = try Session(host: host, preferTcp: true)
                defer { tcp.close() }
                let r = try tcp.rpc(opcode: 2, slot: 0, offset: 0, length: 0, crc: 0, payload: nil)
                return (r, "TCP")
            } catch {
                throw lastErr ?? error
            }
        }

        func close() {
            switch transport {
            case .tcp(let s): s.close()
            case .udp(let u): u.close()
            }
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

    /// UDP：一个请求一个数据报，回包无长度前缀，只认 reqId 对得上的那一个
    static func udpExchange(
        sock: UDPSocket, opcode: Int, slot: Int, reqId: Int,
        offset: Int, length: Int, crc: UInt32, payload: Data?,
        retries: Int, perAttemptTimeout: TimeInterval
    ) throws -> Data {
        let pkt = buildPacket(opcode: opcode, slot: slot, reqId: reqId, offset: offset, length: length, crc: crc, payload: payload)
        var lastErr: Error = SocketError.timeout
        let attempts = max(1, retries)
        for attempt in 0..<attempts {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.05) }
            do {
                try sock.send(pkt)
            } catch {
                lastErr = error
                continue
            }
            var gotAny = false
            let deadline = Date().addingTimeInterval(perAttemptTimeout)
            while true {
                let remain = deadline.timeIntervalSinceNow
                if remain <= 0 { break }
                let rawOpt: Data?
                do {
                    rawOpt = try sock.recv(timeout: remain)
                } catch {
                    lastErr = error
                    break
                }
                guard let raw = rawOpt else { break }
                let b = [UInt8](raw)
                guard b.count >= 24 else { continue }
                // 上一轮重传的回包 reqId 对不上，丢掉继续等
                guard i32le(b, 8) == reqId else { continue }
                gotAny = true
                do {
                    return try parseAndCheck(raw, opcode: opcode, reqId: reqId)
                } catch let e as MthStatusError {
                    throw e
                } catch {
                    lastErr = error
                    continue
                }
            }
            if !gotAny { lastErr = SocketError.timeout }
        }
        throw lastErr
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
                magic, Int32(ver), Int32(rspOp), Int32(status), Int32(rspReq), Int32(reqId)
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

    // MARK: - Catalog parse

    static func parseCatalog(_ rsp: Data, transport: String, maxThemeBytes: Int) throws -> ThemeCatalog {
        let b = [UInt8](rsp)
        guard b.count >= 536, i32le(b, 16) >= 512 else {
            throw NBError("车机目录返回长度异常 (\(b.count) B)")
        }
        let activeSlot = Int(b[6])
        let activeState = i32le(b, 12) & 0xFF
        let seq = u32le(b, 20)
        let limit = maxThemeBytes > 0 ? maxThemeBytes : ThemeClient.maxFileBytes
        var slots: [ThemeSlotInfo] = []
        for i in 0..<ThemeClient.maxSlots {
            let base = i * 64 + 24
            guard base + 64 <= b.count else { break }
            let used = b[base] != 0
            let flags = Int(b[base + 1])
            let size = i32le(b, base + 4)
            let crc = u32le(b, base + 8)
            let slug = ThemeClient.boundedCString(Array(b[(base + 12)..<(base + 32)]), requireNonEmpty: false) ?? ""
            let titleRaw = ThemeClient.boundedCString(Array(b[(base + 32)..<(base + 64)]), requireNonEmpty: false) ?? ""
            let title = titleRaw.isEmpty ? "slot_\(i)" : titleRaw
            slots.append(ThemeSlotInfo(slot: i, used: used, flags: flags, size: size, crc32: crc, slug: slug, title: title))
        }
        return ThemeCatalog(
            activeSlot: activeSlot, activeState: activeState, seq: seq,
            maxThemeBytes: limit, slots: slots, transport: transport
        )
    }

    // MARK: - Operations

    func queryCatalog(host: String) throws -> ThemeCatalog {
        let session = try Session(host: host, preferTcp: false)
        defer { session.close() }
        nbLog("主题会话: \(session.label) 16869")

        let hello = try session.rpc(opcode: 1, slot: 0, offset: 0, length: 0, crc: 0, payload: nil)
        let hb = [UInt8](hello)
        let abi = i32le(hb, 16)
        guard abi == 1 else {
            throw NBError("车机 NTM ABI 版本不匹配: \(abi)")
        }

        let maxAllowed = i32le(hb, 12)
        let got = try session.fetchCatalogRsp()
        return try ThemeClient.parseCatalog(got.rsp, transport: got.transport, maxThemeBytes: maxAllowed)
    }

    /// 上传 .ntm 并提交，返回提交后的槽位号。activateNow = true 时上传完直接激活。
    func uploadTheme(
        host: String,
        ntm: Data,
        activateNow: Bool,
        onProgress: @escaping (Int, Int, String) -> Void
    ) throws -> Int {
        let parsed = try ThemeClient.validateNtm1(ntm)
        let bytes = [UInt8](ntm)
        let total = parsed.totalBytes

        var session = try Session(host: host, preferTcp: false)
        defer { session.close() }

        onProgress(0, total, "握手检查车机状态...")
        let hello = try session.rpc(opcode: 1, slot: 0, offset: 0, length: 0, crc: 0, payload: nil)
        let hb = [UInt8](hello)
        let maxAllowed = i32le(hb, 12)
        let abi = i32le(hb, 16)
        guard abi == 1 else {
            throw NBError("车机 NTM ABI 版本不匹配: \(abi)")
        }
        if maxAllowed > 0, total > maxAllowed {
            throw NBError("主题大小 (\(total) B) 超过当前车机上限 (\(maxAllowed) B，大主题需升级至最新 MiOS v1.4.0+ 固件)")
        }

        onProgress(0, total, "分配 /data/mios 槽位...")
        var slot = try ThemeClient.beginUpload(session, parsed: parsed, activateNow: activateNow)
        nbLog("主题上传: \(session.label) 16869, 槽位 #\(slot)")

        var off = 0
        var lastPct = -1
        var chunkCrcRetries = 0
        var totalReconnects = 0
        var fullRestarts = 0
        var dataAborted = false

        while true {
            // ---------- DATA ----------
            dataAborted = false
            while off < total {
                let n = min(384, total - off)
                let chunk = Data(bytes[off..<(off + n)])
                let chunkCrc = CRC32.compute(bytes, start: off, end: off + n)
                do {
                    let rsp = try session.rpc(opcode: 17, slot: slot, offset: off, length: n, crc: chunkCrc, payload: chunk)
                    let rb = [UInt8](rsp)
                    let rspSlot = Int(rb[6])
                    let nextOffset = i32le(rb, 12)
                    guard rspSlot == slot else {
                        throw NBError("分片确认槽位不一致 (\(rspSlot) != \(slot))")
                    }
                    guard nextOffset >= off + n, nextOffset <= total else {
                        throw NBError("分片确认偏移不一致 (\(nextOffset) != \(off + n))")
                    }
                    off = nextOffset
                    chunkCrcRetries = 0
                    let pct = Int(Double(off) * 100.0 / Double(max(1, total)))
                    if pct != lastPct {
                        lastPct = pct
                        onProgress(off, total, "上传主题 [\(parsed.title)] -> 槽位 #\(slot) (\(pct)%) · \(session.label)")
                    }
                } catch let e as MthStatusError {
                    if e.status == 1 && e.slot == slot && e.offset > off && e.offset <= total {
                        // 车机告诉它实际写到的位置，直接对齐
                        off = e.offset
                        continue
                    }
                    if e.status == 5 {
                        chunkCrcRetries += 1
                        if chunkCrcRetries <= ThemeClient.maxChunkCrcRetries { continue }
                        // 连续分片校验失败 → 重新对齐上传会话（重来一遍）
                        fullRestarts += 1
                        if fullRestarts > ThemeClient.maxFullRestarts { throw e }
                        chunkCrcRetries = 0
                        onProgress(0, total, "分片校验连续失败，重新对齐上传会话 (\(fullRestarts)/\(ThemeClient.maxFullRestarts))...")
                        let wantTcp = !session.isTCP
                        session.close()
                        Thread.sleep(forTimeInterval: 0.3)
                        session = try Session(host: host, preferTcp: wantTcp)
                        slot = try ThemeClient.beginUpload(session, parsed: parsed, activateNow: activateNow)
                        off = 0
                        dataAborted = true
                        break
                    }
                    throw e
                } catch {
                    // 链路断了：重连 + 重新 BEGIN，再从头写
                    totalReconnects += 1
                    if totalReconnects > ThemeClient.maxTotalReconnects {
                        throw NBError("链路反复中断，上传失败 (\(error.localizedDescription))")
                    }
                    onProgress(off, total, String(format: "链路波动，自动断点续传 (%d/6)...", Int32(min(totalReconnects, 6))))
                    let wantTcp = !session.isTCP
                    session.close()
                    Thread.sleep(forTimeInterval: 0.3)
                    session = try Session(host: host, preferTcp: wantTcp)
                    slot = try ThemeClient.beginUpload(session, parsed: parsed, activateNow: activateNow)
                    off = 0
                    chunkCrcRetries = 0
                    lastPct = -1
                }
            }
            if dataAborted { continue }

            // ---------- COMMIT ----------
            onProgress(total, total, "写入 Flash 并执行整包 CRC32 校验...")
            do {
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
            } catch let e as MthStatusError where e.status == 5 {
                // 整包 CRC 没过 → 整包重新上传
                fullRestarts += 1
                if fullRestarts > ThemeClient.maxFullRestarts { throw e }
                chunkCrcRetries = 0
                off = 0
                lastPct = -1
                onProgress(0, total, "整包 CRC 校验重试，重新上传 (\(fullRestarts)/\(ThemeClient.maxFullRestarts))...")
                let wantTcp = !session.isTCP
                session.close()
                Thread.sleep(forTimeInterval: 0.3)
                session = try Session(host: host, preferTcp: wantTcp)
                slot = try ThemeClient.beginUpload(session, parsed: parsed, activateNow: activateNow)
                continue
            } catch {
                // 提交阶段断链：连上去看目录，确认这槽到底写进去没有
                let confirmed = try ThemeClient.reconcileCommitted(
                    host: host, slot: slot, parsed: parsed,
                    activateNow: activateNow, onProgress: onProgress
                )
                return confirmed
            }
        }
    }

    /// BEGIN：按 slug 申请槽位，车机返回分配到的槽位号
    static func beginUpload(_ session: Session, parsed: ParsedNtm, activateNow: Bool) throws -> Int {
        let begin = try session.rpc(
            opcode: 16, slot: activateNow ? 1 : 0, offset: 0,
            length: parsed.totalBytes, crc: parsed.fullCrc32,
            payload: parsed.slugBytes20, timeout: 3.0
        )
        let b = [UInt8](begin)
        let slot = Int(b[6])
        guard slot < ThemeClient.maxSlots else {
            throw NBError("车机分配槽位异常: slot=\(slot)")
        }
        return slot
    }

    /// 提交阶段断链后：重连 6 次，读目录核对槽位是否已落盘（size + 整包 CRC + slug）
    static func reconcileCommitted(
        host: String, slot: Int, parsed: ParsedNtm, activateNow: Bool,
        onProgress: (Int, Int, String) -> Void
    ) throws -> Int {
        var lastErr: Error?
        for attempt in 1...6 {
            onProgress(parsed.totalBytes, parsed.totalBytes, "链路波动，自动断点续传 (\(attempt)/6)...")
            Thread.sleep(forTimeInterval: 0.35)
            do {
                let probe = try Session(host: host, preferTcp: false)
                defer { probe.close() }
                let hello = try probe.rpc(opcode: 1, slot: 0, offset: 0, length: 0, crc: 0, payload: nil)
                let probeMax = i32le([UInt8](hello), 12)
                let got = try probe.fetchCatalogRsp()
                let cat = try ThemeClient.parseCatalog(got.rsp, transport: got.transport, maxThemeBytes: probeMax)
                guard slot >= 0, slot < cat.slots.count else { continue }
                let info = cat.slots[slot]
                if info.used, info.size == parsed.totalBytes,
                   info.crc32 == parsed.fullCrc32, info.slug == parsed.slug {
                    if activateNow && cat.activeSlot != slot {
                        _ = try probe.rpc(
                            opcode: 32, slot: slot, offset: 0, length: 0,
                            crc: parsed.fullCrc32, payload: nil, timeout: 14.0
                        )
                    }
                    nbLog("提交核对: 槽位 #\(slot) 已写入 (\(cat.transport))")
                    return slot
                }
            } catch {
                lastErr = error
            }
        }
        let tail = lastErr?.localizedDescription ?? "目录中没有该槽位的记录"
        throw NBError("提交阶段重连失败，无法确认槽位 #\(slot) 是否已写入 Flash，请重连后刷新目录核对 (\(tail))")
    }

    @discardableResult
    func selectTheme(host: String, slot: Int, seq: UInt32, slotCrc: UInt32, enforce: Bool) throws -> (activeSlot: Int, seq: UInt32) {
        let session = try Session(host: host, preferTcp: false)
        defer { session.close() }
        let rsp = try session.rpc(
            opcode: 32, slot: slot, offset: Int(Int32(bitPattern: seq)),
            length: enforce ? 1 : 0, crc: slotCrc, payload: nil, timeout: 14.0
        )
        let b = [UInt8](rsp)
        return (Int(b[6]), u32le(b, 20))
    }

    func deleteTheme(host: String, slot: Int, seq: UInt32, slotCrc: UInt32, enforce: Bool) throws {
        let session = try Session(host: host, preferTcp: false)
        defer { session.close() }
        _ = try session.rpc(
            opcode: 33, slot: slot, offset: Int(Int32(bitPattern: seq)),
            length: enforce ? 1 : 0, crc: slotCrc, payload: nil, timeout: 14.0
        )
    }
}

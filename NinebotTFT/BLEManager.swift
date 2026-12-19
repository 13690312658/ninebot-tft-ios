import Foundation
import Combine
import CoreBluetooth

struct DiscoveredVehicle: Identifiable {
    let id: UUID
    let peripheral: CBPeripheral
    let name: String
    let rssi: Int
    let model: String?
}

@MainActor
final class BLEManager: NSObject, ObservableObject {
    static let shared = BLEManager()

    private static let serviceNordic = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let txNordic = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let rxNordic = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let serviceNinebot = CBUUID(string: "6E400001-0000-0000-006E-696E65626F74")
    private static let txNinebot = CBUUID(string: "6E400002-0000-0000-006E-696E65626F74")
    private static let rxNinebot = CBUUID(string: "6E400003-0000-0000-006E-696E65626F74")

    @Published var bluetoothState: CBManagerState = .unknown
    @Published var devices: [DiscoveredVehicle] = []
    @Published var scanning = false
    @Published var connectionState = "未连接"
    @Published var connectedName: String?
    @Published var authenticated = false
    @Published var identity: VehicleIdentity?
    @Published var disVersionRaw: Int?
    @Published var tftVersionRaw: Int?
    @Published var wifiInfo: TftWifiInfo?
    @Published var busy = false
    @Published var savedKeyCount = PairingKeyStore.count()

    private var centralStorage: CBCentralManager?

    var central: CBCentralManager {
        if let c = centralStorage { return c }
        let c = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionShowPowerAlertKey: true]
        )
        centralStorage = c
        return c
    }
    private var peripheral: CBPeripheral?
    private var txChar: CBCharacteristic?
    private var rxChar: CBCharacteristic?
    private var selectedTxUUID: CBUUID = BLEManager.txNordic
    private var selectedRxUUID: CBUUID = BLEManager.rxNordic

    private var encryption: NinebotEncryption2?
    private var counter = 2
    private var highestReceived = -1
    private var rxBuffer = Data()
    private var deviceName = ""
    private var scanTimer: Task<Void, Never>?

    private final class PendingRequest {
        let predicate: (Data) -> Bool
        let initial: Bool
        let failSafeAuth: Bool
        var interim: ((Data) -> Void)?
        var continuation: CheckedContinuation<Data, Error>?
        var timeoutTask: Task<Void, Never>?

        init(predicate: @escaping (Data) -> Bool, initial: Bool, failSafeAuth: Bool, interim: ((Data) -> Void)?) {
            self.predicate = predicate
            self.initial = initial
            self.failSafeAuth = failSafeAuth
            self.interim = interim
        }
    }

    private var pending: PendingRequest?
    private var writeContinuation: CheckedContinuation<Void, Error>?

    var bluetoothStateText: String {
        switch bluetoothState {
        case .poweredOn: return "蓝牙已就绪"
        case .poweredOff: return "蓝牙未开启"
        case .unauthorized: return "未授权蓝牙"
        case .unsupported: return "设备不支持蓝牙"
        case .resetting: return "蓝牙重置中"
        case .unknown: return "蓝牙初始化中"
        @unknown default: return "蓝牙状态未知"
        }
    }

    func warmUp() {
        _ = central
    }

    // MARK: - Scan

    func startScan() {
        guard central.state == .poweredOn else {
            let msg = "蓝牙未就绪（\(bluetoothStateText)）"
            connectionState = msg
            nbLog(msg, isError: true)
            return
        }
        devices.removeAll()
        scanning = true
        nbLog("开始 BLE 扫描...")
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        scanTimer?.cancel()
        scanTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            if Task.isCancelled { return }
            self?.stopScan()
        }
    }

    func stopScan() {
        scanTimer?.cancel()
        scanTimer = nil
        guard scanning else { return }
        central.stopScan()
        scanning = false
        nbLog("BLE 扫描已停止，共发现 \(devices.count) 台设备")
    }

    private func handleDiscovered(_ p: CBPeripheral, name: String, rssi: Int) {
        let cleanName = name.isEmpty ? "未命名设备" : name
        if let idx = devices.firstIndex(where: { $0.id == p.identifier }) {
            devices[idx] = DiscoveredVehicle(id: p.identifier, peripheral: p, name: cleanName, rssi: rssi, model: VehicleCatalog.displayName(for: cleanName))
        } else if devices.count < 60 {
            devices.append(DiscoveredVehicle(id: p.identifier, peripheral: p, name: cleanName, rssi: rssi, model: VehicleCatalog.displayName(for: cleanName)))
        } else {
            return
        }
        devices.sort { $0.rssi > $1.rssi }
    }

    // MARK: - Connect

    func connect(_ item: DiscoveredVehicle) {
        stopScan()
        closeCurrentConnection(log: false)
        peripheral = item.peripheral
        peripheral?.delegate = self
        deviceName = item.name
        rxBuffer = Data()
        counter = 2
        highestReceived = -1
        authenticated = false
        identity = nil
        encryption = nil
        disVersionRaw = nil
        tftVersionRaw = nil
        wifiInfo = nil
        connectedName = nil
        connectionState = "正在建立 BLE GATT 连接..."
        nbLog("选择设备: \(item.name)")
        central.connect(item.peripheral, options: nil)
    }

    func disconnect() {
        stopScan()
        if let p = peripheral {
            central.cancelPeripheralConnection(p)
        }
        closeCurrentConnection(log: true)
    }

    private func closeCurrentConnection(log: Bool) {
        if let req = pending {
            pending = nil
            req.timeoutTask?.cancel()
            let c = req.continuation
            req.continuation = nil
            c?.resume(throwing: NBError("蓝牙连接已断开"))
        }
        peripheral?.delegate = nil
        peripheral = nil
        txChar = nil
        rxChar = nil
        encryption = nil
        authenticated = false
        rxBuffer = Data()
        if log {
            connectionState = "已断开"
            connectedName = nil
            nbLog("已断开车辆连接")
        }
    }

    private func fail(_ message: String) {
        nbLog(message, isError: true)
        connectionState = message
        if let p = peripheral {
            central.cancelPeripheralConnection(p)
        }
        closeCurrentConnection(log: false)
    }

    private func handleConnected(_ p: CBPeripheral) {
        connectedName = p.name ?? deviceName
        connectionState = "已连接，正在发现服务..."
        p.discoverServices(nil)
    }

    private func handleServices(_ p: CBPeripheral, error: Error?) {
        if let e = error {
            fail("服务发现失败: \(e.localizedDescription)")
            return
        }
        let services = p.services ?? []
        var target: CBService?
        if let s = services.first(where: { $0.uuid == BLEManager.serviceNordic }) {
            target = s
            selectedTxUUID = BLEManager.txNordic
            selectedRxUUID = BLEManager.rxNordic
        } else if let s = services.first(where: { $0.uuid == BLEManager.serviceNinebot }) {
            target = s
            selectedTxUUID = BLEManager.txNinebot
            selectedRxUUID = BLEManager.rxNinebot
        }
        guard let svc = target else {
            fail("未发现 Ninebot BLE 服务，可能选错了蓝牙设备")
            return
        }
        nbLog("发现 Ninebot 服务: \(svc.uuid.uuidString)")
        p.discoverCharacteristics(nil, for: svc)
    }

    private func handleCharacteristics(_ service: CBService, error: Error?) {
        if let e = error {
            fail("特征发现失败: \(e.localizedDescription)")
            return
        }
        let chars = service.characteristics ?? []
        txChar = chars.first(where: { $0.uuid == selectedTxUUID })
        rxChar = chars.first(where: { $0.uuid == selectedRxUUID })
        guard txChar != nil, rxChar != nil, let rx = rxChar, let p = peripheral else {
            fail("Ninebot GATT 读写特征不完整")
            return
        }
        p.setNotifyValue(true, for: rx)
        connectionState = "通道就绪，正在启动握手..."
    }

    private func beginHandshake() {
        encryption = NinebotEncryption2(bluetoothName: deviceName)
        nbLog("Encryption2 初始化完成（名称派生密钥）")
        connectionState = "通道就绪，正在读取车辆 SN 与身份..."
        Task { @MainActor in
            do {
                try await self.precomm()
            } catch {
                self.fail("读取车辆身份失败: \(error.localizedDescription)")
            }
        }
    }

    private func precomm() async throws {
        let plain = Data(hex: "5AA5003E045B00")
        let frame = try await exchange(plain: plain, initial: true, timeout: 6) { f in
            let b = [UInt8](f)
            return b.count >= 37 && b[3] == 4 && b[5] == 0x5B
        }
        let b = [UInt8](frame)
        let saved = b[6] != 0
        let authParam = frame.subdata(in: 7..<23)
        let serialBytes = frame.subdata(in: 23..<37)
        let serialRaw = String(data: serialBytes, encoding: .ascii) ?? ""
        let serial = serialRaw.replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let ok = serial.count == 14 && serial.allSatisfy { $0.isLetter || $0.isNumber }
        guard ok else {
            throw NBError("车辆未返回有效的 14 字节 SN")
        }
        let id = VehicleIdentity(savedKey: saved, authParameter: authParam, serialBytes: serialBytes, serial: serial)
        identity = id
        let model = VehicleCatalog.displayName(for: serial)
        nbLog("车辆身份: SN=\(serial)" + (model != nil ? " (\(model!))" : ""))

        if saved, let key = PairingKeyStore.load(for: serial), key.count == 16 {
            do {
                try await login(key: key, identity: id)
            } catch {
                nbLog("本机已存密钥登录失败: \(error.localizedDescription)", isError: true)
                connectionState = "需要重新配对（点「开始配对」并按车把确认）"
            }
        } else {
            connectionState = saved ? "车辆有存档密钥，本机没有。请点击「开始配对」" : "尚未配对，点击「开始配对」"
        }
    }

    private func login(key: Data, identity: VehicleIdentity) async throws {
        guard let enc = encryption else { throw NBError("加密通道未初始化") }
        enc.establish(password16: key, auth16: identity.authParameter)
        counter = 2
        highestReceived = -1
        nbLog("正在使用本机已存密钥认证...")
        try await authenticate(serialBytes: identity.serialBytes, isAutoLogin: true)
    }

    private func authenticate(serialBytes: Data, isAutoLogin: Bool) async throws {
        let plain = Data(hex: "5AA50E3E045D00") + serialBytes
        let f = try await exchange(plain: plain, timeout: isAutoLogin ? 3.5 : 6.0, failSafeAuth: isAutoLogin) { f in
            let b = [UInt8](f)
            return b.count >= 7 && b[3] == 4 && b[5] == 0x5D
        }
        let b = [UInt8](f)
        guard b[6] == 1 else { throw NBError("车辆拒绝密钥认证") }
        authenticated = true
        connectionState = "已认证"
        nbLog("BLE 认证成功")
        await probeVersions()
    }

    func pair() async throws {
        guard let id = identity, let enc = encryption else {
            throw NBError("请先连接车辆")
        }
        if busy { return }
        busy = true
        defer { busy = false }
        connectionState = "正在准备临时配对..."

        let secret = NinebotEncryption2.randomBytes(32)
        let key16 = secret.subdata(in: 0..<16)
        enc.establish(password16: key16, auth16: id.authParameter)
        counter = 2
        highestReceived = -1

        let authPlain = Data(hex: "5AA50E3E045D00") + id.serialBytes
        for i in 0..<3 {
            try await sendEncryptedNoWait(authPlain)
            if i < 2 {
                try await Task.sleep(nanoseconds: 510_000_000)
            }
        }
        try await Task.sleep(nanoseconds: 510_000_000)

        enc.establishPairing(auth16: id.authParameter)
        highestReceived = -1

        let pairPlain = Data(hex: "5AA5203E045C00") + secret
        connectionState = "已发送配对请求，请按一下车把按键确认..."
        let reply = try await exchange(plain: pairPlain, timeout: 60, interim: { f in
            let b = [UInt8](f)
            if b.count > 6, b[6] == 0 {
                nbLog("请在实车车把按键上确认配对（60 秒内）...")
            }
        }) { f in
            let b = [UInt8](f)
            return b.count >= 7 && b[3] == 4 && b[5] == 0x5C && b[6] != 0
        }
        let rb = [UInt8](reply)
        guard rb[6] == 1 else { throw NBError("车辆拒绝临时配对") }

        enc.establish(password16: key16, auth16: id.authParameter)
        highestReceived = -1
        try await authenticate(serialBytes: id.serialBytes, isAutoLogin: false)
        PairingKeyStore.save(key16, for: id.serial)
        savedKeyCount = PairingKeyStore.count()
        nbLog("配对成功，密钥已保存到本机钥匙串")
    }

    // MARK: - Registers

    func readBoardRegister(boardId: Int, reg: Int, length: Int, timeout: TimeInterval = 2.5) async throws -> Data {
        guard authenticated else { throw NBError("车辆尚未完成认证") }
        let plain = buildBoardPlainFrame(boardId: boardId, command: 1, index: reg & 0xFF, data: Data([UInt8(length & 0xFF)]))
        let f = try await exchange(plain: plain, timeout: timeout) { f in
            let b = [UInt8](f)
            return b.count >= 7 && Int(b[3]) == boardId && b[4] == 62 && b[5] == 4 && Int(b[6]) == (reg & 0xFF)
        }
        return f.count > 7 ? f.subdata(in: 7..<f.count) : Data()
    }

    @discardableResult
    func writeBoardRegister(boardId: Int, reg: Int, data: Data, timeout: TimeInterval = 2.5) async throws -> Data {
        guard authenticated else { throw NBError("车辆尚未完成认证") }
        let plain = buildBoardPlainFrame(boardId: boardId, command: 2, index: reg & 0xFF, data: data)
        let f = try await exchange(plain: plain, timeout: timeout) { f in
            let b = [UInt8](f)
            return b.count >= 7 && Int(b[3]) == boardId && b[4] == 62 && b[5] == 5 && (b.count < 8 || Int(b[7]) == (reg & 0xFF))
        }
        let b = [UInt8](f)
        if b[6] != 0 {
            throw NBError("写入寄存器 0x\(String(format: "%02X", reg & 0xFF)) 被拒绝, status=\(b[6])")
        }
        return f.count > 7 ? f.subdata(in: 7..<f.count) : Data()
    }

    private func buildBoardPlainFrame(boardId: Int, command: Int, index: Int, data: Data) -> Data {
        var d = Data([
            0x5A, 0xA5,
            UInt8(data.count & 0xFF),
            62,
            UInt8(boardId & 0xFF),
            UInt8(command & 0xFF),
            UInt8(index & 0xFF)
        ])
        d.append(data)
        return d
    }

    // MARK: - Versions / Wi-Fi info

    func probeVersions() async {
        do {
            let d = try await readBoardRegister(boardId: 1, reg: 26, length: 2, timeout: 1.8)
            if d.count >= 2 {
                let raw = u16le([UInt8](d), 0)
                disVersionRaw = raw
                nbLog("DIS (0x01) 版本: \(formatNinebotVersion(raw)) (0x\(String(format: "%04X", raw)))")
            }
        } catch {
            nbLog("读取 DIS 版本失败: \(error.localizedDescription)")
        }

        do {
            let t = try await readBoardRegister(boardId: 35, reg: 1, length: 2, timeout: 2.5)
            if t.count >= 2 {
                let raw = u16le([UInt8](t), 0)
                tftVersionRaw = raw
                nbLog("TFT (0x23) 版本: \(formatNinebotVersion(raw)) (0x\(String(format: "%04X", raw)))")
                return
            }
        } catch {
            nbLog("读取 TFT reg 0x01 失败，尝试 reg 0x1A...")
        }
        do {
            let t2 = try await readBoardRegister(boardId: 35, reg: 26, length: 2, timeout: 1.8)
            if t2.count >= 2 {
                let raw = u16le([UInt8](t2), 0)
                tftVersionRaw = raw
                nbLog("TFT (0x23) 0x1A 版本: \(formatNinebotVersion(raw)) (0x\(String(format: "%04X", raw)))")
            }
        } catch {
            tftVersionRaw = nil
            nbLog("读取 TFT 版本失败: \(error.localizedDescription)")
        }
    }

    func readTftWifiInfo() async throws -> TftWifiInfo {
        guard authenticated else { throw NBError("车辆尚未完成认证") }
        let ssidRaw = try await readBoardRegister(boardId: 35, reg: 227, length: 16, timeout: 3.5)
        let ssid = BLEManager.trimNullAscii(ssidRaw)
        var pwd = ""
        if let pRaw = try? await readBoardRegister(boardId: 35, reg: 235, length: 8, timeout: 2.5) {
            pwd = BLEManager.trimNullAscii(pRaw)
        }
        var ip = "192.168.1.1"
        if let raw = try? await readBoardRegister(boardId: 35, reg: 239, length: 4, timeout: 3.0) {
            if let parsed = BLEManager.parseIPv4Flexible(raw), parsed != "0.0.0.0" {
                ip = parsed
            }
        }
        var port = 16868
        if let raw = try? await readBoardRegister(boardId: 35, reg: 243, length: 4, timeout: 2.5) {
            let b = [UInt8](raw)
            if b.count >= 4 {
                let p = i32le(b, 0)
                if p > 0 && p <= 65535 { port = p }
            } else if b.count >= 2 {
                let p = u16le(b, 0)
                if p > 0 && p <= 65535 { port = p }
            }
        }
        let info = TftWifiInfo(ssid: ssid, password: pwd, ip: ip, port: port)
        wifiInfo = info
        nbLog("车机 Wi-Fi: SSID=\(ssid) IP=\(ip) 端口=\(port)")
        return info
    }

    static func trimNullAscii(_ raw: Data) -> String {
        let bytes = [UInt8](raw)
        if let idx = bytes.firstIndex(of: 0) {
            return String(data: Data(bytes[0..<idx]), encoding: .utf8)?.trimmingCharacters(in: .whitespaces) ?? ""
        }
        return String(data: raw, encoding: .utf8)?.trimmingCharacters(in: .whitespaces) ?? ""
    }

    static func parseIPv4Flexible(_ raw: Data) -> String? {
        let b = [UInt8](raw)
        guard b.count >= 4 else { return nil }
        let b0 = Int(b[0]), b1 = Int(b[1]), b2 = Int(b[2]), b3 = Int(b[3])
        if b0 == 0 && b1 == 0 && b2 == 0 && b3 == 0 { return "0.0.0.0" }
        let fwdPrivate = (b0 == 192 && b1 == 168) || b0 == 10 || (b0 == 172 && b1 >= 16 && b1 <= 31)
        let revPrivate = (b3 == 192 && b2 == 168) || b3 == 10 || (b3 == 172 && b2 >= 16 && b2 <= 31)
        if fwdPrivate || !revPrivate {
            return "\(b0).\(b1).\(b2).\(b3)"
        }
        return "\(b3).\(b2).\(b1).\(b0)"
    }

    // MARK: - Frame exchange

    private func nextCounter() throws -> Int {
        if counter > 65535 { throw NBError("Encryption2 counter exhausted (>65535)") }
        let v = counter
        counter += 1
        return v
    }

    private func sendEncryptedNoWait(_ plain: Data) async throws {
        guard let enc = encryption else { throw NBError("加密通道未初始化") }
        let c = try nextCounter()
        let wire = enc.encryptFrame(counter: c, plainFrame: plain)
        try await writeWire(wire)
    }

    private func exchange(
        plain: Data,
        initial: Bool = false,
        timeout: TimeInterval,
        failSafeAuth: Bool = false,
        interim: ((Data) -> Void)? = nil,
        predicate: @escaping (Data) -> Bool
    ) async throws -> Data {
        if pending != nil { throw NBError("上一条 BLE 请求尚未结束") }
        guard let enc = encryption else { throw NBError("加密通道未初始化") }

        let req = PendingRequest(predicate: predicate, initial: initial, failSafeAuth: failSafeAuth, interim: interim)
        pending = req
        req.timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            if Task.isCancelled { return }
            self?.timeoutPending(req)
        }

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            req.continuation = cont
            Task { @MainActor in
                do {
                    if initial {
                        try await self.writeWire(enc.encryptInitial(plain))
                    } else {
                        let c = try self.nextCounter()
                        let wire = enc.encryptFrame(counter: c, plainFrame: plain)
                        try await self.writeWire(wire)
                    }
                } catch {
                    self.failPending(req, error: error)
                }
            }
        }
    }

    private func timeoutPending(_ req: PendingRequest) {
        guard pending === req else { return }
        pending = nil
        let c = req.continuation
        req.continuation = nil
        c?.resume(throwing: NBError("BLE 响应超时"))
    }

    private func failPending(_ req: PendingRequest, error: Error) {
        guard pending === req else { return }
        pending = nil
        req.timeoutTask?.cancel()
        let c = req.continuation
        req.continuation = nil
        c?.resume(throwing: error)
    }

    private func dispatchFrame(_ wire: Data) {
        guard let req = pending else { return }
        let plain: Data
        if req.initial {
            guard let enc = encryption else { return }
            plain = enc.decryptInitial(wire)
        } else {
            guard let enc = encryption else { return }
            let d = enc.decryptFrame(wire)
            if !d.valid {
                if req.failSafeAuth {
                    failPending(req, error: NBError("本机已存密钥已过期（MAC 不匹配）"))
                }
                return
            }
            if d.counter <= highestReceived { return }
            highestReceived = d.counter
            counter = max(counter, d.counter + 1)
            plain = d.plain
        }
        let pb = [UInt8](plain)
        guard pb.count >= 7 else { return }
        let declared = Int(pb[2])
        guard pb.count == declared + 7 else { return }
        if req.predicate(plain) {
            pending = nil
            req.timeoutTask?.cancel()
            let c = req.continuation
            req.continuation = nil
            c?.resume(returning: plain)
        } else {
            req.interim?(plain)
        }
    }

    private func handleNotification(_ data: Data) {
        rxBuffer.append(data)
        while true {
            let bytes = [UInt8](rxBuffer)
            var start = -1
            var frame: Data?
            var total = 0
            var i = 0
            while i + 3 <= bytes.count {
                if bytes[i] == 0x5A && bytes[i + 1] == 0xA5 {
                    let payloadLen = Int(bytes[i + 2])
                    let wireLen = payloadLen + 13
                    if i + wireLen <= bytes.count {
                        start = i
                        total = wireLen
                        frame = Data(bytes[i..<(i + wireLen)])
                        break
                    } else {
                        start = i
                        break
                    }
                }
                i += 1
            }
            if let f = frame, start >= 0 {
                rxBuffer = Data(bytes[(start + total)...])
                dispatchFrame(f)
                continue
            }
            if start >= 0 {
                rxBuffer = Data(bytes[start...])
            } else if bytes.count > 2 {
                rxBuffer = Data(bytes[(bytes.count - 2)...])
            }
            break
        }
    }

    // MARK: - Writes

    private func writeWire(_ wire: Data) async throws {
        guard let p = peripheral, let tx = txChar else {
            throw NBError("BLE 写入通道不可用")
        }
        let useNoResp = !tx.properties.contains(.write) && tx.properties.contains(.writeWithoutResponse)
        let maxLen = max(20, p.maximumWriteValueLength(for: useNoResp ? .withoutResponse : .withResponse))
        let bytes = [UInt8](wire)
        var offset = 0
        while offset < bytes.count {
            let n = min(maxLen, bytes.count - offset)
            let part = Data(bytes[offset..<(offset + n)])
            if useNoResp {
                await waitCanSend(p)
                p.writeValue(part, for: tx, type: .withoutResponse)
            } else {
                try await writeWithResponse(p, tx, part)
            }
            offset += n
        }
    }

    private func waitCanSend(_ p: CBPeripheral) async {
        var waited = 0
        while !p.canSendWriteWithoutResponse && waited < 1000 {
            try? await Task.sleep(nanoseconds: 1_000_000)
            waited += 1
        }
    }

    private func writeWithResponse(_ p: CBPeripheral, _ tx: CBCharacteristic, _ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            writeContinuation = cont
            p.writeValue(data, for: tx, type: .withResponse)
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            self.bluetoothState = central.state
            if central.state == .poweredOn {
                nbLog("蓝牙已就绪")
            } else if central.state == .poweredOff {
                nbLog("蓝牙未开启", isError: true)
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name: String
        if let a = advName, !a.isEmpty {
            name = a
        } else if let n = peripheral.name, !n.isEmpty {
            name = n
        } else {
            name = ""
        }
        let rssi = RSSI.intValue
        Task { @MainActor in
            self.handleDiscovered(peripheral, name: name, rssi: rssi)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            self.handleConnected(peripheral)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.fail("GATT 连接失败: \(error?.localizedDescription ?? "未知错误")")
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            if self.peripheral === peripheral {
                let msg = error?.localizedDescription ?? "车辆蓝牙已断开"
                self.nbLogDisconnected(msg)
            }
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BLEManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            self.handleServices(peripheral, error: error)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            self.handleCharacteristics(service, error: error)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            guard characteristic.uuid == self.selectedRxUUID else { return }
            if let e = error {
                self.fail("启用通知失败: \(e.localizedDescription)")
                return
            }
            self.beginHandshake()
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let value = characteristic.value else { return }
        Task { @MainActor in
            self.handleNotification(value)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            let cont = self.writeContinuation
            self.writeContinuation = nil
            if let e = error {
                cont?.resume(throwing: NBError("BLE 写入失败: \(e.localizedDescription)"))
            } else {
                cont?.resume()
            }
        }
    }
}

extension BLEManager {
    fileprivate func nbLogDisconnected(_ msg: String) {
        nbLog(msg, isError: true)
        connectionState = "已断开: \(msg)"
        closeCurrentConnection(log: false)
        connectedName = nil
    }
}

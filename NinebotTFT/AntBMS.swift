import Foundation
import CoreBluetooth

// MARK: - 蚂蚁 ANT 保护板（只读）
//
// 协议依据：蚂蚁官方 support-wiki「BMS 协议对接文档 — 实时数据（0x11）」
// https://support-wiki.antbms.com/docs/app-help-documentation/bluetooth-protocol/connection-protocol/chinese/index.html
// 帧：7E A1 [功能码] [寄存器L 寄存器H] [数据字节数] [数据域] [CRC16-Modbus L H] AA 55
// 查询实时数据固定帧：7E A1 01 00 00 F5 58 62 AA 55，应答功能码 0x11。
// 本模块只发送这一条只读查询，绝不发送任何写/设置/均衡/MOS 开关命令。

struct AntBMSData: Equatable {
    var cellCount: Int = 21
    var cellVoltages: [Double] = []      // V，逐串
    var totalVoltage: Double = 0         // V
    var current: Double = 0              // A（符号方向待实车确认）
    var soc: Int = 0                     // %
    var remainingCapacityAh: Double = 0  // Ah
    var physicalCapacityAh: Double = 0   // Ah
    var highestCellVoltage: Double = 0   // V
    var highestCellIndex: Int = 0        // 串号（协议原样，0/1 起待确认）
    var lowestCellVoltage: Double = 0    // V
    var lowestCellIndex: Int = 0
    var voltageDiff: Double = 0          // V
    var mosTemperature: Int = 0          // ℃
    var updatedAt: Date = Date()

    static var demo: AntBMSData {
        // 21 串演示数据：满电 84V 附近、压差约 12mV
        let base: [Double] = [
            3.995, 3.998, 3.992, 4.001, 3.996, 3.990, 3.997,
            3.994, 4.003, 3.991, 3.996, 3.989, 3.998, 3.995,
            3.993, 4.000, 3.990, 3.997, 3.994, 3.996, 3.992
        ]
        var d = AntBMSData()
        d.cellCount = 21
        d.cellVoltages = base
        d.totalVoltage = base.reduce(0, +)
        d.current = -12.4
        d.soc = 96
        d.remainingCapacityAh = 50.9
        d.physicalCapacityAh = 53.0
        d.highestCellVoltage = base.max() ?? 0
        d.highestCellIndex = (base.firstIndex(of: d.highestCellVoltage) ?? 0) + 1
        d.lowestCellVoltage = base.min() ?? 0
        d.lowestCellIndex = (base.firstIndex(of: d.lowestCellVoltage) ?? 0) + 1
        d.voltageDiff = d.highestCellVoltage - d.lowestCellVoltage
        d.mosTemperature = 31
        return d
    }
}

enum AntBMSParser {
    /// 从数据域（应答帧剥掉 7E A1 11 寄存器 数据长度 CRC AA55 后）解析。
    /// 偏移按官方文档：M=温度数@2，N=串数@3，单体@28 起每串 uint16 LE /1000；
    /// 其后动态偏移 base = 28 + N*2 + M*2：MOS温度 base、总压 base+4(/100)、
    /// 电流 base+6(int16/10)、SOC base+8、物理容量 base+16(uint32/1e6)、
    /// 剩余容量 base+20(uint32/1e6)、最高单体 base+40(/1000)、最高串号 base+42、
    /// 最低单体 base+44、最低串号 base+46、压差 base+48(/1000)。
    static func parse(dataDomain d: [UInt8]) -> AntBMSData? {
        guard d.count >= 28 else { return nil }
        let tempCount = Int(d[2])
        let cellCount = Int(d[3])
        guard cellCount > 0, cellCount <= 64, tempCount <= 16 else { return nil }
        let base = 28 + cellCount * 2 + tempCount * 2
        guard d.count >= base + 50 else { return nil }

        func u16(_ off: Int) -> Int { Int(d[off]) | (Int(d[off + 1]) << 8) }
        func i16(_ off: Int) -> Int { Int(Int16(bitPattern: UInt16(u16(off)))) }
        func u32(_ off: Int) -> UInt32 {
            UInt32(d[off]) | (UInt32(d[off + 1]) << 8) | (UInt32(d[off + 2]) << 16) | (UInt32(d[off + 3]) << 24)
        }

        var out = AntBMSData()
        out.cellCount = cellCount
        out.cellVoltages = (0..<cellCount).map { Double(u16(28 + $0 * 2)) / 1000.0 }
        out.mosTemperature = i16(base)
        out.totalVoltage = Double(u16(base + 4)) / 100.0
        out.current = Double(i16(base + 6)) / 10.0
        out.soc = u16(base + 8)
        out.physicalCapacityAh = Double(u32(base + 16)) / 1_000_000.0
        out.remainingCapacityAh = Double(u32(base + 20)) / 1_000_000.0
        out.highestCellVoltage = Double(u16(base + 40)) / 1000.0
        out.highestCellIndex = u16(base + 42)
        out.lowestCellVoltage = Double(u16(base + 44)) / 1000.0
        out.lowestCellIndex = u16(base + 46)
        out.voltageDiff = Double(u16(base + 48)) / 1000.0
        out.updatedAt = Date()
        return out
    }

    static func crc16Modbus(_ bytes: ArraySlice<UInt8>) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for b in bytes {
            crc ^= UInt16(b)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xA001 : crc >> 1
            }
        }
        return crc
    }
}

struct AntDiscovered: Identifiable {
    let id: UUID
    let name: String
    var rssi: Int
}

final class AntBMSManager: NSObject, ObservableObject {
    static let shared = AntBMSManager()

    @Published var bluetoothStateText = "未启动"
    @Published var scanning = false
    @Published var devices: [AntDiscovered] = []
    @Published var connectedName: String?
    @Published var statusText = "未连接"
    @Published var data: AntBMSData?
    @Published var demoMode = false
    @Published var rawFrames: [String] = []

    private var central: CBCentralManager?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var connected: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var queryTimer: Timer?
    private var rxBuffer: [UInt8] = []

    private let serviceUUID = CBUUID(string: "FFE0")
    private let charUUID = CBUUID(string: "FFE1")
    /// 唯一允许发送的只读查询帧（官方文档示例帧）
    private let queryFrame: [UInt8] = [0x7E, 0xA1, 0x01, 0x00, 0x00, 0xF5, 0x58, 0x62, 0xAA, 0x55]

    private override init() { super.init() }

    private func ensureCentral() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    func startScan() {
        ensureCentral()
        demoMode = false
        guard central?.state == .poweredOn else {
            statusText = "等待蓝牙开启…"
            pendingScan = true
            return
        }
        beginScan()
    }
    private var pendingScan = false

    private func beginScan() {
        devices = []
        peripherals = [:]
        scanning = true
        statusText = "扫描保护板中…"
        central?.scanForPeripherals(withServices: [serviceUUID],
                                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func stopScan() {
        central?.stopScan()
        scanning = false
        if connected == nil { statusText = "未连接" }
    }

    func connect(id: UUID) {
        guard let p = peripherals[id] else { return }
        stopScan()
        demoMode = false
        connected = p
        p.delegate = self
        statusText = "连接中…"
        central?.connect(p, options: nil)
    }

    func disconnect() {
        stopQuery()
        if let p = connected { central?.cancelPeripheralConnection(p) }
        connected = nil
        connectedName = nil
        writeChar = nil
        statusText = "未连接"
    }

    func setDemo(_ on: Bool) {
        demoMode = on
        if on {
            stopScan()
            data = AntBMSData.demo
            statusText = "演示模式（假数据）"
        } else {
            data = nil
            statusText = connected == nil ? "未连接" : statusText
        }
    }

    private func startQuery() {
        stopQuery()
        sendQuery()
        queryTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.sendQuery()
        }
    }

    private func stopQuery() {
        queryTimer?.invalidate()
        queryTimer = nil
    }

    private func sendQuery() {
        guard let p = connected, let ch = writeChar else { return }
        let type: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        p.writeValue(Data(queryFrame), for: ch, type: type)
    }

    private func handleRX(_ bytes: [UInt8]) {
        rxBuffer.append(contentsOf: bytes)
        if rxBuffer.count > 4096 { rxBuffer.removeFirst(rxBuffer.count - 4096) }
        // 找帧头 7E A1 11，数据长度在第 6 字节（下标 5）
        while true {
            guard let start = findHeader() else {
                if rxBuffer.count > 2 { rxBuffer.removeFirst(rxBuffer.count - 2) }
                return
            }
            if start > 0 { rxBuffer.removeFirst(start) }
            guard rxBuffer.count >= 6 else { return }
            let dataLen = Int(rxBuffer[5])
            let total = 6 + dataLen + 2 + 2
            guard rxBuffer.count >= total else { return }
            let frame = Array(rxBuffer[0..<total])
            rxBuffer.removeFirst(total)
            processFrame(frame, dataLen: dataLen)
        }
    }

    private func findHeader() -> Int? {
        guard rxBuffer.count >= 3 else { return nil }
        for i in 0...(rxBuffer.count - 3) {
            if rxBuffer[i] == 0x7E, rxBuffer[i + 1] == 0xA1, rxBuffer[i + 2] == 0x11 {
                return i
            }
        }
        return nil
    }

    private func processFrame(_ frame: [UInt8], dataLen: Int) {
        let hex = frame.map { String(format: "%02X", $0) }.joined(separator: " ")
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        rawFrames.insert("[\(stamp)] \(hex)", at: 0)
        if rawFrames.count > 20 { rawFrames.removeLast(rawFrames.count - 20) }

        guard frame.count >= 10,
              frame[frame.count - 2] == 0xAA, frame[frame.count - 1] == 0x55 else { return }
        let crcInFrame = UInt16(frame[6 + dataLen]) | (UInt16(frame[6 + dataLen + 1]) << 8)
        let crcCalc = AntBMSParser.crc16Modbus(frame[1..<(6 + dataLen)])
        guard crcInFrame == crcCalc else {
            statusText = "收到帧但 CRC 不符（已记录原始帧）"
            return
        }
        let domain = Array(frame[6..<(6 + dataLen)])
        if let parsed = AntBMSParser.parse(dataDomain: domain) {
            if !demoMode { data = parsed }
            statusText = "已连接，数据更新中"
        } else {
            statusText = "收到帧但解析失败（已记录原始帧）"
        }
    }
}

extension AntBMSManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            bluetoothStateText = "已开启"
            if pendingScan { pendingScan = false; beginScan() }
        case .poweredOff: bluetoothStateText = "已关闭"
        case .unauthorized: bluetoothStateText = "无权限"
        case .unsupported: bluetoothStateText = "不支持"
        default: bluetoothStateText = "状态未知"
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = peripheral.name
            ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? "未知设备"
        peripherals[peripheral.identifier] = peripheral
        if let idx = devices.firstIndex(where: { $0.id == peripheral.identifier }) {
            devices[idx] = AntDiscovered(id: peripheral.identifier, name: name, rssi: RSSI.intValue)
        } else {
            devices.append(AntDiscovered(id: peripheral.identifier, name: name, rssi: RSSI.intValue))
        }
        devices.sort { $0.rssi > $1.rssi }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectedName = peripheral.name ?? "蚂蚁保护板"
        statusText = "已连接，查找服务…"
        peripheral.discoverServices([serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        statusText = "连接失败：\(error?.localizedDescription ?? "未知错误")"
        connected = nil
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        stopQuery()
        connected = nil
        connectedName = nil
        writeChar = nil
        statusText = "已断开"
    }
}

extension AntBMSManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svc = peripheral.services?.first(where: { $0.uuid == serviceUUID }) else {
            statusText = "未找到 FFE0 服务"
            return
        }
        peripheral.discoverCharacteristics([charUUID], for: svc)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let ch = service.characteristics?.first(where: { $0.uuid == charUUID }) else {
            statusText = "未找到 FFE1 特征"
            return
        }
        writeChar = ch
        peripheral.setNotifyValue(true, for: ch)
        statusText = "已订阅数据，开始查询…"
        startQuery()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let value = characteristic.value else { return }
        handleRX([UInt8](value))
    }
}

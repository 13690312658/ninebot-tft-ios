import SwiftUI
import UIKit

/// 智能续航 v2 状态（opcode 0x40 查询 / 0x41 写入的 32 字节回包 payload）
struct SmartRangeStatus {
    let capacityDah: Int          // 标称容量，0.1Ah
    let state: Int                // 0 未启用 / 1 初始收敛中 / ≥2 已收敛稳态
    let flags: Int
    let qEff01mAh: Int           // 长期电耗，0.1 mAh/km
    let cEffDah: Int             // 当前温区净可用容量，0.1Ah
    let fullRangeDkm: Int        // 预计满电续航，0.1km
    let dispRangeDkm: Int        // 当前智能续航，0.1km
    let targetRangeDkm: Int      // 物理目标续航，0.1km
    let stockRangeDkm: Int       // 原厂续航，0.1km
    let learnedMaturityDkm: Int  // 学习成熟度，0.1km（满 120.0km）
    let ambientTempC: Int        // 环境温度 °C
    let lifetimeKm: UInt32       // 累计智能续航里程，km
    let liveVoltCv: Int          // 实时总压，0.01V
    let reservePctX4: Int        // 截止底线，×0.25%
    let coldWeightPct: Int       // 低温权重 %
    let seq: UInt32              // 采样序号

    var enabled: Bool { capacityDah >= 100 && state > 0 }
    var tempValid: Bool { (flags & 0x02) != 0 && ambientTempC > -1000 }
    var voltValid: Bool { liveVoltCv >= 2500 }

    var stateText: String {
        switch state {
        case 0: return "未启用"
        case 1: return "初始收敛中"
        default: return "已收敛稳态"
        }
    }
}

/// 智能续航 v2 客户端：只发 0x40（查询）/ 0x41（写入·关闭·重置）两个命令，
/// 复用 ThemeClient 的 16869 MTH1 会话（UDP 优先、TCP 回退，24 字节头）。
final class SmartRangeClient {
    static func mapError(_ status: Int, opcode: Int) -> String {
        if opcode == 0x41, status == 1 {
            return "暂不支持智能续航 v2 接口 (0x41)，请先刷 v1.7.1 固件"
        }
        switch status {
        case 1: return "车机返回请求错误 (BAD_REQ, status=1)"
        case 2: return "车速未归零，行车安全锁已拦截 (MOVING, status=2)"
        case 3: return "车机存储已满 (FULL, status=3)"
        case 4: return "车机读写失败 (IO, status=4)"
        case 5: return "传输校验失败 (CRC, status=5)"
        case 6: return "车机拒绝了该请求 (BAD_NTM, status=6)"
        case 7: return "车机正在升级固件 (BUSY_OTA, status=7)"
        case 8: return "车机空间不足 (NOSPC, status=8)"
        case 9: return "车机内存不足 (NOMEM, status=9)"
        default: return "车机返回请求错误 (status=\(status))"
        }
    }

    /// 回包头 length 必须 ≥0x20 且整包 ≥0x38 才解析 32 字节 payload
    static func parseStatus(_ rsp: Data) throws -> SmartRangeStatus {
        let b = [UInt8](rsp)
        guard b.count >= 0x38, i32le(b, 16) >= 0x20 else {
            throw NBError("智能续航回包长度异常 (\(b.count) B)")
        }
        let p = 24
        return SmartRangeStatus(
            capacityDah: u16le(b, p + 0x00),
            state: Int(b[p + 0x02]),
            flags: Int(b[p + 0x03]),
            qEff01mAh: u16le(b, p + 0x04),
            cEffDah: u16le(b, p + 0x06),
            fullRangeDkm: u16le(b, p + 0x08),
            dispRangeDkm: u16le(b, p + 0x0A),
            targetRangeDkm: u16le(b, p + 0x0C),
            stockRangeDkm: u16le(b, p + 0x0E),
            learnedMaturityDkm: u16le(b, p + 0x10),
            ambientTempC: i16le(b, p + 0x12),
            lifetimeKm: u32le(b, p + 0x14),
            liveVoltCv: u16le(b, p + 0x18),
            reservePctX4: Int(b[p + 0x1A]),
            coldWeightPct: Int(b[p + 0x1B]),
            seq: u32le(b, p + 0x1C)
        )
    }

    private func rpc(_ session: ThemeClient.Session, opcode: Int, slot: Int, offset: Int) throws -> Data {
        do {
            return try session.rpc(opcode: opcode, slot: slot, offset: offset, length: 0, crc: 0, payload: nil)
        } catch let e as ThemeClient.MthStatusError {
            throw NBError(SmartRangeClient.mapError(e.status, opcode: opcode))
        }
    }

    /// 查询学习状态（0x40）
    func query(host: String) throws -> SmartRangeStatus {
        let session = try ThemeClient.Session(host: host, preferTcp: false)
        defer { session.close() }
        nbLog("智能续航查询: \(session.label) 16869 opcode=0x40")
        let rsp = try rpc(session, opcode: 0x40, slot: 0, offset: 0)
        return try SmartRangeClient.parseStatus(rsp)
    }

    /// 写入容量 / 关闭 / 重置学习曲线（0x41），并做实测核对：
    /// 先 0x40 记录写入前状态，0x41 后再 0x40 记录写入后状态，返回前后对比。
    /// capacityDeciAh 为 0.1Ah 整数（100~2500），0 = 关闭恢复原厂；
    /// reset=true 时 slot=1 重置学习曲线，offset 传当前已生效容量。
    func configureWithCompare(host: String, capacityDeciAh: Int, reset: Bool) throws -> (before: SmartRangeStatus, after: SmartRangeStatus) {
        let session = try ThemeClient.Session(host: host, preferTcp: false)
        defer { session.close() }
        nbLog("智能续航核对(前): \(session.label) 16869 opcode=0x40")
        let before = try SmartRangeClient.parseStatus(try rpc(session, opcode: 0x40, slot: 0, offset: 0))
        nbLog("智能续航写入前: capacityDah=\(before.capacityDah) state=\(before.state) dispRangeDkm=\(before.dispRangeDkm)")
        nbLog("智能续航写入: \(session.label) 16869 opcode=0x41 slot=\(reset ? 1 : 0) offset=\(capacityDeciAh)")
        _ = try rpc(session, opcode: 0x41, slot: reset ? 1 : 0, offset: capacityDeciAh)
        nbLog("智能续航核对(后): \(session.label) 16869 opcode=0x40")
        let after = try SmartRangeClient.parseStatus(try rpc(session, opcode: 0x40, slot: 0, offset: 0))
        nbLog("智能续航写入后: capacityDah=\(after.capacityDah) state=\(after.state) dispRangeDkm=\(after.dispRangeDkm)")
        return (before, after)
    }
}

@MainActor
final class SmartRangeModel: ObservableObject {
    @Published var host = ""
    @Published var capacityText = "53"
    @Published var status: SmartRangeStatus?
    @Published var busy = false
    @Published var statusText = ""
    @Published var errorText: String?
    @Published var compareText = ""

    func fillFromBLE(_ info: TftWifiInfo) {
        host = info.ip
    }

    /// 输入框容量换算成 0.1Ah 整数；校验 10.0~250.0Ah、最多一位小数
    private func inputDeciAh() -> Int? {
        let text = capacityText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ah = Double(text), ah >= 10.0, ah <= 250.0 else { return nil }
        let deci = Int((ah * 10).rounded())
        guard abs(Double(deci) / 10.0 - ah) < 0.0001 else { return nil }
        return deci
    }

    private func run(_ label: String, _ work: @escaping (String) throws -> SmartRangeStatus) {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else {
            errorText = "请先填写车机 IP"
            return
        }
        busy = true
        errorText = nil
        statusText = label
        Task { [weak self] in
            let outcome: Result<SmartRangeStatus, Error> = await Task.detached(priority: .userInitiated) { () -> Result<SmartRangeStatus, Error> in
                Result { try work(h) }
            }.value
            guard let self = self else { return }
            self.busy = false
            switch outcome {
            case .success(let s):
                self.status = s
                self.statusText = s.enabled
                    ? "智能续航已启用（容量 \(String(format: "%.1f", Double(s.capacityDah) / 10.0)) Ah，\(s.stateText)）"
                    : "智能续航未启用（原厂续航）"
                nbLog("智能续航: enabled=\(s.enabled) cap=\(s.capacityDah) state=\(s.state) disp=\(s.dispRangeDkm) stock=\(s.stockRangeDkm) seq=\(s.seq)")
            case .failure(let error):
                self.errorText = error.localizedDescription
                self.statusText = ""
                nbLog("智能续航操作失败: \(error.localizedDescription)", isError: true)
            }
        }
    }

    /// 写入类操作：自动 0x40(前) → 0x41 → 0x40(后)，生成可复制的对比文本
    private func runCompare(_ label: String, operation: String, expectedDeciAh: Int?,
                            _ work: @escaping (String) throws -> (before: SmartRangeStatus, after: SmartRangeStatus)) {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else {
            errorText = "请先填写车机 IP"
            return
        }
        busy = true
        errorText = nil
        statusText = label
        Task { [weak self] in
            let outcome: Result<(before: SmartRangeStatus, after: SmartRangeStatus), Error> =
                await Task.detached(priority: .userInitiated) { () -> Result<(before: SmartRangeStatus, after: SmartRangeStatus), Error> in
                    Result { try work(h) }
                }.value
            guard let self = self else { return }
            self.busy = false
            switch outcome {
            case .success(let pair):
                let b = pair.before
                let a = pair.after
                self.status = a
                self.statusText = a.enabled
                    ? "智能续航已启用（容量 \(String(format: "%.1f", Double(a.capacityDah) / 10.0)) Ah，\(a.stateText)）"
                    : "智能续航未启用（原厂续航）"
                var lines = [
                    "智能续航 v2 实测核对（\(operation)）",
                    "写入前(0x40): capacityDah=\(b.capacityDah) state=\(b.state) dispRangeDkm=\(b.dispRangeDkm)",
                    "写入后(0x40): capacityDah=\(a.capacityDah) state=\(a.state) dispRangeDkm=\(a.dispRangeDkm)",
                ]
                if let expected = expectedDeciAh {
                    lines.append("核对: capacityDah \(b.capacityDah)→\(a.capacityDah)（应为 \(expected)）"
                        + "，state \(b.state)→\(a.state)"
                        + "，dispRangeDkm \(b.dispRangeDkm)→\(a.dispRangeDkm)（\(a.dispRangeDkm != b.dispRangeDkm ? "有变化" : "无变化")）")
                }
                self.compareText = lines.joined(separator: "\n")
                nbLog("智能续航对比: 前 capacityDah=\(b.capacityDah) state=\(b.state) dispRangeDkm=\(b.dispRangeDkm)；"
                    + "后 capacityDah=\(a.capacityDah) state=\(a.state) dispRangeDkm=\(a.dispRangeDkm)")
            case .failure(let error):
                self.errorText = error.localizedDescription
                self.statusText = ""
                nbLog("智能续航操作失败: \(error.localizedDescription)", isError: true)
            }
        }
    }

    func refresh() {
        run("正在查询智能续航状态...") { h in
            try SmartRangeClient().query(host: h)
        }
    }

    func writeCapacity() {
        guard let deci = inputDeciAh() else {
            errorText = "容量请填 10.0~250.0 Ah（最多一位小数），例如 53"
            return
        }
        runCompare("正在写入容量 \(String(format: "%.1f", Double(deci) / 10.0)) Ah 并核对...",
                   operation: "写入容量 \(deci) (0.1Ah)", expectedDeciAh: deci) { h in
            try SmartRangeClient().configureWithCompare(host: h, capacityDeciAh: deci, reset: false)
        }
    }

    func disable() {
        runCompare("正在关闭智能续航并核对...",
                   operation: "关闭智能续航 (offset=0)", expectedDeciAh: 0) { h in
            try SmartRangeClient().configureWithCompare(host: h, capacityDeciAh: 0, reset: false)
        }
    }

    func resetLearning() {
        let current = status?.capacityDah ?? 0
        let deci = current >= 100 ? current : (inputDeciAh() ?? 0)
        guard deci >= 100, deci <= 2500 else {
            errorText = "重置前请先查询状态，或在容量框填 10.0~250.0 Ah"
            return
        }
        runCompare("正在重置学习曲线并核对...",
                   operation: "重置学习曲线 (slot=1, offset=\(deci))", expectedDeciAh: deci) { h in
            try SmartRangeClient().configureWithCompare(host: h, capacityDeciAh: deci, reset: true)
        }
    }
}

@MainActor
struct SmartRangeView: View {
    @EnvironmentObject var ble: BLEManager
    @EnvironmentObject var range: SmartRangeModel
    @State private var showResetConfirm = false
    @State private var showDisableConfirm = false

    var body: some View {
        NavigationStack {
            Form {
                Section("车机地址（Wi-Fi）") {
                    TextField("IP，例如 192.168.1.1", text: $range.host)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                    Button("从 BLE 读取的 Wi-Fi 信息填入") {
                        if let info = ble.wifiInfo {
                            range.fillFromBLE(info)
                        } else {
                            range.errorText = "还没有读取到车机 Wi-Fi 信息，请先到「设备」页读取"
                        }
                    }
                    Button {
                        range.refresh()
                    } label: {
                        if range.busy {
                            HStack { ProgressView(); Text("处理中...") }
                        } else {
                            Text("查询智能续航状态")
                        }
                    }
                    .disabled(range.busy)
                    if !range.statusText.isEmpty {
                        Text(range.statusText).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let e = range.errorText {
                        Text(e).font(.footnote).foregroundStyle(.red)
                    }
                }

                Section("电池容量（智能续航 v2，需固件 v1.7.1）") {
                    HStack {
                        Text("标称容量")
                        Spacer()
                        TextField("53", text: $range.capacityText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                        Text("Ah").foregroundStyle(.secondary)
                    }
                    Text("填电池标称容量（10.0~250.0 Ah），仪表按实测电流学习电耗算续航。你的电池 72V53Ah，填 53。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("写入容量并启用") { range.writeCapacity() }
                        .disabled(range.busy)
                    Button("重置学习曲线", role: .destructive) { showResetConfirm = true }
                        .disabled(range.busy)
                    Button("关闭智能续航（恢复原厂）", role: .destructive) { showDisableConfirm = true }
                        .disabled(range.busy)
                }

                if let s = range.status {
                    Section("智能续航状态") {
                        row("状态", s.enabled ? "已启用 · \(s.stateText)" : "未启用")
                        row("当前容量", s.capacityDah > 0 ? String(format: "%.1f Ah", Double(s.capacityDah) / 10.0) : "—")
                        row("当前智能续航", km(s.dispRangeDkm))
                        row("预计满电续航", km(s.fullRangeDkm))
                        row("物理目标续航", km(s.targetRangeDkm))
                        row("原厂续航", km(s.stockRangeDkm))
                        row("学习成熟度", "\(km(s.learnedMaturityDkm)) / 120.0 km")
                        row("长期电耗", s.qEff01mAh > 0 ? String(format: "%.1f mAh/km", Double(s.qEff01mAh) / 10.0) : "—")
                        row("净可用容量", s.cEffDah > 0 ? String(format: "%.1f Ah", Double(s.cEffDah) / 10.0) : "—")
                        if s.voltValid {
                            row("实时总压", String(format: "%.2f V", Double(s.liveVoltCv) / 100.0))
                        }
                        if s.tempValid {
                            row("环境温度", "\(s.ambientTempC) °C")
                        }
                        row("累计智能续航里程", "\(s.lifetimeKm) km")
                    }
                }

                if !range.compareText.isEmpty {
                    Section("写入前后对比（实测核对）") {
                        Text(range.compareText)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                        Button {
                            UIPasteboard.general.string = range.compareText
                            range.statusText = "对比结果已复制，可直接发给上游"
                        } label: {
                            Label("复制对比结果", systemImage: "doc.on.doc")
                        }
                    }
                }
            }
            .navigationTitle("智能续航")
            .confirmationDialog("重置学习曲线？", isPresented: $showResetConfirm, titleVisibility: .visible) {
                Button("重置学习曲线", role: .destructive) { range.resetLearning() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("已学习的电耗曲线会被清掉，仪表重新开始学习。容量设置保留。")
            }
            .confirmationDialog("关闭智能续航？", isPresented: $showDisableConfirm, titleVisibility: .visible) {
                Button("关闭并恢复原厂续航", role: .destructive) { range.disable() }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private func km(_ dkm: Int) -> String {
        String(format: "%.1f km", Double(dkm) / 10.0)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary)
        }
    }
}

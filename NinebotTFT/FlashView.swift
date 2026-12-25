import SwiftUI
import CryptoKit
import UniformTypeIdentifiers

@MainActor
final class FlashModel: ObservableObject {
    @Published var firmwareName = ""
    @Published var firmwareData: Data?
    @Published var firmwareSummary = ""
    @Published var sha256Text = ""
    @Published var host = ""
    @Published var portText = "16868"
    @Published var stage = ""
    @Published var percent = 0
    @Published var speedText = ""
    @Published var running = false
    @Published var errorText: String?
    @Published var pingText: String?

    var packetCount: Int {
        guard let d = firmwareData else { return 0 }
        return (d.count + 127) / 128
    }

    func load(data: Data, name: String) throws {
        try WifiOtaClient.validatePackage(data)
        firmwareData = data
        firmwareName = name
        sha256Text = Data(SHA256.hash(data: data)).hexString
        firmwareSummary = "\(data.count) 字节 · \(packetCount) 包"
        errorText = nil
        stage = ""
        percent = 0
        nbLog("已加载固件: \(name) (\(data.count) B, sha256=\(sha256Text.prefix(16))...)")
    }

    func fillFromBLE(_ info: TftWifiInfo) {
        host = info.ip
        portText = String(info.port)
        pingText = nil
    }

    func testReachable() async {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else {
            pingText = "请先填写车机 IP"
            return
        }
        guard let port = Int(portText), port > 0, port <= 65535 else {
            pingText = "端口无效"
            return
        }
        pingText = "正在测试 \(h):\(port) ..."
        let result: String = await Task.detached(priority: .userInitiated) {
            let t0 = Date()
            do {
                let s = try TCPSocket(host: h, port: port, timeout: 3.0)
                s.close()
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                return "TCP \(h):\(port) 可达（\(ms) ms）"
            } catch {
                return "不可达: \(error.localizedDescription)"
            }
        }.value
        pingText = result
        nbLog(result)
    }

    func start() {
        guard let fw = firmwareData, !running else { return }
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else {
            errorText = "请填写车机 IP（可点「从 BLE Wi-Fi 信息填入」）"
            return
        }
        guard let port = Int(portText), port > 0, port <= 65535 else {
            errorText = "端口无效"
            return
        }
        running = true
        percent = 0
        speedText = ""
        errorText = nil
        stage = "准备中..."
        nbLog("=== 开始 Wi-Fi TFT OTA: \(firmwareName) (\(fw.count) B) -> \(h):\(port) ===")
        let fwCopy = fw

        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try WifiOtaClient.flash(
                    host: h,
                    port: port,
                    firmware: fwCopy,
                    onStage: { msg in
                        Task { @MainActor in
                            self?.stage = msg
                            nbLog(msg)
                        }
                    },
                    onProgress: { pct, speed in
                        Task { @MainActor in
                            self?.percent = pct
                            self?.speedText = speed > 0 ? String(format: "%.0f KB/s", speed / 1024.0) : ""
                        }
                    },
                    isCancelled: { false }
                )
                await MainActor.run {
                    self?.percent = 100
                    self?.running = false
                }
            } catch {
                await MainActor.run {
                    self?.errorText = error.localizedDescription
                    self?.stage = "失败: \(error.localizedDescription)"
                    self?.running = false
                    nbLog("刷机失败: \(error.localizedDescription)", isError: true)
                }
            }
        }
    }
}

@MainActor
struct FlashView: View {
    @EnvironmentObject var ble: BLEManager
    @EnvironmentObject var flash: FlashModel
    @State private var showImporter = false
    @State private var showConfirm = false
    @State private var importError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("内置固件（已打包进 App）") {
                    Button {
                        loadBundled(name: "mios-tft")
                    } label: {
                        Label("改版 TFT 固件 mios-tft.bin（v1.6.5 · 2.5.15）", systemImage: "internaldrive.fill")
                    }
                    .disabled(flash.running)

                    Button {
                        loadBundled(name: "Stock_TFT_2.5.15_FullAB_Rollback")
                    } label: {
                        Label("原厂回退包 2.5.15（应急用）", systemImage: "arrow.uturn.backward.circle.fill")
                    }
                    .disabled(flash.running)

                    Text("不用下载、不用选文件，点一下直接加载。刷入选改版包；原厂包留着万一出问题回退。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("固件包") {
                    Button {
                        showImporter = true
                    } label: {
                        Label("选择 D2X5 完整 4 分区固件包 (.bin)", systemImage: "doc.badge.plus")
                    }
                    .disabled(flash.running)

                    if flash.firmwareData != nil {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(flash.firmwareName).font(.headline)
                            Text(flash.firmwareSummary).font(.footnote).foregroundStyle(.secondary)
                            Text("SHA256 \(flash.sha256Text.prefix(24))...")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Label("包结构校验通过（D2X5 头 / ZIP 4 分区 / 内部 MD5 / BES 魔数）", systemImage: "checkmark.seal.fill")
                                .font(.footnote)
                                .foregroundStyle(.green)
                        }
                    } else {
                        Text("尚未选择固件。需要 D2X5 明文头的完整 4 分区 A/B 包（nuttx_ota/ap/a7/a7_psram_xip + .md5）。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let e = importError {
                        Text(e).font(.footnote).foregroundStyle(.red)
                    }
                }

                Section("车机地址（Wi-Fi）") {
                    TextField("IP，例如 192.168.1.1", text: $flash.host)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                        .disabled(flash.running)
                    TextField("端口", text: $flash.portText)
                        .keyboardType(.numberPad)
                        .disabled(flash.running)
                    Button("从 BLE 读取的 Wi-Fi 信息填入") {
                        if let info = ble.wifiInfo {
                            flash.fillFromBLE(info)
                        } else {
                            flash.pingText = "还没有读取到车机 Wi-Fi 信息，请先到「设备」页读取"
                        }
                    }
                    .disabled(flash.running)
                    Button("测试连通") {
                        Task { await flash.testReachable() }
                    }
                    .disabled(flash.running)
                    if let ping = flash.pingText {
                        Text(ping).font(.footnote).foregroundStyle(.secondary)
                    }
                }

                Section("刷机") {
                    Button {
                        showConfirm = true
                    } label: {
                        HStack {
                            Image(systemName: "bolt.fill")
                            Text("开始刷入")
                        }
                    }
                    .disabled(flash.firmwareData == nil || flash.running || flash.host.trimmingCharacters(in: .whitespaces).isEmpty)

                    if flash.running || flash.percent > 0 {
                        ProgressView(value: Double(flash.percent), total: 100)
                        HStack {
                            Text("\(flash.percent)%")
                            Spacer()
                            Text(flash.speedText).foregroundStyle(.secondary)
                        }
                        .font(.footnote)
                    }
                    if !flash.stage.isEmpty {
                        Text(flash.stage).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let e = flash.errorText {
                        Text(e).font(.footnote).foregroundStyle(.red)
                    }
                }

                Section("刷机前确认") {
                    Label("车辆静止（车速为 0），撑好支架", systemImage: "checkmark.circle")
                    Label("保持通电不锁车，手机保持亮屏靠近车机", systemImage: "checkmark.circle")
                    Label("已加入车机 Wi-Fi，TCP 端口可连通", systemImage: "checkmark.circle")
                    Label("TFT 版本为 2.5.15（0x025F）", systemImage: "checkmark.circle")
                    Text("传输约 8-12 秒，随后仪表自动重启并写 4 个分区（约 30-60 秒）。期间千万不要断电。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("刷机")
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
                handleImport(result)
            }
            .alert("确认刷入固件？", isPresented: $showConfirm) {
                Button("取消", role: .cancel) {}
                Button("开始刷入", role: .destructive) {
                    flash.start()
                }
            } message: {
                Text("将向 \(flash.host):\(flash.portText) 写入 \(flash.firmwareName)（\(flash.firmwareSummary)）。刷机期间请勿断电。")
            }
        }
    }

    private func loadBundled(name: String) {
        Task {
            let res = await Task.detached(priority: .userInitiated) { () -> Result<(Data, String), Error> in
                guard let url = Bundle.main.url(forResource: name, withExtension: "bin") else {
                    return .failure(NBError("内置固件缺失: \(name).bin"))
                }
                do {
                    return .success((try Data(contentsOf: url), url.lastPathComponent))
                } catch {
                    return .failure(error)
                }
            }.value
            switch res {
            case .success(let (data, fileName)):
                do {
                    try flash.load(data: data, name: fileName)
                    importError = nil
                } catch {
                    importError = "固件校验失败: \(error.localizedDescription)"
                    nbLog("固件校验失败: \(error.localizedDescription)", isError: true)
                }
            case .failure(let error):
                importError = "加载内置固件失败: \(error.localizedDescription)"
                nbLog("加载内置固件失败: \(error.localizedDescription)", isError: true)
            }
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let started = url.startAccessingSecurityScopedResource()
            defer { if started { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                var name = url.lastPathComponent
                if name.isEmpty { name = "firmware.bin" }
                try flash.load(data: data, name: name)
                importError = nil
            } catch {
                importError = "固件校验失败: \(error.localizedDescription)"
                nbLog("固件校验失败: \(error.localizedDescription)", isError: true)
            }
        case .failure(let error):
            importError = "选择文件失败: \(error.localizedDescription)"
        }
    }
}

import SwiftUI
import UniformTypeIdentifiers

/// 打包进 App 的内置主题包
struct BundledTheme: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let sizeBytes: Int
    /// Bundled/ 下的文件名（不含 .ntm）
    let resource: String

    var fileName: String { "\(resource).ntm" }
    var sizeText: String { String(format: "%.0f KB", Double(sizeBytes) / 1024.0) }

    static let all: [BundledTheme] = [
        BundledTheme(
            id: "xiaomi_os",
            title: "小米澎湃 OS · 光域",
            subtitle: "v1.7.0 全量版：SU7 Ultra 赛道测速秒表、四栏功率/电压遥测、平均能耗",
            sizeBytes: 868600,
            resource: "theme_xiaomi_os"
        ),
        BundledTheme(
            id: "eva",
            title: "EVA 战术蜂窝",
            subtitle: "v1.6.5 版：全屏主题管理、来电/通话双态弹窗、红色氮气倒车动画",
            sizeBytes: 473620,
            resource: "theme_eva_system01"
        ),
        BundledTheme(
            id: "bmw",
            title: "BMW iDrive 8",
            subtitle: "宝马 iDrive 8 风格界面",
            sizeBytes: 961528,
            resource: "theme_bmw_id8"
        ),
        BundledTheme(
            id: "ktm",
            title: "KTM 赛道 · 大数字",
            subtitle: "赛道风大号车速 + 自适应功率尺带",
            sizeBytes: 495280,
            resource: "theme_ktm_track_big"
        ),
        BundledTheme(
            id: "aemeath_record",
            title: "鸣潮 · 爱弥斯（星海唱片）",
            subtitle: "社区主题 v1.2.0，适配 MiOS v1.6.5，新增氮气加速动效",
            sizeBytes: 954636,
            resource: "theme_aemeath_record"
        ),
        BundledTheme(
            id: "aemeath_armor",
            title: "鸣潮 · 爱弥斯（隧者装甲）",
            subtitle: "社区主题 v1.2.0，适配 MiOS v1.6.5，新增氮气加速动效",
            sizeBytes: 1023564,
            resource: "theme_aemeath_armor"
        ),
    ]
}

@MainActor
final class ThemeModel: ObservableObject {
    @Published var host = ""
    @Published var catalog: ThemeCatalog?
    @Published var busy = false
    @Published var stage = ""
    @Published var errorText: String?
    @Published var statusText = ""

    @Published var ntmName = ""
    @Published var ntmData: Data?
    @Published var ntmSummary = ""
    @Published var uploadPercent = 0
    @Published var uploading = false
    @Published var loadingPackId: String?

    private let client = ThemeClient()

    func fillFromBLE(_ info: TftWifiInfo) {
        host = info.ip
    }

    func refresh() {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else {
            errorText = "请先填写车机 IP"
            return
        }
        busy = true
        errorText = nil
        statusText = "正在读取车机主题目录..."
        Task { [weak self] in
            let outcome: Result<ThemeCatalog, Error> = await Task.detached(priority: .userInitiated) { () -> Result<ThemeCatalog, Error> in
                Result { try ThemeClient().queryCatalog(host: h) }
            }.value
            guard let self = self else { return }
            self.busy = false
            switch outcome {
            case .success(let cat):
                self.catalog = cat
                self.statusText = "目录已读取（\(cat.transport) 通道，seq=\(cat.seq)，当前槽位 #\(cat.activeSlot)，上限 \(cat.maxThemeBytes) B）"
                nbLog("主题目录: active=\(cat.activeSlot), state=\(cat.activeState), seq=\(cat.seq)")
                for s in cat.slots where s.used {
                    nbLog("  槽位 #\(s.slot): \(s.title) [\(s.slug)] \(s.size) B crc=\(String(format: "%08X", s.crc32))")
                }
            case .failure(let error):
                self.errorText = error.localizedDescription
                self.statusText = ""
                nbLog("读取主题目录失败: \(error.localizedDescription)", isError: true)
            }
        }
    }

    func loadNtm(data: Data, name: String) throws {
        let parsed = try ThemeClient.validateNtm1(data)
        ntmData = data
        ntmName = name
        ntmSummary = "\(parsed.title) [\(parsed.slug)] · \(data.count) B · CRC32 \(String(format: "%08X", parsed.fullCrc32))"
        errorText = nil
        nbLog("已加载主题包: \(parsed.title) (\(data.count) B)")
    }

    func loadBundled(_ pack: BundledTheme) {
        guard !uploading, loadingPackId == nil else { return }
        loadingPackId = pack.id
        errorText = nil
        let resource = pack.resource
        let fileName = pack.fileName
        Task { [weak self] in
            let outcome: Result<Data, Error> = await Task.detached(priority: .userInitiated) { () -> Result<Data, Error> in
                guard let url = Bundle.main.url(forResource: resource, withExtension: "ntm") else {
                    return .failure(NBError("内置主题缺失: \(fileName)"))
                }
                return Result { try Data(contentsOf: url) }
            }.value
            guard let self = self else { return }
            self.loadingPackId = nil
            switch outcome {
            case .success(let data):
                do {
                    try self.loadNtm(data: data, name: fileName)
                } catch {
                    self.errorText = "内置主题校验失败: \(error.localizedDescription)"
                    nbLog("内置主题校验失败: \(fileName) \(error.localizedDescription)", isError: true)
                }
            case .failure(let error):
                self.errorText = "加载内置主题失败: \(error.localizedDescription)"
                nbLog("加载内置主题失败: \(error.localizedDescription)", isError: true)
            }
        }
    }

    func clearNtm() {
        ntmData = nil
        ntmName = ""
        ntmSummary = ""
        uploadPercent = 0
    }

    func upload(activate: Bool) {
        guard let data = ntmData, !uploading else { return }
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else {
            errorText = "请先填写车机 IP"
            return
        }
        uploading = true
        uploadPercent = 0
        errorText = nil
        stage = "准备上传..."
        nbLog("开始上传主题: \(ntmName)（activate=\(activate)）")
        Task { [weak self] in
            let outcome: Result<Int, Error> = await Task.detached(priority: .userInitiated) { () -> Result<Int, Error> in
                Result {
                    try ThemeClient().uploadTheme(host: h, ntm: data, activateNow: activate) { off, total, msg in
                        Task { @MainActor in
                            self?.uploadPercent = total > 0 ? Int(Double(off) * 100.0 / Double(total)) : 0
                            self?.stage = msg
                        }
                    }
                }
            }.value
            guard let self = self else { return }
            self.uploading = false
            switch outcome {
            case .success(let slot):
                self.uploadPercent = 100
                self.stage = activate ? "上传并激活成功，槽位 #\(slot)" : "上传并提交成功，槽位 #\(slot)"
                nbLog("主题上传成功，槽位 #\(slot)")
                self.clearNtmQuietly()
                self.refresh()
            case .failure(let error):
                self.stage = ""
                self.errorText = error.localizedDescription
                nbLog("主题上传失败: \(error.localizedDescription)", isError: true)
            }
        }
    }

    private func clearNtmQuietly() {
        ntmData = nil
        ntmName = ""
        ntmSummary = ""
        uploadPercent = 0
    }

    func select(slot: ThemeSlotInfo) {
        guard let cat = catalog else { return }
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { errorText = "请先填写车机 IP"; return }
        busy = true
        errorText = nil
        statusText = "正在激活槽位 #\(slot.slot)..."
        let seq = cat.seq
        let crc = slot.crc32
        let target = slot.slot
        Task { [weak self] in
            let outcome: Result<(activeSlot: Int, seq: UInt32), Error> = await Task.detached(priority: .userInitiated) { () -> Result<(activeSlot: Int, seq: UInt32), Error> in
                Result { try ThemeClient().selectTheme(host: h, slot: target, seq: seq, slotCrc: crc, enforce: true) }
            }.value
            guard let self = self else { return }
            self.busy = false
            switch outcome {
            case .success(let res):
                self.statusText = "已激活槽位 #\(res.activeSlot)（seq=\(res.seq)）"
                nbLog("已激活主题槽位 #\(res.activeSlot)")
                self.refresh()
            case .failure(let error):
                self.errorText = error.localizedDescription
                self.statusText = ""
                nbLog("激活主题失败: \(error.localizedDescription)", isError: true)
            }
        }
    }

    func delete(slot: ThemeSlotInfo) {
        guard let cat = catalog else { return }
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { errorText = "请先填写车机 IP"; return }
        busy = true
        errorText = nil
        statusText = "正在删除槽位 #\(slot.slot)..."
        let seq = cat.seq
        let crc = slot.crc32
        let target = slot.slot
        Task { [weak self] in
            let outcome: Result<Void, Error> = await Task.detached(priority: .userInitiated) { () -> Result<Void, Error> in
                Result { try ThemeClient().deleteTheme(host: h, slot: target, seq: seq, slotCrc: crc, enforce: true) }
            }.value
            guard let self = self else { return }
            self.busy = false
            switch outcome {
            case .success:
                self.statusText = "已删除槽位 #\(target)"
                nbLog("已删除主题槽位 #\(target)")
                self.refresh()
            case .failure(let error):
                self.errorText = error.localizedDescription
                self.statusText = ""
                nbLog("删除主题失败: \(error.localizedDescription)", isError: true)
            }
        }
    }

}
@MainActor
struct ThemeView: View {
    @EnvironmentObject var ble: BLEManager
    @EnvironmentObject var theme: ThemeModel
    @State private var showImporter = false
    @State private var importError: String?
    @State private var pendingDelete: ThemeSlotInfo?
    @State private var activateOnUpload = true

    var body: some View {
        NavigationStack {
            Form {
                Section("车机地址（Wi-Fi）") {
                    TextField("IP，例如 192.168.1.1", text: $theme.host)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                    Button("从 BLE 读取的 Wi-Fi 信息填入") {
                        if let info = ble.wifiInfo {
                            theme.fillFromBLE(info)
                        } else {
                            theme.errorText = "还没有读取到车机 Wi-Fi 信息，请先到「设备」页读取"
                        }
                    }
                    Button {
                        theme.refresh()
                    } label: {
                        if theme.busy {
                            HStack { ProgressView(); Text("处理中...") }
                        } else {
                            Text("读取主题目录")
                        }
                    }
                    .disabled(theme.busy)
                    if !theme.statusText.isEmpty {
                        Text(theme.statusText).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let e = theme.errorText {
                        Text(e).font(.footnote).foregroundStyle(.red)
                    }
                }

                if let cat = theme.catalog {
                    Section("车机主题槽位") {
                        if !cat.slots.contains(where: { $0.used }) {
                            Text("车上还没有上传过主题（8 个槽位都是空的）")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(cat.slots) { slot in
                            if slot.used {
                                ThemeSlotRow(
                                    slot: slot,
                                    isActive: slot.slot == cat.activeSlot,
                                    busy: theme.busy,
                                    onActivate: { theme.select(slot: slot) },
                                    onDelete: { pendingDelete = slot }
                                )
                            }
                        }
                    }
                }

                Section("内置主题（已打包进 App）") {
                    ForEach(BundledTheme.all) { pack in
                        Button {
                            theme.loadBundled(pack)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "paintpalette.fill")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(pack.title).foregroundStyle(.primary)
                                    Text(pack.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 6)
                                if theme.loadingPackId == pack.id {
                                    ProgressView()
                                } else if theme.ntmName == pack.fileName {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                } else {
                                    Text(pack.sizeText)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(theme.uploading || theme.loadingPackId != nil)
                    }
                    Text("点一下直接加载，不用去文件里找。加载后到下面点「上传主题」。更新同一套主题前先删掉车上的旧槽位。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("上传 .ntm 主题包") {
                    Button {
                        showImporter = true
                    } label: {
                        Label("选择 .ntm 文件", systemImage: "doc.badge.plus")
                    }
                    .disabled(theme.uploading)
                    if theme.ntmData != nil {
                        Text(theme.ntmSummary).font(.footnote).foregroundStyle(.secondary)
                        Toggle("上传完成后立即激活", isOn: $activateOnUpload)
                        Button {
                            theme.upload(activate: activateOnUpload)
                        } label: {
                            HStack { Image(systemName: "arrow.up.circle.fill"); Text("上传主题") }
                        }
                        .disabled(theme.uploading)
                    }
                    if let e = importError {
                        Text(e).font(.footnote).foregroundStyle(.red)
                    }
                    if theme.uploading || theme.uploadPercent > 0 {
                        ProgressView(value: Double(theme.uploadPercent), total: 100)
                        Text("\(theme.uploadPercent)%").font(.footnote)
                    }
                    if !theme.stage.isEmpty {
                        Text(theme.stage).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("主题")
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
                handleImport(result)
            }
            .confirmationDialog("删除槽位 #\(pendingDelete?.slot ?? 0)？", isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ), titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let s = pendingDelete { theme.delete(slot: s) }
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            } message: {
                Text(pendingDelete.map { "\($0.title) [\($0.slug)]" } ?? "")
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
                if name.isEmpty { name = "theme.ntm" }
                try theme.loadNtm(data: data, name: name)
                importError = nil
            } catch {
                importError = "主题包校验失败: \(error.localizedDescription)"
                nbLog("主题包校验失败: \(error.localizedDescription)", isError: true)
            }
        case .failure(let error):
            importError = "选择文件失败: \(error.localizedDescription)"
        }
    }
}

@MainActor
struct ThemeSlotRow: View {
    let slot: ThemeSlotInfo
    let isActive: Bool
    let busy: Bool
    let onActivate: () -> Void
    let onDelete: () -> Void
    @State private var confirmDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("#\(slot.slot)").font(.headline)
                Text(slot.title).font(.subheadline).lineLimit(1)
                Spacer()
                if isActive {
                    Text("当前激活")
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.15))
                        .foregroundStyle(.green)
                        .clipShape(Capsule())
                }
            }
            Text("slug: \(slot.slug) · \(slot.size) B · crc \(String(format: "%08X", slot.crc32))")
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("激活") { onActivate() }
                    .buttonStyle(.bordered)
                    .disabled(busy || isActive)
                Button("删除", role: .destructive) {
                    confirmDelete = true
                }
                .buttonStyle(.bordered)
                .disabled(busy)
            }
        }
        .padding(.vertical, 4)
        .confirmationDialog("删除槽位 #\(slot.slot)？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) { onDelete() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("\(slot.title) [\(slot.slug)]")
        }
    }
}

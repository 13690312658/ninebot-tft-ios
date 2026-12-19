import SwiftUI
import UniformTypeIdentifiers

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
                self.statusText = "目录已读取（seq=\(cat.seq)，当前槽位 #\(cat.activeSlot)，上限 \(cat.maxThemeBytes) B）"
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

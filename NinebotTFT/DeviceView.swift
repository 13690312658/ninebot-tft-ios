import SwiftUI
import UIKit

@MainActor
struct DeviceView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var showAll = false
    @State private var wifiBusy = false
    @State private var wifiMessage: String?
    @State private var pairBusy = false

    private var filteredDevices: [DiscoveredVehicle] {
        if showAll { return ble.devices }
        return ble.devices.filter { VehicleCatalog.looksLikeNinebotName($0.name) || $0.model != nil }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("连接状态") {
                    HStack {
                        Text("蓝牙")
                        Spacer()
                        Text(ble.bluetoothStateText).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("车辆")
                        Spacer()
                        Text(ble.connectionState).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                    }
                    if let name = ble.connectedName {
                        HStack {
                            Text("设备名")
                            Spacer()
                            Text(name).foregroundStyle(.secondary)
                        }
                    }
                    if let id = ble.identity {
                        HStack {
                            Text("SN")
                            Spacer()
                            Text(id.serial).font(.system(.footnote, design: .monospaced))
                        }
                        if let model = VehicleCatalog.displayName(for: id.serial) {
                            HStack {
                                Text("车型")
                                Spacer()
                                Text(model).foregroundStyle(.secondary)
                            }
                        }
                    }
                    HStack(spacing: 12) {
                        if ble.scanning {
                            Button("停止扫描") { ble.stopScan() }
                                .buttonStyle(.borderedProminent)
                        } else {
                            Button("扫描车辆") { ble.startScan() }
                                .buttonStyle(.borderedProminent)
                        }
                        if ble.connectedName != nil || ble.connectionState.hasPrefix("正在") {
                            Button("断开", role: .destructive) { ble.disconnect() }
                        }
                    }
                    Toggle("显示全部蓝牙设备", isOn: $showAll)
                }

                if !ble.devices.isEmpty {
                    Section("附近设备（点一下连接）") {
                        if filteredDevices.isEmpty {
                            Text("没有发现九号设备。打开车辆电源后重试，或打开上方「显示全部蓝牙设备」。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(filteredDevices) { item in
                            Button {
                                ble.connect(item)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name).foregroundStyle(.primary)
                                        if let m = item.model {
                                            Text(m).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Text("\(item.rssi) dBm").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                if ble.identity != nil && !ble.authenticated {
                    Section("BLE 认证") {
                        Button {
                            Task { await doPair() }
                        } label: {
                            if pairBusy {
                                HStack { ProgressView(); Text("配对中...") }
                            } else {
                                Text("开始配对（需按车把按键确认）")
                            }
                        }
                        .disabled(pairBusy)
                        Text("车辆没存过密钥或本机没有密钥时用这个。发出请求后 60 秒内按一下车把上的按键确认。配对成功后密钥会存在本机钥匙串，下次自动登录。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if ble.authenticated {
                    Section("固件版本") {
                        HStack {
                            Text("DIS (0x01)")
                            Spacer()
                            Text(ble.disVersionRaw.map { "\(formatNinebotVersion($0)) (0x\(String(format: "%04X", $0)))" } ?? "未读取")
                                .foregroundStyle(.secondary)
                        }
                        HStack {
                            Text("TFT (0x23)")
                            Spacer()
                            Text(ble.tftVersionRaw.map { "\(formatNinebotVersion($0)) (0x\(String(format: "%04X", $0)))" } ?? "未读取")
                                .foregroundStyle(.secondary)
                        }
                        if let raw = ble.tftVersionRaw {
                            if raw == 0x025F {
                                Label("TFT 版本 2.5.15，与完整 4 分区 A/B 包匹配", systemImage: "checkmark.seal.fill")
                                    .font(.footnote)
                                    .foregroundStyle(.green)
                            } else {
                                Label("注意：检测到的 TFT 版本不是 2.5.15（0x025F）。强刷不匹配版本包风险很大", systemImage: "exclamationmark.triangle.fill")
                                    .font(.footnote)
                                    .foregroundStyle(.orange)
                            }
                        }
                        Button("重新读取版本") {
                            Task { await ble.probeVersions() }
                        }
                    }

                    Section("车机 Wi-Fi") {
                        if let info = ble.wifiInfo {
                            WiFiInfoRows(info: info)
                            Button {
                                copy(info.password)
                                wifiMessage = "密码已复制"
                            } label: {
                                Text("复制 Wi-Fi 密码")
                            }
                            Button {
                                Task { await joinWiFi(info) }
                            } label: {
                                if wifiBusy {
                                    HStack { ProgressView(); Text("加入中...") }
                                } else {
                                    Text("加入车机 Wi-Fi（一键连接）")
                                }
                            }
                            .disabled(wifiBusy)
                            Text("如果一键连接失败（企业签名可能没有热点配置权限），请到系统「设置 → 无线局域网」手动选择上面的 SSID 并输入密码。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Button("从车辆读取 Wi-Fi 信息") {
                            Task { await readWifi() }
                        }
                        if let msg = wifiMessage {
                            Text(msg).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("九号 TFT")
            .onAppear { ble.warmUp() }
        }
    }

    private func readWifi() async {
        do {
            let info = try await ble.readTftWifiInfo()
            if !info.ssid.isEmpty {
                wifiMessage = "已读取 SSID：\(info.ssid)"
            } else {
                wifiMessage = "SSID 为空，车机可能未开启 Wi-Fi，请重试"
            }
        } catch {
            wifiMessage = "读取失败: \(error.localizedDescription)"
        }
    }

    private func joinWiFi(_ info: TftWifiInfo) async {
        wifiBusy = true
        defer { wifiBusy = false }
        do {
            try await WiFiLink.join(ssid: info.ssid, password: info.password)
            wifiMessage = "已请求加入 \(info.ssid)。如果系统没弹窗或没连上，请到「设置 → 无线局域网」手动选择该网络。"
        } catch {
            wifiMessage = "一键连接没成功：\(error.localizedDescription)。请到「设置 → 无线局域网」手动选择 \(info.ssid) 并输入密码。"
        }
    }

    private func copy(_ text: String) {
        UIPasteboard.general.string = text
    }

    private func doPair() async {
        pairBusy = true
        defer { pairBusy = false }
        do {
            try await ble.pair()
        } catch {
            nbLog("配对失败: \(error.localizedDescription)", isError: true)
            ble.connectionState = "配对失败: \(error.localizedDescription)"
        }
    }
}

struct WiFiInfoRows: View {
    let info: TftWifiInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            row("SSID", info.ssid)
            row("密码", info.password.isEmpty ? "（无密码）" : info.password)
            row("IP", info.ip)
            row("端口", String(info.port))
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
        }
    }
}

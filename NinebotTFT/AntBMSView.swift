import SwiftUI
import UIKit

@MainActor
struct AntBMSView: View {
    @StateObject private var bms = AntBMSManager.shared
    @State private var showRawLog = false
    @State private var copied = false

    private let bgTop = Color(red: 0.02, green: 0.10, blue: 0.28)
    private let bgBottom = Color(red: 0.01, green: 0.04, blue: 0.14)
    private let panel = Color.white.opacity(0.08)
    private let accent = Color(red: 0.25, green: 0.75, blue: 1.0)

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(colors: [bgTop, bgBottom], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 14) {
                        headerPanel
                        if let d = bms.data {
                            statsPanel(d)
                            cellsPanel(d)
                        } else {
                            emptyPanel
                        }
                        controlPanel
                        rawLogPanel
                    }
                    .padding(14)
                }
            }
            .navigationTitle("蚂蚁保护板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
    }

    private var headerPanel: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(bms.connectedName ?? (bms.demoMode ? "演示模式" : "未连接"))
                    .font(.headline).foregroundStyle(.white)
                Text(bms.statusText)
                    .font(.caption).foregroundStyle(.white.opacity(0.7))
            }
            Spacer()
            Text("蓝牙 \(bms.bluetoothStateText)")
                .font(.caption).foregroundStyle(accent)
        }
        .padding(12)
        .background(panel, in: RoundedRectangle(cornerRadius: 14))
    }

    private func statsPanel(_ d: AntBMSData) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                statBox(title: "总压", value: String(format: "%.2f", d.totalVoltage), unit: "V")
                statBox(title: "电流", value: String(format: "%.1f", d.current), unit: "A")
                statBox(title: "电量", value: "\(d.soc)", unit: "%")
                statBox(title: "剩余容量", value: String(format: "%.1f", d.remainingCapacityAh), unit: "Ah")
            }
            HStack(spacing: 10) {
                statBox(title: "最高单体", value: String(format: "%.3f", d.highestCellVoltage), unit: "V")
                statBox(title: "最低单体", value: String(format: "%.3f", d.lowestCellVoltage), unit: "V")
                statBox(title: "压差", value: String(format: "%.0f", d.voltageDiff * 1000), unit: "mV")
                statBox(title: "MOS温度", value: "\(d.mosTemperature)", unit: "℃")
            }
        }
    }

    private func statBox(title: String, value: String, unit: String) -> some View {
        VStack(spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.white.opacity(0.65))
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text(value)
                    .font(.system(size: 19, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1).minimumScaleFactor(0.6)
                Text(unit).font(.caption2).foregroundStyle(accent)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(panel, in: RoundedRectangle(cornerRadius: 12))
    }

    private func cellsPanel(_ d: AntBMSData) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("单体电压（\(d.cellCount) 串）")
                    .font(.subheadline.bold()).foregroundStyle(.white)
                Spacer()
                Text("最高 \(String(format: "%.3f", d.highestCellVoltage))V · 最低 \(String(format: "%.3f", d.lowestCellVoltage))V")
                    .font(.caption2).foregroundStyle(.white.opacity(0.7))
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 7), spacing: 6) {
                ForEach(Array(d.cellVoltages.enumerated()), id: \.offset) { idx, v in
                    cellBox(index: idx + 1, voltage: v,
                            isHigh: v == d.highestCellVoltage,
                            isLow: v == d.lowestCellVoltage)
                }
            }
            Text("更新时间 \(d.updatedAt.formatted(date: .omitted, time: .standard))")
                .font(.caption2).foregroundStyle(.white.opacity(0.5))
        }
        .padding(12)
        .background(panel, in: RoundedRectangle(cornerRadius: 14))
    }

    private func cellBox(index: Int, voltage: Double, isHigh: Bool, isLow: Bool) -> some View {
        VStack(spacing: 1) {
            Text("\(index)").font(.system(size: 9)).foregroundStyle(.white.opacity(0.55))
            Text(String(format: "%.3f", voltage))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(isHigh ? Color.red : (isLow ? Color.orange : .white))
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(
            (isHigh ? Color.red.opacity(0.22) : (isLow ? Color.orange.opacity(0.22) : Color.white.opacity(0.06))),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isHigh ? Color.red : (isLow ? Color.orange : Color.clear), lineWidth: 1)
        )
    }

    private var emptyPanel: some View {
        VStack(spacing: 8) {
            Image(systemName: "battery.75percent")
                .font(.system(size: 40)).foregroundStyle(accent)
            Text("扫描并连接蚂蚁保护板后，这里显示 21 串单体电压")
                .font(.subheadline).foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
            Text("或先点下方「演示模式」看页面效果")
                .font(.caption).foregroundStyle(.white.opacity(0.55))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .background(panel, in: RoundedRectangle(cornerRadius: 14))
    }

    private var controlPanel: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                if bms.scanning {
                    Button("停止扫描") { bms.stopScan() }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("扫描保护板") { bms.startScan() }
                        .buttonStyle(.borderedProminent)
                }
                if bms.connectedName != nil {
                    Button("断开") { bms.disconnect() }
                        .buttonStyle(.bordered)
                }
                Spacer()
                Toggle("演示模式", isOn: Binding(
                    get: { bms.demoMode },
                    set: { bms.setDemo($0) }
                ))
                .labelsHidden()
                Text("演示").font(.caption).foregroundStyle(.white.opacity(0.8))
            }
            if !bms.devices.isEmpty {
                ForEach(bms.devices) { dev in
                    Button {
                        bms.connect(id: dev.id)
                    } label: {
                        HStack {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                            Text(dev.name).lineLimit(1)
                            Spacer()
                            Text("\(dev.rssi) dBm").font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                        .foregroundStyle(.white)
                    }
                }
            }
            Text("只读查询，不会修改保护板任何设置。")
                .font(.caption2).foregroundStyle(.white.opacity(0.5))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(panel, in: RoundedRectangle(cornerRadius: 14))
    }

    private var rawLogPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(showRawLog ? "收起原始帧日志" : "原始帧日志（\(bms.rawFrames.count)）") {
                    showRawLog.toggle()
                }
                .font(.subheadline)
                Spacer()
                if !bms.rawFrames.isEmpty {
                    Button(copied ? "已复制" : "复制全部") {
                        UIPasteboard.general.string = bms.rawFrames.joined(separator: "\n")
                        copied = true
                    }
                    .font(.subheadline)
                }
            }
            if showRawLog {
                if bms.rawFrames.isEmpty {
                    Text("暂无数据帧。连上保护板后，最近 20 帧原始数据会记录在这里，可复制发回校准。")
                        .font(.caption).foregroundStyle(.white.opacity(0.6))
                } else {
                    ForEach(Array(bms.rawFrames.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.75))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .padding(12)
        .background(panel, in: RoundedRectangle(cornerRadius: 14))
    }
}

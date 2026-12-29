import SwiftUI
import UIKit

@main
@MainActor
struct NinebotTFTApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

@MainActor
struct ContentView: View {
    @StateObject private var ble = BLEManager.shared
    @StateObject private var log = AppLog.shared
    @StateObject private var flash = FlashModel()
    @StateObject private var theme = ThemeModel()
    @StateObject private var range = SmartRangeModel()

    init() {
        let appearance = UITabBarAppearance()
        appearance.configureWithDefaultBackground()
        UITabBar.appearance().scrollEdgeAppearance = appearance
    }

    var body: some View {
        TabView {
            DeviceView()
                .tabItem { Label("设备", systemImage: "dot.radiowaves.left.and.right") }
            FlashView()
                .tabItem { Label("刷机", systemImage: "square.and.arrow.down") }
            ThemeView()
                .tabItem { Label("主题", systemImage: "paintpalette") }
            SmartRangeView()
                .tabItem { Label("续航", systemImage: "battery.75percent") }
            LogView()
                .tabItem { Label("日志", systemImage: "text.alignleft") }
        }
        .environmentObject(ble)
        .environmentObject(log)
        .environmentObject(flash)
        .environmentObject(theme)
        .environmentObject(range)
    }
}

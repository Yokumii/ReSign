import AppKit
import SwiftUI

@main
struct ReSignApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("ReSign", id: "main") {
            ContentView(model: model)
                .preferredColorScheme(model.effectiveAppearance.colorScheme)
                .frame(minWidth: 920, minHeight: 640)
                .task {
                    model.applyAppearance()
                    model.start()
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                    Task { await model.scanDevices() }
                }
        }
        .defaultSize(width: 1080, height: 740)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appSettings) {
                SettingsCommandButton(model: model)
            }
        }
        MenuBarExtra("ReSign", systemImage: model.isBusy ? "arrow.triangle.2.circlepath" : "signature") {
            MenuContent(model: model)
        }
    }
}

private struct SettingsCommandButton: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("设置…") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
            model.showSettings = true
        }
        .keyboardShortcut(",")
        .disabled(
            model.isBusy || model.isLoggingIn || model.showLogin
                || model.updateSourceAppID != nil || model.updateSourceGuestID != nil
                || model.exportCertificateHost != nil
        )
    }
}

private struct MenuContent: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Text(model.isBusy ? "正在处理…" : "托管 \(model.library.apps.count) 个应用")
        Button("打开 ReSign") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("扫描设备并续签") { Task { await model.scanDevices() } }
            .disabled(model.isBusy || model.isScanning || model.startupError != nil)
        Divider()
        Button("退出 ReSign") { NSApp.terminate(nil) }
            .disabled(model.isBusy || model.isLoggingIn)
    }
}

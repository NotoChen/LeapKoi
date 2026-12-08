import SwiftUI
import AppKit
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var model: AppModel?
    private var settingsWindowController: SettingsWindowController?

    func showSettings() {
        guard let model else { return }
        NSApp.unhide(nil)
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(model: model)
        }
        settingsWindowController?.present()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        model?.openSettingsWindow = { [weak self] in self?.showSettings() }
        model?.launch()
        if #unavailable(macOS 15), model?.settings.showWorkbenchOnLaunch != true {
            NSApp.hide(nil)
        }
        if ProcessInfo.processInfo.environment["LEAPKOI_DEBUG_OPEN_WINDOW"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                guard let self else { return }
                NSApp.unhide(nil)
                self.model?.openMainWindow?()
                NSRunningApplication.current.activate(options: [.activateAllWindows])
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            NSApp.unhide(nil)
            model?.openMainWindow?()
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }

    func applicationShouldSaveSecureApplicationState(_ app: NSApplication) -> Bool { false }
    func applicationShouldRestoreSecureApplicationState(_ app: NSApplication) -> Bool { false }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let taskId = response.notification.request.content.userInfo["task_id"] as? String ?? ""
        Task { @MainActor in self.model?.showTask(taskId); completionHandler() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        model.commitPendingSettings()
        if !model.client.isRunning { return .terminateNow }
        model.requestQuit { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

@main
struct LeapKoiApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model: AppModel

    init() {
        let model = AppModel()
        _model = StateObject(wrappedValue: model)
        delegate.model = model
    }

    var body: some Scene {
        launchControlledWorkbench
        MenuBarExtra {
            DataMenuPanel().environmentObject(model).tint(Koi.ink)
        } label: {
            MenuBarIcon().environmentObject(model)
        }
        .menuBarExtraStyle(.window)
    }

    private var launchControlledWorkbench: some Scene {
        if #available(macOS 15, *) {
            return SceneBuilder.buildOptional(SceneBuilder.buildLimitedAvailability(
                workbench.defaultLaunchBehavior(.suppressed).restorationBehavior(.disabled)
            ))
        } else {
            return SceneBuilder.buildOptional(SceneBuilder.buildLimitedAvailability(workbench))
        }
    }

    private var workbench: some Scene {
        Window("跃鲤", id: "main") {
            MainView().environmentObject(model).environmentObject(model.logStore).tint(Koi.ink)
        }
        .defaultSize(width: 1180, height: 780)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("设置…") { delegate.showSettings() }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu("监听") {
                Button("开始监听") { model.start() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(model.isActive || model.isBusy)
                Button(model.paused ? "恢复处理" : "暂停处理") { model.togglePause() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(!model.isActive)
                Button("停止监听") { model.stop() }
                    .disabled(!model.isActive && model.status != "starting")
                Divider()
                Button("清空待处理队列") { model.clearQueue() }
                    .disabled(!model.isActive || model.queueCount == 0)
                Button("查看运行详情") { model.openMainWindow?(); model.showDiagnostics = true }
            }
        }
    }
}

private struct MenuBarIcon: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let icon = KoiMark.menuImage(
            paused: model.paused,
            status: model.status,
            isActive: model.isActive,
            attentionCount: model.stuckCount
        )
        let helpText = model.stuckCount > 0
            ? "跃鲤 · \(model.effectiveRunTitle)（\(model.stuckCount) 条异常）"
            : "跃鲤 · \(model.effectiveRunTitle)"
        Image(nsImage: icon)
            .renderingMode(.template)
            .accessibilityLabel("跃鲤")
            .accessibilityValue(model.effectiveRunTitle)
            .help(helpText)
            .onAppear {
                model.installMainWindowOpener {
                    NSApp.unhide(nil)
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
    }
}

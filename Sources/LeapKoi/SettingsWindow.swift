import AppKit
import SwiftUI

// Own the window itself, so SwiftUI hosts the settings content without managing
// or replacing its title bar. Previews and checks use this same controller.
@MainActor
final class SettingsWindowController: NSWindowController {
    init(model: AppModel, initialPane: SettingsPane = .source) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 780),
            // The content view starts below the title bar. The host paints the
            // paper window background behind the traffic lights so the native
            // close button remains reachable.
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false
        )
        window.title = "设置"
        window.identifier = NSUserInterfaceItemIdentifier("leapkoi.settings")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentViewController = NSHostingController(
            rootView: SettingsView(initialPane: initialPane).environmentObject(model).tint(Koi.ink)
        )
        super.init(window: window)
        window.center()
    }

    required init?(coder: NSCoder) { return nil }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

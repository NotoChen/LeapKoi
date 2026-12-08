import AppKit
import SwiftUI

// Own the window itself, so SwiftUI hosts the settings content without managing
// or replacing its title bar. Previews and checks use this same controller.
@MainActor
final class SettingsWindowController: NSWindowController {
    init(model: AppModel, initialPane: SettingsPane = .source) {
        let visibleHeight = NSScreen.main?.visibleFrame.height ?? 900
        let initialHeight = min(780, max(580, visibleHeight - 48))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: initialHeight),
            // Keep the window resizable so 13-inch displays never clip the footer.
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.minSize = NSSize(width: 760, height: 560)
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

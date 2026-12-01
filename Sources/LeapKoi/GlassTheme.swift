import AppKit
import SwiftUI

// A paper window rather than a glass one: the name and the mark both come from
// ink on rice paper, so the window surface follows that material instead of
// sampling the desktop behind it.
struct GlassWindowBackground: View {
    var body: some View {
        KoiBackground()
            .background(WindowTransparency())
            .allowsHitTesting(false)
    }
}

private struct WindowTransparency: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            configureWindow()
        }
        func configureWindow() {
            window?.isOpaque = true
            window?.backgroundColor = Koi.paperNSColor
            // The paper runs behind the traffic lights instead of leaving a
            // system-grey strip above a light panel or a white strip in dark
            // mode. The content view still starts below the title bar, so the
            // native close button stays fully reachable.
            window?.titlebarAppearsTransparent = true
        }
    }
    func makeNSView(context: Context) -> Probe {
        Probe()
    }
    func updateNSView(_ nsView: Probe, context: Context) {
        nsView.configureWindow()
    }
}

struct NavigationButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        NavigationButtonBody(configuration: configuration)
    }
    private struct NavigationButtonBody: View {
        let configuration: Configuration
        @State private var hovered = false
        var body: some View {
            configuration.label
                .background(
                    configuration.isPressed ? Koi.accentSoft : (hovered ? Koi.wash : .clear),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .onHover { hovered = $0 }
        }
    }
}

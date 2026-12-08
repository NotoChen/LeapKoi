import AppKit
import SwiftUI

// MARK: - Workspace

struct MainView: View {
    @EnvironmentObject var model: AppModel
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            DataWorkbenchHeader(searchFocus: $searchFocused)
            if model.isDemo { DemoStrip() }
            if let message = model.errorMessage {
                ErrorStrip(message: message) { model.errorMessage = nil }
            }
            KoiHairline()
            DataFlowWorkspace()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            KoiHairline()
            WorkbenchStatusBar()
        }
        .background(KoiBackground())
        .background(WindowTitleHider().allowsHitTesting(false))
        .background {
            // Keyboard shortcuts for fast triage: ⌘F search, ↑/↓ navigate list.
            Group {
                Button("") { searchFocused = true }
                    .keyboardShortcut("f", modifiers: .command)
                Button("") { model.selectAdjacentTask(offset: -1) }
                    .keyboardShortcut(.upArrow, modifiers: [])
                Button("") { model.selectAdjacentTask(offset: 1) }
                    .keyboardShortcut(.downArrow, modifiers: [])
            }
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .frame(minWidth: 1020, minHeight: 640)
        .sheet(isPresented: $model.showDiagnostics) {
            DiagnosticsView().environmentObject(model).environmentObject(model.logStore)
        }
    }
}

private struct WindowTitleHider: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.titleVisibility = .hidden
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ nsView: Probe, context: Context) {
        nsView.window?.titleVisibility = .hidden
    }
}

// MARK: - Controls

struct KoiSearchField: View {
    @Binding var text: String
    var externalFocus: FocusState<Bool>.Binding?
    @FocusState private var localFocused: Bool
    @State private var draft = ""
    @State private var debounceTask: Task<Void, Never>?

    private var isFocused: Bool {
        externalFocus?.wrappedValue ?? localFocused
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Koi.ink3)
            TextField("搜索发送人、MR 或分支 (⌘F)", text: $draft)
                .textFieldStyle(.plain)
                .font(Koi.sans(11))
                .foregroundStyle(Koi.ink)
                .focused(externalFocus ?? $localFocused)
                .onExitCommand {
                    draft = ""
                    debounceTask?.cancel()
                    text = ""
                }
            if !draft.isEmpty {
                Button {
                    draft = ""
                    debounceTask?.cancel()
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Koi.ink3)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(Koi.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(isFocused ? Koi.focus : Koi.line, lineWidth: isFocused ? 1 : 0.8))
        .onAppear { draft = text }
        .onChange(of: text) { _, value in
            if value != draft {
                debounceTask?.cancel()
                draft = value
            }
        }
        .onChange(of: draft) { _, value in
            guard value != text else { return }
            debounceTask?.cancel()
            if value.isEmpty {
                text = ""
                return
            }
            debounceTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled, draft == value else { return }
                text = value
            }
        }
    }
}

private struct DemoStrip: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Text("演示模式")
                .font(Koi.mono(8.5, weight: .medium))
                .tracking(0.6)
                .foregroundStyle(Koi.ochre)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Koi.ochreSoft, in: Capsule())
                .overlay(Capsule().strokeBorder(Koi.ochre.opacity(0.22), lineWidth: 0.7))
            Text("这些请求是模拟数据，不会连接真实账号")
                .font(Koi.sans(10))
                .foregroundStyle(Koi.ink2)
            Spacer(minLength: 4)
            Button(model.locked ? "模拟解锁" : "模拟锁屏") { model.toggleDemoLock() }
                .koiButton(compact: true)
            Button("新增请求") { model.addDemoMessage() }
                .koiButton(compact: true)
        }
        .padding(.horizontal, 18)
        .frame(height: 34)
        .background(Koi.paper2)
        .overlay(alignment: .bottom) { KoiHairline() }
    }
}

private struct ErrorStrip: View {
    let message: String
    let close: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Koi.cinnabar)
            Text(message)
                .font(Koi.sans(10))
                .foregroundStyle(Koi.ink2)
                .textSelection(.enabled)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Koi.ink3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭错误提示")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
        .background(Koi.cinnabarSoft.opacity(0.62))
        .overlay(alignment: .bottom) { KoiHairline() }
    }
}

// MARK: - Status

private struct WorkbenchStatusBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Label(model.locked ? "电脑已锁屏" : "电脑已解锁",
                  systemImage: model.locked ? "lock.fill" : "lock.open")
            Text("·")
            Text(model.settings.processWhileLocked ? "锁屏时继续处理" : "锁屏时暂停处理")
            Text("·")
            Text("同时最多 \(model.settings.maxConcurrentMrs) 个 MR")
            Spacer(minLength: 6)
            account("钉钉", model.dingtalkAccount)
            account("GitLab", model.gitlabAccount)
            if model.queueCount > 0 {
                HStack(spacing: 5) {
                    Text("队列 \(model.queueCount)")
                    if model.isActive {
                        Button("清空") { model.clearQueue() }
                            .buttonStyle(.plain)
                            .foregroundStyle(Koi.cinnabar)
                            .help("清空所有尚未开始处理的排队请求")
                    }
                }
            }
            Button("运行详情") { model.showDiagnostics = true }
                .buttonStyle(.plain)
                .foregroundStyle(Koi.ink2)
        }
        .font(Koi.mono(9.5))
        .foregroundStyle(Koi.ink3)
        .lineLimit(1)
        .padding(.horizontal, 16)
        .frame(height: 28)
        .background(Koi.paper2)
        .overlay(alignment: .top) { KoiHairline() }
    }

    private func account(_ title: String, _ account: AccountConnection) -> some View {
        HStack(spacing: 4) {
            Circle().fill(statusColor(account.status.rawValue)).frame(width: 4.5, height: 4.5)
            Text("\(title) \(account.displayName)").lineLimit(1)
        }
        .help(account.explanation)
    }
}

// MARK: - Diagnostics

struct DiagnosticsView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var logStore: LogStore
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("运行详情").font(Koi.display(23, weight: .semibold)).foregroundStyle(Koi.ink)
                    Text("引擎、请求与人名，都记在这里。")
                        .font(Koi.sans(11))
                        .foregroundStyle(Koi.ink3)
                }
                Spacer()
                HStack(spacing: 8) {
                    if !logStore.entries.isEmpty {
                        Button(copied ? "已复制" : "复制全部") {
                            let dump = logStore.entries.map {
                                "[\(flowLogTime($0.date))] [\($0.level)] \($0.mrKey.isEmpty ? "" : "\($0.mrKey) ")\($0.message)"
                            }.joined(separator: "\n")
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(dump, forType: .string)
                            copied = true
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(1.5))
                                copied = false
                            }
                        }
                        .koiButton(compact: true)
                        Button("清空日志") { logStore.clear() }
                            .koiButton(compact: true)
                    }
                    Button("关闭") { dismiss() }
                        .koiButton(compact: true)
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(18)
            KoiHairline()
            if logStore.entries.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(Koi.ink3)
                    Text("还没有运行记录").font(Koi.sans(11)).foregroundStyle(Koi.ink3)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(logStore.entries) { entry in
                            HStack(alignment: .top, spacing: 9) {
                                Text(flowLogTime(entry.date))
                                    .font(Koi.mono(9))
                                    .foregroundStyle(Koi.ink3)
                                    .frame(width: 54, alignment: .leading)
                                Circle().fill(flowLogColor(entry.level)).frame(width: 4.5, height: 4.5)
                                    .padding(.top, 5)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.message)
                                        .font(Koi.sans(10.5))
                                        .foregroundStyle(Koi.ink2)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                    if !entry.mrKey.isEmpty {
                                        Text(entry.mrKey).font(Koi.mono(9)).foregroundStyle(Koi.ink3)
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .padding(18)
                }
            }
        }
        .frame(width: 820, height: 560)
        .background(KoiBackground())
    }
}

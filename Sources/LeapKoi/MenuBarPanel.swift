import AppKit
import SwiftUI

struct DataMenuPanel: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            header
            if let error = model.errorMessage {
                errorBlock(error)
            }
            summary
            list
            actions
            footer
        }
        .padding(15)
        .frame(width: 368)
        .background(Koi.paper)
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(Koi.line, lineWidth: 0.8))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(nsImage: KoiMark.menuImage(
                paused: model.paused,
                status: model.status,
                isActive: model.isActive,
                attentionCount: model.stuckCount
            ))
                .resizable()
                .renderingMode(.template)
                .foregroundStyle(Koi.ink)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 0) {
                Text("跃鲤")
                    .font(Koi.display(15, weight: .semibold))
                    .foregroundStyle(Koi.ink)
                Text(model.tasks.isEmpty ? "暂无请求" : "共 \(model.tasks.count) 条请求")
                    .font(Koi.mono(9))
                    .foregroundStyle(Koi.ink3)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            KoiStatusPill(status: model.effectiveStatusCode,
                          label: model.effectiveRunTitle, compact: true)
            Menu {
                Button("打开面板") { model.openMainWindow?() }
                Button("运行详情") {
                    model.openMainWindow?()
                    model.showDiagnostics = true
                }
                Button("设置…") { model.openSettingsWindow?() }
                if model.isActive && model.queueCount > 0 {
                    Divider()
                    Button("清空待处理队列（\(model.queueCount)）") { model.clearQueue() }
                }
                Divider()
                if model.isActive { Button("停止监听") { model.stop() } }
                Button("退出跃鲤") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "ellipsis")
                    .font(Koi.sans(10, weight: .medium))
                    .foregroundStyle(Koi.ink2)
                    .frame(width: 25, height: 25)
                    .background(Koi.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Koi.line, lineWidth: 0.7))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .tint(Koi.ink2)
            .fixedSize()
            .accessibilityLabel("更多菜单")
        }
    }

    private var summary: some View {
        HStack(spacing: 0) {
            menuMetric("待处理", model.waitingTaskCount, Koi.ink3)
            menuDivider
            menuMetric("处理中", model.activeTaskCount, Koi.accent)
            menuDivider
            menuMetric("今日完成", model.todayPassedCount, Koi.mintStrong)
            menuDivider
            menuMetric("异常", model.stuckCount, Koi.cinnabar)
        }
        .padding(.vertical, 9)
        .background(Koi.paper2, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .strokeBorder(Koi.line, lineWidth: 0.8))
    }

    private var menuDivider: some View {
        Rectangle().fill(Koi.line).frame(width: 1, height: 22)
    }

    private func menuMetric(_ title: String, _ count: Int, _ color: Color) -> some View {
        VStack(spacing: 2) {
            Text("\(count)")
                .font(Koi.mono(14, weight: .medium))
                .foregroundStyle(count == 0 ? Koi.ink3.opacity(0.72) : Koi.ink)
            HStack(spacing: 3) {
                Circle().fill(color.opacity(count == 0 ? 0.5 : 0.95)).frame(width: 4, height: 4)
                Text(title).font(Koi.sans(9.5)).foregroundStyle(Koi.ink3)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var list: some View {
        let items = model.menuTasks
        return VStack(spacing: 0) {
            if items.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray")
                        .font(.system(size: 17, weight: .light))
                        .foregroundStyle(Koi.ink3)
                    Text("暂无请求")
                        .font(Koi.sans(10))
                        .foregroundStyle(Koi.ink3)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
            } else {
                ForEach(items) { task in
                    Button { open(task) } label: {
                        MenuRequestRow(task: task, gitlabHost: model.settings.gitlabHost)
                    }
                    .buttonStyle(.plain)
                    if task.id != items.last?.id { KoiHairline() }
                }
            }
        }
        .background(Koi.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .strokeBorder(Koi.line, lineWidth: 0.8))
    }

    private func open(_ task: ApprovalTask) {
        model.showTask(task.id)
    }

    private func errorBlock(_ error: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 9))
                .foregroundStyle(Koi.cinnabar)
            Text(error)
                .font(Koi.sans(9.5))
                .foregroundStyle(Koi.ink2)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(Koi.cinnabarSoft.opacity(0.62), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var actions: some View {
        HStack(spacing: 7) {
            if model.isActive {
                Button { model.togglePause() } label: {
                    Label(model.paused ? "恢复" : "暂停",
                          systemImage: model.paused ? "play.fill" : "pause.fill")
                }
                .koiButton(compact: true)
            } else {
                Button { model.start() } label: {
                    Label("开始监听", systemImage: "play.fill")
                }
                .koiButton(prominent: true, compact: true)
                .disabled(model.isBusy)
            }
            Spacer()
            Button { model.openMainWindow?() } label: {
                Text("打开面板")
            }
            .koiButton(prominent: model.isActive, compact: true)
        }
    }

    private var footer: some View {
        HStack {
            HStack(spacing: 4) {
                Image(systemName: model.settings.processWhileLocked ? "lock.open" : "lock")
                    .font(.system(size: 8, weight: .medium))
                Text(model.settings.processWhileLocked ? "锁屏时继续处理" : "锁屏时暂停处理")
            }
            .font(Koi.mono(9))
            .foregroundStyle(Koi.ink3)
            Spacer()
            Button("设置") { model.openSettingsWindow?() }
                .font(Koi.sans(9.5))
                .buttonStyle(.plain)
                .foregroundStyle(Koi.ink3)
        }
    }
}

private struct MenuRequestRow: View {
    let task: ApprovalTask
    var gitlabHost: String = ""
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 9) {
            SenderAvatar(name: task.sender, url: task.senderAvatarURL,
                         size: 26, gitlabHost: gitlabHost, circular: true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(task.sender)
                        .font(Koi.sans(11, weight: .medium))
                        .foregroundStyle(Koi.ink)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    FlowDots(phase: task.phase,
                             failed: task.needsAttention ? task.failureIndex : nil,
                             skipped: task.isSkipped)
                    Text(task.flowStatusText)
                        .font(Koi.sans(9.5, weight: .medium))
                        .foregroundStyle(flowTaskTint(task))
                        .lineLimit(1)
                }
                Text(flowTaskTitle(task))
                    .font(Koi.sans(10))
                    .foregroundStyle(Koi.ink2)
                    .lineLimit(1)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(Koi.ink3)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(hovered ? Koi.wash : .clear)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
}

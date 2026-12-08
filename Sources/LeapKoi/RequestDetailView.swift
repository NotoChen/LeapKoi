import AppKit
import SwiftUI

struct RequestDetailView: View {
    let task: ApprovalTask
    @EnvironmentObject private var model: AppModel
    @State private var expandMessage = false
    @State private var copiedError = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                message
                flowPanel
                if task.hasErrors || !task.error.isEmpty || task.status == "stopped" {
                    errorNote
                } else if task.status == "discarded" {
                    skippedNote
                }
                mrSection
                if task.isPassed && !task.summary.isEmpty {
                    Text(task.summary)
                        .font(Koi.sans(10))
                        .foregroundStyle(Koi.ink3)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // Isolated child view subscribes to LogStore so incoming logs
                // never re-render the header, steps, or MR rows above.
                TaskLogsSection(taskId: task.id)
            }
            .padding(22)
        }
        .background(Koi.surface)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            SenderAvatar(name: task.sender, url: task.senderAvatarURL,
                         size: 48, gitlabHost: model.settings.gitlabHost, circular: true)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(task.sender)
                        .font(Koi.display(21, weight: .semibold))
                        .foregroundStyle(Koi.ink)
                        .lineLimit(1)
                    Text("的审批请求")
                        .font(Koi.sans(11.5))
                        .foregroundStyle(Koi.ink3)
                }
                HStack(spacing: 6) {
                    Text(flowDateText(task.receivedAt))
                    Text("·")
                    Text(task.conversationTitle.isEmpty ? "钉钉消息" : task.conversationTitle)
                        .lineLimit(1)
                    if task.quoted {
                        Text("·")
                        Image(systemName: "quote.opening").font(.system(size: 8))
                        Text("引用")
                    }
                    if task.elapsed > 0 {
                        Text("·")
                        Text("耗时 \(flowDuration(task.elapsed))")
                    }
                }
                .font(Koi.mono(9.5))
                .foregroundStyle(Koi.ink3)
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                if task.canRetry {
                    Button {
                        model.retryTask(task.id)
                    } label: {
                        Label("重试失败 MR", systemImage: "arrow.clockwise")
                    }
                    .koiButton(compact: true)
                    .disabled(!model.isActive || model.isBusy)
                    .help(model.isActive ? "重新执行尚未完成的 MR" : "开始监听后可重试")
                }
                if task.canResendReceived {
                    Button {
                        model.resendReceived(task.id)
                    } label: {
                        Label("补发收到", systemImage: "checkmark.bubble")
                    }
                    .koiButton(compact: true)
                    .disabled(!model.isActive || model.isBusy)
                    .help("手动给原钉钉消息补发「收到」表态")
                }
                KoiStatusPill(status: task.needsAttention ? "failed" : task.status,
                              label: task.flowStatusText)
                if task.received { ReceiptBadge() }
            }
        }
    }

    @ViewBuilder private var message: some View {
        if !task.content.isEmpty {
            let isLong = task.content.count > 160 || task.content.filter({ $0 == "\n" }).count >= 3
            HStack(alignment: .top, spacing: 10) {
                Rectangle().fill(Koi.lineStrong).frame(width: 2)
                VStack(alignment: .leading, spacing: 6) {
                    Text(task.content)
                        .font(Koi.sans(11.5))
                        .foregroundStyle(Koi.ink2)
                        .lineLimit(expandMessage ? nil : 4)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Text("钉钉消息").font(Koi.mono(9))
                        if task.received {
                            Text("已回执").font(Koi.mono(9)).foregroundStyle(Koi.ink2)
                        }
                        if isLong {
                            Button(expandMessage ? "收起" : "展开全文") {
                                expandMessage.toggle()
                            }
                            .font(Koi.sans(9.5, weight: .medium))
                            .buttonStyle(.plain)
                            .foregroundStyle(Koi.accentStrong)
                        }
                        Spacer(minLength: 2)
                        Text(task.mrCountText)
                            .font(Koi.mono(9))
                    }
                    .foregroundStyle(Koi.ink3)
                }
            }
            .padding(12)
            .background(Koi.wash, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private var flowPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("处理流程")
                    .font(Koi.mono(9.5, weight: .medium))
                    .tracking(0.7)
                    .foregroundStyle(Koi.ink3)
                Spacer(minLength: 8)
                Text(flowSummary(task))
                    .font(Koi.mono(9.5))
                    .foregroundStyle(task.needsAttention ? Koi.cinnabar
                                     : (task.isPassed ? Koi.mintStrong : Koi.ink3))
                    .lineLimit(1)
            }
            RequestFlowSteps(task: task)
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 11)
        .background(Koi.paper2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Koi.line, lineWidth: 0.8))
    }

    private var errorNote: some View {
        let errorText = task.error.isEmpty ? task.summary : task.error
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Koi.cinnabar)
            VStack(alignment: .leading, spacing: 3) {
                Text(task.flowStatusText)
                    .font(Koi.sans(11, weight: .semibold))
                    .foregroundStyle(Koi.cinnabar)
                Text(errorText)
                    .font(Koi.sans(10))
                    .foregroundStyle(Koi.ink2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(copiedError ? "已复制" : "复制报错") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(errorText, forType: .string)
                copiedError = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    copiedError = false
                }
            }
            .koiButton(compact: true)
        }
        .padding(11)
        .background(Koi.cinnabarSoft.opacity(0.7), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var skippedNote: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.uturn.forward")
                .font(.system(size: 11))
                .foregroundStyle(Koi.ochre)
            Text(task.summary.isEmpty ? "这条消息已跳过，没有执行审批。" : task.summary)
                .font(Koi.sans(10))
                .foregroundStyle(Koi.ink2)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(11)
        .background(Koi.ochreSoft.opacity(0.7), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var mrSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("MR 明细").font(Koi.display(15, weight: .semibold))
                Text("\(task.mrCount)")
                    .font(Koi.mono(9.5, weight: .medium))
                    .foregroundStyle(Koi.ink3)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Koi.wash, in: Capsule())
                Spacer()
                Text("审批人、合并人来自 GitLab")
                    .font(Koi.mono(9))
                    .foregroundStyle(Koi.ink3)
            }
            .padding(.bottom, 3)

            if task.mrs.isEmpty {
                if task.resolvedMRSummaries.isEmpty {
                    Text("这条消息里没有解析出 MR")
                        .font(Koi.sans(11))
                        .foregroundStyle(Koi.ink3)
                        .padding(.vertical, 12)
                } else {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(task.resolvedMRSummaries, id: \.self) { summary in
                            Text(summary)
                                .font(Koi.mono(10))
                                .foregroundStyle(Koi.ink2)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 12)
                }
            } else {
                ForEach(task.mrs) { mr in
                    MRFlowRow(
                        mr: mr,
                        isDemo: model.isDemo,
                        gitlabHost: model.settings.gitlabHost,
                        canRetry: model.isActive && !model.isBusy && mr.status == "failed" && !mr.url.isEmpty,
                        onRetry: { model.retryTask(task.id, mrKey: mr.key) }
                    )
                }
            }
        }
    }
}

private struct TaskLogsSection: View {
    let taskId: String
    @EnvironmentObject private var logStore: LogStore
    @State private var showLogs = false

    var body: some View {
        DisclosureGroup(isExpanded: $showLogs) {
            let entries = logStore.entries(for: taskId)
            if entries.isEmpty {
                Text("这条请求还没有运行详情")
                    .font(Koi.sans(10))
                    .foregroundStyle(Koi.ink3)
                    .padding(.top, 8)
            } else {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(entries) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            Text(flowLogTime(entry.date))
                                .font(Koi.mono(9))
                                .foregroundStyle(Koi.ink3)
                                .frame(width: 54, alignment: .leading)
                            Circle().fill(flowLogColor(entry.level)).frame(width: 4.5, height: 4.5)
                                .padding(.top, 5)
                            Text(entry.message)
                                .font(Koi.sans(10))
                                .foregroundStyle(Koi.ink2)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.top, 8)
            }
        } label: {
            let count = logStore.entries(for: taskId).count
            HStack(spacing: 7) {
                Text("运行详情").font(Koi.sans(11, weight: .medium)).foregroundStyle(Koi.ink2)
                Text("\(count)").font(Koi.mono(9.5)).foregroundStyle(Koi.ink3)
                Spacer()
            }
        }
        .tint(Koi.accent)
        .padding(.vertical, 6)
        .overlay(alignment: .top) { KoiHairline() }
    }
}

private struct RequestFlowSteps: View {
    let task: ApprovalTask

    private var total: Int { task.mrs.count }
    private var checked: Int {
        task.mrs.filter { $0.status == "completed" || $0.phase > 0 }.count
    }
    private var approved: Int {
        max(task.approvedCount, task.mrs.filter { $0.phase >= 2 }.count)
    }
    private var merged: Int {
        max(task.mergedCount, task.mrs.filter { $0.phase >= 3 }.count)
    }

    private struct Step {
        let title: String
        let value: Int
        let state: StepState
    }

    private var steps: [Step] {
        let failure = task.failureIndex
        func state(_ index: Int, value: Int) -> StepState {
            if task.isSkipped { return .waiting }
            if failure == index { return .failed }
            if task.isPassed { return .done }
            if total > 0 && value >= total { return .done }
            if task.running && (task.phase == index || (task.phase < 0 && index == 0)) { return .active }
            if task.needsAttention && value > 0 { return .partial }
            return .waiting
        }
        return [
            Step(title: "检查", value: checked, state: state(0, value: checked)),
            Step(title: "审批", value: approved, state: state(1, value: approved)),
            Step(title: "合并", value: merged, state: state(2, value: merged)),
        ]
    }

    private enum StepState: Equatable {
        case waiting, active, partial, done, failed
    }

    var body: some View {
        HStack(spacing: 18) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(stepColor(step.state, index: index))
                            .frame(width: 5, height: 5)
                        Text(step.title)
                            .font(Koi.sans(10.5, weight: .medium))
                            .foregroundStyle(step.state == .failed ? Koi.cinnabar : Koi.ink2)
                        Spacer(minLength: 4)
                        Text(detail(step))
                            .font(Koi.mono(9))
                            .foregroundStyle(step.state == .failed ? Koi.cinnabar : Koi.ink3)
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Koi.wash)
                            Capsule()
                                .fill(stepColor(step.state, index: index))
                                .frame(width: geo.size.width * fraction(step),
                                       alignment: .leading)
                        }
                    }
                    .frame(height: 3.5)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func detail(_ step: Step) -> String {
        total == 0 ? "—" : "\(min(step.value, total)) / \(total)"
    }

    private func fraction(_ step: Step) -> CGFloat {
        if step.state == .done { return 1 }
        guard total > 0 else { return step.state == .failed ? 0.25 : 0 }
        let ratio = min(1, CGFloat(max(0, step.value)) / CGFloat(total))
        // Keep failed steps visually perceptible even when 0 MRs passed that gate.
        if step.state == .failed { return max(0.18, ratio) }
        return ratio
    }

    private func stepColor(_ state: StepState, index: Int) -> Color {
        switch state {
        case .done: return Koi.mint
        case .partial: return Koi.ochre
        case .active:
            switch index {
            case 0: return Koi.accent
            case 1: return Koi.ochre
            default: return Koi.accent
            }
        case .failed: return Koi.cinnabar
        case .waiting: return Koi.lineStrong
        }
    }
}

private struct MRFlowRow: View {
    let mr: MRItem
    let isDemo: Bool
    let gitlabHost: String
    let canRetry: Bool
    let onRetry: () -> Void
    @Environment(\.openURL) private var openURL

    private var tint: Color {
        if mr.status == "failed" { return Koi.cinnabar }
        if mr.status == "completed" { return Koi.mintStrong }
        if mr.status == "waiting" { return Koi.ink3 }
        return Koi.accentStrong
    }

    private var metaParts: [String] {
        var parts: [String] = []
        if !mr.changesCount.isEmpty { parts.append("变更 \(mr.changesCount)") }
        if let commits = mr.commitCount { parts.append("提交 \(commits)") }
        if !mr.author.isEmpty { parts.append("作者 \(mr.author)") }
        if !mr.actor.isEmpty { parts.append("审批账号 \(mr.actor)") }
        return parts
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Text(mr.key)
                    .font(Koi.mono(10.5, weight: .medium))
                    .foregroundStyle(mr.status == "failed" ? Koi.cinnabar : Koi.ink2)
                    .textSelection(.enabled)
                if !isDemo, let url = mr.safeOpenURL(gitlabHost: gitlabHost) {
                    Button { openURL(url) } label: {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Koi.ink3)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("在 GitLab 打开 \(mr.key)")
                    .help("在 GitLab 打开")
                }
                Spacer(minLength: 2)
                if canRetry {
                    Button("重试") { onRetry() }
                        .koiButton(compact: true)
                }
                FlowDots(phase: mr.phase,
                         failed: mr.status == "failed" && mr.phase >= 0 ? mr.phase : nil)
                Text(mr.flowStatusText)
                    .font(Koi.sans(9.5, weight: .medium))
                    .foregroundStyle(tint)
                if mr.elapsed > 0 {
                    Text("·").foregroundStyle(Koi.ink3)
                    Text(flowDuration(mr.elapsed))
                        .font(Koi.mono(9))
                        .foregroundStyle(Koi.ink3)
                }
            }

            Text(mr.title.isEmpty ? "（GitLab 尚未返回标题）" : mr.title)
                .font(Koi.sans(13, weight: .medium))
                .foregroundStyle(Koi.ink)
                .lineLimit(2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if !mr.sourceBranch.isEmpty || !mr.targetBranch.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.branch").font(.system(size: 8))
                    Text(mr.sourceBranch.isEmpty ? "?" : mr.sourceBranch).lineLimit(1)
                    Image(systemName: "arrow.right").font(.system(size: 7))
                    Text(mr.targetBranch.isEmpty ? "?" : mr.targetBranch).lineLimit(1)
                }
                .font(Koi.mono(9))
                .foregroundStyle(Koi.ink3)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Koi.wash, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }

            if !metaParts.isEmpty {
                Text(metaParts.joined(separator: " · "))
                    .font(Koi.mono(9))
                    .foregroundStyle(Koi.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 3) {
                if mr.approvalsKnown || mr.status == "completed" || !mr.approvers.isEmpty {
                    Label(mr.approvalSummary, systemImage: "person.2")
                }
                if mr.status == "completed" || !mr.mergedBy.isEmpty || mr.mergeOwnerKnown || mr.ownedMerge {
                    Label(mr.mergeSummary, systemImage: "arrow.triangle.merge")
                }
            }
            .font(Koi.sans(10))
            .foregroundStyle(Koi.ink2)
            .fixedSize(horizontal: false, vertical: true)

            if !mr.error.isEmpty {
                Text(mr.error)
                    .font(Koi.sans(10))
                    .foregroundStyle(Koi.cinnabar)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 12)
        .overlay(alignment: .top) { KoiHairline() }
    }
}

private struct ReceiptBadge: View {
    var body: some View {
        Text("已回执")
            .font(Koi.mono(9, weight: .medium))
            .foregroundStyle(Koi.ink2)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Koi.wash,
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(Koi.line, lineWidth: 0.7))
            .accessibilityLabel("已在钉钉回执")
    }
}

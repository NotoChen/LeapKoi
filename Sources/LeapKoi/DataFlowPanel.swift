import AppKit
import SwiftUI

// MARK: - Workspace

struct DataFlowWorkspace: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if model.tasks.isEmpty {
            DataEmptyWorkspace()
        } else {
            VStack(spacing: 0) {
                FlowSummaryStrip(tasks: model.visibleTasks)
                KoiHairline()
                HStack(spacing: 0) {
                    RequestListView()
                        .frame(width: 372)
                    Rectangle().fill(Koi.line).frame(width: 1)
                    detail
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let task = model.selectedTask,
           model.visibleTaskIDs.contains(task.id) {
            RequestDetailView(task: task)
                .id(task.id)
        } else {
            DataNoSelectionView()
        }
    }
}

// MARK: - Header

struct DataWorkbenchHeader: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 13) {
            brand
            runState
            Spacer(minLength: 4)
            if !model.tasks.isEmpty || !model.search.isEmpty {
                KoiSearchField(text: $model.search)
                    .frame(width: 190)
            }
            actions
        }
        .padding(.horizontal, 18)
        .frame(height: 62)
        .background(KoiPaperTone(color: Koi.paper2))
        .overlay(alignment: .bottom) { KoiHairline() }
    }

    private var brand: some View {
        HStack(spacing: 8) {
            Image(nsImage: KoiMark.menuImage(paused: model.paused, status: model.status))
                .resizable()
                .renderingMode(.template)
                .foregroundStyle(Koi.ink)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 0) {
                Text("跃鲤").font(Koi.display(16, weight: .semibold))
                Text("LEAPKOI").font(Koi.mono(7, weight: .medium)).tracking(1.7)
                    .foregroundStyle(Koi.ink3)
            }
        }
        .fixedSize()
    }

    private var runState: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(statusColor(model.status))
                .frame(width: 6, height: 6)
                .overlay(Circle().strokeBorder(Koi.paper2, lineWidth: 1))
            VStack(alignment: .leading, spacing: 1) {
                Text(flowRunTitle(model))
                    .font(Koi.sans(10, weight: .medium))
                    .foregroundStyle(Koi.ink)
                Text(summary)
                    .font(Koi.mono(8.5))
                    .foregroundStyle(Koi.ink3)
                    .lineLimit(1)
            }
        }
        .fixedSize()
    }

    private var summary: String { flowRunSummary(model.tasks) }

    private var actions: some View {
        HStack(spacing: 6) {
            if model.isActive {
                Button { model.togglePause() } label: {
                    Label(model.paused ? "恢复" : "暂停",
                          systemImage: model.paused ? "play.fill" : "pause.fill")
                }
                .koiButton(compact: true)
            } else if !model.tasks.isEmpty {
                // The empty workspace already presents the primary start action.
                Button { model.start() } label: {
                    Label("开始监听", systemImage: "play.fill")
                }
                .koiButton(prominent: true, compact: true)
                .disabled(model.isBusy)
            }

            Button { model.openSettingsWindow?() } label: {
                Image(systemName: "gearshape")
            }
            .koiIconButton()

            Menu {
                Button("运行详情") { model.showDiagnostics = true }
                Button("设置…") { model.openSettingsWindow?() }
                Divider()
                Button("清除已结束的记录") { model.clearFinished() }
                    .disabled(!model.tasks.contains { !$0.isSwimming })
                if model.isActive {
                    Button("停止监听") { model.stop() }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(Koi.sans(11, weight: .medium))
                    .foregroundStyle(Koi.ink2)
                    .frame(width: 28, height: 28)
                    .background(Koi.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Koi.line, lineWidth: 0.8))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }
}

@MainActor private func flowRunTitle(_ model: AppModel) -> String {
    if !model.isActive { return statusTitle(model.status) }
    if model.paused { return "已暂停" }
    if model.locked { return "等待解锁" }
    return "正在监听"
}

// MARK: - Flow summary

private enum FlowStage: String, CaseIterable, Identifiable, Hashable {
    case waiting, checking, approving, merging, completed, attention, skipped

    var id: String { rawValue }

    var title: String {
        switch self {
        case .waiting: "待处理"
        case .checking: "检查中"
        case .approving: "审批中"
        case .merging: "合并中"
        case .completed: "已完成"
        case .attention: "异常"
        case .skipped: "已跳过"
        }
    }

    var color: Color {
        switch self {
        case .waiting: Koi.ink3
        case .checking: Koi.accent
        case .approving: Koi.ochre
        // Green is reserved for completed work. A merge in flight is still an
        // active stage, so it uses the same accent as checking.
        case .merging: Koi.accent
        case .completed: Koi.mintStrong
        case .attention: Koi.cinnabar
        case .skipped: Koi.ink3.opacity(0.55)
        }
    }

    static func of(_ task: ApprovalTask) -> FlowStage {
        if task.isSkipped { return .skipped }
        if task.needsAttention { return .attention }
        if task.isPassed { return .completed }
        if task.waiting { return .waiting }
        guard task.running else { return .waiting }
        if task.mrs.isEmpty { return .checking }
        switch task.phase {
        case 1: return .approving
        case 2...: return .merging
        default: return .checking
        }
    }
}

private struct FlowSummaryStrip: View {
    let tasks: [ApprovalTask]

    private var counts: [FlowStage: Int] {
        var result: [FlowStage: Int] = [:]
        for task in tasks { result[FlowStage.of(task), default: 0] += 1 }
        return result
    }

    private var stages: [FlowStage] {
        FlowStage.allCases.filter { $0 != .skipped || (counts[.skipped] ?? 0) > 0 }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text("\(tasks.count)")
                    .font(Koi.mono(18, weight: .semibold))
                    .foregroundStyle(Koi.ink)
                Text("条请求")
                    .font(Koi.sans(9))
                    .foregroundStyle(Koi.ink3)
            }
            .frame(width: 92, alignment: .leading)

            Rectangle().fill(Koi.line).frame(width: 1, height: 22)

            ForEach(stages) { stage in
                metric(stage)
                if stage != stages.last {
                    Spacer(minLength: 10)
                }
            }
            Spacer(minLength: 8)
            Text("按筛选统计")
                .font(Koi.mono(8))
                .foregroundStyle(Koi.ink3)
        }
        .padding(.horizontal, 18)
        .frame(height: 58)
        .background(KoiPaperTone(color: Koi.paper2))
    }

    private func metric(_ stage: FlowStage) -> some View {
        let count = counts[stage] ?? 0
        return VStack(alignment: .leading, spacing: 1) {
            Text("\(count)")
                .font(Koi.mono(13, weight: .medium))
                .foregroundStyle(count == 0 ? Koi.ink3.opacity(0.55) : Koi.ink)
            HStack(spacing: 4) {
                Circle().fill(stage.color.opacity(count == 0 ? 0.4 : 0.9))
                    .frame(width: 4, height: 4)
                Text(stage.title)
                    .font(Koi.sans(8.5))
                    .foregroundStyle(Koi.ink3)
            }
        }
        .fixedSize()
        .padding(.leading, 18)
    }
}

// MARK: - Request list

private struct RequestListView: View {
    @EnvironmentObject private var model: AppModel

    private var lanes: [TaskLane] {
        switch model.filter {
        case .all: [.stuck, .waiting, .running, .passed, .skipped]
        case .swimming: [.waiting, .running]
        case .stuck: [.stuck]
        case .completed: [.stuck, .passed, .skipped]
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Text("请求")
                    .font(Koi.display(14, weight: .semibold))
                Text("\(model.visibleTasks.count)")
                    .font(Koi.mono(8))
                    .foregroundStyle(Koi.ink3)
                Spacer(minLength: 4)
                filterTabs
            }
            .padding(.horizontal, 12)
            .frame(height: 44)
            KoiHairline()

            if model.visibleTasks.isEmpty {
                emptyList
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(lanes) { lane in
                            let tasks = model.visibleTasksByLane[lane] ?? []
                            if !tasks.isEmpty {
                                laneHeader(lane, count: tasks.count)
                                ForEach(tasks) { task in
                                    Button { model.selectedTaskId = task.id } label: {
                                        RequestListRow(task: task,
                                                       selected: task.id == model.selectedTaskId,
                                                       gitlabHost: model.settings.gitlabHost)
                                    }
                                    .buttonStyle(.plain)
                                    .padding(.horizontal, 6)
                                }
                            }
                        }
                    }
                    .padding(.bottom, 12)
                }
            }
        }
        .background(KoiPaperTone(color: Koi.paper2))
    }

    private var filterTabs: some View {
        HStack(spacing: 2) {
            ForEach(TaskFilter.allCases) { item in
                let selected = model.filter == item
                Button { model.filter = item } label: {
                    Text(item.shortTitle)
                        .font(Koi.sans(8.5, weight: .medium))
                        .foregroundStyle(selected ? Koi.accentStrong : Koi.ink3)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(selected ? Koi.accentSoft : .clear,
                                    in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(selected ? Koi.accent.opacity(0.22) : .clear, lineWidth: 0.7))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var emptyList: some View {
        VStack(spacing: 9) {
            Image(systemName: "tray")
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(Koi.ink3)
            Text(model.search.isEmpty ? "这一栏还没有请求" : "没有找到匹配的请求")
                .font(Koi.sans(10))
                .foregroundStyle(Koi.ink3)
            if model.filter != .all || !model.search.isEmpty {
                Button("清除筛选") {
                    model.filter = .all
                    model.search = ""
                }
                .koiButton(compact: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func laneHeader(_ lane: TaskLane, count: Int) -> some View {
        HStack(spacing: 7) {
            Text(lane.title)
                .font(Koi.mono(8.5, weight: .medium))
                .tracking(0.7)
                .foregroundStyle(laneColor(lane))
            Text("\(count)")
                .font(Koi.mono(8.5))
                .foregroundStyle(Koi.ink3)
            Rectangle().fill(Koi.line).frame(height: 1)
        }
        .padding(.horizontal, 12)
        .padding(.top, 13)
        .padding(.bottom, 5)
    }

    private func laneColor(_ lane: TaskLane) -> Color {
        switch lane {
        case .stuck: Koi.cinnabar
        case .waiting: Koi.ink3
        case .running: Koi.accentStrong
        case .passed: Koi.mintStrong
        case .skipped: Koi.ink3
        }
    }
}

private struct RequestListRow: View {
    let task: ApprovalTask
    let selected: Bool
    var gitlabHost: String = ""
    @State private var hovered = false

    private var status: Color {
        if task.needsAttention { return Koi.cinnabar }
        if task.isPassed { return Koi.mintStrong }
        if task.running { return Koi.accentStrong }
        return Koi.ink3
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            SenderAvatar(name: task.sender, url: task.senderAvatarURL,
                         size: 28, gitlabHost: gitlabHost, circular: true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(task.sender)
                        .font(Koi.sans(11, weight: .medium))
                        .foregroundStyle(Koi.ink)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text(flowDateText(task.receivedAt))
                        .font(Koi.mono(8))
                        .foregroundStyle(Koi.ink3)
                }
                Text(flowTaskTitle(task))
                    .font(Koi.sans(10))
                    .foregroundStyle(Koi.ink2)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    FlowDots(phase: task.phase,
                             failed: task.needsAttention ? task.failureIndex : nil,
                             skipped: task.isSkipped)
                    Text(task.flowStatusText)
                        .font(Koi.sans(8.5, weight: .medium))
                        .foregroundStyle(status)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text(task.mrCountText)
                        .font(Koi.mono(8))
                        .foregroundStyle(Koi.ink3)
                }
                .padding(.top, 1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(selected ? Koi.wash : (hovered ? Koi.wash.opacity(0.55) : .clear),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(alignment: .leading) {
            if selected {
                Capsule().fill(Koi.accent)
                    .frame(width: 2.5)
                    .padding(.vertical, 8)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { hovered = $0 }
    }
}

// MARK: - Status dots

struct FlowDots: View {
    let phase: Int
    var failed: Int?
    var skipped = false

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(color(index))
                    .frame(width: 4, height: 4)
                if index < 2 {
                    Rectangle()
                        .fill(Koi.line)
                        .frame(width: 7, height: 1)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("检查、审批、合并进度")
        .help("检查 · 审批 · 合并")
    }

    private func color(_ index: Int) -> Color {
        if skipped { return Koi.lineStrong.opacity(0.6) }
        if let failed, failed == index { return Koi.cinnabar }
        if index < phase { return Koi.mint }
        if index == phase { return stepTint(index) }
        return Koi.lineStrong.opacity(0.55)
    }

    private func stepTint(_ index: Int) -> Color {
        switch index {
        case 0: Koi.accent
        case 1: Koi.ochre
        default: Koi.accent
        }
    }
}

// MARK: - Detail

private struct RequestDetailView: View {
    let task: ApprovalTask
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var logStore: LogStore
    @State private var showLogs = false

    private var entries: [ActivityLog] {
        logStore.entries(for: task.id)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                message
                flowPanel
                if task.hasErrors || !task.error.isEmpty {
                    errorNote
                } else if task.status == "discarded" {
                    skippedNote
                }
                mrSection
                if task.isPassed && !task.summary.isEmpty {
                    Text(task.summary)
                        .font(Koi.sans(9))
                        .foregroundStyle(Koi.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                logsSection
            }
            .padding(22)
        }
        .background(KoiPaperTone(color: Koi.surface))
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
                        .font(Koi.sans(11))
                        .foregroundStyle(Koi.ink3)
                }
                HStack(spacing: 6) {
                    Text(flowDateText(task.receivedAt))
                    Text("·")
                    Text(task.conversationTitle.isEmpty ? "钉钉消息" : task.conversationTitle)
                        .lineLimit(1)
                    if task.quoted {
                        Text("·")
                        Image(systemName: "quote.opening").font(.system(size: 7))
                        Text("引用")
                    }
                    if task.elapsed > 0 {
                        Text("·")
                        Text("耗时 \(flowDuration(task.elapsed))")
                    }
                }
                .font(Koi.mono(8))
                .foregroundStyle(Koi.ink3)
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                KoiStatusPill(status: task.needsAttention ? "failed" : task.status,
                              label: task.flowStatusText)
                if task.received { ReceiptBadge() }
            }
        }
    }

    @ViewBuilder private var message: some View {
        if !task.content.isEmpty {
            HStack(alignment: .top, spacing: 10) {
                Rectangle().fill(Koi.lineStrong).frame(width: 2)
                VStack(alignment: .leading, spacing: 6) {
                    Text(task.content)
                        .font(Koi.sans(11))
                        .foregroundStyle(Koi.ink2)
                        .lineLimit(4)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Text("钉钉消息").font(Koi.mono(8))
                        if task.received {
                            Text("已回执").font(Koi.mono(8)).foregroundStyle(Koi.ink2)
                        }
                        Spacer(minLength: 2)
                        Text(task.mrCountText)
                            .font(Koi.mono(8))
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
                    .font(Koi.mono(8, weight: .medium))
                    .tracking(0.7)
                    .foregroundStyle(Koi.ink3)
                Spacer(minLength: 8)
                Text(flowSummary(task))
                    .font(Koi.mono(8))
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
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(Koi.cinnabar)
            VStack(alignment: .leading, spacing: 3) {
                Text(task.flowStatusText)
                    .font(Koi.sans(10, weight: .semibold))
                    .foregroundStyle(Koi.cinnabar)
                Text(task.error.isEmpty ? task.summary : task.error)
                    .font(Koi.sans(9))
                    .foregroundStyle(Koi.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(11)
        .background(Koi.cinnabarSoft.opacity(0.7), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var skippedNote: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.uturn.forward")
                .font(.system(size: 10))
                .foregroundStyle(Koi.ochre)
            Text(task.summary.isEmpty ? "这条消息已跳过，没有执行审批。" : task.summary)
                .font(Koi.sans(9))
                .foregroundStyle(Koi.ink2)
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
                    .font(Koi.mono(8.5, weight: .medium))
                    .foregroundStyle(Koi.ink3)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Koi.wash, in: Capsule())
                Spacer()
                Text("审批人、合并人来自 GitLab")
                    .font(Koi.mono(8))
                    .foregroundStyle(Koi.ink3)
            }
            .padding(.bottom, 3)

            if task.mrs.isEmpty {
                if task.resolvedMRSummaries.isEmpty {
                    Text("这条消息里没有解析出 MR")
                        .font(Koi.sans(10))
                        .foregroundStyle(Koi.ink3)
                        .padding(.vertical, 12)
                } else {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(task.resolvedMRSummaries, id: \.self) { summary in
                            Text(summary)
                                .font(Koi.mono(9))
                                .foregroundStyle(Koi.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 12)
                }
            } else {
                ForEach(task.mrs) { mr in
                    MRFlowRow(mr: mr, isDemo: model.isDemo)
                }
            }
        }
    }

    private var logsSection: some View {
        DisclosureGroup(isExpanded: $showLogs) {
            if entries.isEmpty {
                Text("这条请求还没有运行详情")
                    .font(Koi.sans(9))
                    .foregroundStyle(Koi.ink3)
                    .padding(.top, 8)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(entries) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            Text(flowLogTime(entry.date))
                                .font(Koi.mono(8))
                                .foregroundStyle(Koi.ink3)
                                .frame(width: 48, alignment: .leading)
                            Circle().fill(flowLogColor(entry.level)).frame(width: 4, height: 4)
                                .padding(.top, 4)
                            Text(entry.message)
                                .font(Koi.sans(9))
                                .foregroundStyle(Koi.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.top, 8)
            }
        } label: {
            HStack(spacing: 7) {
                Text("运行详情").font(Koi.sans(10, weight: .medium)).foregroundStyle(Koi.ink2)
                Text("\(entries.count)").font(Koi.mono(8)).foregroundStyle(Koi.ink3)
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
        func state(_ index: Int) -> StepState {
            if task.isSkipped { return .waiting }
            if failure == index { return .failed }
            if task.isPassed || task.phase > index { return .done }
            if task.running && (task.phase == index || (task.phase < 0 && index == 0)) { return .active }
            return .waiting
        }
        return [
            Step(title: "检查", value: checked, state: state(0)),
            Step(title: "审批", value: approved, state: state(1)),
            Step(title: "合并", value: merged, state: state(2)),
        ]
    }

    private enum StepState: Equatable {
        case waiting, active, done, failed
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
                            .font(Koi.sans(9.5, weight: .medium))
                            .foregroundStyle(step.state == .failed ? Koi.cinnabar : Koi.ink2)
                        Spacer(minLength: 4)
                        Text(detail(step))
                            .font(Koi.mono(8))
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
                    .frame(height: 3)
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
        guard total > 0 else { return 0 }
        return min(1, CGFloat(max(0, step.value)) / CGFloat(total))
    }

    private func stepColor(_ state: StepState, index: Int) -> Color {
        switch state {
        case .done: return Koi.mint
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
                    .font(Koi.mono(9.5, weight: .medium))
                    .foregroundStyle(mr.status == "failed" ? Koi.cinnabar : Koi.ink2)
                if !isDemo, let url = URL(string: mr.url), !mr.url.isEmpty {
                    Button { openURL(url) } label: {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(Koi.ink3)
                    }
                    .buttonStyle(.plain)
                    .help("在 GitLab 打开")
                }
                Spacer(minLength: 2)
                FlowDots(phase: mr.phase,
                         failed: mr.status == "failed" && mr.phase >= 0 ? mr.phase : nil)
                Text(mr.flowStatusText)
                    .font(Koi.sans(8.5, weight: .medium))
                    .foregroundStyle(tint)
                if mr.elapsed > 0 {
                    Text("·").foregroundStyle(Koi.ink3)
                    Text(flowDuration(mr.elapsed))
                        .font(Koi.mono(8))
                        .foregroundStyle(Koi.ink3)
                }
            }

            Text(mr.title.isEmpty ? "（GitLab 尚未返回标题）" : mr.title)
                .font(Koi.sans(12.5, weight: .medium))
                .foregroundStyle(Koi.ink)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            if !mr.sourceBranch.isEmpty || !mr.targetBranch.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.branch").font(.system(size: 7))
                    Text(mr.sourceBranch.isEmpty ? "?" : mr.sourceBranch).lineLimit(1)
                    Image(systemName: "arrow.right").font(.system(size: 6))
                    Text(mr.targetBranch.isEmpty ? "?" : mr.targetBranch).lineLimit(1)
                }
                .font(Koi.mono(8))
                .foregroundStyle(Koi.ink3)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Koi.wash, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            }

            if !metaParts.isEmpty {
                Text(metaParts.joined(separator: " · "))
                    .font(Koi.mono(8))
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
            .font(Koi.sans(9))
            .foregroundStyle(Koi.ink2)
            .fixedSize(horizontal: false, vertical: true)

            if !mr.error.isEmpty {
                Text(mr.error)
                    .font(Koi.sans(9))
                    .foregroundStyle(Koi.cinnabar)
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
            .font(Koi.mono(8, weight: .medium))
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

// MARK: - Placeholders

private struct DataNoSelectionView: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "list.bullet.rectangle")
                .font(.system(size: 27, weight: .light))
                .foregroundStyle(Koi.ink3)
            Text("选择一条请求")
                .font(Koi.display(18, weight: .semibold))
                .foregroundStyle(Koi.ink2)
            Text("查看每个 MR 的检查、审批与合并进度。")
                .font(Koi.sans(10))
                .foregroundStyle(Koi.ink3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(KoiPaperTone(color: Koi.surface))
    }
}

private struct DataEmptyWorkspace: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 25, weight: .light))
                    .foregroundStyle(Koi.ink2)
                    .frame(width: 54, height: 54)
                    .background(Koi.wash, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Koi.line, lineWidth: 0.8))
                VStack(alignment: .leading, spacing: 4) {
                    Text(emptyTitle)
                        .font(Koi.display(27, weight: .semibold))
                        .foregroundStyle(Koi.ink)
                    Text(emptySubtitle)
                        .font(Koi.sans(11))
                        .foregroundStyle(Koi.ink2)
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text("处理流程").font(Koi.mono(8, weight: .medium)).tracking(0.7)
                        .foregroundStyle(Koi.ink3)
                    Rectangle().fill(Koi.line).frame(height: 1)
                    Text("按当前设置").font(Koi.mono(8)).foregroundStyle(Koi.ink3)
                }
                .padding(.bottom, 5)
                emptyStep(1, "从「\(model.settings.approvalGroup)」接收 @我的请求", tag: "接收")
                KoiHairline().padding(.leading, 34)
                emptyStep(2, "只处理「\(model.settings.senderGroup)」成员发的消息", tag: "筛选")
                KoiHairline().padding(.leading, 34)
                emptyStep(3, "检查、审批、合并 MR，再按实际合并人回执", tag: "完成")
            }
            .padding(14)
            .frame(maxWidth: 520, alignment: .leading)
            .background(Koi.paper2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Koi.line, lineWidth: 0.8))

            if !model.checks.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(model.checks) { check in
                        DataCheckRow(check: check)
                        if check.id != model.checks.last?.id { KoiHairline() }
                    }
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: 520, alignment: .leading)
                .background(Koi.paper2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Koi.line, lineWidth: 0.8))
            }

            HStack(spacing: 8) {
                if model.paused {
                    Button { model.togglePause() } label: {
                        Label("恢复监听", systemImage: "play.fill")
                    }
                    .koiButton(prominent: true, compact: true)
                    .disabled(model.isBusy)
                } else if !model.isActive {
                    Button { model.start() } label: {
                        Label(model.status == "error" ? "重新开始监听" : "开始监听", systemImage: "play.fill")
                    }
                    .koiButton(prominent: true, compact: true)
                    .disabled(model.isBusy)
                }
                Button("检查连接") { model.checkEnvironment() }
                    .koiButton(compact: true)
                    .disabled(model.isBusy || model.isActive)
                Button("打开设置") { model.openSettingsWindow?() }
                    .koiButton(compact: true)
            }
        }
        .padding(38)
        .frame(maxWidth: 640, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(KoiPaperTone(color: Koi.surface))
    }

    private var emptyTitle: String {
        if model.paused { return "已暂停监听" }
        if model.locked { return "等待电脑解锁" }
        if model.isActive { return "等待新的请求" }
        if model.status == "error" { return "连接没有完成" }
        return "连接后开始接收请求"
    }

    private var emptySubtitle: String {
        if model.paused { return "恢复监听后，新的审批请求会继续出现在这里。" }
        if model.locked { return "解锁电脑后，请求会按当前设置继续处理。" }
        if model.isActive { return "钉钉里的审批请求会自动出现在这里。" }
        if model.status == "error" { return "检查网络或账号设置后，再重新开始监听。" }
        return "连上钉钉与 GitLab，请求会按流程整理在这里。"
    }

    private func emptyStep(_ number: Int, _ text: String, tag: String) -> some View {
        HStack(spacing: 10) {
            Text("\(number)")
                .font(Koi.mono(9, weight: .medium))
                .foregroundStyle(Koi.ink3)
                .frame(width: 24, height: 24)
                .background(Koi.wash, in: Circle())
                .overlay(Circle().strokeBorder(Koi.line, lineWidth: 0.8))
            Text(text).font(Koi.sans(10)).foregroundStyle(Koi.ink2).lineLimit(1)
            Spacer(minLength: 6)
            Text(tag).font(Koi.mono(8)).tracking(0.5).foregroundStyle(Koi.ink3)
        }
        .padding(.vertical, 8)
    }
}

private struct DataCheckRow: View {
    let check: EnvironmentCheck

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(statusColor(check.status)).frame(width: 5, height: 5)
            Text(check.title).font(Koi.sans(9.5, weight: .medium)).foregroundStyle(Koi.ink2)
            Spacer(minLength: 4)
            Text(check.detail)
                .font(Koi.mono(8))
                .foregroundStyle(Koi.ink3)
                .lineLimit(1)
        }
        .padding(.vertical, 7)
    }
}

// MARK: - Menu bar panel

struct DataMenuPanel: View {
    @EnvironmentObject private var model: AppModel

    private var activeCount: Int { processingCount(model.tasks) }
    private var attentionCount: Int { model.tasks.filter(\.needsAttention).count }

    private var menuTasks: [ApprovalTask] {
        Array(model.tasks.sorted {
            let left = menuRank($0)
            let right = menuRank($1)
            if left != right { return left < right }
            return $0.receivedAt > $1.receivedAt
        }.prefix(4))
    }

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
        .frame(width: 360)
        .background(KoiPaperTone(color: Koi.paper))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(Koi.line, lineWidth: 0.8))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(nsImage: KoiMark.menuImage(paused: model.paused, status: model.status))
                .resizable()
                .renderingMode(.template)
                .foregroundStyle(Koi.ink)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 0) {
                Text("跃鲤")
                    .font(Koi.display(15, weight: .semibold))
                    .foregroundStyle(Koi.ink)
                Text(headerDetail)
                    .font(Koi.mono(8.2))
                    .foregroundStyle(Koi.ink3)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            KoiStatusPill(status: model.paused ? "paused" : model.status,
                          label: menuRunTitle, compact: true)
            Menu {
                Button("打开面板") { model.openMainWindow?() }
                Button("运行详情") {
                    model.openMainWindow?()
                    model.showDiagnostics = true
                }
                Button("设置…") { model.openSettingsWindow?() }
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
        }
    }

    private var headerDetail: String {
        model.tasks.isEmpty ? "暂无请求" : "共 \(model.tasks.count) 条请求"
    }

    private var menuRunTitle: String {
        if !model.isActive { return statusTitle(model.status) }
        if model.paused { return "已暂停" }
        if model.locked { return "等待解锁" }
        return "正在监听"
    }

    private var summary: some View {
        HStack(spacing: 0) {
            menuMetric("待处理", menuCount(.waiting), Koi.ink3)
            menuDivider
            menuMetric("处理中", activeCount, Koi.accent)
            menuDivider
            menuMetric("今日完成", model.todayPassedCount, Koi.mintStrong)
            menuDivider
            menuMetric("异常", attentionCount, Koi.cinnabar)
        }
        .padding(.vertical, 9)
        .background(Koi.paper2, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .strokeBorder(Koi.line, lineWidth: 0.8))
    }

    private var menuDivider: some View {
        Rectangle().fill(Koi.line).frame(width: 1, height: 22)
    }

    private func menuCount(_ stage: FlowStage) -> Int {
        model.tasks.filter { FlowStage.of($0) == stage }.count
    }

    private func menuMetric(_ title: String, _ count: Int, _ color: Color) -> some View {
        VStack(spacing: 2) {
            Text("\(count)")
                .font(Koi.mono(14, weight: .medium))
                .foregroundStyle(count == 0 ? Koi.ink3.opacity(0.55) : Koi.ink)
            HStack(spacing: 3) {
                Circle().fill(color.opacity(count == 0 ? 0.4 : 0.9)).frame(width: 3, height: 3)
                Text(title).font(Koi.sans(8.5)).foregroundStyle(Koi.ink3)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var list: some View {
        VStack(spacing: 0) {
            if menuTasks.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray")
                        .font(.system(size: 17, weight: .light))
                        .foregroundStyle(Koi.ink3)
                    Text("暂无请求")
                        .font(Koi.sans(9))
                        .foregroundStyle(Koi.ink3)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
            } else {
                ForEach(menuTasks) { task in
                    Button { open(task) } label: {
                        MenuRequestRow(task: task, gitlabHost: model.settings.gitlabHost)
                    }
                    .buttonStyle(.plain)
                    if task.id != menuTasks.last?.id { KoiHairline() }
                }
            }
        }
        .background(Koi.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .strokeBorder(Koi.line, lineWidth: 0.8))
    }

    private func open(_ task: ApprovalTask) {
        model.filter = .all
        model.selectedTaskId = task.id
        model.openMainWindow?()
    }

    private func errorBlock(_ error: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 8))
                .foregroundStyle(Koi.cinnabar)
            Text(error)
                .font(Koi.sans(8.5))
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
                    .font(.system(size: 7, weight: .medium))
                Text(model.settings.processWhileLocked ? "锁屏时继续处理" : "锁屏时暂停处理")
            }
            .font(Koi.mono(8))
            .foregroundStyle(Koi.ink3)
            Spacer()
            Button("设置") { model.openSettingsWindow?() }
                .font(Koi.sans(8.5))
                .buttonStyle(.plain)
                .foregroundStyle(Koi.ink3)
        }
    }

    private func menuRank(_ task: ApprovalTask) -> Int {
        if task.needsAttention { return 0 }
        if task.running { return 1 }
        if task.waiting { return 2 }
        if task.isPassed { return 3 }
        return 4
    }
}

private struct MenuRequestRow: View {
    let task: ApprovalTask
    var gitlabHost: String = ""
    @State private var hovered = false

    private var tint: Color {
        if task.needsAttention { return Koi.cinnabar }
        if task.isPassed { return Koi.mintStrong }
        if task.running { return Koi.accentStrong }
        return Koi.ink3
    }

    var body: some View {
        HStack(spacing: 9) {
            SenderAvatar(name: task.sender, url: task.senderAvatarURL,
                         size: 26, gitlabHost: gitlabHost, circular: true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(task.sender)
                        .font(Koi.sans(10, weight: .medium))
                        .foregroundStyle(Koi.ink)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    FlowDots(phase: task.phase,
                             failed: task.needsAttention ? task.failureIndex : nil,
                             skipped: task.isSkipped)
                    Text(task.flowStatusText)
                        .font(Koi.sans(8.5, weight: .medium))
                        .foregroundStyle(tint)
                        .lineLimit(1)
                }
                Text(flowTaskTitle(task))
                    .font(Koi.sans(9))
                    .foregroundStyle(Koi.ink2)
                    .lineLimit(1)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 7, weight: .semibold))
                .foregroundStyle(Koi.ink3)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(hovered ? Koi.wash : .clear)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
}

// MARK: - Helpers

private func processingCount(_ tasks: [ApprovalTask]) -> Int {
    tasks.filter {
        let stage = FlowStage.of($0)
        return stage == .checking || stage == .approving || stage == .merging
    }.count
}

private func flowRunSummary(_ tasks: [ApprovalTask]) -> String {
    guard !tasks.isEmpty else { return "暂无请求" }
    let active = processingCount(tasks)
    let waiting = tasks.filter(\.waiting).count
    let attention = tasks.filter(\.needsAttention).count
    var parts = ["\(tasks.count) 条请求"]
    if active > 0 { parts.append("\(active) 条处理中") }
    if waiting > 0 { parts.append("\(waiting) 条待处理") }
    if attention > 0 { parts.append("\(attention) 条异常") }
    return parts.joined(separator: " · ")
}

private func flowTaskTitle(_ task: ApprovalTask) -> String {
    if let title = task.mrs.first?.title, !title.isEmpty { return title }
    let content = task.content.replacingOccurrences(of: "\n", with: " ")
    return content.isEmpty ? "来自钉钉的审批请求" : content
}

private func flowSummary(_ task: ApprovalTask) -> String {
    if task.isSkipped { return "已跳过" }
    if task.isPassed { return "全部完成" }
    if task.status == "invalid" { return "消息无效" }
    if task.status == "stopped" { return "已停止" }
    if task.needsAttention {
        switch task.failureIndex {
        case 0: return "检查失败"
        case 1: return "审批失败"
        case 2: return task.mergeFailureLabel
        default: return task.flowStatusText
        }
    }
    if task.running {
        if task.mrs.isEmpty { return "正在解析 MR" }
        switch task.phase {
        case 1: return "正在审批"
        case 2...: return "正在合并"
        default: return "正在检查"
        }
    }
    if task.waiting { return "尚未开始" }
    return task.flowStatusText
}

private enum FlowDateText {
    static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter
    }()

    static let log: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

private func flowDateText(_ date: Date) -> String {
    if Calendar.current.isDateInToday(date) { return "今天 " + FlowDateText.clock.string(from: date) }
    if Calendar.current.isDateInYesterday(date) { return "昨天 " + FlowDateText.clock.string(from: date) }
    return FlowDateText.day.string(from: date)
}

private func flowLogTime(_ date: Date) -> String {
    FlowDateText.log.string(from: date)
}

private func flowDuration(_ seconds: Double) -> String {
    if seconds < 60 { return String(format: "%.1f 秒", seconds) }
    return "\(Int(seconds / 60)) 分 \(Int(seconds.truncatingRemainder(dividingBy: 60))) 秒"
}

private func flowLogColor(_ level: String) -> Color {
    switch level {
    case "error": Koi.cinnabar
    case "warning": Koi.ochre
    case "success": Koi.mint
    default: Koi.ink3
    }
}

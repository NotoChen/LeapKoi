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
    var searchFocus: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 13) {
            brand
            runState
            Spacer(minLength: 4)
            if !model.tasks.isEmpty || !model.search.isEmpty {
                KoiSearchField(text: $model.search, externalFocus: searchFocus)
                    .frame(width: 210)
            }
            actions
        }
        .padding(.horizontal, 18)
        .frame(height: 62)
        .background(Koi.paper2)
        .overlay(alignment: .bottom) { KoiHairline() }
    }

    private var brand: some View {
        HStack(spacing: 8) {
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
                Text("跃鲤").font(Koi.display(16, weight: .semibold))
                Text("LEAPKOI").font(Koi.mono(8, weight: .medium)).tracking(1.7)
                    .foregroundStyle(Koi.ink3)
            }
        }
        .fixedSize()
    }

    private var runState: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(statusColor(model.effectiveStatusCode))
                .frame(width: 6, height: 6)
                .overlay(Circle().strokeBorder(Koi.paper2, lineWidth: 1))
            VStack(alignment: .leading, spacing: 1) {
                Text(model.effectiveRunTitle)
                    .font(Koi.sans(11, weight: .medium))
                    .foregroundStyle(Koi.ink)
                Text(summary)
                    .font(Koi.mono(9.5))
                    .foregroundStyle(Koi.ink3)
                    .lineLimit(1)
            }
        }
        .fixedSize()
    }

    private var summary: String {
        guard !model.tasks.isEmpty else { return "暂无请求" }
        var parts = ["\(model.tasks.count) 条请求"]
        if model.activeTaskCount > 0 { parts.append("\(model.activeTaskCount) 条处理中") }
        if model.waitingTaskCount > 0 { parts.append("\(model.waitingTaskCount) 条待处理") }
        if model.stuckCount > 0 { parts.append("\(model.stuckCount) 条异常") }
        return parts.joined(separator: " · ")
    }

    private var actions: some View {
        HStack(spacing: 6) {
            if model.isActive {
                Button { model.togglePause() } label: {
                    Label(model.paused ? "恢复" : "暂停",
                          systemImage: model.paused ? "play.fill" : "pause.fill")
                }
                .koiButton(compact: true)
            } else if !model.tasks.isEmpty {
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
            .accessibilityLabel("打开设置")
            .help("设置 (⌘,)")

            Menu {
                Button("运行详情") { model.showDiagnostics = true }
                Button("设置…") { model.openSettingsWindow?() }
                Divider()
                if model.isActive && model.queueCount > 0 {
                    Button("清空待处理队列（\(model.queueCount)）") { model.clearQueue() }
                }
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
            .accessibilityLabel("更多操作")
        }
    }
}

// MARK: - Flow summary

enum FlowStage: String, CaseIterable, Identifiable, Hashable {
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
        case .merging: Koi.accent
        case .completed: Koi.mintStrong
        case .attention: Koi.cinnabar
        case .skipped: Koi.ink3.opacity(0.75)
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

    var body: some View {
        // Compute stage histogram ONCE per render instead of rescanning inside ForEach.
        var counts: [FlowStage: Int] = [:]
        for task in tasks { counts[FlowStage.of(task), default: 0] += 1 }
        let stages = FlowStage.allCases.filter { $0 != .skipped || (counts[.skipped] ?? 0) > 0 }

        return HStack(alignment: .center, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text("\(tasks.count)")
                    .font(Koi.mono(18, weight: .semibold))
                    .foregroundStyle(Koi.ink)
                Text("条请求")
                    .font(Koi.sans(10))
                    .foregroundStyle(Koi.ink3)
            }
            .frame(width: 96, alignment: .leading)

            Rectangle().fill(Koi.line).frame(width: 1, height: 22)

            ForEach(stages) { stage in
                metric(stage, count: counts[stage] ?? 0)
                if stage != stages.last {
                    Spacer(minLength: 10)
                }
            }
            Spacer(minLength: 8)
            Text("按筛选统计")
                .font(Koi.mono(9))
                .foregroundStyle(Koi.ink3)
        }
        .padding(.horizontal, 18)
        .frame(height: 58)
        .background(Koi.paper2)
    }

    private func metric(_ stage: FlowStage, count: Int) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("\(count)")
                .font(Koi.mono(13.5, weight: .medium))
                .foregroundStyle(count == 0 ? Koi.ink3.opacity(0.72) : Koi.ink)
            HStack(spacing: 4) {
                Circle().fill(stage.color.opacity(count == 0 ? 0.5 : 0.95))
                    .frame(width: 5, height: 5)
                Text(stage.title)
                    .font(Koi.sans(9.5))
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
                    .font(Koi.mono(9.5))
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
                ScrollViewReader { proxy in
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
                                        .accessibilityAddTraits(task.id == model.selectedTaskId ? .isSelected : [])
                                        .padding(.horizontal, 6)
                                        .id(task.id)
                                    }
                                }
                            }
                        }
                        .padding(.bottom, 12)
                    }
                    .onChange(of: model.selectedTaskId) { _, target in
                        guard let target else { return }
                        withAnimation(.easeInOut(duration: 0.15)) {
                            proxy.scrollTo(target, anchor: .center)
                        }
                    }
                }
            }
        }
        .background(Koi.paper2)
    }

    private var filterTabs: some View {
        HStack(spacing: 2) {
            ForEach(TaskFilter.allCases) { item in
                let selected = model.filter == item
                Button { model.filter = item } label: {
                    Text(item.shortTitle)
                        .font(Koi.sans(9.5, weight: .medium))
                        .foregroundStyle(selected ? Koi.accentStrong : Koi.ink3)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(selected ? Koi.accentSoft : .clear,
                                    in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(selected ? Koi.accent.opacity(0.22) : .clear, lineWidth: 0.7))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private var emptyList: some View {
        VStack(spacing: 9) {
            Image(systemName: "tray")
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(Koi.ink3)
            Text(model.search.isEmpty ? "这一栏还没有请求" : "没有找到匹配的请求")
                .font(Koi.sans(11))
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
                .font(Koi.mono(9.5, weight: .medium))
                .tracking(0.7)
                .foregroundStyle(laneColor(lane))
            Text("\(count)")
                .font(Koi.mono(9.5))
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

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            SenderAvatar(name: task.sender, url: task.senderAvatarURL,
                         size: 28, gitlabHost: gitlabHost, circular: true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(task.sender)
                        .font(Koi.sans(11.5, weight: .medium))
                        .foregroundStyle(Koi.ink)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text(flowDateText(task.receivedAt))
                        .font(Koi.mono(9))
                        .foregroundStyle(Koi.ink3)
                }
                Text(flowTaskTitle(task))
                    .font(Koi.sans(10.5))
                    .foregroundStyle(Koi.ink2)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    FlowDots(phase: task.phase,
                             failed: task.needsAttention ? task.failureIndex : nil,
                             skipped: task.isSkipped)
                    Text(task.flowStatusText)
                        .font(Koi.sans(9.5, weight: .medium))
                        .foregroundStyle(flowTaskTint(task))
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text(task.mrCountText)
                        .font(Koi.mono(9))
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
                    .frame(width: 4.5, height: 4.5)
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
        if skipped { return Koi.lineStrong.opacity(0.65) }
        if let failed, failed == index { return Koi.cinnabar }
        if index < phase { return Koi.mint }
        if index == phase { return stepTint(index) }
        return Koi.lineStrong.opacity(0.6)
    }

    private func stepTint(_ index: Int) -> Color {
        switch index {
        case 0: Koi.accent
        case 1: Koi.ochre
        default: Koi.accent
        }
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
                .font(Koi.sans(11))
                .foregroundStyle(Koi.ink3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Koi.surface)
    }
}

private struct DataEmptyWorkspace: View {
    @EnvironmentObject private var model: AppModel

    private var effectivelyPaused: Bool { model.isActive && model.paused }
    private var effectivelyLocked: Bool { model.isActive && model.locked && !model.settings.processWhileLocked }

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
                        .font(Koi.sans(11.5))
                        .foregroundStyle(Koi.ink2)
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text("处理流程").font(Koi.mono(9, weight: .medium)).tracking(0.7)
                        .foregroundStyle(Koi.ink3)
                    Rectangle().fill(Koi.line).frame(height: 1)
                    Text("按当前设置").font(Koi.mono(9)).foregroundStyle(Koi.ink3)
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
                        EnvironmentCheckRow(check: check, compact: true)
                        if check.id != model.checks.last?.id { KoiHairline() }
                    }
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: 520, alignment: .leading)
                .background(Koi.paper2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Koi.line, lineWidth: 0.8))
            }

            HStack(spacing: 8) {
                if effectivelyPaused {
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
        .background(Koi.surface)
    }

    private var emptyTitle: String {
        if model.status == "reconnecting" { return "正在重新连接" }
        if effectivelyPaused { return "已暂停监听" }
        if effectivelyLocked { return "等待电脑解锁" }
        if model.isActive { return "等待新的请求" }
        if model.status == "error" { return "连接没有完成" }
        return "连接后开始接收请求"
    }

    private var emptySubtitle: String {
        if model.status == "reconnecting" { return "钉钉订阅暂时断开，应用正在自动重连。" }
        if effectivelyPaused { return "恢复监听后，新的审批请求会继续出现在这里。" }
        if effectivelyLocked { return "解锁电脑后，请求会按当前设置继续处理。" }
        if model.isActive { return "钉钉里的审批请求会自动出现在这里。" }
        if model.status == "error" { return "检查网络或账号设置后，再重新开始监听。" }
        return "连上钉钉与 GitLab，请求会按流程整理在这里。"
    }

    private func emptyStep(_ number: Int, _ text: String, tag: String) -> some View {
        HStack(spacing: 10) {
            Text("\(number)")
                .font(Koi.mono(9.5, weight: .medium))
                .foregroundStyle(Koi.ink3)
                .frame(width: 24, height: 24)
                .background(Koi.wash, in: Circle())
                .overlay(Circle().strokeBorder(Koi.line, lineWidth: 0.8))
            Text(text).font(Koi.sans(11)).foregroundStyle(Koi.ink2).lineLimit(1)
            Spacer(minLength: 6)
            Text(tag).font(Koi.mono(9)).tracking(0.5).foregroundStyle(Koi.ink3)
        }
        .padding(.vertical, 8)
    }
}

// MARK: - Shared UI components & helpers

struct EnvironmentCheckRow: View {
    let check: EnvironmentCheck
    var compact = false

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(statusColor(check.status)).frame(width: 5, height: 5)
            Text(check.title).font(Koi.sans(10.5, weight: .medium)).foregroundStyle(Koi.ink2)
            Spacer(minLength: 4)
            Text(check.detail)
                .font(Koi.mono(9))
                .foregroundStyle(Koi.ink3)
                .lineLimit(compact ? 1 : 2)
        }
        .padding(.vertical, compact ? 7 : 8)
    }
}

func flowTaskTint(_ task: ApprovalTask) -> Color {
    if task.needsAttention { return Koi.cinnabar }
    if task.isPassed { return Koi.mintStrong }
    if task.running { return Koi.accentStrong }
    return Koi.ink3
}

func flowTaskTitle(_ task: ApprovalTask) -> String {
    // Prefer surfacing a failed MR's title in multi-MR tasks so the user sees what failed.
    if let failedTitle = task.mrs.first(where: { $0.status == "failed" && !$0.title.isEmpty })?.title {
        return failedTitle
    }
    if let title = task.mrs.first(where: { !$0.title.isEmpty })?.title { return title }
    let content = task.content.replacingOccurrences(of: "\n", with: " ")
    return content.isEmpty ? "来自钉钉的审批请求" : content
}

func flowSummary(_ task: ApprovalTask) -> String {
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

func flowDateText(_ date: Date) -> String {
    if Calendar.current.isDateInToday(date) { return "今天 " + FlowDateText.clock.string(from: date) }
    if Calendar.current.isDateInYesterday(date) { return "昨天 " + FlowDateText.clock.string(from: date) }
    return FlowDateText.day.string(from: date)
}

func flowLogTime(_ date: Date) -> String {
    FlowDateText.log.string(from: date)
}

func flowDuration(_ seconds: Double) -> String {
    if seconds < 60 { return String(format: "%.1f 秒", seconds) }
    return "\(Int(seconds / 60)) 分 \(Int(seconds.truncatingRemainder(dividingBy: 60))) 秒"
}

func flowLogColor(_ level: String) -> Color {
    switch level {
    case "error": Koi.cinnabar
    case "warning": Koi.ochre
    case "success": Koi.mint
    default: Koi.ink3
    }
}

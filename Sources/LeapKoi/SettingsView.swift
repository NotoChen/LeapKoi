import AppKit
import SwiftUI

enum SettingsPane: String, CaseIterable, Identifiable {
    case source, gate, receipt, watch
    var id: String { rawValue }
    var title: String {
        switch self { case .source: "连接"; case .gate: "执行"; case .receipt: "回执"; case .watch: "应用" }
    }
    var number: String {
        switch self { case .source: "01"; case .gate: "02"; case .receipt: "03"; case .watch: "04" }
    }
    var subtitle: String {
        switch self {
        case .source: "连接钉钉与 GitLab，决定从哪些群接收请求。"
        case .gate: "决定锁屏、暂停和队列如何放行。"
        case .receipt: "设置已读、收到表态和执行账号。"
        case .watch: "通知、外观、启动与高级等待参数。"
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var pane: SettingsPane = .source
    @State private var beforeRestore: AppSettings?
    @State private var showAdvanced = false
    @State private var hoveredPane: SettingsPane?

    init(initialPane: SettingsPane = .source) { _pane = State(initialValue: initialPane) }

    var body: some View {
        HStack(spacing: 0) {
            rail
            Rectangle().fill(Koi.line).frame(width: 1)
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        heading
                        if model.isDemo { alert("演示设置，与正式配置独立", icon: "play.rectangle", tone: Koi.ink3) }
                        if model.connectionNeedsRestart {
                            HStack(spacing: 10) {
                                alert("账号或消息来源已修改，重新开始监听后生效。", icon: "arrow.clockwise", tone: Koi.ochre)
                                Button("立即重启监听") { model.restartListening() }
                                    .koiButton(prominent: true, compact: true)
                                    .disabled(model.isBusy)
                            }
                        }
                        if let issue = model.configurationIssue {
                            HStack(spacing: 10) {
                                alert(issue, icon: "exclamationmark.triangle", tone: Koi.cinnabar)
                                if model.hasConfigLoadError {
                                    Button("重新读取") { model.reloadConfiguration() }
                                        .koiButton(compact: true)
                                    Button("重置为默认") { model.resetBrokenConfiguration() }
                                        .koiButton(compact: true)
                                }
                            }
                        }
                        if let error = model.errorMessage {
                            alert(error, icon: "exclamationmark.triangle", tone: Koi.cinnabar)
                        }
                        paneContent
                    }
                    .padding(.horizontal, 26)
                    .padding(.top, 24)
                    .padding(.bottom, 30)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .overlay(alignment: .bottom) {
                    LinearGradient(colors: [Koi.surface.opacity(0), Koi.surface],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 22)
                        .allowsHitTesting(false)
                }
                KoiHairline()
                footer
            }
            .background(Koi.surface)
        }
        .background(GlassWindowBackground())
        .frame(minWidth: 760, minHeight: 560)
        .sheet(isPresented: $model.showGroupPicker) { GroupPickerSheet().environmentObject(model) }
        .sheet(isPresented: $model.showAuth) { AuthSheet().environmentObject(model) }
    }

    private var rail: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(nsImage: KoiMark.image)
                    .resizable()
                    .renderingMode(.template)
                    .foregroundStyle(Koi.ink)
                    .frame(width: 25, height: 25)
                VStack(alignment: .leading, spacing: 1) {
                    Text("跃鲤").font(Koi.display(17, weight: .semibold))
                    Text("设置").font(Koi.mono(8)).tracking(1.4).foregroundStyle(Koi.ink3)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 24)

            VStack(spacing: 3) {
                ForEach(SettingsPane.allCases) { item in
                    Button { pane = item } label: {
                        HStack(spacing: 9) {
                            Text(item.number)
                                .font(Koi.mono(8))
                                .foregroundStyle(pane == item ? Koi.accentStrong : Koi.ink3)
                                .frame(width: 17, alignment: .leading)
                            Text(item.title)
                                .font(Koi.sans(11.5, weight: pane == item ? .semibold : .regular))
                                .foregroundStyle(pane == item ? Koi.ink : Koi.ink2)
                            Spacer(minLength: 0)
                            if pane == item {
                                Circle().fill(Koi.accentStrong).frame(width: 4, height: 4)
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 38)
                        .background(pane == item ? Koi.accentSoft : (hoveredPane == item ? Koi.wash : .clear),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(alignment: .leading) {
                            if pane == item {
                                Capsule().fill(Koi.accentStrong).frame(width: 2).padding(.vertical, 8)
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in
                        hoveredPane = inside ? item : (hoveredPane == item ? nil : hoveredPane)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 28)

            Spacer()

            VStack(alignment: .leading, spacing: 3) {
                Text("LEAPKOI").font(Koi.mono(7, weight: .medium)).tracking(1.5).foregroundStyle(Koi.ink3)
                Text("审批流程 · 本地运行").font(Koi.sans(8.5)).foregroundStyle(Koi.ink3)
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 20)
        }
        .frame(width: 190)
        .background(Koi.paper2)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(pane.number)
                .font(Koi.mono(9, weight: .medium))
                .tracking(1.8)
                .foregroundStyle(Koi.accentStrong)
            Text(pane.title)
                .font(Koi.display(30, weight: .semibold))
                .foregroundStyle(Koi.ink)
            Text(pane.subtitle)
                .font(Koi.sans(11))
                .foregroundStyle(Koi.ink2)
        }
    }

    private func alert(_ text: String, icon: String, tone: Color) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon).font(.system(size: 9)).foregroundStyle(tone)
            Text(text).font(Koi.sans(9.5)).foregroundStyle(Koi.ink2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(9)
        .background(Koi.wash, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private var footer: some View {
        HStack(spacing: 7) {
            Circle().fill(model.configurationIssue == nil ? Koi.mint : Koi.cinnabar).frame(width: 5, height: 5)
            Text(model.configurationIssue ?? (model.savedAt == nil ? "配置自动保存" : "所有更改已保存"))
                .font(Koi.sans(9))
                .foregroundStyle(Koi.ink3)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button("查看配置文件") { NSWorkspace.shared.activateFileViewerSelecting([model.configURL]) }
                .font(Koi.sans(9))
                .buttonStyle(.plain)
                .foregroundStyle(Koi.ink3)
        }
        .padding(.horizontal, 24)
        .frame(height: 38)
        .background(Koi.paper2)
    }

    @ViewBuilder var paneContent: some View {
        switch pane {
        case .source: source
        case .gate: gate
        case .receipt: receipt
        case .watch: watch
        }
    }

    // MARK: Source

    private var profileChoices: [KoiChoice] {
        var choices = [KoiChoice("", "使用当前登录账号")]
        choices += model.profileOptions.map { KoiChoice($0.id, $0.title) }
        if !model.settings.profile.isEmpty,
           !model.profileOptions.contains(where: { $0.id == model.settings.profile }) {
            choices.append(KoiChoice(model.settings.profile, model.settings.profile))
        }
        return choices
    }

    private var source: some View {
        VStack(alignment: .leading, spacing: 24) {
            KoiRulePreview(steps: [
                KoiRuleStep(title: "钉钉消息"),
                KoiRuleStep(title: "审批群"),
                KoiRuleStep(title: "提取 MR"),
                KoiRuleStep(title: "进入队列", tone: .accent),
            ])
            SettingsSection("钉钉") {
                SettingsRow("当前账号", detail: model.dingtalkAccount.explanation) {
                    accountLabel(model.dingtalkAccount)
                    Button("登录钉钉") { model.login("dingtalk") }
                        .koiButton(compact: true)
                        .disabled(model.isActive || model.isBusy)
                }
                KoiHairline()
                SettingsRow("组织与账号", detail: "选择已登录的钉钉账号") {
                    KoiSelect(
                        choices: profileChoices,
                        selection: Binding(get: { model.settings.profile }, set: model.selectProfile),
                        width: 240
                    )
                    Button { model.loadProfiles(force: true) } label: { Image(systemName: "arrow.clockwise") }
                        .koiIconButton(size: 24)
                        .accessibilityLabel("刷新已登录账号")
                        .help("刷新已登录账号")
                        .disabled(model.isActive || model.isBusy || model.loadingProfiles)
                }
            }
            .onAppear { model.loadProfiles(force: false) }

            SettingsSection("GitLab") {
                SettingsRow("服务地址", detail: "填写主机名") {
                    DebouncedTextField(placeholder: "git2.superboss.cc", text: $model.settings.gitlabHost, width: 245)
                }
                KoiHairline()
                SettingsRow("当前账号", detail: model.gitlabAccount.explanation) {
                    accountLabel(model.gitlabAccount)
                    Button("浏览器登录") { model.login("gitlab") }
                        .koiButton(compact: true)
                        .disabled(model.isActive || model.isBusy)
                }
                KoiHairline()
                VStack(alignment: .leading, spacing: 8) {
                    Text("当前账号 Token（可选）").font(Koi.sans(11, weight: .medium))
                    Text("留空使用已有登录，也可以直接填写 Token。内容保存在本地 JSON 配置中。")
                        .font(Koi.sans(9.5)).foregroundStyle(Koi.ink3)
                    DebouncedTextField(placeholder: "GitLab 访问令牌", text: $model.settings.gitlabToken, monospaced: true, secure: true)
                }
                .padding(.vertical, 11)
            }

            HStack(spacing: 8) {
                Button("刷新账号") { model.refreshAccounts() }
                    .koiButton(compact: true)
                    .disabled(model.isBusy || model.isActive)
                Button { model.checkEnvironment() } label: {
                    Label(model.status == "checking" ? "正在检查" : "检查全部连接", systemImage: "arrow.clockwise")
                }
                .koiButton(prominent: true, compact: true)
                .disabled(model.isBusy || model.isActive)
                Text("只检查连接与配置，不执行审批")
                    .font(Koi.sans(9)).foregroundStyle(Koi.ink3)
            }

            if !model.checks.isEmpty {
                SettingsSection("连接检查") {
                    VStack(spacing: 0) {
                        ForEach(model.checks) { check in
                            EnvironmentCheckRow(check: check)
                            if check.id != model.checks.last?.id { KoiHairline() }
                        }
                    }
                }
            }

            SettingsSection("消息来源") {
                groupRow("接收审批请求的群", detail: "仅处理这个群中的 @我 消息", kind: "approval")
                KoiHairline()
                groupRow("允许发送人的来源群", detail: "读取群成员，并自动排除本人", kind: "sender")
                if model.isActive {
                    Text("监听中可查找并选择群聊。切换到其他群后，重新开始监听生效。")
                        .font(Koi.sans(9.5)).foregroundStyle(Koi.ink3).padding(.vertical, 9)
                }
                KoiHairline()
                SettingsRow("读取引用消息", detail: "从被引用的消息中提取 MR 链接") {
                    SwitchControl(value: $model.settings.parseQuotedMessages)
                }
                KoiHairline()
                SettingsRow("单条消息的 MR 上限", detail: "超出上限时跳过该消息，并显示原因") {
                    NumberControl(value: $model.settings.maxMrsPerMessage, range: 1...200, suffix: "个")
                }
            }

            SettingsSection("当前人员名单") {
                VStack(alignment: .leading, spacing: 9) {
                    if model.members.isEmpty {
                        Text("检查连接后读取人员名单。群成员在每次开始监听时刷新。")
                            .font(Koi.sans(9.5)).foregroundStyle(Koi.ink3)
                    } else {
                        Text("已纳入 \(model.members.count) 位成员")
                            .font(Koi.sans(9.5)).foregroundStyle(Koi.ink3)
                        Text(model.members.joined(separator: "、"))
                            .font(Koi.sans(10))
                            .lineSpacing(5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if model.isActive {
                        Text("以上为本次监听使用的名单，重新开始监听时按所选来源群刷新。")
                            .font(Koi.sans(9)).foregroundStyle(Koi.ink3)
                    }
                    Button("刷新名单") { model.checkEnvironment() }
                        .koiButton(compact: true)
                        .disabled(model.isBusy || model.isActive)
                }
                .padding(.vertical, 10)
            }
        }
    }

    private func accountLabel(_ account: AccountConnection) -> some View {
        HStack(spacing: 6) {
            if account.status == .checking { ProgressView().controlSize(.mini) }
            if account.status == .error {
                Image(systemName: "exclamationmark.circle").foregroundStyle(Koi.cinnabar)
            }
            Text(account.displayName)
                .font(Koi.sans(10))
                .foregroundStyle(account.status == .error ? Koi.cinnabar : Koi.ink3)
        }
        .help(account.explanation)
    }

    private func groupRow(_ title: String, detail: String, kind: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(Koi.sans(11, weight: .medium))
            Text(detail).font(Koi.sans(9.5)).foregroundStyle(Koi.ink3)
            HStack(spacing: 8) {
                DebouncedTextField(placeholder: "群名称", text: Binding(get: {
                    kind == "approval" ? model.settings.approvalGroup : model.settings.senderGroup
                }, set: { value in
                    model.updateGroupName(value, kind: kind)
                }))
                Button("查找并选择") { model.beginGroupSearch(kind: kind) }
                    .koiButton(compact: true)
                    .disabled(model.isBusy)
            }
            let selected = kind == "approval" ? model.settings.approvalGroupId : model.settings.senderGroupId
            if !selected.isEmpty {
                Label("已选择具体群聊", systemImage: "checkmark.circle")
                    .font(Koi.sans(9)).foregroundStyle(Koi.mintStrong)
            }
        }
        .padding(.vertical, 11)
    }

    // MARK: Gate

    private var gateSteps: [KoiRuleStep] {
        if model.settings.processWhileLocked {
            return [
                KoiRuleStep(title: "新消息"),
                KoiRuleStep(title: "锁屏时继续处理", tone: .accent),
                KoiRuleStep(title: "检查、审批、合并"),
            ]
        }
        if model.settings.lockedMessagePolicy == "queue" {
            return [
                KoiRuleStep(title: "新消息"),
                KoiRuleStep(title: "锁屏暂停", tone: .hold),
                KoiRuleStep(title: "入队"),
                KoiRuleStep(title: "解锁后继续", tone: .accent),
            ]
        }
        return [
            KoiRuleStep(title: "新消息"),
            KoiRuleStep(title: "锁屏暂停", tone: .hold),
            KoiRuleStep(title: "新消息直接丢弃"),
        ]
    }

    private var gate: some View {
        VStack(alignment: .leading, spacing: 24) {
            KoiRulePreview(steps: gateSteps)
            SettingsSection("锁屏时") {
                SettingsRow("继续处理审批", detail: "开启后，电脑锁屏时仍然执行审批与合并") {
                    SwitchControl(value: $model.settings.processWhileLocked)
                }
                if !model.settings.processWhileLocked {
                    KoiHairline()
                    SettingsRow("期间收到的新消息", detail: "暂存的消息在解锁后继续处理") {
                        messagePolicy($model.settings.lockedMessagePolicy)
                    }
                }
                Text(model.settings.processWhileLocked
                     ? "当前策略：锁屏时照常处理，手动暂停仍然有效。"
                     : model.settings.lockedMessagePolicy == "queue"
                     ? "当前策略：锁屏后暂停，新消息入队，解锁后继续。"
                     : "当前策略：锁屏后暂停，期间收到的新消息直接丢弃。")
                    .font(Koi.sans(9.5))
                    .foregroundStyle(Koi.ink3)
                    .padding(.vertical, 10)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SettingsSection("手动暂停时") {
                SettingsRow("期间收到的新消息", detail: "手动暂停独立于锁屏设置") {
                    messagePolicy($model.settings.pausedMessagePolicy)
                }
                Text("已有队列会保留。丢弃的新消息不会在恢复后补做，也不会标记已读或添加收到。")
                    .font(Koi.sans(9.5)).foregroundStyle(Koi.ink3)
                    .padding(.vertical, 10)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SettingsSection("队列与并发") {
                SettingsRow("每条消息的 MR 并发数量", detail: "同一条消息内并发；不同消息依次处理") {
                    NumberControl(value: $model.settings.maxConcurrentMrs, range: 1...16, suffix: "个")
                }
                KoiHairline()
                SettingsRow("待处理队列容量", detail: "按钉钉消息数量计算") {
                    NumberControl(value: $model.settings.queueCapacity, range: 1...10000, suffix: "条")
                }
                KoiHairline()
                SettingsRow("队列已满时") {
                    KoiSelect(
                        choices: [KoiChoice("reject_new", "丢弃新消息"),
                                  KoiChoice("drop_oldest", "移除最早的未开始消息")],
                        selection: $model.settings.queueOverflowPolicy,
                        width: 225
                    )
                }
                KoiHairline()
                SettingsRow("最长等待时间", detail: "0 分钟表示不过期；恢复后会先检查是否过期") {
                    NumberControl(
                        value: Binding(get: { model.settings.maxQueueAgeSeconds / 60 },
                                       set: { model.settings.maxQueueAgeSeconds = $0 * 60 }),
                        range: 0...10080, suffix: "分钟"
                    )
                }
            }
            Text("队列仅保留在本次运行中。停止监听或退出应用后，未执行的请求不会自动恢复。")
                .font(Koi.sans(9.5)).foregroundStyle(Koi.ink3)
        }
    }

    private func messagePolicy(_ value: Binding<String>) -> some View {
        KoiSelect(
            choices: [KoiChoice("queue", "入队待处理"), KoiChoice("discard", "直接丢弃")],
            selection: value,
            width: 170
        )
    }

    // MARK: Receipt

    private var receipt: some View {
        VStack(alignment: .leading, spacing: 24) {
            KoiRulePreview(steps: [
                KoiRuleStep(title: "MR 完成"),
                KoiRuleStep(title: model.settings.receivedCondition == "any_owned_merge" ? "至少一个本人合并" : "全部成功且本人合并"),
                KoiRuleStep(title: model.settings.sendReceived ? "添加收到" : "不添加收到", tone: .accent),
            ])
            SettingsSection("执行账号") {
                SettingsRow("为自己创建的 MR 使用备用账号", detail: "未配置备用账号时，自己创建的 MR 会跳过") {
                    SwitchControl(value: $model.settings.useFallbackForOwnMr)
                }
                KoiHairline()
                VStack(alignment: .leading, spacing: 8) {
                    Text("备用账号 Token").font(Koi.sans(11, weight: .medium))
                    Text("此账号负责审批和合并自己创建的 MR。Token 保存在普通 JSON 配置中。")
                        .font(Koi.sans(9.5)).foregroundStyle(Koi.ink3)
                    DebouncedTextField(placeholder: "可选", text: $model.settings.fallbackToken, monospaced: true, secure: true)
                }
                .padding(.vertical, 11)
            }
            SettingsSection("消息回执") {
                SettingsRow("开始处理时标记已读", detail: "排队和丢弃时不标记已读") {
                    SwitchControl(value: $model.settings.markRead)
                }
                KoiHairline()
                SettingsRow("处理后添加收到表态") {
                    SwitchControl(value: $model.settings.sendReceived)
                }
                if model.settings.sendReceived {
                    KoiHairline()
                    SettingsRow("添加收到的条件") {
                        KoiSelect(
                            choices: [KoiChoice("any_owned_merge", "至少一个 MR 由本人合并"),
                                      KoiChoice("all_succeeded_and_owned", "全部成功且包含本人合并")],
                            selection: $model.settings.receivedCondition,
                            width: 235
                        )
                    }
                    KoiHairline()
                    SettingsRow("将备用账号的合并计入本人结果", detail: "用于判断上方的收到条件") {
                        SwitchControl(value: $model.settings.includeFallbackForReceived)
                    }
                }
            }
            Text("每个 MR 都会查询当前状态、审批、请求合并，并确认 GitLab 的实际结果。")
                .font(Koi.sans(9.5)).foregroundStyle(Koi.ink3)
        }
    }

    // MARK: Watch

    private var watch: some View {
        VStack(alignment: .leading, spacing: 24) {
            KoiRulePreview(steps: [
                KoiRuleStep(title: "登录 Mac"),
                KoiRuleStep(title: model.settings.startOnLaunch ? "自动监听" : "手动开始", tone: .hold),
                KoiRuleStep(title: "菜单栏运行", tone: .accent),
            ])
            SettingsSection("通知") {
                SettingsRow("允许系统通知", detail: "首次开始监听时申请 macOS 通知权限") {
                    SwitchControl(value: $model.settings.notificationsEnabled)
                }
                if model.settings.notificationsEnabled {
                    KoiHairline()
                    SettingsRow("开始处理请求时") { SwitchControl(value: $model.settings.notifyOnRequest) }
                    KoiHairline()
                    SettingsRow("处理成功时") { SwitchControl(value: $model.settings.notifyOnSuccess) }
                    KoiHairline()
                    SettingsRow("处理异常时", detail: "包括处理失败、部分完成和消息无效") {
                        SwitchControl(value: $model.settings.notifyOnFailure)
                    }
                }
            }
            SettingsSection("外观") {
                SettingsRow("界面外观") {
                    KoiSelect(
                        choices: [KoiChoice("system", "跟随系统"),
                                  KoiChoice("light", "浅色"),
                                  KoiChoice("dark", "深色")],
                        selection: $model.settings.appearance,
                        width: 170
                    )
                }
            }
            SettingsSection("启动") {
                SettingsRow("登录 Mac 时打开跃鲤", detail: model.loginItemDetail) {
                    SwitchControl(value: Binding(get: { model.settings.launchAtLogin }, set: model.setLaunchAtLogin))
                        .disabled(model.updatingLoginItem)
                }
                KoiHairline()
                SettingsRow("打开应用后自动开始监听", detail: "关闭时，需要手动点击开始监听") {
                    SwitchControl(value: $model.settings.startOnLaunch)
                }
                KoiHairline()
                SettingsRow("打开应用时显示工作台", detail: "默认关闭，仅在菜单栏运行；点击菜单栏图标可打开工作台和设置") {
                    SwitchControl(value: $model.settings.showWorkbenchOnLaunch)
                }
            }
            SettingsSection("活动记录") {
                SettingsRow("保留最近的请求", detail: "仅存于内存，退出后清空；排队和进行中的任务始终保留") {
                    NumberControl(value: $model.settings.activityLimit, range: 50...3000, suffix: "条")
                }
            }

            DisclosureGroup(isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 24) {
                    SettingsSection("等待与重试") {
                        SettingsRow("默认命令超时") {
                            NumberControl(value: $model.settings.commandTimeoutSeconds, range: 5...600, suffix: "秒")
                        }
                        KoiHairline()
                        SettingsRow("合并结果确认窗口") {
                            NumberControl(value: $model.settings.mergeTimeoutSeconds, range: 5...3600, suffix: "秒")
                        }
                        KoiHairline()
                        SettingsRow("合并状态查询间隔") {
                            NumberControl(value: $model.settings.mergePollSeconds, range: 1...60, suffix: "秒")
                        }
                        KoiHairline()
                        SettingsRow("最大尝试次数", detail: "包括第一次请求") {
                            NumberControl(value: $model.settings.maxAttempts, range: 1...10, suffix: "次")
                        }
                        KoiHairline()
                        SettingsRow("重试等待间隔", detail: "按顺序使用，之后重复最后一个间隔") {
                            DelayEditor(values: $model.settings.retryDelays)
                        }
                        KoiHairline()
                        SettingsRow("连接重试等待间隔", detail: "秒，英文逗号分隔") {
                            DelayEditor(values: $model.settings.reconnectDelays)
                        }
                    }
                    SettingsSection("运行组件") {
                        executableRow("钉钉组件", value: $model.settings.dwsPath)
                        KoiHairline()
                        executableRow("GitLab 组件", value: $model.settings.glabPath)
                        Text("留空优先使用应用内置组件，也会查找本机常用安装位置。")
                            .font(Koi.sans(9.5)).foregroundStyle(Koi.ink3).padding(.vertical, 10)
                    }
                    SettingsSection("诊断") {
                        SettingsRow("显示底层调试信息", detail: "只在运行详情中显示，不生成日志文件") {
                            SwitchControl(value: $model.settings.debugOutput)
                        }
                    }
                    SettingsSection("默认设置") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("恢复执行策略、审批回执、通知和超时。保留账号、群聊、组件路径及启动选项。")
                                .font(Koi.sans(9.5)).foregroundStyle(Koi.ink3)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 8) {
                                Button("恢复行为默认值") {
                                    beforeRestore = model.settings
                                    model.restoreBehaviorDefaults()
                                }
                                .koiButton(compact: true)
                                if let previous = beforeRestore {
                                    Button("撤销恢复") {
                                        model.settings = previous
                                        beforeRestore = nil
                                    }
                                    .koiButton(compact: true)
                                }
                            }
                        }
                        .padding(.vertical, 12)
                    }
                }
                .padding(.top, 14)
            } label: {
                HStack(spacing: 8) {
                    Text("高级参数").font(Koi.sans(10.5, weight: .medium)).foregroundStyle(Koi.ink2)
                    Text("等待、重试与运行组件").font(Koi.sans(9)).foregroundStyle(Koi.ink3)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .tint(Koi.ink2)
        }
    }

    private func executableRow(_ title: String, value: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(Koi.sans(11, weight: .medium))
            HStack(spacing: 8) {
                DebouncedTextField(placeholder: "自动选择", text: value, monospaced: true, fontSize: 10)
                Button("选择") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = false
                    panel.allowsMultipleSelection = false
                    panel.begin { response in
                        if response == .OK, let url = panel.url {
                            value.wrappedValue = url.path
                        }
                    }
                }
                .koiButton(compact: true)
            }
        }
        .padding(.vertical, 11)
    }
}

// MARK: - Shared settings controls

struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(Koi.accent.opacity(0.65))
                    .frame(width: 3, height: 3)
                Text(title)
                    .font(Koi.mono(8.5, weight: .medium))
                    .tracking(0.7)
                    .foregroundStyle(Koi.ink2)
                Rectangle().fill(Koi.line).frame(height: 1)
            }
            .padding(.bottom, 2)
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct SettingsRow<Control: View>: View {
    let title: String
    let detail: String
    @ViewBuilder var control: Control
    init(_ title: String, detail: String = "", @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(Koi.sans(11, weight: .medium)).foregroundStyle(Koi.ink)
                if !detail.isEmpty {
                    Text(detail)
                        .font(Koi.sans(9.5))
                        .foregroundStyle(Koi.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 9) { control }
                .font(Koi.sans(10))
        }
        .padding(.vertical, 12)
        .frame(minHeight: 46)
    }
}

struct SwitchControl: View {
    @Binding var value: Bool
    var body: some View {
        Toggle("", isOn: $value)
            .toggleStyle(KoiSwitchToggleStyle())
            .labelsHidden()
    }
}

struct NumberControl: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    let suffix: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 5) {
            stepButton("minus", enabled: value > range.lowerBound) {
                value = max(range.lowerBound, value - 1)
            }
            TextField("", value: $value, format: .number.grouping(.never))
                .textFieldStyle(.plain)
                .font(Koi.mono(10, weight: .medium))
                .foregroundStyle(Koi.ink)
                .multilineTextAlignment(.trailing)
                .padding(.horizontal, 7)
                .frame(width: 54, height: 26)
                .background(Koi.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Koi.line, lineWidth: 0.8))
                .focused($focused)
                .onSubmit(commit)
                .onChange(of: focused) { _, isFocused in
                    if !isFocused { commit() }
                }
            stepButton("plus", enabled: value < range.upperBound) {
                value = min(range.upperBound, value + 1)
            }
            Text(suffix).font(Koi.sans(9)).foregroundStyle(Koi.ink3)
                .frame(minWidth: 20, alignment: .leading)
        }
    }

    private func commit() {
        value = min(max(value, range.lowerBound), range.upperBound)
    }

    private func stepButton(_ icon: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(enabled ? Koi.ink2 : Koi.ink3.opacity(0.45))
                .frame(width: 21, height: 21)
                .background(Koi.surface, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Koi.line, lineWidth: 0.7))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(icon == "minus" ? "减少" : "增加")
        .disabled(!enabled)
    }
}

struct DelayEditor: View {
    @Binding var values: [Int]
    @State private var text = ""
    @State private var invalid = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 6) {
                TextField("2, 5", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(Koi.mono(9))
                    .frame(width: 140)
                    .focused($focused)
                    .onSubmit(apply)
                    .onChange(of: focused) { _, isFocused in
                        if !isFocused { commitOnBlur() }
                    }
                Button(action: apply) { Image(systemName: "checkmark") }
                    .koiIconButton(size: 24)
                    .help("应用间隔")
            }
            if invalid {
                Text("请输入 1–300 的秒数").font(Koi.sans(8.5)).foregroundStyle(Koi.cinnabar)
            }
        }
        .onAppear { text = formatted }
        .onChange(of: values) { _, _ in
            text = formatted
            invalid = false
        }
    }

    private var formatted: String {
        values.map(String.init).joined(separator: ", ")
    }

    private func commitOnBlur() {
        // An untouched or emptied field should not turn into a validation
        // error just because focus moved elsewhere; show the applied values.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == formatted {
            text = formatted
            invalid = false
            return
        }
        apply()
        if invalid { text = formatted; invalid = false }
    }

    private func apply() {
        let components = text.split(separator: ",", omittingEmptySubsequences: false)
        let parsed = components.compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        invalid = parsed.isEmpty || parsed.count != components.count || parsed.count > 10 || parsed.contains { !(1...300).contains($0) }
        if !invalid {
            values = parsed
            text = parsed.map(String.init).joined(separator: ", ")
        }
    }
}

// MARK: - Sheets

struct GroupPickerSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text("选择群聊").font(Koi.display(20, weight: .semibold))
                Spacer()
                Button("取消") {
                    model.cancelGroupSearch()
                    dismiss()
                }
                    .koiButton(compact: true)
                    .keyboardShortcut(.cancelAction)
            }
            Text("使用当前钉钉账号搜索到的群聊。重名时请选择对应的群。")
                .font(Koi.sans(10.5)).foregroundStyle(Koi.ink3)
            if model.searchingGroups {
                ProgressView("正在查找群聊")
                    .font(Koi.sans(10.5))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.groupOptions.isEmpty {
                Text(model.errorMessage ?? "没有找到匹配的群聊，请调整名称后再试。")
                    .font(Koi.sans(10.5)).foregroundStyle(Koi.ink3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(model.groupOptions) { item in
                            Button { model.selectGroup(item) } label: {
                                HStack(spacing: 11) {
                                    Image(systemName: "person.2")
                                        .foregroundStyle(Koi.mintStrong)
                                        .frame(width: 26)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.title).font(Koi.sans(11.5, weight: .medium))
                                        Text("\(item.count) 位成员 · \(item.id.suffix(12))")
                                            .font(Koi.mono(9)).foregroundStyle(Koi.ink3)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 8))
                                        .foregroundStyle(Koi.ink3)
                                }
                                .padding(11)
                                .background(Koi.paper2, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Koi.line, lineWidth: 0.8))
                            }
                            .buttonStyle(NavigationButtonStyle())
                        }
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 520, height: 400)
        .background(KoiBackground())
        .onDisappear {
            if model.searchingGroups {
                model.cancelGroupSearch()
            }
        }
    }
}

struct AuthSheet: View {
    @EnvironmentObject var model: AppModel
    @State private var input = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(model.authService == "dingtalk" ? "登录钉钉" : "登录 GitLab")
                    .font(Koi.display(20, weight: .semibold))
                Spacer()
                if model.authStatus == "running" { ProgressView().controlSize(.small) }
            }
            Text(model.authStatus == "running"
                 ? "在浏览器中完成官方授权，授权结果会自动返回。"
                 : model.authStatus == "completed"
                 ? "授权流程已结束，可以检查连接。"
                 : "授权未完成。可以查看返回信息，或直接在设置中填写 GitLab Token。")
                .font(Koi.sans(10.5)).foregroundStyle(Koi.ink3)
            ScrollView {
                Text(model.authText.isEmpty ? (model.errorMessage ?? "正在打开授权流程…") : model.authText)
                    .font(Koi.mono(9.5))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .frame(height: 230)
            .background(Koi.wash, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            if model.authStatus == "running" {
                HStack(spacing: 8) {
                    TextField("授权流程需要输入时，在这里填写", text: $input)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(sendInput)
                    Button("回车", action: sendInput).koiButton(compact: true)
                }
            }
            HStack(spacing: 8) {
                if model.authStatus == "running" {
                    Button("取消授权") {
                        model.cancelAuth()
                    }
                    .koiButton(compact: true)
                }
                Spacer()
                Button("完成") {
                    model.showAuth = false
                    if model.authStatus == "completed" { model.checkEnvironment() }
                }
                .koiButton(prominent: true, compact: true)
                .disabled(model.authStatus == "running")
            }
        }
        .padding(24)
        .frame(width: 570)
        .background(KoiBackground())
        .interactiveDismissDisabled(model.authStatus == "running")
    }

    private func sendInput() {
        model.sendAuthInput(input + "\r")
        input = ""
    }
}

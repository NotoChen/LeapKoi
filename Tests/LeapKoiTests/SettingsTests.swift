#if canImport(XCTest)
import XCTest
@testable import LeapKoi
#else
import Foundation
// The same checks also run on Macs with Command Line Tools and no XCTest SDK.
class XCTestCase {}
func XCTAssertEqual<T: Equatable>(_ actual: T, _ expected: T, file: StaticString = #file, line: UInt = #line) {
    precondition(actual == expected, "Expected \(expected), got \(actual)", file: file, line: line)
}
func XCTAssertTrue(_ value: Bool, file: StaticString = #file, line: UInt = #line) { precondition(value, file: file, line: line) }
func XCTAssertFalse(_ value: Bool, file: StaticString = #file, line: UInt = #line) { precondition(!value, file: file, line: line) }
func XCTAssertNotNil<T>(_ value: T?, file: StaticString = #file, line: UInt = #line) { precondition(value != nil, file: file, line: line) }
func XCTAssertNil<T>(_ value: T?, file: StaticString = #file, line: UInt = #line) { precondition(value == nil, file: file, line: line) }
#endif

final class SettingsTests: XCTestCase {
    func testJSONRoundTripKeepsIndependentPoliciesAndPlainToken() throws {
        var settings = AppSettings()
        settings.processWhileLocked = true
        settings.lockedMessagePolicy = "discard"
        settings.pausedMessagePolicy = "queue"
        settings.queueOverflowPolicy = "reject_new"
        settings.receivedCondition = "any_owned_merge"
        settings.launchAtLogin = false
        settings.startOnLaunch = false
        settings.showWorkbenchOnLaunch = true
        settings.gitlabToken = "fixture-token"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("settings.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try settings.save(to: file)
        let loaded = try AppSettings.load(from: file)
        XCTAssertEqual(loaded, settings)
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("fixture-token"))
        XCTAssertTrue(text.contains("max_concurrent_mrs"))
        XCTAssertTrue(text.contains("use_fallback_for_own_mr"))
    }

    func testPartialConfigurationGetsDefaults() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("{\"locked_message_policy\":\"discard\"}".utf8).write(to: file)
        let loaded = try AppSettings.load(from: file)
        XCTAssertEqual(loaded.lockedMessagePolicy, "discard")
        XCTAssertEqual(loaded.pausedMessagePolicy, "discard")
        XCTAssertEqual(loaded.queueOverflowPolicy, "drop_oldest")
        XCTAssertEqual(loaded.receivedCondition, "all_succeeded_and_owned")
        XCTAssertTrue(loaded.launchAtLogin)
        XCTAssertTrue(loaded.startOnLaunch)
        XCTAssertEqual(loaded.showWorkbenchOnLaunch, false)
        XCTAssertEqual(loaded.maxConcurrentMrs, 3)
    }

    func testInvalidCapacityIsRejectedBeforeSaving() {
        var settings = AppSettings()
        settings.queueCapacity = 0
        XCTAssertNotNil(settings.validationIssue)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        do { try settings.save(to: file); preconditionFailure("Invalid config must not be saved") }
        catch { XCTAssertTrue(!FileManager.default.fileExists(atPath: file.path)) }
    }

    func testSavedConfigurationIsReadableOnlyByItsOwner() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = folder.appendingPathComponent("settings.json")
        defer { try? FileManager.default.removeItem(at: folder) }
        var settings = AppSettings()
        settings.gitlabToken = "fixture-token"
        try settings.save(to: file)
        let fileMode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        let folderMode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(fileMode?.intValue, 0o600)
        XCTAssertEqual(folderMode?.intValue, 0o700)
    }

    func testExistingLooseConfigurationIsTightenedOnLoad() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = folder.appendingPathComponent("settings.json")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{\"schema_version\":\(AppSettings.currentSchemaVersion)}".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        _ = try AppSettings.load(from: file)
        let fileMode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        let folderMode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(fileMode?.intValue, 0o600)
        XCTAssertEqual(folderMode?.intValue, 0o700)
    }

    func testConfigurationSchemaMustMatchTheApplication() throws {
        for version in [0, AppSettings.currentSchemaVersion + 1] {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
            defer { try? FileManager.default.removeItem(at: file) }
            try Data("{\"schema_version\":\(version)}".utf8).write(to: file)
            do {
                _ = try AppSettings.load(from: file)
                preconditionFailure("Schema \(version) must be rejected")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("配置"))
            }
        }
    }

    func testGitlabHostIsNormalizedAndStrictlyValidated() throws {
        XCTAssertEqual(AppSettings.normalizedGitlabHost("  Git2.SuperBoss.CC  "), "git2.superboss.cc")
        for invalid in ["", ".example.com", "example.com.", "a..b", "https://example.com",
                        "example.com/path", "-example.com", "example-.com", "exa mple.com"] {
            XCTAssertNil(AppSettings.normalizedGitlabHost(invalid))
        }
        var settings = AppSettings()
        settings.gitlabHost = " Git2.SuperBoss.CC "
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("settings.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try settings.save(to: file)
        XCTAssertEqual(try AppSettings.load(from: file).gitlabHost, "git2.superboss.cc")
    }

    func testTaskSnapshotsAndMRFailureStageSurviveUpdates() {
        var task = ApprovalTask(["id": "task", "sender": "测试",
                                 "conversation_title": "本次监听的群",
                                 "mrs": [["key": "project!1", "status": "approving"]]])
        task.merge(["status": "partial", "summary": "审批完成，合并失败"])
        task.mrs[0].merge(["status": "failed", "stage": "merge", "error": "冲突"])
        XCTAssertEqual(task.conversationTitle, "本次监听的群")
        XCTAssertEqual(task.mrs[0].stage, "merge")
        XCTAssertEqual(TaskFilter.completed.includes(task), true)
    }

    func testTaskUpdatesRetainMRDetailsAndPartialSuccess() {
        var task = ApprovalTask(["id": "task", "sender": "测试", "mrs": [["key": "project!1", "url": "https://example.test", "title": "保留标题"]]])
        task.merge(["status": "partial", "received": true, "merged_count": 1,
                    "mr_summaries": ["project!1：审批人 张三 · 合并人 李四"],
                    "error": "另一个 MR 失败"])
        XCTAssertEqual(task.mrs.first?.title, "保留标题")
        XCTAssertTrue(task.hasErrors)
        XCTAssertTrue(task.received)
        XCTAssertEqual(task.mergedCount, 1)
        XCTAssertEqual(task.mrSummaries.first, "project!1：审批人 张三 · 合并人 李四")
    }

    func testMRDetailsUseServerURLAndKeepItThroughProgressUpdates() {
        var mr = MRItem(["key": "erp/erp-core!42", "url": "https://git2.superboss.cc/erp/erp-core/-/merge_requests/42"])
        let serverURL = "https://git2.superboss.cc/erp/erp-core/merge_requests/42"
        mr.merge(["url": serverURL, "title": "修复页面跳转"])
        XCTAssertEqual(mr.url, serverURL)
        mr.merge(["status": "completed", "merged_by": "当前账号"])
        XCTAssertEqual(mr.url, serverURL)
        XCTAssertEqual(mr.title, "修复页面跳转")
        mr.merge(["url": ""])
        XCTAssertEqual(mr.url, serverURL)
    }

    func testSenderAvatarUpdatesKeepRequestAndMRState() {
        var task = ApprovalTask(["id": "task", "sender": "测试成员", "status": "running",
                                 "mrs": [["key": "project!1", "url": "https://example.test/mr"]]])
        XCTAssertEqual(task.senderAvatarURL, "")
        task.merge(["sender_avatar_url": "https://example.test/avatar.jpg"])
        XCTAssertEqual(task.senderAvatarURL, "https://example.test/avatar.jpg")
        XCTAssertEqual(task.status, "running")
        XCTAssertEqual(task.mrs.first?.key, "project!1")
        task.merge(["status": "completed"])
        XCTAssertEqual(task.senderAvatarURL, "https://example.test/avatar.jpg")
        XCTAssertEqual(task.sender, "测试成员")
    }

    func testConfirmedMergeReplacesErrorWithActualMerger() {
        var mr = MRItem(["key": "project!1", "status": "failed", "error": "HTTP 405", "actor": "当前账号"])
        mr.merge(["merged_by": "协作成员"])
        mr.merge(["status": "completed", "error": "", "owned_merge": false, "merge_owner_known": true])
        XCTAssertEqual(mr.status, "completed")
        XCTAssertEqual(mr.error, "")
        XCTAssertEqual(mr.actor, "当前账号")
        XCTAssertEqual(mr.mergeSummary, "合并人：协作成员")
        XCTAssertEqual(mr.ownedMerge, false)
    }

    func testConfirmedMergeWithoutMergerKeepsIdentityUnknown() {
        let mr = MRItem(["key": "project!1", "status": "completed", "actor": "当前账号"])
        XCTAssertEqual(mr.mergeSummary, "合并人：GitLab 未返回")
        XCTAssertEqual(mr.ownedMerge, false)
        let knownOther = MRItem(["key": "project!1", "status": "completed", "merged_by": "",
                                 "merge_owner_known": true, "owned_merge": false])
        XCTAssertEqual(knownOther.mergeSummary, "合并人：GitLab 未返回")
    }

    func testMergeFailuresDistinguishConflictsFromOtherErrors() {
        let conflict = MRItem(["key": "project!1", "status": "failed", "stage": "merge",
                               "error": "合并请求不可合并：存在合并冲突"])
        XCTAssertEqual(conflict.mergeFailureText, "合并冲突")
        let blocked = MRItem(["key": "project!1", "status": "failed", "stage": "merge",
                              "error": "HTTP 405 Method Not Allowed"])
        XCTAssertEqual(blocked.mergeFailureText, "合并失败")
        let task = ApprovalTask(["id": "failed", "sender": "成员", "status": "failed",
                                 "mrs": [["key": "project!1", "status": "failed", "stage": "merge",
                                          "error": "HTTP 405 Method Not Allowed"]]])
        XCTAssertEqual(task.flowStatusText, "合并失败")
    }

    func testApprovalAndMergeSummariesListActualPeople() {
        var mr = MRItem(["key": "project!1", "status": "completed"])
        mr.merge(["approvers": ["张三", "李四"], "approvals_known": true, "approved_by_own": false])
        XCTAssertEqual(mr.approvalSummary, "审批人：张三、李四")
        mr.merge(["approvers": ["张三", "当前账号"], "approved_by_own": true,
                  "merged_by": "当前账号", "merge_owner_known": true, "owned_merge": true])
        XCTAssertEqual(mr.approvalSummary, "审批人：张三、当前账号")
        XCTAssertEqual(mr.mergeSummary, "合并人：当前账号")
    }

    func testApprovalAndMergeIdentityUnknownStatesAreExplicit() {
        let unloaded = MRItem(["key": "project!1", "status": "completed"])
        XCTAssertEqual(unloaded.approvalSummary, "审批人：未获取")
        var knownEmpty = MRItem(["key": "project!1"])
        knownEmpty.merge(["approvals_known": true])
        XCTAssertEqual(knownEmpty.approvalSummary, "审批人：GitLab 未返回")
        var namedWithoutOwner = MRItem(["key": "project!1"])
        namedWithoutOwner.merge(["merged_by": "同事"])
        XCTAssertEqual(namedWithoutOwner.mergeSummary, "合并人：同事")
    }

    func testTaskUpdateKeepsSeparateMergeCounts() {
        var task = ApprovalTask(["id": "task", "sender": "测试"])
        task.merge(["status": "completed", "approved_count": 1, "merged_count": 3,
                    "owned_merge_count": 1, "other_merge_count": 1, "unknown_merge_count": 1])
        XCTAssertEqual(task.approvedCount, 1)
        XCTAssertEqual(task.mergedCount, 3)
        XCTAssertEqual(task.ownedMergeCount, 1)
        XCTAssertEqual(task.otherMergeCount, 1)
        XCTAssertEqual(task.unknownMergeCount, 1)
    }

    func testMRSummaryFollowsBackgroundApproverRefresh() {
        var task = ApprovalTask([
            "id": "task", "sender": "测试",
            "mrs": [[
                "key": "project!1", "status": "completed", "merged_by": "协作成员",
                "merge_owner_known": true, "owned_merge": false,
                "approvers": ["张三"], "approvals_known": true, "approved_by_own": false,
            ]],
        ])
        XCTAssertEqual(
            task.resolvedMRSummaries,
            ["project!1：审批人 张三 · 合并人 协作成员"]
        )
        task.mrs[0].merge(["approvers": ["张三", "当前账号"], "approved_by_own": true])
        XCTAssertEqual(
            task.resolvedMRSummaries,
            ["project!1：审批人 张三、当前账号 · 合并人 协作成员"]
        )
    }

    func testMRCountUsesAvailableSummaryWhenDetailsAreMissing() {
        var task = ApprovalTask(["id": "task", "sender": "测试", "status": "completed",
                                 "mr_summaries": ["project!1：审批人 张三 · 合并人 李四",
                                                  "project!2：审批人 张三 · 合并人 李四"]])
        XCTAssertEqual(task.mrCount, 2)
        XCTAssertEqual(task.mrCountText, "2 个 MR")
        task.mrSummaries = []
        XCTAssertEqual(task.mrCountText, "0 个 MR")
        task.status = "queued"
        XCTAssertEqual(task.mrCountText, "等待解析")
    }

    func testTokenValidationAndSafeOpenURLRejectUnsafeInputs() {
        var settings = AppSettings()
        settings.gitlabToken = "tok\nheader: bad"
        XCTAssertNotNil(settings.validationIssue)
        settings.gitlabToken = "中文令牌"
        XCTAssertNotNil(settings.validationIssue)
        settings.gitlabToken = "glpat-valid123"
        XCTAssertNil(settings.validationIssue)

        var mr = MRItem(["key": "erp/core!1", "url": "javascript:alert(1)"])
        XCTAssertNil(mr.safeOpenURL(gitlabHost: "git2.superboss.cc"))
        mr.merge(["url": "https://evil.example/erp/core/-/merge_requests/1"])
        XCTAssertNil(mr.safeOpenURL(gitlabHost: "git2.superboss.cc"))
        mr.merge(["url": "https://git2.superboss.cc/erp/core/-/merge_requests/1"])
        XCTAssertEqual(mr.safeOpenURL(gitlabHost: "git2.superboss.cc")?.absoluteString,
                       "https://git2.superboss.cc/erp/core/-/merge_requests/1")
    }
}

#if !canImport(XCTest)
@main struct ModelChecks {
    @MainActor static func main() async throws {
        let tests = SettingsTests()
        try tests.testJSONRoundTripKeepsIndependentPoliciesAndPlainToken()
        try tests.testPartialConfigurationGetsDefaults()
        tests.testInvalidCapacityIsRejectedBeforeSaving()
        try tests.testSavedConfigurationIsReadableOnlyByItsOwner()
        try tests.testExistingLooseConfigurationIsTightenedOnLoad()
        try tests.testConfigurationSchemaMustMatchTheApplication()
        try tests.testGitlabHostIsNormalizedAndStrictlyValidated()
        tests.testTaskSnapshotsAndMRFailureStageSurviveUpdates()
        tests.testTaskUpdatesRetainMRDetailsAndPartialSuccess()
        tests.testMRDetailsUseServerURLAndKeepItThroughProgressUpdates()
        tests.testSenderAvatarUpdatesKeepRequestAndMRState()
        tests.testConfirmedMergeReplacesErrorWithActualMerger()
        tests.testConfirmedMergeWithoutMergerKeepsIdentityUnknown()
        tests.testMergeFailuresDistinguishConflictsFromOtherErrors()
        tests.testApprovalAndMergeSummariesListActualPeople()
        tests.testApprovalAndMergeIdentityUnknownStatesAreExplicit()
        tests.testTaskUpdateKeepsSeparateMergeCounts()
        tests.testMRSummaryFollowsBackgroundApproverRefresh()
        tests.testMRCountUsesAvailableSummaryWhenDetailsAreMissing()
        tests.testTokenValidationAndSafeOpenURLRejectUnsafeInputs()
        print("20 native model checks passed")
        try await AvatarTests().testListAndDetailShareTheDownloadedImage()
        try await AvatarTests().testMissingOrInvalidImageReturnsThePlaceholderState()
        AvatarTests().testAvatarHostAllowlistRejectsUnsafeURLs()
        AvatarTests().testGitLabAvatarHostsAreAllowedOnlyForTheConfiguredHost()
        print("4 native avatar loading checks passed")
        let app = AppModelTests()
        try app.testLegacyConfigurationMigratesOnce()
        try app.testStartupReadsAccountsWithoutStartingListener()
        try app.testOneAccountFailureKeepsOtherIdentityAndErrorDetail()
        try app.testOpeningSettingsDuringStartupDefersProfileLoadUntilOperationFinishes()
        try app.testAutoStartWaitsForBothAccountsAndReleasedOperation()
        try app.testPendingProfilesLoadBeforeAutoStartAndListeningDoesNotStayBusy()
        try await app.testChangedProfileRejectsOldResultsAndRefreshesAfterDebounce()
        try app.testWorkerExitEndsLoadingAndRefreshRestartsHandshake()
        try app.testWorkerLaunchFailureDoesNotLeaveAccountsLoading()
        try app.testSuccessfulLoginRefreshesAccountsAfterOperationIsReleased()
        try app.testManualCheckAfterEngineExitWaitsForStartupRead()
        try app.testQuitDuringStartupDoesNotRunPendingAutoStartOrProfiles()
        try app.testRejectedAccountReadCanBeRetriedWithoutStuckLoading()
        try app.testMenuOnlyStartupStartsOnceWithoutShowingWorkbench()
        try app.testWorkbenchLaunchOptInOpensOnceAndKeepsManualListeningChoice()
        try await app.testStartupRegistersLoginItemAndDisablingItPersists()
        try await app.testLoginItemFailureDoesNotBlockAutoListening()
        try await app.testPendingLoginApprovalIsShownAsPending()
        try await app.testUnexpectedWorkerExitRestartsEngineWithoutStartingListener()
        try await app.testManualStopDoesNotRestartAnExitedWorker()
        try await app.testStopDuringStartupDoesNotRestartAnExitedWorker()
        try app.testStopDuringStartupReleasesBusyStateAndPendingAutoStart()
        try await app.testWorkerExitAfterListeningStoppedDoesNotRestart()
        try await app.testWorkerRestartResumesAnActiveListener()
        try await app.testWorkerRestartPreservesPendingCheckWithoutStartingListener()
        try await app.testListeningStateCancelsStartupTimeout()
        try await app.testWorkerRestartStopsAfterBoundedAttempts()
        try await app.testShortLivedWorkerDoesNotResetRestartBudget()
        try await app.testStableWorkerResetsRestartBudget()
        try app.testRejectedGroupSendDoesNotLeaveTheModelBusy()
        try app.testPendingTextEditIsFlushedBeforeGroupSearch()
        try app.testCompletedCountIncludesPartialTasks()
        try app.testVisibleTaskCachesFollowFilterAndSearchWithoutRescanningInViews()
        try app.testLogStoreKeepsTheNewestEntriesAndScopesThemToTheirTask()
        print("34 native startup, login-item and account checks passed")
        try app.testBothGroupSelectorsDisplayCandidatesAndSaveTheSelectedGroup()
        try app.testFailedGroupSearchCanBeRetriedAndAnEmptyResultEndsLoading()
        try app.testGroupSelectionWhileActiveSavesForNextStartAndKeepsTasks()
        try app.testGroupSearchFailureKeepsListeningPauseAndLockState()
        try app.testGroupResultFromPreviousAccountCannotBeSelected()
        try app.testLateGroupResultsCannotEndOrReplaceTheNextSearch()
        try app.testFinishingGroupSearchAfterStopDoesNotResumeListening()
        try app.testGroupCompletionWaitsForListenerExitBeforePendingAccountRefresh()
        try app.testSelectingRunningGroupOnlyFillsIdentityWithoutRestart()
        try app.testDifferentGroupWithSameNameRequiresRestartAndSelectingOriginalClearsIt()
        try app.testGroupSearchCancellationDoesNotChangeSettingsOrRestartState()
        try app.testResolvedGroupsBelongToStartupSnapshotAndIgnoreOldSessions()
        try app.testGroupIdentityMatchingPreservesConnectionAndPolicyChanges()
        try app.testEditingSameGroupNameRetainsSelection()
        try app.testTrimActivityKeepsNewestTasksAndEvictsOldest()
        try await app.testPausedStateResetsOnStopAndPreservesAcrossCrashRestart()
        try app.testCancelGroupSearchClearsBusyAndHistoryHydratesOnce()
        try await app.testRealEngineClientIPCHandshakeConfigureAndShutdown()
        SettingsWindowTests().testHostedSettingsKeepsNativeCloseButtonReachableAndClosesOnlySettings()
        print("19 native group selection, IPC and settings-window checks passed")
    }
}
#endif

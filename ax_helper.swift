import Cocoa
import ApplicationServices
import Darwin
import Foundation
import IOKit.ps
import IOKit.pwr_mgt

// MARK: - Exit codes
// 0: success
// 10: missing Accessibility permission
// 11: Gemini.app not installed or failed to launch / no main window / screen locked or asleep
// 12: failed to switch to Task mode / start new task
// 13: failed to connect folder (or target outside connected roots / no idle mounted conversation)
// 14: failed to input prompt or submit
// 20: action skipped due to window state (hidden/minimized)
// 2: invalid CLI arguments

let kGeminiBundleID = "com.google.GeminiMacOS" // 依据: /Applications/Gemini.app/Contents/Info.plist CFBundleIdentifier; 实测: v1.153.4.1690 一致
let kGeminiAppPath = "/Applications/Gemini.app" // 依据: 本机安装路径; 实测: 存在且可执行
let kDefaultPlistRelPath = "Library/Preferences/com.google.GeminiMacOS.plist" // 依据: Gemini.app UserDefaults 域 com.google.GeminiMacOS; 实测: 按账号别名存 <user_alias>_connected_folders_bookmarks
let kDefaultAccountConfigRelPath = "Library/Application Support/com.google.GeminiMacOS/account_config" // 依据: Gemini.app argo.auth.AccountManagerConfig protobuf; 实测: field 4 为 active_user_alias（如 user1/user2/user3）
let kConnectedFoldersPlistKeySuffix = "_connected_folders_bookmarks" // 依据: 实测多账号 plist 确认按账号别名分键存储 (<user_alias>_connected_folders_bookmarks)
let kRecommendedRoots: [String] = { // 依据: 默认推荐父目录，可用 GEMINI_APP_RUN_PARENT_ROOTS 覆盖
    if let raw = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PARENT_ROOTS"], !raw.isEmpty {
        let parts = raw.split { $0 == ":" || $0 == "," }.map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if !parts.isEmpty { return parts }
    }
    return [
        NSHomeDirectory() + "/work",
        NSHomeDirectory() + "/Projects",
    ]
}() // 默认推荐父目录，可用 GEMINI_APP_RUN_PARENT_ROOTS 覆盖

let kDefaultMaxAXDepth = 25 // 依据: 继承原 ax_helper.swift 对 Gemini v1.153 AX 树深度预留; 实测: 目标控件均在 depth<=18 命中; 未验证: 大版本 UI 改版后是否需调大
let kDefaultPollIntervalMs: UInt32 = 80 // 依据: 兼顾 AX IPC 开销与响应速度; 实测: 正常负载下每轮查询 <30ms; 未验证: 15 槽并发高负载下是否需微调
let kMenuPollIntervalMs: UInt32 = 25 // 依据: 仅在显式 prepare-pool / --allow-folder-menu 建槽时轮询 AXMenu; 实测: 20-30ms 轮询可快速点选关闭; 未验证: 满载时最优间隔
let kFolderMenuPressTimeoutSec: Float = 4.0 // 依据: ConnectedFolderNSMenu 走同步 NSMenu.popUp 会阻塞 AXPress 返回,仅限显式建槽路径使用; 实测: 点选后 0.34-0.61s 返回; 未验证: 目录 >50 个时耗时
let kFolderMenuAppearTimeoutSec: Double = 2.5 // 依据: 显式建槽路径等待 AXMenu 出现上限; 实测: 0.16-0.33s 出现; 未验证: 极高负载首次弹窗上限
let kMenuCloseWaitSec: Double = 3.0 // 依据: 显式建槽路径点选或取消菜单后等待异步 AXPress 收尾; 实测: 0.16-0.27s 返回; 未验证: 异常卡死场景
let kMainWindowMinHeight: CGFloat = 200 // 依据: 过滤迷你对话/工具浮层窗口; 实测: 主窗口高度 882-893px; 未验证: 极小缩放窗口
let kAppLaunchTimeoutSec: Double = 15.0 // 依据: 冷启动 Gemini.app 预留; 实测: 已运行时 0s; 未验证: 冷机首次启动耗时
let kWindowAppearTimeoutSec: Double = 5.0 // 依据: 无主窗口时后台重建主窗口等待上限; 实测: 已有窗口 0s; 未验证: 关窗重建极限耗时
let kModeSwitchTimeoutSec: Double = 4.0 // 依据: 新建对话与切任务模式等待 AX 树刷新; 实测: 0.25-0.35s 完成; 未验证: 慢网/高负载上限
let kSendEnableTimeoutSec: Double = 3.0 // 依据: AXValue 写入后等待 send_button 启用; 实测: 0.2-0.3s 启用; 未验证: 超长提示词场景
let kSubmitVerifyHalfTimeoutSec: Double = 2.5 // 依据: 首次按发送后确认已提交,超时后台重试一次(总 5s); 实测: 0.5-0.8s 出现 stop_button 且输入框清空; 未验证: 网络抖动场景
let kBackupPromptPostDispatchWaitSec: Double = 1.5 // 依据: 派发后短窗检测立即弹出的备份上限提示卡片,同时不拖慢并发派发锁; 实测: 晚弹卡片由轮询阶段 dismiss-backup-prompt 兜底; 未验证: 不同体量目录首次弹窗延迟分布
let kSkipPostWaitSettleUs: UInt32 = 150_000 // 依据: 12-11 并发锁优化，--skip-post-wait 模式下点击发送后仅等待 150ms 让 SwiftUI 接收点击即放锁，其余等生成开始与晚弹备份卡片移到锁外轮询阶段处理
let kSkipPostWaitQuickVerifySec: Double = 0.3 // 依据: 12-11 并发锁优化，--skip-post-wait 模式下锁内快速确认窗口上限 0.3s，不阻塞后续高优状态查询与停对话
let kBackupPromptDismissWaitSec: Double = 2.0 // 依据: 后台 AXPress「继续」后等待备份上限卡片消失确认; 实测: AXPress 后 SwiftUI 卡片 0.2-0.5s 移除; 未验证: 高负载极限刷新耗时
let kSidebarToggleTimeoutSec: Double = 1.5 // 依据: 侧边栏折叠时后台按 sidebar_toggle 等待会话列表出现; 实测: 0.2-0.4s 展开; 未验证: 高负载极限耗时
let kConvSwitchTimeoutSec: Double = 1.5 // 依据: 侧边栏 AXPress 切换会话后等待输入区与挂载标签就绪; 实测: 0.25-0.5s 渲染完成; 未验证: 长对话渲染上限
let kSidebarScrollParentMaxHops = 12 // 依据: 从 sidebar.conversation 按钮沿 AXParent 向上找侧栏 AXScrollArea 的最大层数; 未验证: 大版本嵌套加深时需调大
let kSidebarScrollStep: Double = 0.08 // 依据: 侧栏懒加载每屏约 20 条,按 0.08 步进约 13 步覆盖全表且相邻屏有重叠不漏项; 未验证: 超过 300 条会话时需调小步长
let kSidebarMaxScrollSteps = 25 // 依据: 侧栏滚动查找最大步数上限,防止异常滚动条死循环并控制单次查询耗时在 4s 内; 未验证: 超长历史列表场景
let kSidebarScrollSettleUs: UInt32 = 150_000 // 依据: 调整 AXVerticalScrollBar 后等待 SwiftUI 懒加载列表渲染新行的时间(150ms); 未验证: 高负载下是否需加长
let kSidebarScrollRestoreUs: UInt32 = 100_000 // 依据: 还原侧栏滚动位置后等待 AXValue 稳定再读回确认的时间(100ms); 未验证: 高负载下是否需加长
let kRenameMenuAppearTimeoutSec: Double = 2.0 // 依据: 侧栏会话打开菜单等待 AXMenu 出现上限，避免无菜单时拖慢派发
let kRenameFieldAppearTimeoutSec: Double = 4.5 // 依据: 点击重命名菜单项后等待标题输入框(AXTextField)出现上限，兼容刚派发消息渲染高峰
let kRenameConfirmWaitSec: Double = 1.5 // 依据: 提交新标题后等待输入框收起与侧栏标题刷新上限
let kRenameMenuScanDepth = 16 // 依据: 扫描主窗口与侧栏内 AXMenu 的深度上限，与 listSidebarConversations 一致
let kRenameMenuItemDepth = 8 // 依据: AXMenu 内部扫描 AXMenuItem 的深度上限，与 withBackgroundFolderMenu 一致
let kRenameParentMaxHops = 3 // 依据: 从 sidebar.conversation 按钮沿 AXParent 向上找行容器与更多按钮的最大层数
let kRenamePollIntervalMs: UInt32 = 40 // 依据: 侧栏重命名菜单与输入框轮询间隔 40ms，兼顾响应速度与 AX IPC 开销

let kExitCodeActionSkippedWindowState = 20 // 避开已占用的 15~19，作为首个空闲码供 rename-conv 隐藏/最小化跳过使用
let kPrevAXAppTimeoutSec: Float = 0.25 // 第三方前台应用仅读焦点元素，超短超时避免外部卡死拖慢桌面快照
let kAXTimeoutDismissBackupSec: Float = 0.8
let kAXTimeoutConvStatusSec: Float = 1.5
let kAXTimeoutStopSec: Float = 1.5
let kAXTimeoutRenameSec: Float = 1.5
let kAXTimeoutReadOnlySec: Float = 1.5
let kAXTimeoutDefaultActionSec: Float = 2.0
let kAXCircuitBreakThreshold: Int = 3 // 连续 -25205 (.cannotComplete) >=3 次熔断，防止卡死挂满外层硬超时
let kBackupScanMaxDepth: Int = 14
let kBackupScanMaxNodes: Int = 1500
let kBackupScanDeadlineSec: Double = 2.0
let kPhaseFlushNodeInterval: Int = 200
let kPhaseFlushMinIntervalSec: Double = 0.25
let kPhaseMaxFlushes: Int = 20
let kClamshellACRecheckDelayUs: UInt32 = 400_000 // AC 供电下纯盒盖初判补 1 次 400ms 复核，防止 Dock/DP 热插拔瞬态误判
let kScreenSaverOwnerNames: Set<String> = ["ScreenSaverEngine", "legacyScreenSaver", "loginwindow"]

struct JSONResult: Codable {
    var ok: Bool
    var code: Int
    var message: String?
    var error: String?
    var folder_mode: String?
    var mount_dir: String?
    var target_dir: String?
    var foreground_sec: Double?
    var prev_app: String?
    var window_title: String?
    var trusted: Bool?
    var gemini_running: Bool?
    var gemini_installed: Bool?
    var connected_folders: [String]?
    var active_user_alias: String?
    var recommended_roots: [String: Bool]?
    var backup_skipped: Bool?
    var conv_id: String?
    var dispatch_mode: String?
    var pool_all_busy: Bool?
    var invalid_convs: [String]?
    var desktop_restored: Bool?
    var gemini_prev_state: String?
    var restore_steps: [String]?
    var restore_sec: Double?
    var conv_found: Bool?
    var conv_scan_skipped: Bool?
    var in_progress: Bool?
    var needs_attention: Bool?
    var sidebar_busy: Bool?
    var has_stop_button: Bool?
    var sidebar_desc: String?
    var continued: Bool?
    var sidebar_scrolled: Bool?
    var sidebar_scroll_before: Double?
    var sidebar_scroll_after: Double?
    var press_fallback_selected: Bool?
    var stopped: Bool?
    var tool_allowed: String?
    var renamed: Bool?
    var conv_title: String?
    var skipped_reason: String?
    var model_tier: String?
    var model_readable: Bool?
    var model_changed: Bool?
    var available_models: [String]?
    var composer_ready: Bool?
    var composer_has_draft: Bool?
    var composer_draft_len: Int?
    var composer_draft_text: String?
    var slot_idle_ready: Bool?
    var step_timings_ms: [String: Double]?
    var screen_locked: Bool?
    var display_asleep: Bool?
    var password_required: Bool?
    var keybag_lock_state: Int?
    var grace_remaining_sec: Int?
    var screen_saver_running: Bool?
    var saver_probe_mode: String?
    var lock_signal_indeterminate: Bool?
    var window_unavailable_reason: String?
    var ax_ipc_degraded: Bool?
    var last_ax_phase: String?
    var last_ax_timeout_count: Int?
    var gate_ms: Double?
    var wake_ms: Double?
    var ax_scan_ms: Double?
}

// MARK: - PhaseTracker & Timing Metrics

final class PhaseTracker {
    var phaseFilePath: String? = nil
    var currentPhase: String = "init"
    var nodesVisited: Int = 0
    var flushCount: Int = 0
    var lastFlushNodes: Int = 0
    var lastFlushTs: Double = 0.0
    var gateMs: Double = 0.0
    var wakeMs: Double = 0.0
    var axScanStartTs: Double? = nil
    var axScanMs: Double? = nil
    var lastLockSnapshot: ScreenLockSleepSnapshot? = nil
    var lastUnavailableReason: String? = nil

    func configure(path: String?) {
        let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        phaseFilePath = trimmed.isEmpty ? nil : trimmed
    }

    func setPhase(_ phase: String, snapshot: ScreenLockSleepSnapshot? = nil, reason: String? = nil) {
        currentPhase = phase
        if let s = snapshot { lastLockSnapshot = s }
        if let r = reason { lastUnavailableReason = r }
        flush(force: true, isFinal: phase == "emit_exit")
    }

    func recordNode() {
        nodesVisited += 1
        guard phaseFilePath != nil else { return }
        // 节点级刷盘预留至少 1 次给 emit_exit，严格控制单次调用 <= 20 次写盘
        guard flushCount < (kPhaseMaxFlushes - 1) else { return }
        guard (nodesVisited - lastFlushNodes) >= kPhaseFlushNodeInterval else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard (now - lastFlushTs) >= kPhaseFlushMinIntervalSec else { return }
        flush(force: false, isFinal: false, now: now)
    }

    func recordGateMs(_ ms: Double) {
        gateMs = round(max(0.0, ms) * 10.0) / 10.0
    }

    func addWakeMs(_ ms: Double) {
        wakeMs = round((wakeMs + max(0.0, ms)) * 10.0) / 10.0
    }

    func startAXScan() {
        if axScanStartTs == nil {
            axScanStartTs = CFAbsoluteTimeGetCurrent()
        }
        // 进入 AX 扫描阶段后脱离锁检/唤醒阶段名，防止后续真 AX 超时/熔断被 NON_APP_TIMEOUT_PHASES 误滤
        if currentPhase == "init" || currentPhase == "gate_enter" || currentPhase == "lock_snapshot" || currentPhase.hasPrefix("wake_") {
            setPhase("ax_scan")
        }
    }

    func currentAXScanMs() -> Double {
        if let fixed = axScanMs { return fixed }
        guard let t0 = axScanStartTs else { return 0.0 }
        return round(max(0.0, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0) * 10.0) / 10.0
    }

    func finalizeAXScanMs() {
        axScanMs = currentAXScanMs()
    }

    private func flush(force: Bool, isFinal: Bool, now: Double = CFAbsoluteTimeGetCurrent()) {
        guard let path = phaseFilePath else { return }
        if !force && flushCount >= (kPhaseMaxFlushes - 1) { return }
        if force && !isFinal && flushCount >= (kPhaseMaxFlushes - 1) { return }
        if flushCount >= kPhaseMaxFlushes { return }

        var payload: [String: Any] = [
            "phase": currentPhase,
            "nodes_visited": nodesVisited,
            "flush_count": flushCount + 1,
            "ts": Date().timeIntervalSince1970,
            "gate_ms": gateMs,
            "wake_ms": wakeMs,
            "ax_scan_ms": currentAXScanMs(),
            "timeout_count": gAXTotalCannotComplete,
            "ax_ipc_degraded": gAXCircuitBroken,
        ]
        if let snap = lastLockSnapshot {
            if let locked = snap.screenLocked { payload["screen_locked"] = locked }
            payload["display_asleep"] = snap.displayAsleep
            payload["password_required"] = snap.isPasswordRequiredFailSafe
            payload["keybag_lock_state"] = snap.keybagLockState.map { Int($0) } ?? -1
            payload["saver_probe_mode"] = snap.saverProbeMode
            if let indet = snap.screenLocked == nil ? true : (snap.indeterminateDetail != nil ? true : nil), indet {
                payload["lock_signal_indeterminate"] = true
            }
        }
        if let r = lastUnavailableReason {
            payload["window_unavailable_reason"] = r
        }

        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return }
        let tmpPath = path + ".tmp"
        do {
            try data.write(to: URL(fileURLWithPath: tmpPath), options: [])
            if Darwin.rename(tmpPath, path) == 0 {
                flushCount += 1
                lastFlushNodes = nodesVisited
                lastFlushTs = now
            } else {
                try? FileManager.default.removeItem(atPath: tmpPath)
            }
        } catch {
            try? FileManager.default.removeItem(atPath: tmpPath)
        }
    }
}

let gPhaseTracker = PhaseTracker()

/// 纯函数：在 emitAndExit 出口对 gAXCircuitBroken == true 的非免责子命令做统一兜底收口。
/// - dismiss-backup-prompt / self-test-* 豁免（保持无副作用/夹具契约）。
/// - 已失败且缺 password_required 时补齐锁诊断；非安全锁态强制覆写 code=11。
/// - 解锁安全态下的 MAYBE_SENT 失败帧保留原 code=14 与 error，防止上层重派同一提示词。
/// - 已确认提交成功的 dispatch / continue-conv / prepare-pool-slot 保留原 ok:true, code:0（仅标 ax_ipc_degraded: true），防重复派发。
/// - 其余非豁免子命令的 ok:true 伪成功一律转为 makeAXCircuitBreakResult（解锁 13 / 锁屏 11）。
func reconcileResultOnAXCircuitBreak(
    _ res: JSONResult,
    cmd: String,
    circuitBroken: Bool,
    readSnapshot: () -> ScreenLockSleepSnapshot,
    currentPhase: String,
    totalTimeouts: Int
) -> JSONResult {
    var out = res
    guard circuitBroken else { return out }
    if cmd == "dismiss-backup-prompt" || cmd.hasPrefix("self-test-") {
        return out
    }
    let snap = readSnapshot()
    let isSafe = isSafeForConfirmWrite(snap)
    let isMaybeSentErr = (out.error ?? "").contains("MAYBE_SENT")
    let isConfirmedSendSuccess = out.ok && (
        (cmd == "dispatch" && (out.dispatch_mode == "reuse" || out.dispatch_mode == "new_menu")) ||
        (cmd == "continue-conv" && out.continued == true) ||
        (cmd == "prepare-pool-slot" && out.dispatch_mode == "prepare_pool")
    )

    if isConfirmedSendSuccess {
        out.ax_ipc_degraded = true
        return out
    }

    if out.ok {
        var cb = makeAXCircuitBreakResult(
            snap: snap,
            message: "AX IPC 连续超时熔断，结果不可信已拦截",
            mountDir: out.mount_dir,
            geminiRunning: out.gemini_running,
            convId: out.conv_id,
            inProgress: out.in_progress,
            needsAttention: out.needs_attention,
            continued: (cmd == "continue-conv") ? false : out.continued,
            stopped: (cmd == "stop-conv" || cmd == "click-stop") ? false : out.stopped,
            renamed: (cmd == "rename-conv") ? false : out.renamed,
            dispatchMode: out.dispatch_mode,
            stepTimingsMs: out.step_timings_ms,
            lastPhase: out.last_ax_phase ?? currentPhase,
            timeoutCount: out.last_ax_timeout_count ?? (totalTimeouts > 0 ? totalTimeouts : nil)
        )
        if cmd == "composer-ready" {
            cb.composer_ready = false
            cb.composer_has_draft = false
            cb.composer_draft_len = 0
        }
        if cmd == "read-model" {
            cb.model_readable = false
        }
        return cb
    }

    if out.password_required == nil {
        applyLockDiag(to: &out, snapshot: snap)
    }
    if out.ax_ipc_degraded == nil {
        out.ax_ipc_degraded = true
    }
    if !isSafe {
        out.code = 11
    } else if isMaybeSentErr {
        return out
    }
    return out
}

func emitAndExit(_ res: JSONResult) -> Never {
    var out = res
    if gAXCircuitBroken {
        out = reconcileResultOnAXCircuitBreak(
            out,
            cmd: gCurrentCommand,
            circuitBroken: true,
            readSnapshot: { readScreenLockSleepSnapshot(targetPID: gCurrentTargetPID ?? getGeminiApp()?.processIdentifier) },
            currentPhase: gPhaseTracker.currentPhase,
            totalTimeouts: gAXTotalCannotComplete
        )
    }
    gPhaseTracker.finalizeAXScanMs()
    if out.gate_ms == nil { out.gate_ms = gPhaseTracker.gateMs }
    if out.wake_ms == nil { out.wake_ms = gPhaseTracker.wakeMs }
    if out.ax_scan_ms == nil { out.ax_scan_ms = gPhaseTracker.axScanMs ?? 0.0 }
    if out.last_ax_phase == nil { out.last_ax_phase = gPhaseTracker.currentPhase }
    if out.last_ax_timeout_count == nil && gAXTotalCannotComplete > 0 {
        out.last_ax_timeout_count = gAXTotalCannotComplete
    }
    if out.ax_ipc_degraded == nil && gAXCircuitBroken {
        out.ax_ipc_degraded = true
    }
    gPhaseTracker.setPhase("emit_exit", reason: out.window_unavailable_reason)
    releaseDisplaySleepAssertion()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    if let data = try? encoder.encode(out), let s = String(data: data, encoding: .utf8) {
        print(s)
    } else {
        print("{\"ok\":\(out.ok),\"code\":\(out.code),\"password_required\":\(out.password_required ?? true)}")
    }
    fflush(stdout)
    exit(Int32(out.code))
}

// MARK: - Path & Plist Connected Folder Helpers

func canonicalPath(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s == "~" {
        s = NSHomeDirectory()
    } else if s.hasPrefix("~/") {
        s = NSHomeDirectory() + String(s.dropFirst(1))
    }
    if let resolved = realpath(s, nil) {
        defer { free(resolved) }
        return String(cString: resolved)
    }
    let url = URL(fileURLWithPath: s).standardizedFileURL.resolvingSymlinksInPath()
    return url.path
}

func plistPath() -> String {
    if let custom = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PLIST"], !custom.isEmpty {
        return canonicalPath(custom)
    }
    return NSHomeDirectory() + "/" + kDefaultPlistRelPath
}

func isAllowedMountRoot(_ path: String) -> Bool {
    if path == "/" || path == "/Users" || path == "/Volumes" || path == "/tmp" || path == "/private/tmp" {
        return false
    }
    return path.hasPrefix("/")
}

func isPath(_ targetCanonical: String, under rootCanonical: String) -> Bool {
    guard isAllowedMountRoot(rootCanonical) else { return false }
    if targetCanonical == rootCanonical { return true }
    let prefix = rootCanonical.hasSuffix("/") ? rootCanonical : (rootCanonical + "/")
    return targetCanonical.hasPrefix(prefix)
}

func accountConfigPath() -> String? {
    if let custom = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_ACCOUNT_CONFIG"] {
        let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : canonicalPath(trimmed)
    }
    if let customPlist = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PLIST"],
       !customPlist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        // 测试或自定义 plist 未显式指定 GEMINI_APP_RUN_ACCOUNT_CONFIG 时，不读取宿主机真实 account_config，避免跨环境串扰
        return nil
    }
    return NSHomeDirectory() + "/" + kDefaultAccountConfigRelPath
}

func readProtobufVarint(_ bytes: [UInt8], offset: inout Int) -> UInt64? {
    var result: UInt64 = 0
    var shift: UInt64 = 0
    while offset < bytes.count {
        let byte = bytes[offset]
        offset += 1
        if shift == 63 && byte > 1 {
            return nil
        }
        result |= UInt64(byte & 0x7F) << shift
        if (byte & 0x80) == 0 {
            return result
        }
        shift += 7
        if shift > 63 {
            return nil
        }
    }
    return nil
}

/// 解析 Gemini.app `account_config`（protobuf `argo.auth.AccountManagerConfig`）中的 field 4 (`active_user_alias`)。
func parseActiveUserAliasFromAccountConfigData(_ data: Data) -> String? {
    let bytes = [UInt8](data)
    var offset = 0
    var activeAlias: String? = nil

    while offset < bytes.count {
        guard let tag = readProtobufVarint(bytes, offset: &offset) else { return nil }
        let fieldNumber = tag >> 3
        let wireType = tag & 0x7
        guard fieldNumber > 0 else { return nil }

        switch wireType {
        case 0: // varint
            guard readProtobufVarint(bytes, offset: &offset) != nil else { return nil }
        case 1: // 64-bit
            guard bytes.count - offset >= 8 else { return nil }
            offset += 8
        case 2: // length-delimited
            guard let lenU64 = readProtobufVarint(bytes, offset: &offset),
                  lenU64 <= UInt64(bytes.count - offset) else { return nil }
            let len = Int(lenU64)
            let start = offset
            offset += len
            if fieldNumber == 4 {
                if len == 0 {
                    activeAlias = nil
                } else {
                    guard let raw = String(bytes: bytes[start..<offset], encoding: .utf8) else { return nil }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty,
                          trimmed == raw,
                          trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }) else {
                        return nil
                    }
                    activeAlias = trimmed
                }
            }
        case 5: // 32-bit
            guard bytes.count - offset >= 4 else { return nil }
            offset += 4
        default:
            return nil
        }
    }
    return activeAlias
}

func resolveActiveUserAlias() -> String? {
    if let raw = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_USER_ALIAS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !raw.isEmpty {
        return raw
    }
    if let cfgPath = accountConfigPath(),
       let data = try? Data(contentsOf: URL(fileURLWithPath: cfgPath)),
       let alias = parseActiveUserAliasFromAccountConfigData(data) {
        return alias
    }
    return nil
}

func connectedFolderBookmarkDicts(in dict: NSDictionary, activeUserAlias: String?) -> [[String: Data]] {
    if let alias = activeUserAlias, !alias.isEmpty {
        let key = alias + kConnectedFoldersPlistKeySuffix
        if let bms = dict[key] as? [String: Data] {
            return [bms]
        }
        return []
    }
    var out: [[String: Data]] = []
    let keys = (dict.allKeys as? [String] ?? []).sorted()
    for key in keys {
        let isBookmarkKey = (key.count > kConnectedFoldersPlistKeySuffix.count && key.hasSuffix(kConnectedFoldersPlistKeySuffix))
            || key == "connected_folders_bookmarks"
        guard isBookmarkKey, let bms = dict[key] as? [String: Data] else { continue }
        out.append(bms)
    }
    return out
}

func readAuthorizedConnectedFolders(activeUserAlias: String? = resolveActiveUserAlias()) -> [String] {
    let path = plistPath()
    guard let dict = NSDictionary(contentsOfFile: path) else { return [] }
    var paths: Set<String> = []

    for bms in connectedFolderBookmarkDicts(in: dict, activeUserAlias: activeUserAlias) {
        for (_, data) in bms {
            // 优先通过 resourceValues 读取书签路径，避免在 macOS 27.3 下每次调用
            // URL(resolvingBookmarkData:) 消费 Gemini.app 应用沙盒扩展向 stderr 打印 sandbox_extension_consume failed: 22。
            if let vals = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: data),
               let rawPath = vals.path, !rawPath.isEmpty {
                let p = canonicalPath(rawPath)
                if isAllowedMountRoot(p) && FileManager.default.fileExists(atPath: p) {
                    paths.insert(p)
                    continue
                }
            }
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: data,
                options: [.withoutUI, .withoutMounting],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ), !isStale {
                let p = canonicalPath(url.path)
                if isAllowedMountRoot(p) {
                    paths.insert(p)
                }
            }
        }
    }
    if ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PLIST"] != nil,
       let testArr = dict["test_connected_folders"] as? [String] {
        for raw in testArr {
            let p = canonicalPath(raw)
            if isAllowedMountRoot(p) {
                paths.insert(p)
            }
        }
    }
    return paths.sorted()
}

func findBestConnectedRoot(targetCanonical: String, roots: [String]) -> String? {
    var best: String? = nil
    for raw in roots {
        let r = canonicalPath(raw)
        guard isPath(targetCanonical, under: r) else { continue }
        if best == nil || r.count > best!.count {
            best = r
        }
    }
    return best
}

func recommendedRootsStatus(connected: [String]) -> [String: Bool] {
    var out: [String: Bool] = [:]
    for r in kRecommendedRoots {
        let canon = canonicalPath(r)
        out[canon] = connected.contains(canon)
    }
    return out
}

// MARK: - AX Helpers

var gAXDefaultMessagingTimeoutSec: Float = kAXTimeoutDefaultActionSec
var gAXConsecutiveCannotComplete: Int = 0
var gAXTotalCannotComplete: Int = 0
var gAXCircuitBroken: Bool = false
var gCurrentCommand: String = ""
var gCurrentTargetPID: pid_t? = nil

func configureSystemWideAXTimeout(_ timeoutSec: Float) {
    gAXDefaultMessagingTimeoutSec = timeoutSec
    let sysWide = AXUIElementCreateSystemWide()
    _ = AXUIElementSetMessagingTimeout(sysWide, timeoutSec)
}

func createGeminiAXApp(_ pid: pid_t, timeoutSec: Float? = nil) -> AXUIElement {
    let axApp = AXUIElementCreateApplication(pid)
    let t = timeoutSec ?? gAXDefaultMessagingTimeoutSec
    _ = AXUIElementSetMessagingTimeout(axApp, t)
    return axApp
}

func resetAXCircuitBreaker(resetTotal: Bool = false) {
    gAXConsecutiveCannotComplete = 0
    gAXCircuitBroken = false
    if resetTotal { gAXTotalCannotComplete = 0 }
}

func recordAXError(_ err: AXError) {
    if err == .success {
        gAXConsecutiveCannotComplete = 0
    } else if err == .cannotComplete {
        gAXConsecutiveCannotComplete += 1
        gAXTotalCannotComplete += 1
        if gAXConsecutiveCannotComplete >= kAXCircuitBreakThreshold {
            gAXCircuitBroken = true
        }
    }
}

func axAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    if gAXCircuitBroken { return nil }
    var val: AnyObject?
    let err = AXUIElementCopyAttributeValue(el, name as CFString, &val)
    recordAXError(err)
    return err == .success ? val : nil
}

func axString(_ el: AXUIElement, _ name: String) -> String {
    return axAttr(el, name) as? String ?? ""
}

func axBool(_ el: AXUIElement, _ name: String) -> Bool? {
    // 单次 IPC 读取属性，避免非 Bool 返回值连续两次触发 cannotComplete 提前熔断
    guard let raw = axAttr(el, name) else { return nil }
    if let b = raw as? Bool { return b }
    if let n = raw as? NSNumber { return n.boolValue }
    return nil
}

func axActions(_ el: AXUIElement) -> [String] {
    if gAXCircuitBroken { return [] }
    var names: CFArray?
    let err = AXUIElementCopyActionNames(el, &names)
    recordAXError(err)
    if err == .success, let arr = names as? [String] {
        return arr
    }
    return []
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    return axAttr(el, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

func axFrame(_ el: AXUIElement) -> CGRect? {
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard let pVal = axAttr(el, kAXPositionAttribute),
          let sVal = axAttr(el, kAXSizeAttribute) else { return nil }
    guard AXValueGetValue(pVal as! AXValue, .cgPoint, &pt),
          AXValueGetValue(sVal as! AXValue, .cgSize, &sz) else { return nil }
    return CGRect(origin: pt, size: sz)
}

func axFind(
    _ el: AXUIElement,
    maxDepth: Int = kDefaultMaxAXDepth,
    depth: Int = 0,
    deadline: CFAbsoluteTime? = nil,
    maxVisitedNodes: Int? = nil,
    visited: UnsafeMutablePointer<Int>? = nil,
    skipRoles: Set<String>? = nil,
    pred: (AXUIElement) -> Bool
) -> AXUIElement? {
    if gAXCircuitBroken { return nil }
    if let dl = deadline, CFAbsoluteTimeGetCurrent() >= dl { return nil }
    if let v = visited {
        if let maxN = maxVisitedNodes, v.pointee >= maxN { return nil }
        v.pointee += 1
    }
    gPhaseTracker.recordNode()
    if let skips = skipRoles, skips.contains(axString(el, kAXRoleAttribute)) {
        return nil
    }
    if pred(el) { return el }
    if gAXCircuitBroken || depth >= maxDepth { return nil }
    for c in axChildren(el) {
        if gAXCircuitBroken { return nil }
        if let dl = deadline, CFAbsoluteTimeGetCurrent() >= dl { return nil }
        if let v = visited, let maxN = maxVisitedNodes, v.pointee >= maxN { return nil }
        if let f = axFind(c, maxDepth: maxDepth, depth: depth + 1, deadline: deadline, maxVisitedNodes: maxVisitedNodes, visited: visited, skipRoles: skipRoles, pred: pred) {
            return f
        }
    }
    return nil
}

func axFindAll(
    _ el: AXUIElement,
    maxDepth: Int = kDefaultMaxAXDepth,
    depth: Int = 0,
    deadline: CFAbsoluteTime? = nil,
    maxVisitedNodes: Int? = nil,
    visited: UnsafeMutablePointer<Int>? = nil,
    skipRoles: Set<String>? = nil,
    pred: (AXUIElement) -> Bool,
    out: inout [AXUIElement]
) {
    if gAXCircuitBroken { return }
    if let dl = deadline, CFAbsoluteTimeGetCurrent() >= dl { return }
    if let v = visited {
        if let maxN = maxVisitedNodes, v.pointee >= maxN { return }
        v.pointee += 1
    }
    gPhaseTracker.recordNode()
    if let skips = skipRoles, skips.contains(axString(el, kAXRoleAttribute)) {
        return
    }
    if pred(el) { out.append(el) }
    if gAXCircuitBroken || depth >= maxDepth { return }
    for c in axChildren(el) {
        if gAXCircuitBroken { return }
        if let dl = deadline, CFAbsoluteTimeGetCurrent() >= dl { return }
        if let v = visited, let maxN = maxVisitedNodes, v.pointee >= maxN { return }
        axFindAll(c, maxDepth: maxDepth, depth: depth + 1, deadline: deadline, maxVisitedNodes: maxVisitedNodes, visited: visited, skipRoles: skipRoles, pred: pred, out: &out)
    }
}

@discardableResult
func axPress(_ el: AXUIElement) -> AXError {
    return AXUIElementPerformAction(el, kAXPressAction as CFString)
}

@discardableResult
func axCancel(_ el: AXUIElement) -> AXError {
    return AXUIElementPerformAction(el, kAXCancelAction as CFString)
}

func waitUntil(timeoutSec: Double, intervalMs: UInt32 = kDefaultPollIntervalMs, _ cond: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSec)
    while Date() < deadline {
        if cond() { return true }
        usleep(intervalMs * 1000)
    }
    return cond()
}

// MARK: - Process Helper (Strictly Background, No Window Raising)

func runProcess(_ path: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do {
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    } catch {
        return -1
    }
}

// MARK: - Gemini Window Helpers

func getGeminiApp() -> NSRunningApplication? {
    return NSRunningApplication.runningApplications(withBundleIdentifier: kGeminiBundleID).first
}

func ensureGeminiRunning() -> NSRunningApplication? {
    // 绝不恢复隐藏或激活窗口：实测隐藏/最小化状态下 AX 树和全部后台复用派发均可用。
    if let app = getGeminiApp() {
        return app
    }
    guard FileManager.default.fileExists(atPath: kGeminiAppPath) else { return nil }
    // -g 后台启动不激活，-j 隐藏启动不弹出窗口
    _ = runProcess("/usr/bin/open", ["-g", "-j", "-a", kGeminiAppPath])
    _ = waitUntil(timeoutSec: kAppLaunchTimeoutSec, intervalMs: 250) { getGeminiApp() != nil }
    usleep(800_000) // 依据: 冷启动后等待 AX 树初始化; 未验证: 极慢冷启是否需更久
    return getGeminiApp()
}

func getMainWindow(_ axApp: AXUIElement) -> AXUIElement? {
    let windows = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []
    let candidates = windows.filter { w in
        let sub = axString(w, kAXSubroleAttribute)
        let id = axString(w, "AXIdentifier")
        if sub != "AXStandardWindow" || id == "open-panel" { return false }
        if let f = axFrame(w), f.height < kMainWindowMinHeight { return false }
        return true
    }
    if let main = candidates.first(where: { let t = axString($0, kAXTitleAttribute); return t == "Gemini" || t.hasPrefix("Gemini -") || t.hasPrefix("Gemini –") }) {
        return main
    }
    return candidates.first
}

func getOpenPanel(_ axApp: AXUIElement) -> AXUIElement? {
    let windows = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []
    return windows.first { axString($0, "AXIdentifier") == "open-panel" }
}

let kGracePasswordSafetyMarginSec: Double = 5.0 // 依据: 宽限期安全裕量 5s，涵盖立即锁屏(⌘⌃Q)、“需要密码=立即”及宽限期临界到期
let kWakeCaffeinateDurationSec: Int = 15 // 依据: 覆盖慢握手 10s 唤醒窗口与首动作且自动退出，不阻止后续系统自动熄屏
let kWakePollTimeoutSec: Double = 6.0 // standard 档上限：兼容普通息屏恢复并重新暴露 AX 窗口
let kWakeSlowDisplayPollTimeoutSec: Double = 10.0 // slowDisplay 档上限：兼容慢握手多屏/外接显示器
let kWakeSecondSpawnDelaySec: Double = 3.5 // t>=3.5s 仍息屏时补发第 2 次 spawnWake（单次最多 2 次）
let kWakeLateSaverWindowSec: Double = 2.0 // 显示器 asleep -> awake 后 2.0s 内允许节流解除晚起屏保
let kWakeFallbackStopSaverDelaySec: Double = 0.6 // 依据: 唤醒 0.6s 后仍处于免密锁盾态则兜底调用 SACScreenSaverStopNow
let kWakeStopSaverRetryIntervalSec: Double = 0.6 // 亮屏后免密屏保节流重试间隔
let kWakeMaxStopSaverAttempts: Int = 5 // 单次安全唤醒最多尝试 5 次 SACScreenSaverStopNow
let kWakePollIntervalMs: UInt32 = 150 // 依据: 唤醒过渡期每 150ms 采样一次，兼顾响应速度与系统查询开销
let kWakeTransientIndeterminateMaxSec: Double = 1.2 // 依据: 唤醒解盾过渡期允许瞬态 nil 最多防抖 1.2s，超时仍无法确认宽限状态则严格按 fail-safe 中止

enum WindowAcquireMode {
    case readOnly      // 仅读不建窗：composer-ready / dump / read-model / dismiss-backup-prompt / conv-status(默认)
    case confirmWrite  // 含点击切会话/允许工具确认等 UI 写操作：conv-status --allow-tool-confirmation
    case writeNoCreate // 写操作不建窗：continue-conv / stop-conv / click-stop / rename-conv
    case allowCreate   // 允许后台建窗：dispatch / prepare-pool-slot
}

enum WakeProfile: String {
    case standard = "standard"
    case slowDisplay = "slowDisplay"

    var timeoutSec: Double {
        switch self {
        case .standard: return kWakePollTimeoutSec
        case .slowDisplay: return kWakeSlowDisplayPollTimeoutSec
        }
    }
}

enum WindowWakePolicy {
    case safeWake(profile: WakeProfile)
    case noWake
}

struct DisplayInfo {
    let id: CGDirectDisplayID
    let bounds: CGRect
    let isAsleep: Bool
    let isBuiltin: Bool
    let mirrorsId: CGDirectDisplayID // kCGNullDirectDisplay 表示非镜像屏
}

struct WindowInfo {
    let ownerPID: pid_t
    let ownerName: String
    let layer: Int
    let isOnscreen: Bool
    let alpha: Double
    let bounds: CGRect
}

struct ScreenLockSleepSnapshot {
    let screenLocked: Bool?
    let displayAsleep: Bool
    let lockUIShowing: Bool?
    let keybagLockState: Int32?
    let screenLockedTime: Double?
    let screenSaverRunning: Bool?
    let saverProbeMode: String // "native" | "cgwindow_fallback" | "unavailable"
    let clamshellClosed: Bool
    let hasExternalOnlineDisplay: Bool
    let windowSpaceHint: String?
    let timestamp: Double

    init(
        screenLocked: Bool?,
        displayAsleep: Bool,
        lockUIShowing: Bool?,
        keybagLockState: Int32?,
        screenLockedTime: Double?,
        screenSaverRunning: Bool?,
        saverProbeMode: String = "native",
        clamshellClosed: Bool = false,
        hasExternalOnlineDisplay: Bool = true,
        windowSpaceHint: String? = nil,
        timestamp: Double
    ) {
        self.screenLocked = screenLocked
        self.displayAsleep = displayAsleep
        self.lockUIShowing = lockUIShowing
        self.keybagLockState = keybagLockState
        self.screenLockedTime = screenLockedTime
        self.screenSaverRunning = screenSaverRunning
        self.saverProbeMode = saverProbeMode
        self.clamshellClosed = clamshellClosed
        self.hasExternalOnlineDisplay = hasExternalOnlineDisplay
        self.windowSpaceHint = windowSpaceHint
        self.timestamp = timestamp
    }

    /// 盒盖且在线列表不存在任何非内建显示器时，唤醒轮询注定无效，直接快退。
    var isUnwakeableClamshell: Bool {
        return clamshellClosed && !hasExternalOnlineDisplay
    }

    /// 返回免密宽限期剩余秒数（仅在明确锁屏态且存在有效正时间戳时有值）。
    var graceRemainingSec: Int? {
        guard screenLocked == true, let lockedTime = screenLockedTime, lockedTime > 0 else { return nil }
        return max(0, Int(floor(lockedTime - timestamp)))
    }

    /// 明确的真密码锁屏或撕裂态信号（无首行 guard screenLocked 守卫，确保撕裂态 100% 拦截；
    /// screenLockedTime 仅在 screenLocked == true 时校验，绝不误拦正常解锁桌面）。
    var definitivePasswordLockDetail: String? {
        if lockUIShowing == true {
            return "锁屏密码界面已显示"
        }
        if let state = keybagLockState, !(state == 0 || state == 2 || state == 3) {
            return "Keybag 处于需密码状态"
        }
        if screenLocked == false && saverProbeMode == "cgwindow_fallback" && screenSaverRunning == true {
            return "二级探针检测到在屏全屏屏保或锁屏覆盖窗口"
        }
        if screenLocked == true, let lockedTime = screenLockedTime {
            if lockedTime <= 0 {
                return "宽限时间无效"
            }
            if timestamp + kGracePasswordSafetyMarginSec >= lockedTime {
                return "宽限期已到期或为立即锁屏"
            }
        }
        return nil
    }

    /// 关键诊断信号缺失（无首行 guard screenLocked 守卫；screenLockedTime 仅在 screenLocked == true 时要求非 nil）。
    var indeterminateDetail: String? {
        if screenLocked == nil { return "session_dict_unavailable" }
        if lockUIShowing == nil { return "无法读取锁屏界面状态" }
        if keybagLockState == nil { return "无法读取 Keybag 状态" }
        if saverProbeMode == "unavailable" { return "无法读取屏保状态" }
        if screenLocked == true && screenLockedTime == nil { return "宽限时间缺失" }
        return nil
    }

    /// 严格 fail-safe 判定：无条件绕过禁止，明确真锁/撕裂态或任一关键信号缺失一律拦截。
    var isPasswordRequiredFailSafe: Bool {
        return definitivePasswordLockDetail != nil || indeterminateDetail != nil
    }

    /// 是否需在 JSON 输出中显式标记 lock_signal_indeterminate（防止 nil 键被省略导致上层误读）。
    var isIndeterminate: Bool {
        return indeterminateDetail != nil
    }
}

enum MainWindowUnavailableReason: String {
    case appNotRunning = "app_not_running"
    case passwordLocked = "password_locked"
    case lockSignalIndeterminate = "lock_signal_indeterminate"
    case screenLockedNoWake = "screen_locked_no_wake"
    case displayAsleepNoWake = "display_asleep_no_wake"
    case displayAsleepClamshell = "display_asleep_clamshell"
    case wakeAbortedPasswordLocked = "wake_aborted_password_locked"
    case wakeAbortedIndeterminate = "wake_aborted_indeterminate"
    case wakeTimeoutScreenLocked = "wake_timeout_screen_locked"
    case wakeTimeoutDisplayAsleep = "wake_timeout_display_asleep"
    case wakeTimeoutNoWindow = "wake_timeout_no_window"
    case wakeTimeoutLateScreensaver = "wake_timeout_late_screensaver"
    case noMainWindow = "no_main_window"
}

struct MainWindowFailureContext {
    let reason: MainWindowUnavailableReason
    let snapshot: ScreenLockSleepSnapshot
    let detail: String?
}

enum WakeLoopOutcome<Window> {
    case window(Window)
    case failed(MainWindowFailureContext)
}

func applyLockDiag(to res: inout JSONResult, snapshot snap: ScreenLockSleepSnapshot, reason: MainWindowUnavailableReason? = nil) {
    res.screen_locked = snap.screenLocked
    res.display_asleep = snap.displayAsleep
    let passwordRequired = snap.isPasswordRequiredFailSafe
    res.password_required = passwordRequired
    res.keybag_lock_state = snap.keybagLockState.map { Int($0) } ?? -1
    res.grace_remaining_sec = snap.graceRemainingSec
    res.screen_saver_running = snap.screenSaverRunning
    res.saver_probe_mode = snap.saverProbeMode
    if snap.isIndeterminate {
        res.lock_signal_indeterminate = true
    }
    if let r = reason {
        res.window_unavailable_reason = r.rawValue
    } else if snap.screenLocked == nil || snap.indeterminateDetail != nil {
        res.window_unavailable_reason = MainWindowUnavailableReason.lockSignalIndeterminate.rawValue
    } else if passwordRequired {
        res.window_unavailable_reason = MainWindowUnavailableReason.passwordLocked.rawValue
    } else if snap.isUnwakeableClamshell {
        res.window_unavailable_reason = MainWindowUnavailableReason.displayAsleepClamshell.rawValue
    }
}

func applyLockDiag(to res: inout JSONResult, failure: MainWindowFailureContext) {
    applyLockDiag(to: &res, snapshot: failure.snapshot, reason: failure.reason)
}

/// 统一获取在线显示器列表：禁用会丢弃休眠屏及刚插入 DP 握手瞬态屏的 CGGetActiveDisplayList。
func fetchOnlineDisplays() -> [DisplayInfo] {
    let maxDisplays: UInt32 = 16
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(maxDisplays))
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(maxDisplays, &ids, &count) == .success, count > 0 else {
        return []
    }
    var out: [DisplayInfo] = []
    out.reserveCapacity(Int(count))
    for i in 0..<Int(count) {
        let id = ids[i]
        out.append(DisplayInfo(
            id: id,
            bounds: CGDisplayBounds(id),
            isAsleep: CGDisplayIsAsleep(id) != 0,
            isBuiltin: CGDisplayIsBuiltin(id) != 0,
            mirrorsId: CGDisplayMirrorsDisplay(id)
        ))
    }
    return out
}

func fetchAllCGWindows() -> [WindowInfo]? {
    guard let rawList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }
    var out: [WindowInfo] = []
    out.reserveCapacity(rawList.count)
    for dict in rawList {
        let pid = (dict[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
        let owner = dict[kCGWindowOwnerName as String] as? String ?? ""
        let layer = (dict[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
        let onscreen = (dict[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
        let alpha = (dict[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 0.0
        var bounds = CGRect.zero
        if let bDict = dict[kCGWindowBounds as String] as? NSDictionary {
            _ = CGRectMakeWithDictionaryRepresentation(bDict, &bounds)
        }
        out.append(WindowInfo(ownerPID: pid, ownerName: owner, layer: layer, isOnscreen: onscreen, alpha: alpha, bounds: bounds))
    }
    return out
}

func resolveMirroredPrimary(id: CGDirectDisplayID, displaysById: [CGDirectDisplayID: DisplayInfo]) -> DisplayInfo? {
    var cur = id
    var hops = 0
    while hops < 8, let info = displaysById[cur] {
        let m = info.mirrorsId
        if m == kCGNullDirectDisplay || m == 0 || m == cur || displaysById[m] == nil {
            return info
        }
        cur = m
        hops += 1
    }
    return displaysById[id]
}

/// 纯函数：零 AX IPC 判定目标窗口所在屏幕是否休眠（CGGetOnlineDisplayList + CGDisplayMirrorsDisplay 归一化）。
func evaluateTargetDisplayAsleep(
    displays: [DisplayInfo],
    windows: [WindowInfo]?,
    targetPID: pid_t?,
    mainDisplayId: CGDirectDisplayID = CGMainDisplayID()
) -> (targetAsleep: Bool, hasExternalOnline: Bool, windowSpaceHint: String?) {
    let hasExternalOnline = displays.contains { !$0.isBuiltin }
    guard !displays.isEmpty else {
        return (targetAsleep: true, hasExternalOnline: false, windowSpaceHint: nil)
    }
    var byId: [CGDirectDisplayID: DisplayInfo] = [:]
    for d in displays { byId[d.id] = d }

    var logicalById: [CGDirectDisplayID: DisplayInfo] = [:]
    for d in displays {
        let primary = resolveMirroredPrimary(id: d.id, displaysById: byId) ?? d
        logicalById[primary.id] = primary
    }
    let logicalDisplays = Array(logicalById.values)

    // 从单份 .optionAll CGWindowList 快照定位目标应用 layer==0 主窗，严禁在快照层调 axFrame
    let mainWin: WindowInfo? = {
        guard let pid = targetPID, let ws = windows else { return nil }
        return ws.filter { w in
            w.ownerPID == pid && w.layer == 0 && w.bounds.height >= kMainWindowMinHeight && w.bounds.width >= 100
        }.max(by: { ($0.bounds.width * $0.bounds.height) < ($1.bounds.width * $1.bounds.height) })
    }()

    let spaceHint: String? = (mainWin != nil && mainWin?.isOnscreen == false) ? "other_space_or_fullscreen" : nil

    if let w = mainWin {
        let intersectsAwake = logicalDisplays.contains { d in
            guard !d.isAsleep else { return false }
            let inter = d.bounds.intersection(w.bounds)
            return !inter.isNull && inter.width > 0 && inter.height > 0
        }
        let anyAsleep = logicalDisplays.contains { $0.isAsleep }
        if intersectsAwake {
            return (targetAsleep: false, hasExternalOnline: hasExternalOnline, windowSpaceHint: spaceHint)
        }
        if anyAsleep {
            return (targetAsleep: true, hasExternalOnline: hasExternalOnline, windowSpaceHint: spaceHint)
        }
        return (targetAsleep: false, hasExternalOnline: hasExternalOnline, windowSpaceHint: spaceHint)
    }

    if let mainDisp = resolveMirroredPrimary(id: mainDisplayId, displaysById: byId) {
        return (targetAsleep: mainDisp.isAsleep, hasExternalOnline: hasExternalOnline, windowSpaceHint: spaceHint)
    }
    return (targetAsleep: logicalDisplays.allSatisfy { $0.isAsleep }, hasExternalOnline: hasExternalOnline, windowSpaceHint: spaceHint)
}

func windowCoversAtLeastOneOnlineDisplay(_ bounds: CGRect, displays: [DisplayInfo]) -> Bool {
    guard !displays.isEmpty, bounds.width > 0, bounds.height > 0 else { return false }
    return displays.contains { d in
        let inter = bounds.intersection(d.bounds)
        guard !inter.isNull && inter.width > 0 && inter.height > 0 else { return false }
        return inter.width >= d.bounds.width * 0.9 && inter.height >= d.bounds.height * 0.9
    }
}

/// 严格 5 项纯合取式二级屏保探针判定：防第三方透明 HUD、离屏全屏窗、在屏小浮窗误判。
func isScreenSaverWindow(_ win: WindowInfo, displays: [DisplayInfo]) -> Bool {
    return win.isOnscreen == true
        && win.alpha > 0.0
        && kScreenSaverOwnerNames.contains(win.ownerName)
        && win.layer >= 1000
        && windowCoversAtLeastOneOnlineDisplay(win.bounds, displays: displays)
}

func evaluateScreenSaverFallback(windows: [WindowInfo]?, displays: [DisplayInfo]) -> (running: Bool?, mode: String) {
    guard let ws = windows else {
        return (nil, "unavailable")
    }
    let hit = ws.contains { isScreenSaverWindow($0, displays: displays) }
    return (hit, "cgwindow_fallback")
}

/// 只读查询 IOKit IOPMrootDomain AppleClamshellState。
func isClamshellClosed() -> Bool {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard service != 0 else { return false }
    defer { IOObjectRelease(service) }
    guard let prop = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
        return false
    }
    if let b = prop as? Bool { return b }
    if let n = prop as? NSNumber { return n.boolValue }
    return false
}

func isACPowerConnected() -> Bool {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let rawType = IOPSGetProvidingPowerSourceType(info)?.takeRetainedValue() as? String else {
        return false
    }
    return rawType == (kIOPMACPowerKey as String)
}

func isScreenLocked() -> Bool {
    guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    if let locked = dict["CGSSessionScreenIsLocked"] as? Bool { return locked }
    if let num = dict["CGSSessionScreenIsLocked"] as? NSNumber { return num.boolValue }
    return false
}

func isDisplayAsleep() -> Bool {
    return readScreenLockSleepSnapshot().displayAsleep
}

private typealias MKBGetDeviceLockStateFn = @convention(c) (CFDictionary?) -> Int32
private typealias NotifyRegisterCheckFn = @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<Int32>) -> UInt32
private typealias NotifyGetStateFn = @convention(c) (Int32, UnsafeMutablePointer<UInt64>) -> UInt32
private typealias NotifyCancelFn = @convention(c) (Int32) -> UInt32
private typealias SACScreenSaverIsRunningFn = @convention(c) () -> Int32
private typealias SACScreenSaverStopNowFn = @convention(c) () -> Void

private enum LockStateBridge {
    static let mkbGetDeviceLockState: MKBGetDeviceLockStateFn? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/MobileKeyBag.framework/MobileKeyBag", RTLD_LAZY),
              let sym = dlsym(handle, "MKBGetDeviceLockState") else {
            return nil
        }
        return unsafeBitCast(sym, to: MKBGetDeviceLockStateFn.self)
    }()

    static let loginFrameworkHandle: UnsafeMutableRawPointer? = {
        dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY)
    }()

    static let sacScreenSaverIsRunning: SACScreenSaverIsRunningFn? = {
        guard let handle = loginFrameworkHandle,
              let sym = dlsym(handle, "SACScreenSaverIsRunning") else {
            return nil
        }
        return unsafeBitCast(sym, to: SACScreenSaverIsRunningFn.self)
    }()

    static let sacScreenSaverStopNow: SACScreenSaverStopNowFn? = {
        guard let handle = loginFrameworkHandle,
              let sym = dlsym(handle, "SACScreenSaverStopNow") else {
            return nil
        }
        return unsafeBitCast(sym, to: SACScreenSaverStopNowFn.self)
    }()

    // Darwin 的 RTLD_DEFAULT 在 C 头中定义为 (void *)-2，Swift 下通过 UnsafeMutableRawPointer 构造避免模块宏差异。
    static let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
    static let notifyRegisterCheck: NotifyRegisterCheckFn? = {
        guard let sym = dlsym(rtldDefault, "notify_register_check") else { return nil }
        return unsafeBitCast(sym, to: NotifyRegisterCheckFn.self)
    }()
    static let notifyGetState: NotifyGetStateFn? = {
        guard let sym = dlsym(rtldDefault, "notify_get_state") else { return nil }
        return unsafeBitCast(sym, to: NotifyGetStateFn.self)
    }()
    static let notifyCancel: NotifyCancelFn? = {
        guard let sym = dlsym(rtldDefault, "notify_cancel") else { return nil }
        return unsafeBitCast(sym, to: NotifyCancelFn.self)
    }()
}

/// 读取 CGSSessionScreenLockedTime（Unix 秒时间戳，兼容 Double/Int/NSNumber）；缺失返回 nil。
func getScreenLockedTime() -> Double? {
    guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
          let raw = dict["CGSSessionScreenLockedTime"] else {
        return nil
    }
    if let d = raw as? Double { return d }
    if let i = raw as? Int { return Double(i) }
    if let num = raw as? NSNumber { return num.doubleValue }
    return nil
}

/// 返回免密宽限期剩余秒数（仅在锁屏态且存在时间戳时有值）。
func getGraceRemainingSec() -> Int? {
    return readScreenLockSleepSnapshot().graceRemainingSec
}

/// 查询屏保是否正在运行（login.framework 符号缺失时返回 nil，由 snapshot 层切换二级 CGWindowList 探针）。
func isScreenSaverRunning() -> Bool? {
    guard let fn = LockStateBridge.sacScreenSaverIsRunning else { return nil }
    return fn() != 0
}

/// 查询 macOS Keybag 锁状态：0=Unlocked，1=Locked（需密码），2=Locking（免密宽限期），3=Disabled（免密）；符号缺失返回 nil。
func getKeybagLockState() -> Int32? {
    guard let fn = LockStateBridge.mkbGetDeviceLockState else { return nil }
    return fn(nil)
}

/// 查询系统是否正在显示锁屏密码界面（Darwin notify 状态非 0 视为正在显示；符号缺失或查询失败返回 nil，调用方按 fail-safe 处理）。
func isScreenLockUIShowing() -> Bool? {
    guard let registerCheck = LockStateBridge.notifyRegisterCheck,
          let getState = LockStateBridge.notifyGetState,
          let cancel = LockStateBridge.notifyCancel else {
        return nil
    }
    var token: Int32 = 0
    let regStatus = "com.apple.sessionagent.screenLockUIIsShowing".withCString { cName in
        registerCheck(cName, &token)
    }
    guard regStatus == 0 else { return nil }
    defer { _ = cancel(token) }
    var state: UInt64 = 0
    guard getState(token, &state) == 0 else { return nil }
    return state != 0
}

/// 解析 CGSessionCopyCurrentDictionary 中的 CGSSessionScreenIsLocked：
/// dict == nil 返回 nil（触发 fail-safe）；键缺失在 macOS 解锁桌面语义下返回 false；
/// Bool/NSNumber 返回对应布尔值；其他非法类型保守返回 nil。
func parseSessionScreenLocked(_ dict: [String: Any]?) -> Bool? {
    guard let dict = dict else { return nil }
    guard let raw = dict["CGSSessionScreenIsLocked"] else { return false }
    if let b = raw as? Bool { return b }
    if let n = raw as? NSNumber { return n.boolValue }
    return nil
}

/// 原子读取一次锁屏/休眠快照：单次 CGSessionCopyCurrentDictionary + 单份 CGWindowList(.optionAll) + CGGetOnlineDisplayList，零 AX IPC。
func readScreenLockSleepSnapshot(
    targetPID: pid_t? = nil,
    now: Double = Date().timeIntervalSince1970
) -> ScreenLockSleepSnapshot {
    let dict = CGSessionCopyCurrentDictionary() as? [String: Any]
    // CGSessionCopyCurrentDictionary() == nil 时必须置 screenLocked = nil 触发 fail-safe；
    // dict != nil 但缺 CGSSessionScreenIsLocked 键在 macOS 解锁桌面语义下返回 false。
    let locked = parseSessionScreenLocked(dict)
    let lockedTime: Double? = {
        guard let dict = dict, let raw = dict["CGSSessionScreenLockedTime"] else { return nil }
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber { return n.doubleValue }
        return nil
    }()

    let resolvedPID = targetPID ?? getGeminiApp()?.processIdentifier
    let displays = fetchOnlineDisplays()
    let cgWindows = fetchAllCGWindows()
    let dispEval = evaluateTargetDisplayAsleep(displays: displays, windows: cgWindows, targetPID: resolvedPID)
    let clamshell = isClamshellClosed()

    let saverRunning: Bool?
    let saverMode: String
    if let native = isScreenSaverRunning() {
        saverRunning = native
        saverMode = "native"
    } else {
        let fb = evaluateScreenSaverFallback(windows: cgWindows, displays: displays)
        saverRunning = fb.running
        saverMode = fb.mode
    }

    let snap = ScreenLockSleepSnapshot(
        screenLocked: locked,
        displayAsleep: dispEval.targetAsleep,
        lockUIShowing: isScreenLockUIShowing(),
        keybagLockState: getKeybagLockState(),
        screenLockedTime: lockedTime,
        screenSaverRunning: saverRunning,
        saverProbeMode: saverMode,
        clamshellClosed: clamshell,
        hasExternalOnlineDisplay: dispEval.hasExternalOnline,
        windowSpaceHint: dispEval.windowSpaceHint,
        timestamp: now
    )
    gPhaseTracker.lastLockSnapshot = snap
    return snap
}

/// 严格 fail-safe 判定是否需要密码解锁：未知/缺失/撕裂态/宽限期已到期或余量 <=5s 一律按需要密码处理，宁可不唤醒也不误亮屏。
func isPasswordRequired() -> Bool {
    return readScreenLockSleepSnapshot().isPasswordRequiredFailSafe
}

/// 仅在已二次确认非真密码锁屏态后调用 SACScreenSaverStopNow 解除免密屏保护盾。
func stopScreenSaverIfSafe() {
    let snap = readScreenLockSleepSnapshot()
    guard !snap.isPasswordRequiredFailSafe, let fn = LockStateBridge.sacScreenSaverStopNow else { return }
    fn()
}

private let kDisplaySleepAssertionName = "com.geminidock.ax-helper.prevent-idle-display-sleep"
private let displaySleepAssertionLock = NSLock()
private var displaySleepAssertionID: IOPMAssertionID = 0
private var hasDisplaySleepAssertion = false
private var gSignalSafeAssertionID: IOPMAssertionID = 0

func installTerminationSignalHandlers() {
    let handler: @convention(c) (Int32) -> Void = { sig in
        // 信号上下文避免加锁，直接释放原子记录的断言 ID
        let id = gSignalSafeAssertionID
        if id != 0 {
            gSignalSafeAssertionID = 0
            _ = IOPMAssertionRelease(id)
        }
        _exit(sig == SIGINT ? 130 : 143)
    }
    signal(SIGTERM, handler)
    signal(SIGINT, handler)
}

/// 幂等创建进程级防显示器空闲息屏断言（PreventUserIdleDisplaySleep），防止长 AX 操作中途再次熄屏。
/// 仅在已通过 fail-safe 安全校验的路径调用；进程退出时系统自动释放，不影响命令结束后按策略自动息屏。
@discardableResult
func acquireDisplaySleepAssertionIfNeeded() -> Bool {
    displaySleepAssertionLock.lock()
    defer { displaySleepAssertionLock.unlock() }
    if hasDisplaySleepAssertion {
        return true
    }
    var assertionID: IOPMAssertionID = 0
    let ret = IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn),
        kDisplaySleepAssertionName as CFString,
        &assertionID
    )
    if ret == kIOReturnSuccess {
        displaySleepAssertionID = assertionID
        gSignalSafeAssertionID = assertionID
        hasDisplaySleepAssertion = true
        return true
    }
    return false
}

/// 立即释放当前进程持有的防显示器空闲息屏断言（真密码锁屏/indeterminate 中止及进程退出前调用）。
func releaseDisplaySleepAssertion() {
    displaySleepAssertionLock.lock()
    defer { displaySleepAssertionLock.unlock() }
    guard hasDisplaySleepAssertion else { return }
    let id = displaySleepAssertionID
    gSignalSafeAssertionID = 0
    _ = IOPMAssertionRelease(id)
    displaySleepAssertionID = 0
    hasDisplaySleepAssertion = false
}

/// 异步拉起 caffeinate -u -t <seconds>，重定向标准流避免阻塞调用方读取 stdout 管道或拖慢轮询首帧。
private func spawnCaffeinateWake(seconds: Int = kWakeCaffeinateDurationSec) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
    p.arguments = ["-u", "-t", String(seconds)]
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
}

/// 纯逻辑安全唤醒状态机（覆盖 T1~T3 / 撕裂态 / 晚起屏保 / 慢握手二次唤醒 / 盒盖快退）。
func runSafeWakeLoop<Window>(
    timeoutSec: Double = kWakePollTimeoutSec,
    fallbackStopSaverDelaySec: Double = kWakeFallbackStopSaverDelaySec,
    indeterminateDebounceSec: Double = kWakeTransientIndeterminateMaxSec,
    pollIntervalSec: Double = Double(kWakePollIntervalMs) / 1000.0,
    stopSaverRetryIntervalSec: Double = kWakeStopSaverRetryIntervalSec,
    maxStopSaverAttempts: Int = kWakeMaxStopSaverAttempts,
    secondSpawnDelaySec: Double = kWakeSecondSpawnDelaySec,
    lateSaverWindowSec: Double = kWakeLateSaverWindowSec,
    maxPollIterations: Int? = nil,
    readSnapshot: () -> ScreenLockSleepSnapshot,
    getWindow: () -> Window?,
    spawnWake: () -> Void,
    stopSaver: () -> Void,
    sleepStep: (Double) -> Void,
    onAbort: () -> Void = {},
    onPhase: ((String, ScreenLockSleepSnapshot) -> Void)? = nil
) -> WakeLoopOutcome<Window> {
    let initialSnap = readSnapshot()
    if let indet = initialSnap.indeterminateDetail {
        return .failed(MainWindowFailureContext(
            reason: .lockSignalIndeterminate,
            snapshot: initialSnap,
            detail: indet
        ))
    }
    if let definitive = initialSnap.definitivePasswordLockDetail {
        return .failed(MainWindowFailureContext(
            reason: .passwordLocked,
            snapshot: initialSnap,
            detail: definitive
        ))
    }
    if initialSnap.isUnwakeableClamshell {
        return .failed(MainWindowFailureContext(
            reason: .displayAsleepClamshell,
            snapshot: initialSnap,
            detail: "盒盖且无外接显示器"
        ))
    }
    if initialSnap.screenLocked == false && !initialSnap.displayAsleep {
        if let mw = getWindow() {
            return .window(mw)
        }
        return .failed(MainWindowFailureContext(
            reason: .noMainWindow,
            snapshot: initialSnap,
            detail: nil
        ))
    }

    onPhase?("wake_spawn_1", initialSnap)
    spawnWake()
    var spawnWakeCount = 1
    var stopSaverAttempts = 0
    var lastStopSaverTs: Double? = nil
    var triedFallbackStopSaver = false
    var prevDisplayAsleep = initialSnap.displayAsleep
    var displayWokeAtTs: Double? = nil

    // 黑屏态不在屏幕尚未点亮的第 0 微秒耗尽 stopSaver；仅当屏幕已亮且处于免密屏保时立即尝试一次。
    if initialSnap.screenLocked == true && !initialSnap.isPasswordRequiredFailSafe && initialSnap.screenSaverRunning == true && !initialSnap.displayAsleep {
        stopSaver()
        stopSaverAttempts = 1
        lastStopSaverTs = initialSnap.timestamp
    }

    let safeTimeoutSec = (timeoutSec.isFinite && timeoutSec >= 0) ? timeoutSec : kWakePollTimeoutSec
    let safeFallbackSec = (fallbackStopSaverDelaySec.isFinite && fallbackStopSaverDelaySec >= 0) ? fallbackStopSaverDelaySec : kWakeFallbackStopSaverDelaySec
    let safeDebounceSec = (indeterminateDebounceSec.isFinite && indeterminateDebounceSec >= 0) ? indeterminateDebounceSec : kWakeTransientIndeterminateMaxSec
    let safeRetryIntervalSec = (stopSaverRetryIntervalSec.isFinite && stopSaverRetryIntervalSec >= 0) ? stopSaverRetryIntervalSec : kWakeStopSaverRetryIntervalSec
    let safeMaxStopAttempts = max(0, maxStopSaverAttempts)
    let safeSecondSpawnSec = (secondSpawnDelaySec.isFinite && secondSpawnDelaySec >= 0) ? secondSpawnDelaySec : kWakeSecondSpawnDelaySec
    let safeLateSaverWindowSec = (lateSaverWindowSec.isFinite && lateSaverWindowSec >= 0) ? lateSaverWindowSec : kWakeLateSaverWindowSec

    let startTs = initialSnap.timestamp
    let fallbackStopAt = startTs + safeFallbackSec
    let deadline = startTs + safeTimeoutSec
    var indeterminateSince: Double? = nil
    var iterations = 0

    while true {
        let snap = readSnapshot()
        if iterations == 0 {
            onPhase?("wake_poll", snap)
        }
        // 记录 asleep -> awake 边沿，开启晚起屏保窗口
        let justWokeUp = (prevDisplayAsleep && !snap.displayAsleep)
        if justWokeUp {
            displayWokeAtTs = snap.timestamp
        }
        prevDisplayAsleep = snap.displayAsleep

        // 每帧先无条件检查真密码/撕裂态信号，防止解盾途中出现撕裂态被错误放行
        if let definitiveDetail = snap.definitivePasswordLockDetail {
            onAbort()
            return .failed(MainWindowFailureContext(
                reason: .wakeAbortedPasswordLocked,
                snapshot: snap,
                detail: definitiveDetail
            ))
        }
        if snap.isUnwakeableClamshell {
            onAbort()
            return .failed(MainWindowFailureContext(
                reason: .displayAsleepClamshell,
                snapshot: snap,
                detail: "盒盖且无外接显示器"
            ))
        }

        // 若 session_dict_unavailable / lockUI==nil / keybag==nil（非仅宽限时间戳瞬态缺失），零延迟按 indeterminate 中止
        if let indetDetail = snap.indeterminateDetail {
            let onlyGraceTimeMissing = (snap.screenLocked == true && snap.lockUIShowing != nil && snap.keybagLockState != nil && snap.saverProbeMode != "unavailable" && snap.screenLockedTime == nil)
            if !onlyGraceTimeMissing {
                onAbort()
                return .failed(MainWindowFailureContext(
                    reason: .wakeAbortedIndeterminate,
                    snapshot: snap,
                    detail: indetDetail
                ))
            }
            if let since = indeterminateSince {
                if snap.timestamp < since {
                    indeterminateSince = snap.timestamp
                } else if snap.timestamp - since >= safeDebounceSec {
                    onAbort()
                    return .failed(MainWindowFailureContext(
                        reason: .wakeAbortedIndeterminate,
                        snapshot: snap,
                        detail: indetDetail
                    ))
                }
            } else {
                indeterminateSince = snap.timestamp
            }
        } else if snap.screenLocked == false && !snap.displayAsleep {
            indeterminateSince = nil
            // 若晚起屏保仍在运行（native 探针）则尝试解除后再拿窗
            let inLateWindow = displayWokeAtTs.map { (snap.timestamp - $0) <= safeLateSaverWindowSec } ?? false
            if snap.screenSaverRunning == true && inLateWindow && stopSaverAttempts < safeMaxStopAttempts {
                let throttlePassed = justWokeUp || (lastStopSaverTs.map {
                    snap.timestamp >= $0 && (snap.timestamp - $0) >= safeRetryIntervalSec
                } ?? true)
                if throttlePassed {
                    stopSaver()
                    stopSaverAttempts += 1
                    lastStopSaverTs = snap.timestamp
                }
            } else if let mw = getWindow() {
                onPhase?("wake_done", snap)
                return .window(mw)
            }
        } else if snap.screenLocked == false {
            // 未锁但目标屏仍睡：清零防抖计时，t>=3.5s 补发第 2 次唤醒
            indeterminateSince = nil
            if spawnWakeCount < 2 && (snap.timestamp - startTs) >= safeSecondSpawnSec {
                onPhase?("wake_spawn_2", snap)
                spawnWake()
                spawnWakeCount += 1
            }
        } else {
            // screenLocked == true && !isPasswordRequiredFailSafe
            indeterminateSince = nil
            if snap.displayAsleep && spawnWakeCount < 2 && (snap.timestamp - startTs) >= safeSecondSpawnSec {
                onPhase?("wake_spawn_2", snap)
                spawnWake()
                spawnWakeCount += 1
            }
            if stopSaverAttempts < safeMaxStopAttempts {
                let inLateWindow = displayWokeAtTs.map { (snap.timestamp - $0) <= safeLateSaverWindowSec } ?? false
                if snap.screenSaverRunning == true {
                    let readyToStop = !snap.displayAsleep || inLateWindow || snap.timestamp >= fallbackStopAt
                    let throttlePassed = justWokeUp || (lastStopSaverTs.map {
                        snap.timestamp >= $0 && (snap.timestamp - $0) >= safeRetryIntervalSec
                    } ?? true)
                    if readyToStop && throttlePassed {
                        stopSaver()
                        stopSaverAttempts += 1
                        lastStopSaverTs = snap.timestamp
                    }
                } else if !triedFallbackStopSaver && stopSaverAttempts == 0 && snap.timestamp >= fallbackStopAt {
                    stopSaver()
                    stopSaverAttempts += 1
                    triedFallbackStopSaver = true
                    lastStopSaverTs = snap.timestamp
                }
            }
        }
        iterations += 1
        if snap.timestamp >= deadline {
            break
        }
        if let maxIter = maxPollIterations, iterations >= maxIter {
            break
        }
        sleepStep(pollIntervalSec)
    }

    let finalSnap = readSnapshot()
    if let definitiveDetail = finalSnap.definitivePasswordLockDetail {
        onAbort()
        return .failed(MainWindowFailureContext(
            reason: .wakeAbortedPasswordLocked,
            snapshot: finalSnap,
            detail: definitiveDetail
        ))
    }
    if let indetDetail = finalSnap.indeterminateDetail {
        onAbort()
        return .failed(MainWindowFailureContext(
            reason: .wakeAbortedIndeterminate,
            snapshot: finalSnap,
            detail: indetDetail
        ))
    }
    if finalSnap.isUnwakeableClamshell {
        onAbort()
        return .failed(MainWindowFailureContext(
            reason: .displayAsleepClamshell,
            snapshot: finalSnap,
            detail: "盒盖且无外接显示器"
        ))
    }
    if finalSnap.screenLocked == false && !finalSnap.displayAsleep, let mw = getWindow() {
        onPhase?("wake_done", finalSnap)
        return .window(mw)
    }
    if finalSnap.screenLocked == true {
        let lateSaver = (finalSnap.screenSaverRunning == true && displayWokeAtTs != nil)
        return .failed(MainWindowFailureContext(
            reason: lateSaver ? .wakeTimeoutLateScreensaver : .wakeTimeoutScreenLocked,
            snapshot: finalSnap,
            detail: nil
        ))
    }
    if finalSnap.displayAsleep {
        return .failed(MainWindowFailureContext(
            reason: .wakeTimeoutDisplayAsleep,
            snapshot: finalSnap,
            detail: nil
        ))
    }
    return .failed(MainWindowFailureContext(
        reason: .wakeTimeoutNoWindow,
        snapshot: finalSnap,
        detail: nil
    ))
}

func wakeDisplayAndDismissGraceLockDetailed(
    _ axApp: AXUIElement,
    targetPID: pid_t? = nil,
    profile: WakeProfile = .standard
) -> WakeLoopOutcome<AXUIElement> {
    let t0 = CFAbsoluteTimeGetCurrent()
    let outcome = runSafeWakeLoop(
        timeoutSec: profile.timeoutSec,
        readSnapshot: { readScreenLockSleepSnapshot(targetPID: targetPID) },
        getWindow: { getMainWindow(axApp) },
        spawnWake: {
            _ = acquireDisplaySleepAssertionIfNeeded()
            spawnCaffeinateWake(seconds: kWakeCaffeinateDurationSec)
        },
        stopSaver: { stopScreenSaverIfSafe() },
        sleepStep: { sec in usleep(useconds_t(max(0.0, sec) * 1_000_000.0)) },
        onAbort: { releaseDisplaySleepAssertion() },
        onPhase: { p, snap in gPhaseTracker.setPhase(p, snapshot: snap) }
    )
    gPhaseTracker.addWakeMs((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
    if case .failed(let failure) = outcome, failure.reason != .wakeTimeoutNoWindow {
        releaseDisplaySleepAssertion()
    }
    return outcome
}

/// 精确静态/唤醒失败上下文构造函数：didAttemptWake 默认 false，未经过唤醒循环绝不误报 wake_timeout_*。
func snapshotFailureContext(
    _ snap: ScreenLockSleepSnapshot = readScreenLockSleepSnapshot(),
    didAttemptWake: Bool = false
) -> MainWindowFailureContext {
    if let indet = snap.indeterminateDetail {
        return MainWindowFailureContext(
            reason: didAttemptWake ? .wakeAbortedIndeterminate : .lockSignalIndeterminate,
            snapshot: snap,
            detail: indet
        )
    }
    if let definitive = snap.definitivePasswordLockDetail {
        return MainWindowFailureContext(
            reason: didAttemptWake ? .wakeAbortedPasswordLocked : .passwordLocked,
            snapshot: snap,
            detail: definitive
        )
    }
    if snap.isUnwakeableClamshell {
        return MainWindowFailureContext(
            reason: .displayAsleepClamshell,
            snapshot: snap,
            detail: "盒盖且无外接显示器"
        )
    }
    if snap.screenLocked == true {
        return MainWindowFailureContext(
            reason: didAttemptWake ? .wakeTimeoutScreenLocked : .screenLockedNoWake,
            snapshot: snap,
            detail: nil
        )
    }
    if snap.displayAsleep {
        return MainWindowFailureContext(
            reason: didAttemptWake ? .wakeTimeoutDisplayAsleep : .displayAsleepNoWake,
            snapshot: snap,
            detail: nil
        )
    }
    return MainWindowFailureContext(
        reason: didAttemptWake ? .wakeTimeoutNoWindow : .noMainWindow,
        snapshot: snap,
        detail: nil
    )
}

func mainWindowUnavailableError(_ fallback: String, context ctx: MainWindowFailureContext) -> String {
    let snap = ctx.snapshot
    let stateText = snap.keybagLockState.map { String($0) } ?? "nil"
    switch ctx.reason {
    case .appNotRunning:
        return "\(fallback)（Gemini.app 未运行）"
    case .lockSignalIndeterminate:
        let detail = ctx.detail ?? snap.indeterminateDetail ?? "无法读取锁屏信号"
        return "\(fallback)（macOS 锁屏信号未知，keybag_lock_state=\(stateText)，\(detail)，已按 fail-safe 拦截；请确认解锁后重试）"
    case .passwordLocked:
        let detail = ctx.detail ?? snap.definitivePasswordLockDetail ?? snap.indeterminateDetail ?? "Keybag 处于需密码状态"
        return "\(fallback)（macOS 当前处于真密码锁屏状态，keybag_lock_state=\(stateText)，\(detail)，已跳过自动唤醒；请解锁屏幕后重试）"
    case .screenLockedNoWake:
        return "\(fallback)（macOS 当前处于免密屏保/熄屏护盾态，本策略未执行唤醒，可解锁或唤醒后重试）"
    case .displayAsleepNoWake:
        return "\(fallback)（macOS 显示器当前处于息屏状态，本策略未执行唤醒，可唤醒屏幕后重试）"
    case .displayAsleepClamshell:
        return "\(fallback)（macOS 当前处于盒盖且无外接显示器状态，已跳过无效唤醒；请开盖或连接显示器后重试）"
    case .wakeAbortedPasswordLocked:
        let detail = ctx.detail ?? snap.definitivePasswordLockDetail ?? "Keybag 处于需密码状态"
        return "\(fallback)（macOS 安全唤醒中途检测到真密码锁屏，keybag_lock_state=\(stateText)，\(detail)，已立即中止唤醒；请解锁屏幕后重试）"
    case .wakeAbortedIndeterminate:
        let detail = ctx.detail ?? snap.indeterminateDetail ?? "无法确认宽限状态"
        return "\(fallback)（macOS 免密唤醒过渡期无法确认锁屏宽限状态，keybag_lock_state=\(stateText)，\(detail)，已按 fail-safe 中止唤醒；请轻触屏幕或解锁后重试）"
    case .wakeTimeoutScreenLocked:
        return "\(fallback)（macOS 当前处于免密屏保/熄屏护盾态，尝试安全唤醒后仍未恢复；请轻触屏幕或解锁后重试）"
    case .wakeTimeoutLateScreensaver:
        return "\(fallback)（macOS 亮屏后检测到晚起屏保，多次解除后仍未恢复；请轻触屏幕后重试）"
    case .wakeTimeoutDisplayAsleep:
        return "\(fallback)（macOS 显示器当前处于休眠/息屏状态，尝试安全唤醒后仍未亮起；请唤醒屏幕或运行 caffeinate -dimsu 后重试）"
    case .wakeTimeoutNoWindow:
        return "\(fallback)（macOS 屏幕已从息屏/护盾恢复，但 WindowServer 尚未暴露 Gemini 主窗口；请稍后重试或确认 Gemini 主窗口未被关闭）"
    case .noMainWindow:
        return fallback
    }
}

/// 纯判定函数：allowCreate 路径在回退 open -g 前二次强校验，任何锁屏/未知/息屏/盒盖均严禁执行 open -g。
func shouldAllowOpenNewChatFallback(snapshot snap: ScreenLockSleepSnapshot) -> Bool {
    if snap.isPasswordRequiredFailSafe { return false }
    if snap.isUnwakeableClamshell { return false }
    if snap.screenLocked != false { return false }
    if snap.displayAsleep { return false }
    return true
}

/// 可离线测试的 open -g TOCTOU 回退保护执行器（菜单探测前后均阻断熔断态执行 open -g）。
func createMainWindowWithTOCTOUGuard<Window>(
    tryMenuOpen: () -> Window?,
    readPreOpenSnapshot: () -> ScreenLockSleepSnapshot,
    runOpenNewChat: () -> Bool,
    waitForWindowAfterOpen: () -> Window?,
    isCircuitBroken: () -> Bool = { gAXCircuitBroken }
) -> WakeLoopOutcome<Window> {
    if isCircuitBroken() {
        return .failed(snapshotFailureContext(readPreOpenSnapshot(), didAttemptWake: false))
    }
    if let mw = tryMenuOpen() {
        return .window(mw)
    }
    if isCircuitBroken() {
        return .failed(snapshotFailureContext(readPreOpenSnapshot(), didAttemptWake: false))
    }
    let preOpenSnap = readPreOpenSnapshot()
    guard shouldAllowOpenNewChatFallback(snapshot: preOpenSnap) else {
        return .failed(snapshotFailureContext(preOpenSnap, didAttemptWake: false))
    }
    _ = runOpenNewChat()
    if let mw = waitForWindowAfterOpen() {
        return .window(mw)
    }
    return .failed(snapshotFailureContext(readPreOpenSnapshot(), didAttemptWake: false))
}

/// 首次探测主窗口（可注入探针用于离线夹具）：
/// - 调用面向 axApp 的 IPC 前先切 startAXScan()，严禁前置到 readScreenLockSleepSnapshot / runSafeWakeLoop 之前。
/// - 仅当 getWindow 返 nil 且 gAXConsecutiveCannotComplete > 0（确认遭遇 -25205）时补探至触发熔断；
///   正常 ⌘W 无窗（gAXConsecutiveCannotComplete == 0）零延迟返 nil，绝不误触发。
func probeMainWindowOrTripCircuitWithProbes<Window>(
    phaseTracker: PhaseTracker = gPhaseTracker,
    getWindow: () -> Window?,
    probeAttr: () -> Void
) -> Window? {
    phaseTracker.startAXScan()
    if let mw = getWindow() { return mw }
    var attempts = 0
    while gAXConsecutiveCannotComplete > 0 && !gAXCircuitBroken && attempts < kAXCircuitBreakThreshold {
        attempts += 1
        probeAttr()
    }
    return nil
}

func probeMainWindowOrTripCircuit(_ axApp: AXUIElement) -> AXUIElement? {
    return probeMainWindowOrTripCircuitWithProbes(
        phaseTracker: gPhaseTracker,
        getWindow: { getMainWindow(axApp) },
        probeAttr: { _ = axAttr(axApp, kAXRoleAttribute) }
    )
}

/// 统一 AX 入口门控：合并废弃原重复的两套入口，覆盖全部 4 种 mode 与 2 种 wakePolicy。
func acquireMainWindow(
    _ axApp: AXUIElement,
    app: NSRunningApplication,
    mode: WindowAcquireMode,
    wakePolicy: WindowWakePolicy
) -> WakeLoopOutcome<AXUIElement> {
    gPhaseTracker.setPhase("gate_enter")
    let tGate0 = CFAbsoluteTimeGetCurrent()
    gPhaseTracker.setPhase("lock_snapshot")
    var entrySnap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)

    // 1. 真锁密 / 撕裂态 / 信号未知：零唤醒、零保活、零弹窗、零 open -g
    if entrySnap.isPasswordRequiredFailSafe {
        gPhaseTracker.recordGateMs((CFAbsoluteTimeGetCurrent() - tGate0) * 1000.0)
        return .failed(snapshotFailureContext(entrySnap, didAttemptWake: false))
    }

    // 2. 纯盒盖快退（.safeWake 且 AC 供电下补 1 次 400ms 复核防热插拔瞬态）
    if entrySnap.isUnwakeableClamshell {
        if case .safeWake = wakePolicy, isACPowerConnected() {
            usleep(kClamshellACRecheckDelayUs)
            entrySnap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
            if entrySnap.isPasswordRequiredFailSafe || entrySnap.isUnwakeableClamshell {
                gPhaseTracker.recordGateMs((CFAbsoluteTimeGetCurrent() - tGate0) * 1000.0)
                return .failed(snapshotFailureContext(entrySnap, didAttemptWake: false))
            }
        } else {
            gPhaseTracker.recordGateMs((CFAbsoluteTimeGetCurrent() - tGate0) * 1000.0)
            return .failed(snapshotFailureContext(entrySnap, didAttemptWake: false))
        }
    }
    gPhaseTracker.recordGateMs((CFAbsoluteTimeGetCurrent() - tGate0) * 1000.0)

    let shouldAssertDisplay: Bool = {
        if case .noWake = wakePolicy { return false }
        return true
    }()

    // 3. 亮屏且解锁
    if entrySnap.screenLocked == false && !entrySnap.displayAsleep {
        if let mw = probeMainWindowOrTripCircuit(axApp) {
            if shouldAssertDisplay { _ = acquireDisplaySleepAssertionIfNeeded() }
            return .window(mw)
        }
        if gAXCircuitBroken {
            return .failed(MainWindowFailureContext(reason: .noMainWindow, snapshot: entrySnap, detail: "ax_circuit_broken"))
        }
        if mode != .allowCreate {
            return .failed(MainWindowFailureContext(reason: .noMainWindow, snapshot: entrySnap, detail: nil))
        }
    }

    // 4. 锁屏免密 或 目标屏休眠
    var wakeFailure: MainWindowFailureContext? = nil
    if entrySnap.screenLocked == true || entrySnap.displayAsleep {
        switch wakePolicy {
        case .noWake:
            return .failed(snapshotFailureContext(entrySnap, didAttemptWake: false))
        case .safeWake(let profile):
            switch wakeDisplayAndDismissGraceLockDetailed(axApp, targetPID: app.processIdentifier, profile: profile) {
            case .window(let mw):
                if shouldAssertDisplay { _ = acquireDisplaySleepAssertionIfNeeded() }
                gPhaseTracker.startAXScan()
                return .window(mw)
            case .failed(let failure):
                if mode == .allowCreate && failure.reason == .wakeTimeoutNoWindow && !gAXCircuitBroken {
                    wakeFailure = failure
                } else {
                    if failure.reason != .passwordLocked &&
                       failure.reason != .lockSignalIndeterminate &&
                       failure.reason != .wakeAbortedPasswordLocked &&
                       failure.reason != .wakeAbortedIndeterminate &&
                       failure.reason != .displayAsleepClamshell {
                        let afterSnap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
                        if !afterSnap.isPasswordRequiredFailSafe &&
                           !afterSnap.isUnwakeableClamshell &&
                           afterSnap.screenLocked == false &&
                           !afterSnap.displayAsleep,
                           let mw = probeMainWindowOrTripCircuit(axApp) {
                            if shouldAssertDisplay { _ = acquireDisplaySleepAssertionIfNeeded() }
                            return .window(mw)
                        }
                    }
                    releaseDisplaySleepAssertion()
                    return .failed(failure)
                }
            }
        }
    }

    // 5. allowCreate 后台建窗（其余模式已提前返回）
    guard mode == .allowCreate else {
        return .failed(wakeFailure ?? snapshotFailureContext(readScreenLockSleepSnapshot(targetPID: app.processIdentifier), didAttemptWake: false))
    }
    if gAXCircuitBroken {
        releaseDisplaySleepAssertion()
        return .failed(wakeFailure ?? snapshotFailureContext(readScreenLockSleepSnapshot(targetPID: app.processIdentifier), didAttemptWake: false))
    }

    let preCreateSnap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
    guard shouldAllowOpenNewChatFallback(snapshot: preCreateSnap) else {
        releaseDisplaySleepAssertion()
        return .failed(snapshotFailureContext(preCreateSnap, didAttemptWake: false))
    }
    _ = acquireDisplaySleepAssertionIfNeeded()

    let wasHidden = app.isHidden
    let createOutcome: WakeLoopOutcome<AXUIElement> = createMainWindowWithTOCTOUGuard(
        tryMenuOpen: {
            gPhaseTracker.startAXScan()
            if let mb = axAttr(axApp, kAXMenuBarAttribute) {
                let openTitles = Set(["打开应用", "Open App", "Open Gemini"])
                if let openItem = axFind(mb as! AXUIElement, maxDepth: 4, pred: { openTitles.contains(axString($0, kAXTitleAttribute)) }) {
                    axPress(openItem)
                    let opened = waitUntil(timeoutSec: kWindowAppearTimeoutSec, intervalMs: 120) { getMainWindow(axApp) != nil }
                    if opened {
                        return getMainWindow(axApp)
                    }
                }
            }
            return nil
        },
        readPreOpenSnapshot: { readScreenLockSleepSnapshot(targetPID: app.processIdentifier) },
        runOpenNewChat: { runProcess("/usr/bin/open", ["-g", "googlegemini://newchat"]) == 0 },
        waitForWindowAfterOpen: {
            _ = waitUntil(timeoutSec: 8.0, intervalMs: 150) { getMainWindow(axApp) != nil }
            return getMainWindow(axApp)
        }
    )

    switch createOutcome {
    case .window(let mw):
        // 若原本为隐藏态保持 hidden；若 wasHidden == false 则保持普通后台非激活态，严禁强设 kAXMinimizedAttribute = true。
        if wasHidden {
            _ = AXUIElementSetAttributeValue(axApp, kAXHiddenAttribute as CFString, kCFBooleanTrue)
        }
        gPhaseTracker.startAXScan()
        return .window(getMainWindow(axApp) ?? mw)
    case .failed(let failure):
        releaseDisplaySleepAssertion()
        if let wf = wakeFailure,
           !failure.snapshot.isPasswordRequiredFailSafe &&
           !failure.snapshot.isUnwakeableClamshell &&
           failure.snapshot.screenLocked == false &&
           !failure.snapshot.displayAsleep {
            return .failed(wf)
        }
        return .failed(failure)
    }
}

/// 纯函数：仅在完全解锁且亮屏、无密码锁/未知信号/纯盒盖时允许 --allow-tool-confirmation 执行点击写入。
func isSafeForConfirmWrite(_ snap: ScreenLockSleepSnapshot) -> Bool {
    return !snap.isPasswordRequiredFailSafe
        && !snap.isUnwakeableClamshell
        && snap.screenLocked == false
        && !snap.displayAsleep
}

/// 纯函数：当工具确认写入前/后状态不安全时构造统一早退结果（ok: false, code: 11, conv_found: false, conv_scan_skipped: true）。
func makeConfirmWriteAbortResult(snap: ScreenLockSleepSnapshot, convId: String, message: String) -> JSONResult? {
    guard !isSafeForConfirmWrite(snap) else { return nil }
    let failure = snapshotFailureContext(snap, didAttemptWake: false)
    var res = JSONResult(
        ok: false,
        code: 11,
        error: mainWindowUnavailableError(message, context: failure),
        gemini_running: true,
        conv_id: convId,
        conv_found: false,
        conv_scan_skipped: true,
        in_progress: false,
        needs_attention: true
    )
    applyLockDiag(to: &res, failure: failure)
    return res
}

/// 纯函数：当 gAXCircuitBroken 熔断中止扫描时复读快照决定退出码：
/// 非安全态（锁屏/免密屏保/熄屏/纯盒盖/未知信号）仍返回 11 与真实锁屏原因；
/// 解锁亮屏态统一返回 13 + ax_ipc_degraded: true 且清空 window_unavailable_reason。
func makeAXCircuitBreakResult(
    snap: ScreenLockSleepSnapshot,
    message: String,
    mountDir: String? = nil,
    geminiRunning: Bool? = nil,
    convId: String? = nil,
    inProgress: Bool? = nil,
    needsAttention: Bool? = nil,
    continued: Bool? = nil,
    stopped: Bool? = nil,
    renamed: Bool? = nil,
    dispatchMode: String? = nil,
    stepTimingsMs: [String: Double]? = nil,
    lastPhase: String? = nil,
    timeoutCount: Int? = nil
) -> JSONResult {
    let safe = isSafeForConfirmWrite(snap)
    var res = JSONResult(
        ok: false,
        code: safe ? 13 : 11,
        error: message,
        mount_dir: mountDir,
        gemini_running: geminiRunning,
        conv_id: convId,
        dispatch_mode: dispatchMode,
        conv_found: false,
        conv_scan_skipped: true,
        in_progress: inProgress,
        needs_attention: needsAttention,
        continued: continued,
        stopped: stopped,
        renamed: renamed,
        step_timings_ms: stepTimingsMs,
        ax_ipc_degraded: true,
        last_ax_phase: lastPhase,
        last_ax_timeout_count: timeoutCount
    )
    if safe {
        applyLockDiag(to: &res, snapshot: snap, reason: nil)
        res.window_unavailable_reason = nil
    } else {
        let failure = snapshotFailureContext(snap, didAttemptWake: false)
        applyLockDiag(to: &res, failure: failure)
    }
    return res
}

/// 纯函数：判定冷启动（ensureGeminiRunning / open -g -j -a）前是否必须拦截。
func evaluatePreLaunchLockGate(snap: ScreenLockSleepSnapshot) -> MainWindowFailureContext? {
    if snap.isPasswordRequiredFailSafe || snap.isUnwakeableClamshell {
        return snapshotFailureContext(snap, didAttemptWake: false)
    }
    return nil
}

/// prepare-pool-slot 与 dispatch 共用：在 ensureGeminiRunning() 拉起 App 前执行锁屏/纯盒盖拦截。
/// AC 供电下初判纯盒盖补 1 次 400ms 复核，防止 Dock/DP 热插拔瞬态误拦；
/// 免密息屏/屏保且非盒盖允许继续进入 ensureGeminiRunning() + acquireMainWindow(.allowCreate, .safeWake)。
func enforcePreLaunchLockGateOrExit() {
    gPhaseTracker.setPhase("lock_snapshot")
    let tGate0 = CFAbsoluteTimeGetCurrent()
    var snap = readScreenLockSleepSnapshot()
    if snap.isUnwakeableClamshell && isACPowerConnected() {
        usleep(kClamshellACRecheckDelayUs)
        snap = readScreenLockSleepSnapshot()
    }
    gPhaseTracker.recordGateMs((CFAbsoluteTimeGetCurrent() - tGate0) * 1000.0)
    if let failure = evaluatePreLaunchLockGate(snap: snap) {
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("当前屏幕状态不允许启动或唤醒 Gemini.app", context: failure)
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    }
}

/// 计算 check 子命令传递给 applyLockDiag 的可选 reason：
/// 仅在非真密码锁屏/非信号未知且非纯盒盖时给出 .screenLockedNoWake / .displayAsleepNoWake，
/// 其余返回 nil 交由 applyLockDiag 精确落位 password_locked / lock_signal_indeterminate / display_asleep_clamshell。
func checkDiagnosticReason(for snap: ScreenLockSleepSnapshot) -> MainWindowUnavailableReason? {
    if snap.isPasswordRequiredFailSafe || snap.isUnwakeableClamshell {
        return nil
    }
    if snap.screenLocked == true { return .screenLockedNoWake }
    if snap.displayAsleep { return .displayAsleepNoWake }
    return nil
}

/// 纯函数：conv-status 入口锁检（先于 getGeminiApp()）与 app_not_running 归类边界（r4 P2-2）。
struct ConvStatusPreGateDecision {
    let shouldProceed: Bool
    let reason: MainWindowUnavailableReason?
    let detail: String?
    let isAppNotRunning: Bool
}

func evaluateConvStatusPreGate(
    snap: ScreenLockSleepSnapshot,
    hasApp: Bool,
    noWake: Bool
) -> ConvStatusPreGateDecision {
    if let indet = snap.indeterminateDetail {
        return ConvStatusPreGateDecision(shouldProceed: false, reason: .lockSignalIndeterminate, detail: indet, isAppNotRunning: false)
    }
    if let definitive = snap.definitivePasswordLockDetail {
        return ConvStatusPreGateDecision(shouldProceed: false, reason: .passwordLocked, detail: definitive, isAppNotRunning: false)
    }
    if snap.isUnwakeableClamshell {
        return ConvStatusPreGateDecision(shouldProceed: false, reason: .displayAsleepClamshell, detail: "盒盖且无外接显示器", isAppNotRunning: false)
    }
    if noWake && snap.screenLocked == true {
        return ConvStatusPreGateDecision(shouldProceed: false, reason: .screenLockedNoWake, detail: nil, isAppNotRunning: false)
    }
    if noWake && snap.displayAsleep {
        return ConvStatusPreGateDecision(shouldProceed: false, reason: .displayAsleepNoWake, detail: nil, isAppNotRunning: false)
    }
    // 严格落地 r4 P2-2：!isPasswordRequiredFailSafe && !isUnwakeableClamshell && !noWake（含免密屏保与免密自然息屏）且 app == nil 时返回 app_not_running
    if !hasApp {
        return ConvStatusPreGateDecision(shouldProceed: false, reason: .appNotRunning, detail: nil, isAppNotRunning: true)
    }
    return ConvStatusPreGateDecision(shouldProceed: true, reason: nil, detail: nil, isAppNotRunning: false)
}

/// 纯函数：rename-conv 门控顺序（真锁密优先返 11，通过后隐藏/最小化返 20）。
enum RenameGateDecision {
    case proceed
    case unavailable(MainWindowFailureContext)
    case skipped(code: Int, reason: String)
}

func evaluateRenameGate<W>(
    gateOutcome: WakeLoopOutcome<W>,
    isHidden: Bool,
    isMinimized: Bool
) -> RenameGateDecision {
    if case .failed(let failure) = gateOutcome {
        return .unavailable(failure)
    }
    if isHidden {
        return .skipped(code: kExitCodeActionSkippedWindowState, reason: "app_hidden")
    }
    if isMinimized {
        return .skipped(code: kExitCodeActionSkippedWindowState, reason: "window_minimized")
    }
    return .proceed
}

func dismissStaleDialogs(_ axApp: AXUIElement) {
    if let mw = getMainWindow(axApp),
       let menu = axFind(mw, maxDepth: 15, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }) {
        axCancel(menu)
        _ = waitUntil(timeoutSec: 1.5, intervalMs: 50) {
            guard let w = getMainWindow(axApp) else { return true }
            return axFind(w, maxDepth: 15, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }) == nil
        }
    }
    if let panel = getOpenPanel(axApp) {
        if let cancelBtn = axFind(panel, maxDepth: 6, pred: { axString($0, "AXIdentifier") == "CancelButton" }) {
            axPress(cancelBtn)
            _ = waitUntil(timeoutSec: 2.0) { getOpenPanel(axApp) == nil }
        }
    }
    if let mw = getMainWindow(axApp) {
        if let sheet = axFind(mw, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXSheet" }) {
            if let cancelBtn = axFind(sheet, maxDepth: 6, pred: {
                axString($0, "AXIdentifier") == "action-button-2" ||
                axString($0, kAXDescriptionAttribute) == "取消" ||
                axString($0, kAXDescriptionAttribute) == "Cancel"
            }) {
                axPress(cancelBtn)
                _ = waitUntil(timeoutSec: 2.0) {
                    axFind(mw, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXSheet" }) == nil
                }
            }
        }
    }
}

func findComposerTextArea(_ mw: AXUIElement) -> AXUIElement? {
    let root = findContentContainer(mw) ?? mw
    let depthLimit = (root === mw) ? 20 : 16
    let matchPreferred: (AXUIElement) -> Bool = { el in
        guard axString(el, kAXRoleAttribute) == "AXTextArea" else { return false }
        let desc = axString(el, kAXDescriptionAttribute)
        let help = axString(el, kAXHelpAttribute)
        return desc.contains("分配任务") || desc.contains("接下来做什么") || desc.contains("问问") ||
               desc.contains("Assign") || desc.contains("Ask") || desc.lowercased().contains("what's next") ||
               help.contains("Gemini") || !desc.isEmpty
    }
    if let hit = axFind(root, maxDepth: depthLimit, pred: matchPreferred)
        ?? axFind(root, maxDepth: depthLimit, pred: { axString($0, kAXRoleAttribute) == "AXTextArea" }) {
        return hit
    }
    if root !== mw {
        return axFind(mw, maxDepth: 20, pred: matchPreferred)
            ?? axFind(mw, maxDepth: 20, pred: { axString($0, kAXRoleAttribute) == "AXTextArea" })
    }
    return nil
}

func findStopButton(_ mw: AXUIElement) -> AXUIElement? {
    let root = findContentContainer(mw) ?? mw
    let depthLimit = (root === mw) ? 18 : 14
    return axFind(root, maxDepth: depthLimit, pred: { axString($0, "AXIdentifier") == "stop_button" })
}

func findSendButton(_ mw: AXUIElement) -> AXUIElement? {
    let root = findContentContainer(mw) ?? mw
    let depthLimit = (root === mw) ? 18 : 14
    return axFind(root, maxDepth: depthLimit, pred: { axString($0, "AXIdentifier") == "send_button" })
}

func findFolderButton(_ mw: AXUIElement) -> AXUIElement? {
    return axFind(mw, maxDepth: 15, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let d = axString(el, kAXDescriptionAttribute)
        return d == "文件夹" || d == "Folders" || d == "Folder"
    })
}

func hasRemoveFolderButton(_ mw: AXUIElement) -> Bool {
    return axFind(mw, maxDepth: 15, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let h = axString(el, kAXHelpAttribute)
        let d = axString(el, kAXDescriptionAttribute)
        return h == "移除此选择" || h == "Remove this selection" || (d == "移除" && h.contains("选择"))
    }) != nil
}

func hasExactFolderChip(_ mw: AXUIElement, expectedName: String) -> Bool {
    guard hasRemoveFolderButton(mw) else { return false }
    return axFind(mw, maxDepth: 15, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let d = axString(el, kAXDescriptionAttribute)
        let h = axString(el, kAXHelpAttribute)
        return d == expectedName && h == expectedName
    }) != nil
}

func hasSelectedFolderChip(_ mw: AXUIElement, expectedName: String) -> Bool {
    return axFind(mw, maxDepth: 15, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let d = axString(el, kAXDescriptionAttribute)
        let h = axString(el, kAXHelpAttribute)
        return (d == expectedName && h == expectedName) || h == "移除此选择" || h == "Remove this selection"
    }) != nil
}

func isInTaskMode(_ mw: AXUIElement) -> Bool {
    if findFolderButton(mw) != nil { return true }
    if hasRemoveFolderButton(mw) { return true }
    if let ta = findComposerTextArea(mw) {
        let d = axString(ta, kAXDescriptionAttribute)
        if d.contains("分配任务") || d.lowercased().contains("assign") || d.lowercased().contains("task") {
            return true
        }
    }
    if let btn = axFind(mw, maxDepth: 15, pred: { axString($0, "AXIdentifier") == "chat-input-mode-assign" }) {
        let h = axString(btn, kAXHelpAttribute)
        if h.contains("切换到对话") || h.lowercased().contains("switch to chat") {
            return true
        }
    }
    return false
}

// MARK: - Zero-Popup Sidebar Mounted Conversation Reuse Engine

struct SidebarConvItem {
    var id: String
    var desc: String
    var element: AXUIElement
}

func findSplitGroupChildren(_ mw: AXUIElement) -> [AXUIElement] {
    guard let split = axFind(mw, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXSplitGroup" }) else {
        return []
    }
    return axChildren(split)
}

func findSplitGroupPanes(_ mw: AXUIElement) -> [AXUIElement] {
    // AXSplitGroup 子节点为 [Sidebar AXGroup, AXSplitter, Content AXGroup]；
    // 过滤掉 AXSplitter，避免把分割线误当成内容区容器（否则 ?? mw 兜底不生效且 stop_button 检测恒为 false）。
    return findSplitGroupChildren(mw).filter { axString($0, kAXRoleAttribute) != "AXSplitter" }
}

func findSidebarContainer(_ mw: AXUIElement) -> AXUIElement? {
    let panes = findSplitGroupPanes(mw)
    if panes.count >= 2 { return panes[0] }
    if let first = panes.first,
       axFind(first, maxDepth: 4, pred: {
           axString($0, kAXRoleAttribute) == "AXOutline" || axString($0, "AXIdentifier") == "sidebar_toggle"
       }) != nil {
        return first
    }
    return nil
}

func findContentContainer(_ mw: AXUIElement) -> AXUIElement? {
    let panes = findSplitGroupPanes(mw)
    if panes.count >= 2 { return panes.last }
    if let only = panes.first,
       axFind(only, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXOutline" }) == nil {
        return only
    }
    return nil
}

func listSidebarConversations(_ mw: AXUIElement) -> [SidebarConvItem] {
    let root = findSidebarContainer(mw) ?? mw
    let depthLimit = (root === mw) ? 16 : 12
    var buttons: [AXUIElement] = []
    axFindAll(root, maxDepth: depthLimit, pred: { el in
        axString(el, kAXRoleAttribute) == "AXButton" &&
        axString(el, "AXIdentifier").hasPrefix("sidebar.conversation.")
    }, out: &buttons)
    return buttons.map { btn in
        SidebarConvItem(
            id: axString(btn, "AXIdentifier"),
            desc: axString(btn, kAXDescriptionAttribute),
            element: btn
        )
    }
}

func findSidebarConversationById(_ mw: AXUIElement, convId: String) -> SidebarConvItem? {
    let root = findSidebarContainer(mw) ?? mw
    let depthLimit = (root === mw) ? 16 : 12
    guard let btn = axFind(root, maxDepth: depthLimit, pred: { el in
        axString(el, kAXRoleAttribute) == "AXButton" &&
        axString(el, "AXIdentifier") == convId
    }) else {
        return nil
    }
    return SidebarConvItem(
        id: convId,
        desc: axString(btn, kAXDescriptionAttribute),
        element: btn
    )
}

func hasAnySidebarConversation(_ mw: AXUIElement) -> Bool {
    let root = findSidebarContainer(mw) ?? mw
    let depthLimit = (root === mw) ? 16 : 12
    return axFind(root, maxDepth: depthLimit, pred: { el in
        axString(el, kAXRoleAttribute) == "AXButton" &&
        axString(el, "AXIdentifier").hasPrefix("sidebar.conversation.")
    }) != nil
}

func ensureSidebarVisible(_ axApp: AXUIElement) -> Bool {
    guard let mw = getMainWindow(axApp) else { return false }
    if hasAnySidebarConversation(mw) { return true }
    if let toggle = axFind(mw, maxDepth: 10, pred: { axString($0, "AXIdentifier") == "sidebar_toggle" }) {
        axPress(toggle)
        return waitUntil(timeoutSec: kSidebarToggleTimeoutSec, intervalMs: 80) {
            guard let w = getMainWindow(axApp) else { return false }
            return hasAnySidebarConversation(w)
        }
    }
    return false
}

func isSidebarItemNeedsAttention(_ desc: String) -> Bool {
    let lower = desc.lowercased()
    return desc.contains("需要注意") || lower.contains("needs attention")
}

func isSidebarItemBusy(_ desc: String) -> Bool {
    let lower = desc.lowercased()
    if desc.contains("进行中") || desc.contains("正在") {
        return true
    }
    if lower.contains("in progress") || lower.contains("running") {
        return true
    }
    return false
}

func isSidebarItemBusyOrNeedsAttention(_ desc: String) -> Bool {
    return isSidebarItemBusy(desc) || isSidebarItemNeedsAttention(desc)
}

// 未验证: maxDepth 20 沿用本文件其他 AX 遍历的深度,12-11 起看复用对话认错/漏认再调
func collectNonSidebarTexts(_ el: AXUIElement, maxDepth: Int = 20, depth: Int = 0, out: inout [String]) {
    if depth > maxDepth { return }
    let role = axString(el, kAXRoleAttribute)
    // 跳过侧边栏列表，避免把其他会话的标题误当成当前会话正文
    if role == "AXOutline" { return }
    if role == "AXHeading" || role == "AXStaticText" {
        let d = axString(el, kAXDescriptionAttribute)
        let v = axString(el, kAXValueAttribute)
        if !d.isEmpty { out.append(d) }
        if !v.isEmpty && v != d { out.append(v) }
    }
    for c in axChildren(el) {
        collectNonSidebarTexts(c, maxDepth: maxDepth, depth: depth + 1, out: &out)
    }
}

func conversationMatchesMountDir(_ mw: AXUIElement, mountCanonical: String, allConnected: [String]) -> Bool {
    let mountBase = URL(fileURLWithPath: mountCanonical).lastPathComponent
    guard hasExactFolderChip(mw, expectedName: mountBase) else { return false }

    var texts: [String] = []
    collectNonSidebarTexts(mw, maxDepth: 20, out: &texts)
    let joined = texts.joined(separator: "\n")

    // 严禁借用用户自己的普通聊天：仅允许复用带有 gemini-app-run 特征的自动化任务会话
    let isAutomatedTaskConv = joined.contains(".gemini-task/") ||
        joined.contains("项目工作目录是 ") ||
        joined.contains("[gapp-pool]") ||
        joined.contains("绝对路径 ")
    if !isAutomatedTaskConv {
        return false
    }

    // 检查是否存在同 basename 的其他已连接目录（如 ~/work 与 ~/Projects/work）
    let sameBaseOthers = allConnected.filter { other in
        other != mountCanonical && URL(fileURLWithPath: other).lastPathComponent == mountBase
    }

    let mountMarkers = [
        mountCanonical + "/",
        mountCanonical + "）",
        mountCanonical + ")",
        "mount=" + mountCanonical,
    ]
    let hasPositivePath = mountMarkers.contains { joined.contains($0) }

    for other in sameBaseOthers {
        let otherMarkers = [
            other + "/",
            other + "）",
            other + ")",
            "mount=" + other,
        ]
        if otherMarkers.contains(where: { joined.contains($0) }) && !hasPositivePath {
            return false
        }
    }

    if !sameBaseOthers.isEmpty {
        // 同名目录消歧：必须命中完整路径证据，防止挂错目录
        return hasPositivePath
    }
    return true
}

func conversationBodyHasMountPath(_ mw: AXUIElement, mountCanonical: String) -> Bool {
    var texts: [String] = []
    collectNonSidebarTexts(mw, maxDepth: 20, out: &texts)
    let joined = texts.joined(separator: "\n")
    let mountMarkers = [
        mountCanonical + "/",
        mountCanonical + "）",
        mountCanonical + ")",
        "mount=" + mountCanonical,
    ]
    return mountMarkers.contains { joined.contains($0) }
}

func isConversationIdleAndReady(_ mw: AXUIElement) -> Bool {
    // 若正在生成（存在 stop_button），绝不复用，防止串话
    if findStopButton(mw) != nil {
        return false
    }
    if findBackupLimitContinueButton(mw) != nil {
        return false
    }
    guard let ta = findComposerTextArea(mw) else { return false }
    if let enabled = axBool(ta, kAXEnabledAttribute), !enabled {
        return false
    }
    return true
}

func axDouble(_ el: AXUIElement, _ name: String) -> Double? {
    if let n = axAttr(el, name) as? NSNumber { return n.doubleValue }
    if let d = axAttr(el, name) as? Double { return d }
    if let s = axAttr(el, name) as? String, let d = Double(s) { return d }
    return nil
}

func axParent(_ el: AXUIElement) -> AXUIElement? {
    guard let obj = axAttr(el, kAXParentAttribute) else { return nil }
    return (obj as! AXUIElement)
}

func isElementOrRowSelected(_ btn: AXUIElement) -> (btnSelected: Bool, btnValueSelected: Bool, parentRowSelected: Bool) {
    let btnSel = (axBool(btn, kAXSelectedAttribute) == true)
    let valSel = (axBool(btn, kAXValueAttribute) == true) || (axString(btn, kAXValueAttribute) == "1")
    var rowSel = false
    var cur: AXUIElement? = btn
    for _ in 0..<3 {
        guard let parent = cur.flatMap({ axParent($0) }) else { break }
        let role = axString(parent, kAXRoleAttribute)
        if role == "AXRow" || role == "AXCell" || role == "AXGroup" {
            if axBool(parent, kAXSelectedAttribute) == true {
                rowSel = true
                break
            }
        }
        if role == "AXOutline" || role == "AXScrollArea" { break }
        cur = parent
    }
    return (btnSel, valSel, rowSel)
}

/// 纯函数：当侧栏按钮 AXPress 失败（如 AXError -25205，常见于会话本就是当前选中项）时，判断是否已选中并可安全继续。
func shouldProceedAfterSidebarPressFailure(
    pressErrRaw: Int32,
    btnSelected: Bool,
    btnValueSelected: Bool,
    parentRowSelected: Bool,
    otherSidebarSelected: Bool,
    bodyMatchesMount: Bool
) -> Bool {
    if pressErrRaw == AXError.success.rawValue { return true }
    if btnSelected || btnValueSelected || parentRowSelected { return true }
    if !otherSidebarSelected && bodyMatchesMount { return true }
    return false
}

func isSidebarConversationAlreadySelected(
    _ btn: AXUIElement,
    convId: String,
    window mw: AXUIElement,
    mountCanonical: String,
    allConnected: [String]
) -> Bool {
    let sel = isElementOrRowSelected(btn)
    if sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected {
        return true
    }
    let otherSelected = listSidebarConversations(mw).contains { item in
        if item.id == convId { return false }
        let other = isElementOrRowSelected(item.element)
        return other.btnSelected || other.btnValueSelected || other.parentRowSelected
    }
    let bodyMatches = findComposerTextArea(mw) != nil &&
        conversationMatchesMountDir(mw, mountCanonical: mountCanonical, allConnected: allConnected) &&
        conversationBodyHasMountPath(mw, mountCanonical: mountCanonical)
    return shouldProceedAfterSidebarPressFailure(
        pressErrRaw: AXError.actionUnsupported.rawValue,
        btnSelected: sel.btnSelected,
        btnValueSelected: sel.btnValueSelected,
        parentRowSelected: sel.parentRowSelected,
        otherSidebarSelected: otherSelected,
        bodyMatchesMount: bodyMatches
    )
}

func findSidebarScrollArea(_ mw: AXUIElement) -> AXUIElement? {
    if let sidebar = findSidebarContainer(mw) {
        if let area = axFind(sidebar, maxDepth: 6, pred: { axString($0, kAXRoleAttribute) == "AXScrollArea" }) {
            return area
        }
    }
    return axFind(mw, maxDepth: 14, pred: { el in
        guard axString(el, kAXRoleAttribute) == "AXScrollArea" else { return false }
        return axFind(el, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXOutline" }) != nil
    })
}

func findSidebarVerticalScrollBar(_ mw: AXUIElement) -> AXUIElement? {
    guard let area = findSidebarScrollArea(mw) else { return nil }
    if let obj = axAttr(area, kAXVerticalScrollBarAttribute) {
        return (obj as! AXUIElement)
    }
    return axFind(area, maxDepth: 3, pred: { el in
        axString(el, kAXRoleAttribute) == "AXScrollBar" &&
        axString(el, kAXOrientationAttribute) == "AXVerticalOrientation"
    })
}

func readSidebarScrollPos(_ mw: AXUIElement) -> Double? {
    guard let sb = findSidebarVerticalScrollBar(mw) else { return nil }
    return axDouble(sb, kAXValueAttribute)
}

@discardableResult
func setSidebarScrollPos(_ mw: AXUIElement, value: Double) -> Bool {
    guard let sb = findSidebarVerticalScrollBar(mw) else { return false }
    let clamped = min(1.0, max(0.0, value))
    return AXUIElementSetAttributeValue(sb, kAXValueAttribute as CFString, NSNumber(value: clamped) as CFTypeRef) == .success
}

struct SidebarScrollSearchResult {
    var item: SidebarConvItem?
    var scrolled: Bool
    var scrollBefore: Double?
}

/// 在侧边栏查找目标会话：先查当前可视区；找不到时用 AXVerticalScrollBar 逐屏扫描（绝不截屏、不抢焦点、不切前台）。
/// 调用方结束操作后须调用 restoreSidebarScrollPosition 还原滚动位置。
func findSidebarConversationWithScroll(_ axApp: AXUIElement, convId: String) -> SidebarScrollSearchResult {
    guard let mw = getMainWindow(axApp) else {
        return SidebarScrollSearchResult(item: nil, scrolled: false, scrollBefore: nil)
    }
    let scrollBefore = readSidebarScrollPos(mw)
    if let direct = findSidebarConversationById(mw, convId: convId) {
        return SidebarScrollSearchResult(item: direct, scrolled: false, scrollBefore: scrollBefore)
    }
    guard let origPos = scrollBefore else {
        return SidebarScrollSearchResult(item: nil, scrolled: false, scrollBefore: nil)
    }

    // 生成全量扫描位置序列：先从当前位置向下到底，再从顶部回到当前位置，覆盖 [0.0, 1.0] 全范围
    var targets: [Double] = []
    var pos = origPos + kSidebarScrollStep
    while pos < 1.0 && targets.count < kSidebarMaxScrollSteps {
        targets.append(pos)
        pos += kSidebarScrollStep
    }
    if origPos < 1.0 && targets.count < kSidebarMaxScrollSteps {
        targets.append(1.0)
    }
    if origPos > 0.0 && targets.count < kSidebarMaxScrollSteps {
        var topPos = 0.0
        while topPos < origPos && targets.count < kSidebarMaxScrollSteps {
            targets.append(topPos)
            topPos += kSidebarScrollStep
        }
    }

    var didScroll = false
    for target in targets {
        guard let wNow = getMainWindow(axApp) else { break }
        if !setSidebarScrollPos(wNow, value: target) { break }
        didScroll = true
        usleep(kSidebarScrollSettleUs)
        guard let wAfter = getMainWindow(axApp) else { break }
        if let found = findSidebarConversationById(wAfter, convId: convId) {
            _ = AXUIElementPerformAction(found.element, "AXScrollToVisible" as CFString)
            return SidebarScrollSearchResult(item: found, scrolled: didScroll, scrollBefore: scrollBefore)
        }
    }
    return SidebarScrollSearchResult(item: nil, scrolled: didScroll, scrollBefore: scrollBefore)
}

func restoreSidebarScrollPosition(_ axApp: AXUIElement, scrollBefore: Double?, didScroll: Bool) -> Double? {
    guard let mw = getMainWindow(axApp) else { return nil }
    if didScroll, let orig = scrollBefore {
        _ = setSidebarScrollPos(mw, value: orig)
        usleep(kSidebarScrollRestoreUs)
        if let wAfter = getMainWindow(axApp) {
            return readSidebarScrollPos(wAfter)
        }
    }
    return readSidebarScrollPos(mw)
}

struct ReuseSelectionOutcome {
    var ok: Bool
    var convId: String?
    var skippedBusyCount: Int
    var preferredBusyCount: Int
    var invalidRegisteredConvIds: [String]
    var error: String?
}

/// 纯零弹窗复用已挂载指定父目录的空闲会话：仅尝试已登记候选，不做侧边栏盲扫，绝不触发 ConnectedFolderNSMenu。
func selectReusableMountedConversation(
    _ axApp: AXUIElement,
    mountCanonical: String,
    preferredConvIds: [String],
    excludedConvIds: Set<String>
) -> ReuseSelectionOutcome {
    let effectivePreferred = preferredConvIds.filter { !excludedConvIds.contains($0) }
    if effectivePreferred.isEmpty {
        return ReuseSelectionOutcome(
            ok: false,
            convId: nil,
            skippedBusyCount: 0,
            preferredBusyCount: 0,
            invalidRegisteredConvIds: [],
            error: "未提供可复用的已登记空闲会话，已跳过侧边栏盲扫"
        )
    }
    guard ensureSidebarVisible(axApp), let mw = getMainWindow(axApp) else {
        return ReuseSelectionOutcome(
            ok: false,
            convId: nil,
            skippedBusyCount: 0,
            preferredBusyCount: 0,
            invalidRegisteredConvIds: [],
            error: "未能展开或读取 Gemini 侧边栏会话列表"
        )
    }

    let mountBase = URL(fileURLWithPath: mountCanonical).lastPathComponent
    let allConnected = readAuthorizedConnectedFolders()
    let allItems = listSidebarConversations(mw)
    var byId: [String: SidebarConvItem] = [:]
    for it in allItems { byId[it.id] = it }

    var skippedBusy = 0
    var preferredBusy = 0
    var invalidRegistered: [String] = []
    var orderedCandidates: [SidebarConvItem] = []
    var seen: Set<String> = []

    // 仅尝试池中已登记、空闲且干净的候选会话（禁止侧边栏未登记盲扫）
    for cid in effectivePreferred {
        if seen.contains(cid) { continue }
        guard let it = byId[cid] else { continue }
        if isSidebarItemBusyOrNeedsAttention(it.desc) {
            skippedBusy += 1
            preferredBusy += 1
            continue
        }
        orderedCandidates.append(it)
        seen.insert(cid)
    }

    for cand in orderedCandidates {
        // 每次点击前重新定位该按钮，防止列表重排导致句柄失效
        guard let wNow = getMainWindow(axApp),
              let btnNow = axFind(wNow, maxDepth: 16, pred: {
                  axString($0, kAXRoleAttribute) == "AXButton" &&
                  axString($0, "AXIdentifier") == cand.id
              }) else {
            continue
        }
        if isSidebarItemBusyOrNeedsAttention(axString(btnNow, kAXDescriptionAttribute)) {
            skippedBusy += 1
            preferredBusy += 1
            continue
        }
        let pressErr = axPress(btnNow)
        if pressErr != .success {
            let alreadySelected = isSidebarConversationAlreadySelected(
                btnNow,
                convId: cand.id,
                window: wNow,
                mountCanonical: mountCanonical,
                allConnected: allConnected
            )
            if !alreadySelected { continue }
        }

        let settled = waitUntil(timeoutSec: kConvSwitchTimeoutSec, intervalMs: 60) {
            guard let w2 = getMainWindow(axApp),
                  findComposerTextArea(w2) != nil else { return false }
            if let curBtn = findSidebarConversationById(w2, convId: cand.id) {
                let st = isElementOrRowSelected(curBtn.element)
                return st.btnSelected || st.btnValueSelected || st.parentRowSelected
            }
            return false
        }
        if !settled { continue }
        usleep(120_000) // 依据: 等待右侧正文与目录芯片完成渲染; 实测: 80-120ms 稳定

        guard let wCheck = getMainWindow(axApp) else { continue }
        if !isConversationIdleAndReady(wCheck) {
            skippedBusy += 1
            preferredBusy += 1
            continue
        }
        if hasExactFolderChip(wCheck, expectedName: mountBase) {
            return ReuseSelectionOutcome(
                ok: true,
                convId: cand.id,
                skippedBusyCount: skippedBusy,
                preferredBusyCount: preferredBusy,
                invalidRegisteredConvIds: invalidRegistered,
                error: nil
            )
        }
        invalidRegistered.append(cand.id)
    }

    let invalidHint = invalidRegistered.isEmpty ? "" : "，已登记槽位目录不匹配 \(invalidRegistered.count) 个"
    return ReuseSelectionOutcome(
        ok: false,
        convId: nil,
        skippedBusyCount: skippedBusy,
        preferredBusyCount: preferredBusy,
        invalidRegisteredConvIds: invalidRegistered,
        error: "未找到已挂载 \(mountCanonical) 的空闲可复用会话（忙碌 \(skippedBusy) 个\(invalidHint)）。为避免弹出 ConnectedFolderNSMenu 导致浮窗与抢焦点，默认派发禁止弹窗建槽；请先一次性执行 `gemini-app-run prepare-pool --dir \(mountCanonical)` 预建会话槽位，或显式加 `--allow-folder-menu`。"
    )
}

// MARK: - Explicit Setup-Only New Task & Folder Menu (Never Called in Default Dispatch!)

func startNewTask(_ axApp: AXUIElement, _ mw: AXUIElement) -> Bool {
    var triggered = false
    if let mb = axAttr(axApp, kAXMenuBarAttribute) {
        let titles = Set(["发起新对话", "New Chat", "New chat"])
        if let item = axFind(mb as! AXUIElement, maxDepth: 4, pred: { titles.contains(axString($0, kAXTitleAttribute)) }) {
            if axPress(item) == .success { triggered = true }
        }
    }
    if !triggered {
        if let btn = axFind(mw, maxDepth: 12, pred: { el in
            guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
            let d = axString(el, kAXDescriptionAttribute)
            return d == "发起新对话" || d == "New chat" || d == "New Chat"
        }) {
            if axPress(btn) == .success { triggered = true }
        }
    }
    if !triggered { return false }

    let ready = waitUntil(timeoutSec: kWindowAppearTimeoutSec, intervalMs: 80) {
        guard let curWin = getMainWindow(axApp) else { return false }
        return isInTaskMode(curWin) ||
               axFind(curWin, maxDepth: 15, pred: { axString($0, "AXIdentifier") == "chat-input-mode-assign" }) != nil
    }
    if !ready { return false }

    guard let curWin = getMainWindow(axApp) else { return false }
    if !isInTaskMode(curWin) {
        if let taskBtn = axFind(curWin, maxDepth: 15, pred: { axString($0, "AXIdentifier") == "chat-input-mode-assign" }) {
            axPress(taskBtn)
        } else if let mb = axAttr(axApp, kAXMenuBarAttribute),
                  let swItem = axFind(mb as! AXUIElement, maxDepth: 4, pred: {
                      let t = axString($0, kAXTitleAttribute)
                      return t == "切换到任务" || t.lowercased().contains("switch to task")
                  }) {
            axPress(swItem)
        }
        let switched = waitUntil(timeoutSec: kModeSwitchTimeoutSec, intervalMs: 80) {
            guard let w = getMainWindow(axApp) else { return false }
            return isInTaskMode(w)
        }
        if !switched { return false }
    }

    if let w = getMainWindow(axApp),
       let rmBtn = axFind(w, maxDepth: 15, pred: { el in
           guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
           let h = axString(el, kAXHelpAttribute)
           let d = axString(el, kAXDescriptionAttribute)
           return h == "移除此选择" || h == "Remove this selection" || (d == "移除" && h.contains("选择"))
       }) {
        axPress(rmBtn)
        _ = waitUntil(timeoutSec: 2.0, intervalMs: 60) {
            guard let w2 = getMainWindow(axApp) else { return false }
            return findFolderButton(w2) != nil
        }
    }

    return true
}

// MARK: - Model Selector Helpers (Zero-Popup via AXMenuBar Next Model)

func findModelSelectorButton(_ window: AXUIElement) -> AXUIElement? {
    let root = findContentContainer(window) ?? window
    let depthLimit = (root === window) ? 18 : 14
    let matchById: (AXUIElement) -> Bool = { el in
        axString(el, "AXIdentifier") == "tab_stop_model_selector"
    }
    let matchByLabel: (AXUIElement) -> Bool = { el in
        let role = axString(el, kAXRoleAttribute)
        guard role == "AXButton" || role == "AXPopUpButton" || role == "AXMenuButton" else { return false }
        let desc = axString(el, kAXDescriptionAttribute).lowercased()
        let help = axString(el, kAXHelpAttribute).lowercased()
        return desc.contains("选择模型") || desc.contains("select model") ||
            help.contains("下一个模型") || help.contains("next model")
    }
    if let hit = axFind(root, maxDepth: depthLimit, pred: matchById)
        ?? axFind(root, maxDepth: depthLimit, pred: matchByLabel) {
        return hit
    }
    if root !== window {
        return axFind(window, maxDepth: 18, pred: matchById)
            ?? axFind(window, maxDepth: 18, pred: matchByLabel)
    }
    return nil
}

func parseModelNameFromSelector(_ btn: AXUIElement) -> String {
    let raw = [
        axString(btn, kAXDescriptionAttribute),
        axString(btn, kAXTitleAttribute),
        axString(btn, kAXValueAttribute),
    ].first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "" }
    let suffixes = ["，选择模型", ", 选择模型", "，Select model", ", Select model", "选择模型", "Select model"]
    for s in suffixes {
        if let r = trimmed.range(of: s, options: [.caseInsensitive]) {
            let head = String(trimmed[..<r.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: " ,，\t\n"))
            if !head.isEmpty { return head }
        }
    }
    return trimmed
}

func readCurrentModelName(_ axApp: AXUIElement) -> String? {
    guard let mw = getMainWindow(axApp), let btn = findModelSelectorButton(mw) else { return nil }
    let name = parseModelNameFromSelector(btn)
    return name.isEmpty ? nil : name
}

func modelMatches(_ actual: String, target: String) -> Bool {
    let a = actual.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let t = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if a.isEmpty || t.isEmpty { return false }
    return a == t || a.contains(t)
}

func findNextModelMenuItem(_ axApp: AXUIElement) -> AXUIElement? {
    guard let mbObj = axAttr(axApp, kAXMenuBarAttribute),
          CFGetTypeID(mbObj) == AXUIElementGetTypeID() else {
        return nil
    }
    let menuBar = mbObj as! AXUIElement
    return axFind(menuBar, maxDepth: 6, pred: { el in
        let t = axString(el, kAXTitleAttribute)
        return t == "下一个模型" || t == "Next Model"
    })
}

func pressNextModelAndWait(_ axApp: AXUIElement, nextItem: AXUIElement, prevModel: String) -> String {
    _ = axPress(nextItem)
    let deadline = CFAbsoluteTimeGetCurrent() + 1.5
    var cur = prevModel
    while CFAbsoluteTimeGetCurrent() < deadline {
        usleep(40_000)
        if let now = readCurrentModelName(axApp), !now.isEmpty {
            cur = now
            if now != prevModel {
                return now
            }
        }
    }
    return cur
}

func selectModelIfNeeded(
    _ axApp: AXUIElement,
    targetModel: String
) -> (ok: Bool, currentModel: String, changed: Bool, availableModels: [String], error: String?) {
    let target = targetModel.trimmingCharacters(in: .whitespacesAndNewlines)
    let startModel = readCurrentModelName(axApp) ?? ""
    if target.isEmpty {
        return (true, startModel, false, [], nil)
    }
    if !startModel.isEmpty && modelMatches(startModel, target: target) {
        return (true, startModel, false, [], nil)
    }
    guard let nextItem = findNextModelMenuItem(axApp) else {
        return (false, startModel, false, [], "未在 Gemini 菜单栏找到「下一个模型 / Next Model」菜单项")
    }
    var seen: [String] = []
    if !startModel.isEmpty { seen.append(startModel) }
    var cur = startModel
    var matched = false
    for _ in 0..<8 {
        let nxt = pressNextModelAndWait(axApp, nextItem: nextItem, prevModel: cur)
        cur = nxt
        if !nxt.isEmpty && !seen.contains(nxt) {
            seen.append(nxt)
        }
        if !nxt.isEmpty && modelMatches(nxt, target: target) {
            matched = true
            break
        }
        if nxt.isEmpty || nxt == startModel {
            break
        }
    }
    if !matched {
        // 恢复原模型，避免残留状态变更
        for _ in 0..<8 where !startModel.isEmpty && cur != startModel {
            cur = pressNextModelAndWait(axApp, nextItem: nextItem, prevModel: cur)
        }
        let avail = seen.joined(separator: ", ")
        return (false, cur, false, seen, "当前模式/账号无法切换到模型「\(target)」，当前可切换模型：\(avail)")
    }
    return (true, cur, true, seen, nil)
}

func withBackgroundFolderMenu<T>(
    _ axApp: AXUIElement,
    _ handler: (AXUIElement, [AXUIElement]) -> (result: T, keepOpenForOpenPanel: Bool)
) -> (ok: Bool, value: T?, error: String?) {
    guard let mw = getMainWindow(axApp) else {
        return (false, nil, "未找到 Gemini 主窗口")
    }
    guard let folderBtn = findFolderButton(mw) else {
        return (false, nil, "未在任务模式界面找到「文件夹」按钮")
    }

    let sem = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInteractive).async {
        AXUIElementSetMessagingTimeout(folderBtn, kFolderMenuPressTimeoutSec)
        _ = AXUIElementPerformAction(folderBtn, kAXPressAction as CFString)
        sem.signal()
    }

    var foundMenu: AXUIElement? = nil
    var items: [AXUIElement] = []
    let appeared = waitUntil(timeoutSec: kFolderMenuAppearTimeoutSec, intervalMs: kMenuPollIntervalMs) {
        guard let w = getMainWindow(axApp) else { return false }
        var menus: [AXUIElement] = []
        axFindAll(w, maxDepth: 15, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }, out: &menus)
        for m in menus {
            var curItems: [AXUIElement] = []
            axFindAll(m, maxDepth: 8, pred: { axString($0, kAXRoleAttribute) == "AXMenuItem" }, out: &curItems)
            let hasFolderContent = curItems.contains { it in
                !axString(it, kAXValueAttribute).isEmpty || axString(it, "AXIdentifier") == "performAction"
            }
            if hasFolderContent {
                foundMenu = m
                items = curItems
                return true
            }
        }
        return false
    }

    guard appeared, let menu = foundMenu else {
        if let w = getMainWindow(axApp),
           let staleMenu = axFind(w, maxDepth: 15, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }) {
            axCancel(staleMenu)
        }
        _ = sem.wait(timeout: .now() + kMenuCloseWaitSec)
        return (false, nil, "点击「文件夹」按钮后未出现已填充的文件夹菜单(AXMenu)")
    }

    let (val, keepOpen) = handler(menu, items)
    if !keepOpen {
        if let w = getMainWindow(axApp),
           let stillMenu = axFind(w, maxDepth: 15, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }) {
            axCancel(stillMenu)
        }
    }
    _ = sem.wait(timeout: .now() + kMenuCloseWaitSec)
    return (true, val, nil)
}

func handleAllowSheetIfPresent(_ axApp: AXUIElement, expectedBase: String) -> (ok: Bool, error: String?) {
    var sheetEl: AXUIElement? = nil
    _ = waitUntil(timeoutSec: 3.0, intervalMs: 60) {
        guard let w = getMainWindow(axApp) else { return false }
        if hasSelectedFolderChip(w, expectedName: expectedBase) { return true }
        if let sh = axFind(w, maxDepth: 4, pred: { axString($0, kAXRoleAttribute) == "AXSheet" }) {
            sheetEl = sh
            return true
        }
        return false
    }

    if let sheet = sheetEl {
        var texts: [AXUIElement] = []
        axFindAll(sheet, maxDepth: 5, pred: { axString($0, kAXRoleAttribute) == "AXStaticText" }, out: &texts)
        let msg = texts.map { axString($0, kAXValueAttribute) }.filter { !$0.isEmpty }.joined(separator: " ")

        if let allowBtn = axFind(sheet, maxDepth: 6, pred: { el in
            let id = axString(el, "AXIdentifier")
            let d = axString(el, kAXDescriptionAttribute)
            return (id == "action-button-1" && (d == "允许" || d == "Allow")) || d == "允许" || d == "Allow"
        }) {
            axPress(allowBtn)
            _ = waitUntil(timeoutSec: 3.0, intervalMs: 60) {
                guard let w = getMainWindow(axApp) else { return false }
                return hasSelectedFolderChip(w, expectedName: expectedBase)
            }
        } else {
            if let okAlertBtn = axFind(sheet, maxDepth: 6, pred: { axString($0, kAXRoleAttribute) == "AXButton" }) {
                axPress(okAlertBtn)
            }
            return (false, "Gemini 拒绝挂载该文件夹：\(msg.isEmpty ? "未知弹窗提示" : msg)")
        }
    }

    guard let finalW = getMainWindow(axApp), hasSelectedFolderChip(finalW, expectedName: expectedBase) else {
        return (false, "选择文件夹「\(expectedBase)」后界面未确认挂载")
    }
    return (true, nil)
}

struct FolderConnectOutcome {
    var ok: Bool
    var mode: String
    var mountDir: String
    var foregroundSec: Double
    var prevAppName: String
    var error: String?
}

struct DesktopSnapshot {
    var geminiPrevState: String // minimized | hidden | behind | front
    var prevNonGeminiApp: NSRunningApplication?
    var prevFocusedElement: AXUIElement?
    var prevAppName: String
}

/// 捕获文件夹菜单建槽前的桌面状态：原前台非 Gemini 应用、其键盘焦点元素、Gemini 主窗口原态。
func captureDesktopSnapshot(app: NSRunningApplication, axApp: AXUIElement, mw: AXUIElement) -> DesktopSnapshot {
    let frontmost = NSWorkspace.shared.frontmostApplication
    let geminiState: String
    if axBool(mw, kAXMinimizedAttribute) == true {
        geminiState = "minimized"
    } else if app.isHidden {
        geminiState = "hidden"
    } else if frontmost?.bundleIdentifier == kGeminiBundleID || frontmost?.processIdentifier == app.processIdentifier {
        geminiState = "front"
    } else {
        geminiState = "behind"
    }

    var prevApp: NSRunningApplication? = nil
    var prevFocused: AXUIElement? = nil
    let prevName = frontmost?.localizedName ?? ""
    if let fm = frontmost,
       fm.bundleIdentifier != kGeminiBundleID,
       fm.processIdentifier != app.processIdentifier,
       !fm.isTerminated {
        prevApp = fm
        let prevAXApp = AXUIElementCreateApplication(fm.processIdentifier)
        // 第三方前台应用单独设 0.25s 超短超时，并直接调用底层 API 以免外部卡死触发 Gemini 熔断器
        _ = AXUIElementSetMessagingTimeout(prevAXApp, kPrevAXAppTimeoutSec)
        var focusedObj: AnyObject?
        if AXUIElementCopyAttributeValue(prevAXApp, kAXFocusedUIElementAttribute as CFString, &focusedObj) == .success,
           let obj = focusedObj {
            prevFocused = (obj as! AXUIElement)
        }
    }
    return DesktopSnapshot(
        geminiPrevState: geminiState,
        prevNonGeminiApp: prevApp,
        prevFocusedElement: prevFocused,
        prevAppName: prevName
    )
}

/// 纯函数：根据原桌面快照计算需要执行的恢复步骤（便于单元测试覆盖全部 4 种窗口状态）。
func computeDesktopRestoreSteps(geminiPrevState: String, hasPrevNonGeminiApp: Bool, hasPrevFocus: Bool) -> [String] {
    var steps: [String] = []
    if geminiPrevState == "minimized" {
        steps.append("minimize_gemini")
    } else if geminiPrevState == "hidden" {
        steps.append("hide_gemini")
    }
    if hasPrevNonGeminiApp {
        steps.append("reactivate_prev_app")
        if hasPrevFocus {
            steps.append("restore_prev_focus")
        }
    }
    return steps
}

/// 唯一允许调用 activate 的隔离函数：严格校验目标绝非 Gemini.app 后，才把焦点还给原先的前台非 Gemini 应用。
func restorePreviousNonGeminiApp(_ prevApp: NSRunningApplication, geminiPID: pid_t) -> Bool {
    guard prevApp.bundleIdentifier != kGeminiBundleID,
          prevApp.processIdentifier != geminiPID,
          !prevApp.isTerminated else {
        return false
    }
    if #available(macOS 14.0, *) {
        return prevApp.activate()
    }
    // macOS 13 fallback (NSApplication.ActivationOptions.activateIgnoringOtherApps.rawValue == 2), avoids deprecation warning on macOS 14+
    return prevApp.activate(options: NSApplication.ActivationOptions(rawValue: 2))
}

/// 文件夹菜单建槽结束后立刻恢复桌面原状（目标打断 < 1s）：恢复 Gemini 原态 + 切回原非 Gemini 应用并恢复键盘焦点。
func restoreDesktopAfterFolderMenu(
    snapshot: DesktopSnapshot,
    app: NSRunningApplication,
    axApp: AXUIElement
) -> (restored: Bool, steps: [String], elapsedSec: Double) {
    let t0 = Date()
    let planned = computeDesktopRestoreSteps(
        geminiPrevState: snapshot.geminiPrevState,
        hasPrevNonGeminiApp: snapshot.prevNonGeminiApp != nil,
        hasPrevFocus: snapshot.prevFocusedElement != nil
    )
    var executed: [String] = []
    for step in planned {
        switch step {
        case "minimize_gemini":
            if let mw = getMainWindow(axApp) {
                if AXUIElementSetAttributeValue(mw, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success {
                    executed.append(step)
                }
            }
        case "hide_gemini":
            if AXUIElementSetAttributeValue(axApp, kAXHiddenAttribute as CFString, kCFBooleanTrue) == .success {
                executed.append(step)
            }
        case "reactivate_prev_app":
            if let prevApp = snapshot.prevNonGeminiApp,
               restorePreviousNonGeminiApp(prevApp, geminiPID: app.processIdentifier) {
                executed.append(step)
            }
        case "restore_prev_focus":
            if let focusedEl = snapshot.prevFocusedElement {
                if AXUIElementSetAttributeValue(focusedEl, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
                    executed.append(step)
                }
            }
        default:
            break
        }
    }
    let elapsed = (Date().timeIntervalSince(t0) * 1000.0).rounded() / 1000.0
    return (!executed.isEmpty || planned.isEmpty, executed, elapsed)
}

/// 仅用于显式一次性 prepare-pool 建槽或显式传 --allow-folder-menu。
func formatFolderMenuMissingOutcome(
    targetCanonical: String,
    authorizedFolders: [String],
    menuPaths: [String],
    prevAppName: String
) -> FolderConnectOutcome {
    let authList = authorizedFolders.sorted().joined(separator: ", ")
    let menuList = menuPaths.joined(separator: ", ")
    let targetAuthorized = findBestConnectedRoot(targetCanonical: targetCanonical, roots: authorizedFolders) != nil
    if targetAuthorized && menuPaths.isEmpty {
        return FolderConnectOutcome(
            ok: false,
            mode: "menu_empty",
            mountDir: "",
            foregroundSec: 0,
            prevAppName: prevAppName,
            error: "目标目录 \(targetCanonical) 已在 Gemini 授权列表中（已授权：\(authList)），但文件夹菜单为空（菜单未就绪，常见于 Gemini.app 冷启动或主窗口尚未唤醒）。请切到 Gemini.app 主窗口激活一次界面（或手动点一次输入框/文件夹按钮）后重试。"
        )
    }
    if targetAuthorized {
        return FolderConnectOutcome(
            ok: false,
            mode: "menu_mismatch",
            mountDir: "",
            foregroundSec: 0,
            prevAppName: prevAppName,
            error: "目标目录 \(targetCanonical) 已在 Gemini 授权列表中（已授权：\(authList)），但当前文件夹菜单未出现匹配项（菜单项：\(menuList)）。请切到 Gemini.app 确认当前登录账号及「设置 -> 任务 -> 关联的文件夹」状态，必要时重启 Gemini.app 后重试。"
        )
    }
    return FolderConnectOutcome(
        ok: false,
        mode: "unconnected",
        mountDir: "",
        foregroundSec: 0,
        prevAppName: prevAppName,
        error: "目标目录 \(targetCanonical) 不在任何已连接父目录内（当前已授权：\(authList.isEmpty ? "无" : authList)；菜单项：\(menuList.isEmpty ? "空" : menuList)）。请先在 Gemini「设置 -> 任务 -> 关联的文件夹」添加父目录后重试。"
    )
}

func connectFolderViaMenu(_ axApp: AXUIElement, targetDir: String, preferredMountDir: String?) -> FolderConnectOutcome {
    let targetCanonical = canonicalPath(targetDir)
    let prevName = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
    let authorizedSet = Set(readAuthorizedConnectedFolders())

    struct MenuPick {
        var matchedPath: String?
        var pressErr: AXError = .failure
        var availablePaths: [String] = []
    }

    let menuRes = withBackgroundFolderMenu(axApp) { menu, items -> (MenuPick, Bool) in
        var pathToItem: [(path: String, item: AXUIElement)] = []
        for it in items {
            let val = axString(it, kAXValueAttribute)
            if val.isEmpty { continue }
            let canon = canonicalPath(val)
            pathToItem.append((canon, it))
        }

        var chosen: (path: String, item: AXUIElement)? = nil
        if let pref = preferredMountDir, !pref.isEmpty {
            let prefCanon = canonicalPath(pref)
            chosen = pathToItem.first(where: { $0.path == prefCanon })
        }
        if chosen == nil {
            let candidates: [(path: String, item: AXUIElement)] = pathToItem.filter { pair in
                guard isPath(targetCanonical, under: pair.path) else { return false }
                if !authorizedSet.isEmpty {
                    return authorizedSet.contains(pair.path)
                }
                return pair.path == targetCanonical
            }
            chosen = candidates.max(by: { $0.path.count < $1.path.count })
        }

        if let pick = chosen {
            let err = axPress(pick.item)
            return (MenuPick(matchedPath: pick.path, pressErr: err, availablePaths: pathToItem.map { $0.path }), true)
        } else {
            axCancel(menu)
            return (MenuPick(matchedPath: nil, pressErr: .failure, availablePaths: pathToItem.map { $0.path }), false)
        }
    }

    guard menuRes.ok, let pick = menuRes.value else {
        return FolderConnectOutcome(ok: false, mode: "", mountDir: "", foregroundSec: 0, prevAppName: prevName, error: menuRes.error)
    }

    guard let matchedPath = pick.matchedPath else {
        return formatFolderMenuMissingOutcome(
            targetCanonical: targetCanonical,
            authorizedFolders: Array(authorizedSet),
            menuPaths: pick.availablePaths,
            prevAppName: prevName
        )
    }

    if pick.pressErr != .success {
        return FolderConnectOutcome(ok: false, mode: "", mountDir: matchedPath, foregroundSec: 0, prevAppName: prevName, error: "点选文件夹菜单项失败（AXError \(pick.pressErr.rawValue)）")
    }

    let mountBase = URL(fileURLWithPath: matchedPath).lastPathComponent
    let confirm = handleAllowSheetIfPresent(axApp, expectedBase: mountBase)
    if !confirm.ok {
        return FolderConnectOutcome(ok: false, mode: "", mountDir: matchedPath, foregroundSec: 0, prevAppName: prevName, error: confirm.error)
    }

    let mode = (matchedPath == targetCanonical) ? "exact" : "parent"
    return FolderConnectOutcome(ok: true, mode: mode, mountDir: matchedPath, foregroundSec: 0.0, prevAppName: prevName, error: nil)
}

// MARK: - Background Backup Limit Prompt Dismissal

func isContinueActionButton(_ el: AXUIElement) -> Bool {
    guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
    let id = axString(el, "AXIdentifier")
    let d = axString(el, kAXDescriptionAttribute)
    return id == "tab_stop_继续" || id == "tab_stop_Continue" ||
           d == "继续" || d == "Continue" ||
           d.hasPrefix("继续，") || d.hasPrefix("继续,") ||
           d.hasPrefix("Continue,") || d.hasPrefix("Continue，")
}

func textIndicatesBackupLimit(_ text: String) -> Bool {
    if text.isEmpty { return false }
    let lower = text.lowercased()
    if lower.contains("backup can’t be completed") ||
       lower.contains("backup can't be completed") ||
       lower.contains("backup limit") ||
       lower.contains("failed backups") ||
       lower.contains("continue without a backup") {
        return true
    }
    if text.contains("无法完成备份") ||
       text.contains("备份上限") ||
       text.contains("备份失败") ||
       text.contains("不备份继续") {
        return true
    }
    return false
}

// MARK: - Pruned Single-Pass Backup Limit Prompt Scan (T9 Testable Core)

final class MockBackupNode {
    let role: String
    let id: String
    let desc: String
    let value: String
    let children: [MockBackupNode]
    weak var parent: MockBackupNode?

    init(role: String, id: String = "", desc: String = "", value: String = "", children: [MockBackupNode] = []) {
        self.role = role
        self.id = id
        self.desc = desc
        self.value = value
        self.children = children
        for c in children { c.parent = self }
    }
}

struct BackupPruneScanResult<Node> {
    let hitButton: Node?
    let visitedNodes: Int
    let skippedOutlines: Int
    let earlyExited: Bool
    let exitReason: String
}

/// 剪枝单遍 DFS：跳过 AXOutline 侧栏，命中备份链接或文案后仅沿 parent 向上 3 跳查找「继续」按钮。
func scanBackupPrunedTree<Node>(
    root: Node,
    maxDepth: Int = kBackupScanMaxDepth,
    maxVisitedNodes: Int = kBackupScanMaxNodes,
    deadlineSec: Double = kBackupScanDeadlineSec,
    now: () -> Double = { CFAbsoluteTimeGetCurrent() },
    isCircuitBroken: () -> Bool = { false },
    role: (Node) -> String,
    identifier: (Node) -> String,
    description: (Node) -> String,
    value: (Node) -> String,
    children: (Node) -> [Node],
    parent: (Node) -> Node?,
    isContinueBtn: (Node) -> Bool
) -> BackupPruneScanResult<Node> {
    let deadline = now() + deadlineSec
    var visited = 0
    var skippedOutlines = 0
    var hitButton: Node? = nil
    var earlyExited = false
    var exitReason = "completed"

    func findContinueInSubtree(_ node: Node, depth: Int) -> Node? {
        if depth > 3 || isCircuitBroken() { return nil }
        if visited >= maxVisitedNodes {
            earlyExited = true
            exitReason = "max_nodes"
            return nil
        }
        if now() >= deadline {
            earlyExited = true
            exitReason = "deadline"
            return nil
        }
        visited += 1
        if isContinueBtn(node) { return node }
        if depth == 3 { return nil }
        for c in children(node) {
            if let b = findContinueInSubtree(c, depth: depth + 1) { return b }
            if earlyExited { return nil }
        }
        return nil
    }

    func findContinueNearHit(_ hit: Node) -> Node? {
        var cur: Node? = hit
        for _ in 0..<3 {
            guard let p = cur.flatMap(parent) else { break }
            if role(p) == "AXOutline" { break }
            if let btn = findContinueInSubtree(p, depth: 0) {
                return btn
            }
            if earlyExited { return nil }
            cur = p
        }
        return nil
    }

    func dfs(_ node: Node, depth: Int) {
        if hitButton != nil || earlyExited { return }
        if isCircuitBroken() {
            earlyExited = true
            exitReason = "circuit_broken"
            return
        }
        if visited >= maxVisitedNodes {
            earlyExited = true
            exitReason = "max_nodes"
            return
        }
        if now() >= deadline {
            earlyExited = true
            exitReason = "deadline"
            return
        }
        visited += 1
        let r = role(node)
        if r == "AXOutline" {
            skippedOutlines += 1
            return
        }
        let isBackupLink = (r == "AXLink" && identifier(node) == "gemini://settings/tasks")
        let isBackupText = ((r == "AXGroup" || r == "AXHeading" || r == "AXStaticText") &&
            (textIndicatesBackupLimit(description(node)) || textIndicatesBackupLimit(value(node))))
        if isBackupLink || isBackupText {
            if let btn = findContinueNearHit(node) {
                hitButton = btn
                exitReason = "found"
                return
            }
        }
        if depth >= maxDepth { return }
        for c in children(node) {
            dfs(c, depth: depth + 1)
            if hitButton != nil || earlyExited { return }
        }
    }

    dfs(root, depth: 0)
    return BackupPruneScanResult(
        hitButton: hitButton,
        visitedNodes: visited,
        skippedOutlines: skippedOutlines,
        earlyExited: earlyExited,
        exitReason: exitReason
    )
}

func findBackupLimitContinueButton(_ mw: AXUIElement) -> AXUIElement? {
    // 优先收敛到内容区容器，直接剪掉 300+ 行侧边栏 AXOutline
    let root = findContentContainer(mw) ?? mw
    let res = scanBackupPrunedTree(
        root: root,
        maxDepth: kBackupScanMaxDepth,
        maxVisitedNodes: kBackupScanMaxNodes,
        deadlineSec: kBackupScanDeadlineSec,
        isCircuitBroken: { gAXCircuitBroken },
        role: { axString($0, kAXRoleAttribute) },
        identifier: { axString($0, "AXIdentifier") },
        description: { axString($0, kAXDescriptionAttribute) },
        value: { axString($0, kAXValueAttribute) },
        children: { axChildren($0) },
        parent: { axParent($0) },
        isContinueBtn: { isContinueActionButton($0) }
    )
    return res.hitButton
}

func dismissBackupLimitCardIfPresent(_ axApp: AXUIElement, waitTimeoutSec: Double = 0.0) -> Bool {
    var targetBtn: AXUIElement? = nil
    if waitTimeoutSec > 0 {
        _ = waitUntil(timeoutSec: waitTimeoutSec, intervalMs: kDefaultPollIntervalMs) {
            guard let w = getMainWindow(axApp) else { return false }
            if let btn = findBackupLimitContinueButton(w) {
                targetBtn = btn
                return true
            }
            return false
        }
    } else if let w = getMainWindow(axApp) {
        targetBtn = findBackupLimitContinueButton(w)
    }

    guard let btn = targetBtn else { return false }
    let err = axPress(btn)
    guard err == .success else { return false }

    _ = waitUntil(timeoutSec: kBackupPromptDismissWaitSec, intervalMs: kDefaultPollIntervalMs) {
        guard let w = getMainWindow(axApp) else { return true }
        return findBackupLimitContinueButton(w) == nil
    }
    return true
}

// MARK: - Background Prompt Input & Send

func inputAndSendPromptBackground(_ axApp: AXUIElement, prompt: String, skipPostWait: Bool = false) -> (ok: Bool, backupSkipped: Bool, error: String?) {
    guard let mw = getMainWindow(axApp), let ta = findComposerTextArea(mw) else {
        return (false, false, "未找到任务输入框(AXTextArea)")
    }

    var writeOk = false
    for _ in 0..<2 {
        let err = AXUIElementSetAttributeValue(ta, kAXValueAttribute as CFString, prompt as CFTypeRef)
        usleep(180_000) // 依据: 等待 SwiftUI 绑定同步到输入框; 实测: 150-200ms 同步完成
        let readback = axString(ta, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        if err == .success && !readback.isEmpty {
            writeOk = true
            break
        }
        usleep(150_000)
    }
    if !writeOk {
        return (false, false, "后台通过 AXValue 向 Gemini 任务输入框写入提示词失败")
    }

    let hasSend = waitUntil(timeoutSec: kSendEnableTimeoutSec, intervalMs: 60) {
        guard let w = getMainWindow(axApp),
              let sb = findSendButton(w) else {
            return false
        }
        return axBool(sb, kAXEnabledAttribute) ?? false
    }

    guard hasSend,
          let w = getMainWindow(axApp),
          let sendBtn = findSendButton(w) else {
        return (false, false, "未找到可用的发送按钮(send_button)")
    }

    func verifySubmitted(timeout: Double) -> Bool {
        return waitUntil(timeoutSec: timeout, intervalMs: 100) {
            guard let w2 = getMainWindow(axApp) else { return false }
            if findStopButton(w2) != nil {
                return true
            }
            if let ta2 = findComposerTextArea(w2) {
                let v = axString(ta2, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if v.isEmpty { return true }
            } else {
                return true
            }
            return false
        }
    }

    axPress(sendBtn)

    var backupSkipped = false
    if skipPostWait {
        usleep(kSkipPostWaitSettleUs)
        if dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0) {
            backupSkipped = true
        }
        _ = verifySubmitted(timeout: kSkipPostWaitQuickVerifySec)
        return (true, backupSkipped, nil)
    }

    usleep(400_000) // 依据: 等待可能出现的备份提示卡片或一次性引导页渲染; 实测: 无弹窗时直接跳过
    if dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0) {
        backupSkipped = true
    } else if let wOnb = getMainWindow(axApp),
              let contBtn = axFind(wOnb, maxDepth: 15, pred: { el in
                  guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
                  let id = axString(el, "AXIdentifier")
                  let d = axString(el, kAXDescriptionAttribute)
                  return id == "tab_stop_继续" || id == "tab_stop_Continue" || d == "继续" || d == "Continue"
              }) {
        axPress(contBtn)
        usleep(450_000)
    }

    // 不再二次点击发送：首次点击可能已经发出、只是输入框还没刷新，
    // 再点一次会把同一任务发两遍（实测出现过同一任务进两个对话、输入框残留任务文字）。
    // 这里只把确认等待延长到原来两次的总和；仍未确认时带 MAYBE_SENT 标记报失败，交给上层决定。
    let submitted = verifySubmitted(timeout: kSubmitVerifyHalfTimeoutSec * 2)

    if !submitted {
        return (false, backupSkipped, "后台点击发送按钮后输入框未清空，任务可能已发出（MAYBE_SENT），为避免重复发送不再重试")
    }

    if !backupSkipped && dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: kBackupPromptPostDispatchWaitSec) {
        backupSkipped = true
    }
    return (true, backupSkipped, nil)
}

// MARK: - Dump AX Tree

func dumpAXTree(_ el: AXUIElement, depth: Int = 0, maxDepth: Int = 18) {
    if gAXCircuitBroken { return }
    if depth > maxDepth { return }
    let indent = String(repeating: "  ", count: depth)
    let role = axString(el, kAXRoleAttribute)
    let sub = axString(el, kAXSubroleAttribute)
    let id = axString(el, "AXIdentifier")
    let title = axString(el, kAXTitleAttribute)
    let desc = axString(el, kAXDescriptionAttribute)
    let help = axString(el, kAXHelpAttribute)
    let val = axAttr(el, kAXValueAttribute).map { "\($0)".replacingOccurrences(of: "\n", with: "\\n") } ?? ""
    var parts = [role]
    if !sub.isEmpty { parts.append("sub=\(sub)") }
    if !id.isEmpty { parts.append("id=\(id)") }
    if !title.isEmpty { parts.append("title=\(title.prefix(60))") }
    if !desc.isEmpty { parts.append("desc=\(desc.prefix(60))") }
    if !help.isEmpty { parts.append("help=\(help.prefix(40))") }
    if !val.isEmpty && !val.hasPrefix("<AX") { parts.append("val=\(val.prefix(60))") }
    let acts = axActions(el).filter { !$0.contains("\n") }
    if !acts.isEmpty { parts.append("acts=\(acts.joined(separator: ","))") }
    print("\(indent)- \(parts.joined(separator: " | "))")
    for c in axChildren(el) {
        dumpAXTree(c, depth: depth + 1, maxDepth: maxDepth)
    }
}

// MARK: - Main

installTerminationSignalHandlers()
let rawArgs = Array(CommandLine.arguments.dropFirst())
var phaseFileFromCLI: String? = nil
var args: [String] = []
do {
    var ri = 0
    while ri < rawArgs.count {
        if rawArgs[ri] == "--phase-file", ri + 1 < rawArgs.count {
            phaseFileFromCLI = rawArgs[ri + 1]
            ri += 2
        } else {
            args.append(rawArgs[ri])
            ri += 1
        }
    }
}
do {
    let envPhase = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PHASE_FILE"]
        ?? ProcessInfo.processInfo.environment["GEMINI_AX_PHASE_FILE"]
    gPhaseTracker.configure(path: phaseFileFromCLI ?? envPhase)
}

guard let cmd = args.first else {
    emitAndExit(JSONResult(
        ok: false,
        code: 2,
        error: "用法: gemini-ax-helper <check|dump|resolve-mount|plan-desktop-restore|connect-folder|prepare-pool-slot|dispatch|dismiss-backup-prompt|conv-status|continue-conv|stop-conv|rename-conv|read-model> [--dir <路径>] [--mount-dir <路径>] [--conv-id <会话ID>] [--title <标题>] [--prompt <内容>] [--wait-sec <秒>] [--no-wake] [--slow-display] [--phase-file <路径>]"
    ))
}
gCurrentCommand = cmd

if cmd == "self-test-folder-menu-error" {
    var targetDir = ""
    var authRaw = ""
    var menuRaw = ""
    var i = 1
    while i < args.count {
        if args[i] == "--dir", i + 1 < args.count {
            targetDir = args[i + 1]; i += 2
        } else if args[i] == "--authorized", i + 1 < args.count {
            authRaw = args[i + 1]; i += 2
        } else if args[i] == "--menu", i + 1 < args.count {
            menuRaw = args[i + 1]; i += 2
        } else {
            i += 1
        }
    }
    let auths = authRaw.split(separator: ",").map { canonicalPath(String($0)) }.filter { !$0.isEmpty }
    let menus = menuRaw.split(separator: ",").map { canonicalPath(String($0)) }.filter { !$0.isEmpty }
    let out = formatFolderMenuMissingOutcome(
        targetCanonical: canonicalPath(targetDir),
        authorizedFolders: auths,
        menuPaths: menus,
        prevAppName: ""
    )
    emitAndExit(JSONResult(
        ok: out.ok,
        code: 13,
        error: out.error,
        folder_mode: out.mode,
        target_dir: canonicalPath(targetDir)
    ))
}

if cmd == "resolve-mount" {
    var targetDir = ""
    var i = 1
    while i < args.count {
        if args[i] == "--dir", i + 1 < args.count {
            targetDir = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }
    if targetDir.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "resolve-mount 需要 --dir 参数"))
    }
    let absDir = canonicalPath(targetDir)
    let activeUserAlias = resolveActiveUserAlias()
    let connected = readAuthorizedConnectedFolders(activeUserAlias: activeUserAlias)
    if let best = findBestConnectedRoot(targetCanonical: absDir, roots: connected) {
        let mode = (best == absDir) ? "exact" : "parent"
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: mode == "exact" ? "目标目录已直接连接" : "已命中预连父目录：\(best)",
            folder_mode: mode,
            mount_dir: best,
            target_dir: absDir,
            connected_folders: connected,
            active_user_alias: activeUserAlias,
            recommended_roots: recommendedRootsStatus(connected: connected)
        ))
    }
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: "目标目录不在任何已连接父目录内",
        folder_mode: "unconnected",
        mount_dir: "",
        target_dir: absDir,
        connected_folders: connected,
        active_user_alias: activeUserAlias,
        recommended_roots: recommendedRootsStatus(connected: connected)
    ))
}

if cmd == "plan-desktop-restore" {
    var geminiState = "behind"
    var hasPrevApp = false
    var hasPrevFocus = false
    var i = 1
    while i < args.count {
        if args[i] == "--gemini-state", i + 1 < args.count {
            geminiState = args[i + 1]
            i += 2
        } else if args[i] == "--has-prev-app" {
            hasPrevApp = true
            i += 1
        } else if args[i] == "--has-prev-focus" {
            hasPrevFocus = true
            i += 1
        } else {
            i += 1
        }
    }
    let validStates = Set(["minimized", "hidden", "behind", "front"])
    if !validStates.contains(geminiState) {
        emitAndExit(JSONResult(ok: false, code: 2, error: "无效的 --gemini-state：\(geminiState)"))
    }
    let steps = computeDesktopRestoreSteps(
        geminiPrevState: geminiState,
        hasPrevNonGeminiApp: hasPrevApp,
        hasPrevFocus: hasPrevFocus
    )
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: "桌面恢复计划生成成功",
        desktop_restored: !steps.isEmpty,
        gemini_prev_state: geminiState,
        restore_steps: steps,
        restore_sec: 0.0
    ))
}

if cmd == "self-test-allow-button" {
    var btnId = ""
    var btnTitle = ""
    var btnDesc = ""
    var i = 1
    while i < args.count {
        if args[i] == "--id", i + 1 < args.count {
            btnId = args[i + 1]
            i += 2
        } else if args[i] == "--title", i + 1 < args.count {
            btnTitle = args[i + 1]
            i += 2
        } else if args[i] == "--desc", i + 1 < args.count {
            btnDesc = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }
    let matched = isAllowConfirmationButton(id: btnId, title: btnTitle, desc: btnDesc)
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: matched ? "matched" : "not_matched",
        tool_allowed: matched ? "matched" : nil
    ))
}

func isRenameMenuItem(title: String, desc: String) -> Bool {
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let d = desc.trimmingCharacters(in: .whitespacesAndNewlines)
    let tl = t.lowercased()
    let dl = d.lowercased()
    return t == "重命名" || d == "重命名" || tl == "rename" || dl == "rename" ||
           t.contains("重命名") || d.contains("重命名") || tl.contains("rename") || dl.contains("rename")
}

func isRenameConfirmButton(id: String, title: String, desc: String, enabled: Bool?) -> Bool {
    if enabled == false { return false }
    let idTrim = id.trimmingCharacters(in: .whitespacesAndNewlines)
    if idTrim == "tab_stop_确认" || idTrim.lowercased() == "tab_stop_confirm" || idTrim.lowercased() == "tab_stop_save" {
        return true
    }
    let d = desc.trimmingCharacters(in: .whitespacesAndNewlines)
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let vals = Set([d, t, d.lowercased(), t.lowercased()])
    return !vals.isDisjoint(with: ["确认", "重命名", "确定", "保存", "完成", "confirm", "rename", "ok", "save", "done"])
}

func isMatchingConversationContextMenu(
    menuId: String,
    hasRenameItem: Bool,
    frameWidth: Double,
    targetConvId: String,
    inTargetCell: Bool
) -> Bool {
    if inTargetCell {
        if !menuId.isEmpty && menuId != targetConvId { return false }
        return menuId == targetConvId || hasRenameItem
    }
    if menuId == targetConvId && hasRenameItem { return true }
    return frameWidth > 0 && hasRenameItem
}

if cmd == "self-test-rename-fixture" {
    var mode = ""
    var convId = ""
    var menuId = ""
    var hasRename = false
    var frameW: Double = 0
    var inCell = false
    var btnId = ""
    var btnTitle = ""
    var btnDesc = ""
    var btnEnabled: Bool? = nil
    var i = 1
    while i < args.count {
        if args[i] == "--mode", i + 1 < args.count {
            mode = args[i + 1]; i += 2
        } else if args[i] == "--conv-id", i + 1 < args.count {
            convId = args[i + 1]; i += 2
        } else if args[i] == "--menu-id", i + 1 < args.count {
            menuId = args[i + 1]; i += 2
        } else if args[i] == "--has-rename", i + 1 < args.count {
            hasRename = (args[i + 1] == "1" || args[i + 1] == "true"); i += 2
        } else if args[i] == "--frame-w", i + 1 < args.count {
            frameW = Double(args[i + 1]) ?? 0; i += 2
        } else if args[i] == "--in-cell", i + 1 < args.count {
            inCell = (args[i + 1] == "1" || args[i + 1] == "true"); i += 2
        } else if args[i] == "--id", i + 1 < args.count {
            btnId = args[i + 1]; i += 2
        } else if args[i] == "--title", i + 1 < args.count {
            btnTitle = args[i + 1]; i += 2
        } else if args[i] == "--desc", i + 1 < args.count {
            btnDesc = args[i + 1]; i += 2
        } else if args[i] == "--enabled", i + 1 < args.count {
            btnEnabled = (args[i + 1] == "1" || args[i + 1] == "true"); i += 2
        } else {
            i += 1
        }
    }
    let matched: Bool
    if mode == "menu" {
        matched = isMatchingConversationContextMenu(
            menuId: menuId,
            hasRenameItem: hasRename,
            frameWidth: frameW,
            targetConvId: convId,
            inTargetCell: inCell
        )
    } else if mode == "confirm" {
        matched = isRenameConfirmButton(id: btnId, title: btnTitle, desc: btnDesc, enabled: btnEnabled)
    } else {
        emitAndExit(JSONResult(ok: false, code: 2, error: "未知 self-test-rename-fixture mode: \(mode)", renamed: false))
    }
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: matched ? "matched" : "not_matched",
        renamed: matched
    ))
}

if cmd == "self-test-wake-transition" {
    struct WakeTestFrame: Decodable {
        let screen_locked: Bool?
        let display_asleep: Bool
        let lock_ui_showing: Bool?
        let keybag_lock_state: Int32?
        let screen_locked_time: Double?
        let screen_saver_running: Bool?
        let saver_probe_mode: String?
        let clamshell_closed: Bool?
        let has_external_online_display: Bool?
        let has_window: Bool
        let timestamp: Double
    }
    var framesRaw = ""
    var timeoutSec = kWakePollTimeoutSec
    var timeoutExplicit = false
    var wakeProfile: WakeProfile = .standard
    var debounceSec = kWakeTransientIndeterminateMaxSec
    var fallbackStopSec = kWakeFallbackStopSaverDelaySec
    var i = 1
    while i < args.count {
        if args[i] == "--frames-json", i + 1 < args.count {
            framesRaw = args[i + 1]; i += 2
        } else if args[i] == "--timeout-sec", i + 1 < args.count {
            timeoutSec = Double(args[i + 1]) ?? timeoutSec; timeoutExplicit = true; i += 2
        } else if args[i] == "--wake-profile", i + 1 < args.count {
            wakeProfile = (args[i + 1] == "slowDisplay") ? .slowDisplay : .standard; i += 2
        } else if args[i] == "--debounce-sec", i + 1 < args.count {
            debounceSec = Double(args[i + 1]) ?? debounceSec; i += 2
        } else if args[i] == "--fallback-stop-sec", i + 1 < args.count {
            fallbackStopSec = Double(args[i + 1]) ?? fallbackStopSec; i += 2
        } else {
            i += 1
        }
    }
    if !timeoutExplicit {
        timeoutSec = wakeProfile.timeoutSec
    }
    guard let data = framesRaw.data(using: .utf8),
          let frames = try? JSONDecoder().decode([WakeTestFrame].self, from: data),
          !frames.isEmpty else {
        emitAndExit(JSONResult(ok: false, code: 2, error: "self-test-wake-transition 需要非空合法 --frames-json"))
    }
    var idx = 0
    var currentFrame = frames[0]
    var spawnCount = 0
    var stopSaverCount = 0
    var pollSteps = 0
    var abortReleaseCount = 0
    let pollIntervalSec = Double(kWakePollIntervalMs) / 1000.0
    let maxPollSteps = max(frames.count * 4, 256)
    var virtualTs = frames[0].timestamp.isFinite ? frames[0].timestamp : 0.0
    let outcome: WakeLoopOutcome<Bool> = runSafeWakeLoop(
        timeoutSec: timeoutSec,
        fallbackStopSaverDelaySec: fallbackStopSec,
        indeterminateDebounceSec: debounceSec,
        pollIntervalSec: pollIntervalSec,
        maxPollIterations: maxPollSteps,
        readSnapshot: {
            let f: WakeTestFrame
            let ts: Double
            if idx < frames.count {
                f = frames[idx]
                idx += 1
                ts = f.timestamp.isFinite ? f.timestamp : (virtualTs + pollIntervalSec)
                virtualTs = ts
            } else {
                f = frames[frames.count - 1]
                virtualTs += pollIntervalSec
                ts = virtualTs
            }
            currentFrame = f
            return ScreenLockSleepSnapshot(
                screenLocked: f.screen_locked,
                displayAsleep: f.display_asleep,
                lockUIShowing: f.lock_ui_showing,
                keybagLockState: f.keybag_lock_state,
                screenLockedTime: f.screen_locked_time,
                screenSaverRunning: f.screen_saver_running,
                saverProbeMode: f.saver_probe_mode ?? "native",
                clamshellClosed: f.clamshell_closed ?? false,
                hasExternalOnlineDisplay: f.has_external_online_display ?? true,
                timestamp: ts
            )
        },
        getWindow: { currentFrame.has_window ? true : nil },
        spawnWake: { spawnCount += 1 },
        stopSaver: { stopSaverCount += 1 },
        sleepStep: { _ in pollSteps += 1 },
        onAbort: { abortReleaseCount += 1 }
    )
    let counters: [String: Double] = [
        "spawn_wake_count": Double(spawnCount),
        "stop_saver_count": Double(stopSaverCount),
        "poll_steps": Double(pollSteps),
        "abort_release_count": Double(abortReleaseCount),
    ]
    switch outcome {
    case .window:
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "wake_ok",
            step_timings_ms: counters,
            screen_locked: currentFrame.screen_locked,
            display_asleep: currentFrame.display_asleep,
            password_required: false,
            keybag_lock_state: currentFrame.keybag_lock_state.map { Int($0) } ?? -1,
            screen_saver_running: currentFrame.screen_saver_running,
            saver_probe_mode: currentFrame.saver_probe_mode ?? "native"
        ))
    case .failed(let failure):
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("Gemini.app 已运行但未能获取主窗口", context: failure),
            step_timings_ms: counters
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    }
}

if cmd == "self-test-sleep-suite" {
    var checks: [(name: String, ok: Bool, detail: String)] = []
    func assertCheck(_ name: String, _ cond: Bool, _ detail: String = "") {
        checks.append((name: name, ok: cond, detail: detail))
    }

    // T1: 熄屏后晚起屏保（第 5 帧亮屏且 saver=true）-> displayWokeAtTs 刷新并触发 stopSaver 解盾
    do {
        let baseTs = 1000.0
        let graceEnd = baseTs + 120.0
        let frames: [ScreenLockSleepSnapshot] = [
            .init(screenLocked: false, displayAsleep: true, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, timestamp: baseTs + 0.0),
            .init(screenLocked: false, displayAsleep: true, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, timestamp: baseTs + 0.15),
            .init(screenLocked: false, displayAsleep: true, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, timestamp: baseTs + 0.30),
            .init(screenLocked: true, displayAsleep: true, lockUIShowing: false, keybagLockState: 2, screenLockedTime: graceEnd, screenSaverRunning: false, timestamp: baseTs + 0.45),
            .init(screenLocked: true, displayAsleep: false, lockUIShowing: false, keybagLockState: 2, screenLockedTime: graceEnd, screenSaverRunning: true, timestamp: baseTs + 0.60),
            .init(screenLocked: false, displayAsleep: false, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, timestamp: baseTs + 0.75),
        ]
        var i = 0; var spawnN = 0; var stopN = 0
        let out: WakeLoopOutcome<Bool> = runSafeWakeLoop(
            readSnapshot: { let s = frames[min(i, frames.count - 1)]; i += 1; return s },
            getWindow: { true },
            spawnWake: { spawnN += 1 },
            stopSaver: { stopN += 1 },
            sleepStep: { _ in }
        )
        let ok: Bool = { if case .window = out { return spawnN == 1 && stopN >= 1 }; return false }()
        assertCheck("T1_late_screensaver_after_display_wake", ok, "spawn=\(spawnN),stop=\(stopN)")
    }

    // T2: 宽限期临界归零（6s -> 4s）-> 零延迟中止 wake_aborted_password_locked, abort=1, stopSaver=0
    do {
        let baseTs = 2000.0
        let frames: [ScreenLockSleepSnapshot] = [
            .init(screenLocked: true, displayAsleep: true, lockUIShowing: false, keybagLockState: 2, screenLockedTime: baseTs + 6.0, screenSaverRunning: true, timestamp: baseTs),
            .init(screenLocked: true, displayAsleep: true, lockUIShowing: false, keybagLockState: 2, screenLockedTime: baseTs + 4.0, screenSaverRunning: true, timestamp: baseTs + 0.15),
        ]
        var i = 0; var stopN = 0; var abortN = 0
        let out: WakeLoopOutcome<Bool> = runSafeWakeLoop(
            readSnapshot: { let s = frames[min(i, frames.count - 1)]; i += 1; return s },
            getWindow: { true },
            spawnWake: {},
            stopSaver: { stopN += 1 },
            sleepStep: { _ in },
            onAbort: { abortN += 1 }
        )
        var ok = false
        var reasonStr = ""
        if case .failed(let f) = out {
            reasonStr = f.reason.rawValue
            ok = (f.reason == .wakeAbortedPasswordLocked && abortN == 1 && stopN == 0 && f.snapshot.isPasswordRequiredFailSafe)
        }
        assertCheck("T2_grace_period_expiry_abort", ok, "reason=\(reasonStr),abort=\(abortN),stop=\(stopN)")
    }

    // T3: 慢握手显示器 7s 恢复 -> standard(6s) 超时 vs slowDisplay(10s) t>=3.5s 二次唤醒并成功
    do {
        func runT3(profile: WakeProfile) -> (WakeLoopOutcome<Bool>, Int) {
            let start = 3000.0
            var t = start
            var spawnN = 0
            let out: WakeLoopOutcome<Bool> = runSafeWakeLoop(
                timeoutSec: profile.timeoutSec,
                pollIntervalSec: 0.5,
                readSnapshot: {
                    let asleep = (t - start) < 7.0
                    return ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: asleep, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, timestamp: t)
                },
                getWindow: { (t - start) >= 7.0 ? true : nil },
                spawnWake: { spawnN += 1 },
                stopSaver: {},
                sleepStep: { step in t += step }
            )
            return (out, spawnN)
        }
        let (stdOut, stdSpawn) = runT3(profile: .standard)
        let (slowOut, slowSpawn) = runT3(profile: .slowDisplay)
        var stdOk = false
        if case .failed(let f) = stdOut { stdOk = (f.reason == .wakeTimeoutDisplayAsleep) }
        var slowOk = false
        if case .window = slowOut { slowOk = (slowSpawn == 2) }
        assertCheck("T3_slow_display_handshake_profiles", stdOk && slowOk, "stdSpawn=\(stdSpawn),slowSpawn=\(slowSpawn)")
    }

    // T4: CGSession == nil (screenLocked == nil) -> 首帧拦截 + 显式序列化 password_required:true + lock_signal_indeterminate + spawn=0
    do {
        let snap = ScreenLockSleepSnapshot(
            screenLocked: nil, displayAsleep: false, lockUIShowing: false, keybagLockState: 0,
            screenLockedTime: nil, screenSaverRunning: false, saverProbeMode: "native", timestamp: 4000.0
        )
        var spawnN = 0
        let out: WakeLoopOutcome<Bool> = runSafeWakeLoop(
            readSnapshot: { snap },
            getWindow: { true },
            spawnWake: { spawnN += 1 },
            stopSaver: {},
            sleepStep: { _ in }
        )
        var ok = false
        var jsonCheck = ""
        if case .failed(let f) = out {
            var res = JSONResult(ok: false, code: 11)
            applyLockDiag(to: &res, failure: f)
            let enc = JSONEncoder()
            if let d = try? enc.encode(res),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                let pr = obj["password_required"] as? Bool
                let reason = obj["window_unavailable_reason"] as? String
                let indet = obj["lock_signal_indeterminate"] as? Bool
                jsonCheck = "pr=\(String(describing: pr)),reason=\(reason ?? "nil"),indet=\(String(describing: indet))"
                ok = (f.reason == .lockSignalIndeterminate && spawnN == 0 && pr == true && reason == "lock_signal_indeterminate" && indet == true)
            }
        }
        assertCheck("T4_cgsession_nil_explicit_json", ok, "\(jsonCheck),spawn=\(spawnN)")
    }

    // T5: 严格 5 项纯合取式二级屏保探针（含 4 类负向断言 + 正向拦截 + 锁信号异常）
    do {
        let disp = DisplayInfo(id: 1, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), isAsleep: false, isBuiltin: true, mirrorsId: kCGNullDirectDisplay)
        let thirdPartyHUD = WindowInfo(ownerPID: 500, ownerName: "OverlayHUD", layer: 2000, isOnscreen: true, alpha: 0.9, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let offscreenFull = WindowInfo(ownerPID: 600, ownerName: "ScreenSaverEngine", layer: 2000, isOnscreen: false, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let smallOnscreen = WindowInfo(ownerPID: 601, ownerName: "loginwindow", layer: 2000, isOnscreen: true, alpha: 1.0, bounds: CGRect(x: 100, y: 100, width: 400, height: 300))
        let alphaZeroFull = WindowInfo(ownerPID: 602, ownerName: "legacyScreenSaver", layer: 2000, isOnscreen: true, alpha: 0.0, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let lowLayerFull = WindowInfo(ownerPID: 603, ownerName: "loginwindow", layer: 0, isOnscreen: true, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let realSaver = WindowInfo(ownerPID: 700, ownerName: "ScreenSaverEngine", layer: 1000, isOnscreen: true, alpha: 1.0, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080))

        let fbEmpty = evaluateScreenSaverFallback(windows: [], displays: [disp])
        let fbNeg = evaluateScreenSaverFallback(windows: [thirdPartyHUD, offscreenFull, smallOnscreen, alphaZeroFull, lowLayerFull], displays: [disp])
        let fbPos = evaluateScreenSaverFallback(windows: [realSaver], displays: [disp])

        let snapNeg = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: false, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: fbNeg.running, saverProbeMode: fbNeg.mode, timestamp: 5000.0)
        let snapPos = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: false, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: fbPos.running, saverProbeMode: fbPos.mode, timestamp: 5000.0)
        let snapLockBad = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: false, lockUIShowing: false, keybagLockState: 1, screenLockedTime: nil, screenSaverRunning: fbNeg.running, saverProbeMode: fbNeg.mode, timestamp: 5000.0)

        let ok = fbEmpty.running == false && fbEmpty.mode == "cgwindow_fallback"
            && fbNeg.running == false && fbNeg.mode == "cgwindow_fallback"
            && !snapNeg.isPasswordRequiredFailSafe
            && fbPos.running == true && snapPos.isPasswordRequiredFailSafe
            && snapLockBad.isPasswordRequiredFailSafe
        assertCheck("T5_cgwindow_saver_probe_conjunction", ok, "empty=\(String(describing: fbEmpty.running)),neg=\(String(describing: fbNeg.running)),pos=\(String(describing: fbPos.running)),snapPosBlocked=\(snapPos.isPasswordRequiredFailSafe)")
    }

    // T6: 撕裂态无条件拦截 + 正常解锁 screenLockedTime=nil 不误拦
    do {
        let tornKeybag = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: false, lockUIShowing: false, keybagLockState: 1, screenLockedTime: nil, screenSaverRunning: false, timestamp: 6000.0)
        let tornUI = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: false, lockUIShowing: true, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, timestamp: 6000.0)
        let tornNilKeybag = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: false, lockUIShowing: false, keybagLockState: nil, screenLockedTime: nil, screenSaverRunning: false, timestamp: 6000.0)
        let tornNilUI = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: false, lockUIShowing: nil, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, timestamp: 6000.0)
        let unlockedNormal = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: false, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, timestamp: 6000.0)
        let ok = tornKeybag.isPasswordRequiredFailSafe
            && tornUI.isPasswordRequiredFailSafe
            && tornNilKeybag.isPasswordRequiredFailSafe
            && tornNilUI.isPasswordRequiredFailSafe
            && !unlockedNormal.isPasswordRequiredFailSafe
            && unlockedNormal.indeterminateDetail == nil
        assertCheck("T6_torn_state_and_normal_unlocked", ok, "kb1=\(tornKeybag.isPasswordRequiredFailSafe),ui=\(tornUI.isPasswordRequiredFailSafe),normal=\(unlockedNormal.isPasswordRequiredFailSafe)")
    }

    // T7: 多屏镜像归一化 + 纯盒盖快退 vs 合盖接外接屏休眠正常唤醒
    do {
        let builtinAwake = DisplayInfo(id: 1, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), isAsleep: false, isBuiltin: true, mirrorsId: kCGNullDirectDisplay)
        let extAsleep = DisplayInfo(id: 2, bounds: CGRect(x: 1512, y: 0, width: 2560, height: 1440), isAsleep: true, isBuiltin: false, mirrorsId: kCGNullDirectDisplay)
        let extMirrorBuiltin = DisplayInfo(id: 3, bounds: CGRect(x: 1512, y: 0, width: 2560, height: 1440), isAsleep: true, isBuiltin: false, mirrorsId: 1)
        let builtinAsleep = DisplayInfo(id: 1, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), isAsleep: true, isBuiltin: true, mirrorsId: kCGNullDirectDisplay)

        let winOnBuiltin = WindowInfo(ownerPID: 99, ownerName: "Gemini", layer: 0, isOnscreen: true, alpha: 1.0, bounds: CGRect(x: 100, y: 100, width: 1000, height: 800))
        let winOnExt = WindowInfo(ownerPID: 99, ownerName: "Gemini", layer: 0, isOnscreen: true, alpha: 1.0, bounds: CGRect(x: 1600, y: 100, width: 1000, height: 800))

        let eIdleExt = evaluateTargetDisplayAsleep(displays: [builtinAwake, extAsleep], windows: [winOnBuiltin], targetPID: 99)
        let eTargetExt = evaluateTargetDisplayAsleep(displays: [builtinAwake, extAsleep], windows: [winOnExt], targetPID: 99)
        let eMirrored = evaluateTargetDisplayAsleep(displays: [builtinAwake, extMirrorBuiltin], windows: [winOnExt], targetPID: 99)
        let ePureClamshell = evaluateTargetDisplayAsleep(displays: [builtinAsleep], windows: [winOnBuiltin], targetPID: 99)
        let eClamshellWithExt = evaluateTargetDisplayAsleep(displays: [builtinAsleep, extAsleep], windows: [winOnExt], targetPID: 99)

        let pureSnap = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: true, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, clamshellClosed: true, hasExternalOnlineDisplay: ePureClamshell.hasExternalOnline, timestamp: 7000.0)
        let extSnap = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: true, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, clamshellClosed: true, hasExternalOnlineDisplay: eClamshellWithExt.hasExternalOnline, timestamp: 7000.0)

        var pureSpawn = 0
        let pureOut: WakeLoopOutcome<Bool> = runSafeWakeLoop(readSnapshot: { pureSnap }, getWindow: { true }, spawnWake: { pureSpawn += 1 }, stopSaver: {}, sleepStep: { _ in })
        var pureOk = false
        if case .failed(let f) = pureOut { pureOk = (f.reason == .displayAsleepClamshell && pureSpawn == 0) }

        var extSpawn = 0; var extFrames = 0
        let extOut: WakeLoopOutcome<Bool> = runSafeWakeLoop(
            readSnapshot: {
                extFrames += 1
                if extFrames == 1 { return extSnap }
                return ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: false, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, clamshellClosed: true, hasExternalOnlineDisplay: true, timestamp: 7000.15)
            },
            getWindow: { true },
            spawnWake: { extSpawn += 1 },
            stopSaver: {},
            sleepStep: { _ in }
        )
        var extOk = false
        if case .window = extOut { extOk = (extSpawn == 1) }

        let ok = !eIdleExt.targetAsleep && eTargetExt.targetAsleep && !eMirrored.targetAsleep && pureOk && extOk
        assertCheck("T7_multidisplay_mirror_and_clamshell", ok, "idleExt=\(eIdleExt.targetAsleep),targetExt=\(eTargetExt.targetAsleep),mirrored=\(eMirrored.targetAsleep),pureClamshell=\(pureOk),clamshellExtWake=\(extOk)")
    }

    // T8: 门控矩阵 + r4 P2-2 conv-status 锁检前置与 app_not_running + rename-conv 11 vs 20
    do {
        let lockedSnap = ScreenLockSleepSnapshot(screenLocked: true, displayAsleep: false, lockUIShowing: true, keybagLockState: 1, screenLockedTime: 8000.0, screenSaverRunning: true, timestamp: 8000.0)
        let graceSnap = ScreenLockSleepSnapshot(screenLocked: true, displayAsleep: false, lockUIShowing: false, keybagLockState: 2, screenLockedTime: 8120.0, screenSaverRunning: true, timestamp: 8000.0)
        let asleepSnap = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: true, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, timestamp: 8000.0)
        let unlockedSnap = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: false, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, timestamp: 8000.0)
        let clamshellSnap = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: true, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, clamshellClosed: true, hasExternalOnlineDisplay: false, timestamp: 8000.0)

        let staticGraceCtx = snapshotFailureContext(graceSnap, didAttemptWake: false)
        let staticAsleepCtx = snapshotFailureContext(asleepSnap, didAttemptWake: false)

        let csLockedNoApp = evaluateConvStatusPreGate(snap: lockedSnap, hasApp: false, noWake: false)
        let csClamshellNoApp = evaluateConvStatusPreGate(snap: clamshellSnap, hasApp: false, noWake: false)
        let csGraceNoAppWake = evaluateConvStatusPreGate(snap: graceSnap, hasApp: false, noWake: false)
        let csAsleepNoAppWake = evaluateConvStatusPreGate(snap: asleepSnap, hasApp: false, noWake: false)
        let csUnlockedNoApp = evaluateConvStatusPreGate(snap: unlockedSnap, hasApp: false, noWake: false)
        let csGraceNoWake = evaluateConvStatusPreGate(snap: graceSnap, hasApp: true, noWake: true)
        let csAsleepNoWake = evaluateConvStatusPreGate(snap: asleepSnap, hasApp: true, noWake: true)

        let renLockedHidden = evaluateRenameGate(gateOutcome: WakeLoopOutcome<Bool>.failed(snapshotFailureContext(lockedSnap, didAttemptWake: false)), isHidden: true, isMinimized: false)
        let renUnlockedHidden = evaluateRenameGate(gateOutcome: WakeLoopOutcome<Bool>.window(true), isHidden: true, isMinimized: false)
        let renUnlockedMin = evaluateRenameGate(gateOutcome: WakeLoopOutcome<Bool>.window(true), isHidden: false, isMinimized: true)

        var renOk = false
        if case .unavailable(let f) = renLockedHidden,
           case .skipped(let cH, let rH) = renUnlockedHidden,
           case .skipped(let cM, let rM) = renUnlockedMin {
            renOk = (f.reason == .passwordLocked && cH == 20 && rH == "app_hidden" && cM == 20 && rM == "window_minimized")
        }

        let ok = staticGraceCtx.reason == .screenLockedNoWake
            && staticAsleepCtx.reason == .displayAsleepNoWake
            && csLockedNoApp.reason == .passwordLocked
            && csClamshellNoApp.reason == .displayAsleepClamshell
            && csGraceNoAppWake.reason == .appNotRunning
            && csAsleepNoAppWake.reason == .appNotRunning
            && csUnlockedNoApp.reason == .appNotRunning
            && csGraceNoWake.reason == .screenLockedNoWake
            && csAsleepNoWake.reason == .displayAsleepNoWake
            && renOk
        assertCheck("T8_gate_matrix_conv_status_r4p22_rename20", ok, "graceNoWake=\(staticGraceCtx.reason.rawValue),csGraceNoApp=\(csGraceNoAppWake.reason?.rawValue ?? "nil"),renOk=\(renOk)")
    }

    // T9: 剪枝单遍 DFS（300 行 AXOutline 侧栏跳过 + maxVisitedNodes=1500 早退 + deadline 早退）
    do {
        var outlineChildren: [MockBackupNode] = []
        for idx in 0..<300 {
            outlineChildren.append(MockBackupNode(role: "AXButton", id: "sidebar.conversation.\(idx)", desc: "backup limit fake"))
        }
        let sidebar = MockBackupNode(role: "AXOutline", children: outlineChildren)
        let contBtn = MockBackupNode(role: "AXButton", id: "tab_stop_继续", desc: "继续")
        let link = MockBackupNode(role: "AXLink", id: "gemini://settings/tasks")
        let card = MockBackupNode(role: "AXGroup", children: [link, contBtn])
        let content = MockBackupNode(role: "AXGroup", children: [card])
        let root = MockBackupNode(role: "AXSplitGroup", children: [sidebar, content])

        let hitRes = scanBackupPrunedTree(
            root: root,
            role: { $0.role }, identifier: { $0.id }, description: { $0.desc }, value: { $0.value },
            children: { $0.children }, parent: { $0.parent },
            isContinueBtn: { $0.id == "tab_stop_继续" }
        )

        var hugeChildren: [MockBackupNode] = []
        for idx in 0..<2000 {
            hugeChildren.append(MockBackupNode(role: "AXStaticText", desc: "item \(idx)"))
        }
        let hugeRoot = MockBackupNode(role: "AXGroup", children: hugeChildren)
        let maxNodesRes = scanBackupPrunedTree(
            root: hugeRoot, maxVisitedNodes: 1500,
            role: { $0.role }, identifier: { $0.id }, description: { $0.desc }, value: { $0.value },
            children: { $0.children }, parent: { $0.parent },
            isContinueBtn: { _ in false }
        )

        var fakeNow = 0.0
        let deadlineRes = scanBackupPrunedTree(
            root: hugeRoot, deadlineSec: 0.5,
            now: { fakeNow += 0.2; return fakeNow },
            role: { $0.role }, identifier: { $0.id }, description: { $0.desc }, value: { $0.value },
            children: { $0.children }, parent: { $0.parent },
            isContinueBtn: { _ in false }
        )

        let ok = hitRes.hitButton === contBtn && hitRes.skippedOutlines == 1 && hitRes.visitedNodes < 30
            && maxNodesRes.earlyExited && maxNodesRes.exitReason == "max_nodes" && maxNodesRes.visitedNodes == 1500
            && deadlineRes.earlyExited && deadlineRes.exitReason == "deadline"
        assertCheck("T9_backup_prune_dfs", ok, "hitVisited=\(hitRes.visitedNodes),skipped=\(hitRes.skippedOutlines),maxN=\(maxNodesRes.exitReason)/\(maxNodesRes.visitedNodes),dl=\(deadlineRes.exitReason)")
    }

    // T10: open -g TOCTOU 二次锁检模拟 -> 首检解锁、openItem 失败后翻转锁密 -> 严禁调 open -g 并返 11
    do {
        var openCalls = 0
        let unlocked = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: false, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, timestamp: 10000.0)
        let flippedLocked = ScreenLockSleepSnapshot(screenLocked: true, displayAsleep: false, lockUIShowing: true, keybagLockState: 1, screenLockedTime: 10000.0, screenSaverRunning: true, timestamp: 10000.2)
        var readCount = 0
        let out: WakeLoopOutcome<Bool> = createMainWindowWithTOCTOUGuard(
            tryMenuOpen: { readCount += 1; return nil },
            readPreOpenSnapshot: { return readCount > 0 ? flippedLocked : unlocked },
            runOpenNewChat: { openCalls += 1; return true },
            waitForWindowAfterOpen: { true }
        )
        var ok = false
        var reasonStr = ""
        if case .failed(let f) = out {
            reasonStr = f.reason.rawValue
            ok = (openCalls == 0 && f.reason == .passwordLocked && f.snapshot.isPasswordRequiredFailSafe)
        }
        assertCheck("T10_open_g_toctou_blocked", ok, "openCalls=\(openCalls),reason=\(reasonStr)")
    }

    // 附加: 连续 3 次 -25205 (.cannotComplete) 熔断与成功归零校验
    do {
        resetAXCircuitBreaker(resetTotal: true)
        recordAXError(.cannotComplete)
        recordAXError(.cannotComplete)
        recordAXError(.success)
        let stillAlive = !gAXCircuitBroken
        recordAXError(.cannotComplete)
        recordAXError(.cannotComplete)
        recordAXError(.cannotComplete)
        let tripped = gAXCircuitBroken && gAXConsecutiveCannotComplete == 3 && gAXTotalCannotComplete == 5
        resetAXCircuitBreaker(resetTotal: true)
        assertCheck("AX_circuit_breaker_3x_cannotComplete", stillAlive && tripped, "stillAlive=\(stillAlive),tripped=\(tripped)")
    }

    // T11: [P0-1] parseSessionScreenLocked 4 态（nil / 缺键 / true / 非法类型）
    do {
        let sNil = parseSessionScreenLocked(nil)
        let sEmpty = parseSessionScreenLocked([:])
        let sTrue = parseSessionScreenLocked(["CGSSessionScreenIsLocked": true])
        let sBad = parseSessionScreenLocked(["CGSSessionScreenIsLocked": "bad"])
        let ok = (sNil == nil && sEmpty == false && sTrue == true && sBad == nil)
        assertCheck("T11_parse_session_screen_locked_4states", ok, "nil=\(String(describing: sNil)),empty=\(String(describing: sEmpty)),true=\(String(describing: sTrue)),bad=\(String(describing: sBad))")
    }

    // T12: [P1-3] 冷启动前锁屏/纯盒盖门控纯函数断言
    do {
        let lockedSnap = ScreenLockSleepSnapshot(screenLocked: true, displayAsleep: false, lockUIShowing: true, keybagLockState: 1, screenLockedTime: 12000.0, screenSaverRunning: true, timestamp: 12000.0)
        let indetSnap = ScreenLockSleepSnapshot(screenLocked: nil, displayAsleep: false, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, timestamp: 12000.0)
        let clamshellSnap = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: true, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, clamshellClosed: true, hasExternalOnlineDisplay: false, timestamp: 12000.0)
        let graceSnap = ScreenLockSleepSnapshot(screenLocked: true, displayAsleep: false, lockUIShowing: false, keybagLockState: 2, screenLockedTime: 12120.0, screenSaverRunning: true, timestamp: 12000.0)
        let asleepSnap = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: true, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, clamshellClosed: false, hasExternalOnlineDisplay: false, timestamp: 12000.0)

        let fLocked = evaluatePreLaunchLockGate(snap: lockedSnap)
        let fIndet = evaluatePreLaunchLockGate(snap: indetSnap)
        let fClamshell = evaluatePreLaunchLockGate(snap: clamshellSnap)
        let fGrace = evaluatePreLaunchLockGate(snap: graceSnap)
        let fAsleep = evaluatePreLaunchLockGate(snap: asleepSnap)
        let ok = (fLocked?.reason == .passwordLocked
            && fIndet?.reason == .lockSignalIndeterminate
            && fClamshell?.reason == .displayAsleepClamshell
            && fGrace == nil
            && fAsleep == nil)
        assertCheck("T12_pre_launch_lock_gate", ok, "locked=\(fLocked?.reason.rawValue ?? "nil"),indet=\(fIndet?.reason.rawValue ?? "nil"),clam=\(fClamshell?.reason.rawValue ?? "nil"),grace=\(fGrace == nil),asleep=\(fAsleep == nil)")
    }

    // T13: [P1-4] check 诊断原因不被覆写（真锁屏->password_locked，免密屏保->screen_locked_no_wake，纯盒盖->display_asleep_clamshell）
    do {
        let lockedSnap = ScreenLockSleepSnapshot(screenLocked: true, displayAsleep: false, lockUIShowing: true, keybagLockState: 1, screenLockedTime: 13000.0, screenSaverRunning: true, timestamp: 13000.0)
        let graceSnap = ScreenLockSleepSnapshot(screenLocked: true, displayAsleep: false, lockUIShowing: false, keybagLockState: 2, screenLockedTime: 13120.0, screenSaverRunning: true, timestamp: 13000.0)
        let clamshellSnap = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: true, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, clamshellClosed: true, hasExternalOnlineDisplay: false, timestamp: 13000.0)

        var rLocked = JSONResult(ok: true, code: 0)
        applyLockDiag(to: &rLocked, snapshot: lockedSnap, reason: checkDiagnosticReason(for: lockedSnap))
        var rGrace = JSONResult(ok: true, code: 0)
        applyLockDiag(to: &rGrace, snapshot: graceSnap, reason: checkDiagnosticReason(for: graceSnap))
        var rClam = JSONResult(ok: true, code: 0)
        applyLockDiag(to: &rClam, snapshot: clamshellSnap, reason: checkDiagnosticReason(for: clamshellSnap))

        let ok = (rLocked.window_unavailable_reason == "password_locked"
            && rGrace.window_unavailable_reason == "screen_locked_no_wake"
            && rClam.window_unavailable_reason == "display_asleep_clamshell")
        assertCheck("T13_check_diag_reason_preserved", ok, "locked=\(rLocked.window_unavailable_reason ?? "nil"),grace=\(rGrace.window_unavailable_reason ?? "nil"),clam=\(rClam.window_unavailable_reason ?? "nil")")
    }

    // T14: [P1-2] --allow-tool-confirmation 切会话前/后翻转锁屏/免密屏保/息屏/纯盒盖全部早退 11，仅亮屏解锁放行
    do {
        let lockedSnap = ScreenLockSleepSnapshot(screenLocked: true, displayAsleep: false, lockUIShowing: true, keybagLockState: 1, screenLockedTime: 14000.0, screenSaverRunning: true, timestamp: 14000.0)
        let graceSnap = ScreenLockSleepSnapshot(screenLocked: true, displayAsleep: false, lockUIShowing: false, keybagLockState: 2, screenLockedTime: 14120.0, screenSaverRunning: true, timestamp: 14000.0)
        let asleepSnap = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: true, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, clamshellClosed: false, hasExternalOnlineDisplay: false, timestamp: 14000.0)
        let clamshellSnap = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: true, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, clamshellClosed: true, hasExternalOnlineDisplay: false, timestamp: 14000.0)
        let unlockedSnap = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: false, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, clamshellClosed: false, hasExternalOnlineDisplay: false, timestamp: 14000.0)

        let unsafeSnaps: [(String, ScreenLockSleepSnapshot)] = [
            ("locked", lockedSnap),
            ("grace", graceSnap),
            ("asleep", asleepSnap),
            ("clamshell", clamshellSnap),
        ]
        var allUnsafeAborted = true
        var failDetail = ""
        for (label, snap) in unsafeSnaps {
            for stage in ["preClick", "preAllow"] {
                guard let abortRes = makeConfirmWriteAbortResult(snap: snap, convId: "c-t14", message: stage),
                      !abortRes.ok,
                      abortRes.code == 11,
                      abortRes.conv_found == false,
                      abortRes.conv_scan_skipped == true,
                      !isSafeForConfirmWrite(snap) else {
                    allUnsafeAborted = false
                    failDetail += "\(stage)_\(label)=FAIL,"
                    continue
                }
            }
        }
        let unlockedAllowed = isSafeForConfirmWrite(unlockedSnap)
            && makeConfirmWriteAbortResult(snap: unlockedSnap, convId: "c-t14", message: "preClick") == nil
            && makeConfirmWriteAbortResult(snap: unlockedSnap, convId: "c-t14", message: "preAllow") == nil
        assertCheck("T14_confirm_write_midway_lock_abort", allUnsafeAborted && unlockedAllowed, "unsafeAborted=\(allUnsafeAborted),unlockedAllowed=\(unlockedAllowed)\(failDetail.isEmpty ? "" : "," + failDetail)")
    }

    // T15: [P1-2] gAXCircuitBroken 熔断出口按快照安全态分流：锁屏/屏保/息屏/盒盖返 11+真实原因，解锁亮屏返 13+ax_ipc_degraded 且 reason=nil
    do {
        let lockedSnap = ScreenLockSleepSnapshot(screenLocked: true, displayAsleep: false, lockUIShowing: true, keybagLockState: 1, screenLockedTime: 15000.0, screenSaverRunning: true, timestamp: 15000.0)
        let graceSnap = ScreenLockSleepSnapshot(screenLocked: true, displayAsleep: false, lockUIShowing: false, keybagLockState: 2, screenLockedTime: 15120.0, screenSaverRunning: true, timestamp: 15000.0)
        let asleepSnap = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: true, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, clamshellClosed: false, hasExternalOnlineDisplay: false, timestamp: 15000.0)
        let clamshellSnap = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: true, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, clamshellClosed: true, hasExternalOnlineDisplay: false, timestamp: 15000.0)
        let unlockedSnap = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: false, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, clamshellClosed: false, hasExternalOnlineDisplay: false, timestamp: 15000.0)

        let rLocked = makeAXCircuitBreakResult(snap: lockedSnap, message: "cb", convId: "c-t15", lastPhase: "scroll_find_conv")
        let rGrace = makeAXCircuitBreakResult(snap: graceSnap, message: "cb", convId: "c-t15", lastPhase: "scroll_find_conv")
        let rAsleep = makeAXCircuitBreakResult(snap: asleepSnap, message: "cb", convId: "c-t15", lastPhase: "scroll_find_conv")
        let rClam = makeAXCircuitBreakResult(snap: clamshellSnap, message: "cb", convId: "c-t15", lastPhase: "scroll_find_conv")
        let rUnlocked = makeAXCircuitBreakResult(snap: unlockedSnap, message: "cb", convId: "c-t15", lastPhase: "scroll_find_conv")

        let unsafeOk = rLocked.code == 11 && rLocked.window_unavailable_reason == "password_locked" && rLocked.ax_ipc_degraded == true
            && rGrace.code == 11 && rGrace.window_unavailable_reason == "screen_locked_no_wake"
            && rAsleep.code == 11 && rAsleep.window_unavailable_reason == "display_asleep_no_wake"
            && rClam.code == 11 && rClam.window_unavailable_reason == "display_asleep_clamshell"
        let unlockedOk = !rUnlocked.ok
            && rUnlocked.code == 13
            && rUnlocked.ax_ipc_degraded == true
            && rUnlocked.conv_found == false
            && rUnlocked.conv_scan_skipped == true
            && rUnlocked.window_unavailable_reason == nil
        assertCheck("T15_ax_circuit_break_exit_code_split", unsafeOk && unlockedOk, "unsafeOk=\(unsafeOk),unlockedOk=\(unlockedOk),uCode=\(rUnlocked.code),uReason=\(rUnlocked.window_unavailable_reason ?? "nil")")
    }

    // T16: [P1-2/P2-2] startAXScan 必须将 init/gate_enter/lock_snapshot/wake_* 切换为 ax_scan，且不覆盖已有 AX 阶段
    do {
        var allTransitioned = true
        var detailParts: [String] = []
        for pre in ["init", "gate_enter", "lock_snapshot", "wake_poll"] {
            let pt = PhaseTracker()
            pt.currentPhase = pre
            pt.startAXScan()
            if pt.currentPhase != "ax_scan" {
                allTransitioned = false
                detailParts.append("\(pre)->\(pt.currentPhase)")
            }
        }
        let ptExisting = PhaseTracker()
        ptExisting.currentPhase = "scroll_find_conv"
        ptExisting.startAXScan()
        let preserved = ptExisting.currentPhase == "scroll_find_conv"
        assertCheck("T16_start_ax_scan_phase_transition", allTransitioned && preserved, "transitioned=\(allTransitioned),preserved=\(preserved)\(detailParts.isEmpty ? "" : "," + detailParts.joined(separator: ","))")
    }

    // T17: [P1-1] 首拍 -25205 补探熔断（currentPhase==ax_scan、零 open -g、解锁返 13）vs 正常无窗（0 次补探、仍可建窗）
    do {
        let savedConsec = gAXConsecutiveCannotComplete
        let savedTotal = gAXTotalCannotComplete
        let savedBroken = gAXCircuitBroken
        defer {
            gAXConsecutiveCannotComplete = savedConsec
            gAXTotalCannotComplete = savedTotal
            gAXCircuitBroken = savedBroken
        }
        let unlockedSnap = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: false, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, clamshellClosed: false, hasExternalOnlineDisplay: false, timestamp: 17000.0)

        // 场景 A：解锁亮屏首拍 getWindow 返 -25205 -> 补探触发熔断 -> 阻断 open -g -> 返 code 13
        resetAXCircuitBreaker(resetTotal: true)
        let ptA = PhaseTracker()
        ptA.currentPhase = "lock_snapshot"
        var probeCallsA = 0
        let winA: Bool? = probeMainWindowOrTripCircuitWithProbes(
            phaseTracker: ptA,
            getWindow: {
                recordAXError(.cannotComplete)
                return nil
            },
            probeAttr: {
                probeCallsA += 1
                recordAXError(.cannotComplete)
            }
        )
        var openCallsA = 0
        let createA: WakeLoopOutcome<Bool> = createMainWindowWithTOCTOUGuard(
            tryMenuOpen: { nil },
            readPreOpenSnapshot: { unlockedSnap },
            runOpenNewChat: { openCallsA += 1; return true },
            waitForWindowAfterOpen: { nil },
            isCircuitBroken: { gAXCircuitBroken }
        )
        let createAFailed: Bool = { if case .failed = createA { return true }; return false }()
        let resA = makeAXCircuitBreakResult(snap: unlockedSnap, message: "freeze", lastPhase: ptA.currentPhase, timeoutCount: gAXTotalCannotComplete)
        let okA = winA == nil
            && ptA.currentPhase == "ax_scan"
            && gAXCircuitBroken
            && gAXTotalCannotComplete == kAXCircuitBreakThreshold
            && probeCallsA == (kAXCircuitBreakThreshold - 1)
            && createAFailed
            && openCallsA == 0
            && resA.code == 13
            && resA.window_unavailable_reason == nil
            && resA.ax_ipc_degraded == true

        // 场景 B：正常 ⌘W 无窗（gAXConsecutiveCannotComplete == 0）-> 零补探、不误熔断、仍可走建窗
        resetAXCircuitBreaker(resetTotal: true)
        let ptB = PhaseTracker()
        ptB.currentPhase = "lock_snapshot"
        var probeCallsB = 0
        let winB: Bool? = probeMainWindowOrTripCircuitWithProbes(
            phaseTracker: ptB,
            getWindow: { nil },
            probeAttr: { probeCallsB += 1 }
        )
        var openCallsB = 0
        let createB: WakeLoopOutcome<Bool> = createMainWindowWithTOCTOUGuard(
            tryMenuOpen: { nil },
            readPreOpenSnapshot: { unlockedSnap },
            runOpenNewChat: { openCallsB += 1; return true },
            waitForWindowAfterOpen: { true },
            isCircuitBroken: { gAXCircuitBroken }
        )
        let createBWindow: Bool = { if case .window(true) = createB { return true }; return false }()
        let okB = winB == nil
            && ptB.currentPhase == "ax_scan"
            && !gAXCircuitBroken
            && probeCallsB == 0
            && createBWindow
            && openCallsB == 1
        assertCheck("T17_first_beat_ax_freeze_and_no_window_distinction", okA && okB, "okA=\(okA)(probe=\(probeCallsA),open=\(openCallsA),phase=\(ptA.currentPhase),code=\(resA.code)),okB=\(okB)(probe=\(probeCallsB),open=\(openCallsB))")
    }

    // T18: [P1-2] 正文区熔断零 ok:true,code:0 + 解锁 13 / 锁屏 11 + 中途锁屏伴随 code=14 覆写 11 + MAYBE_SENT 与已确认提交保护
    do {
        let unlockedSnap = ScreenLockSleepSnapshot(screenLocked: false, displayAsleep: false, lockUIShowing: false, keybagLockState: 0, screenLockedTime: nil, screenSaverRunning: false, clamshellClosed: false, hasExternalOnlineDisplay: false, timestamp: 18000.0)
        let lockedSnap = ScreenLockSleepSnapshot(screenLocked: true, displayAsleep: false, lockUIShowing: true, keybagLockState: 1, screenLockedTime: 18000.0, screenSaverRunning: true, timestamp: 18000.0)

        var fakeOkAllGood = true
        for sub in ["conv-status", "stop-conv", "composer-ready", "read-model"] {
            let fakeOk = JSONResult(ok: true, code: 0, message: "fake", gemini_running: true, conv_id: "c-t18", in_progress: false, stopped: sub == "stop-conv" ? true : nil, model_readable: sub == "read-model" ? true : nil, composer_ready: sub == "composer-ready" ? true : nil)
            let rU = reconcileResultOnAXCircuitBreak(fakeOk, cmd: sub, circuitBroken: true, readSnapshot: { unlockedSnap }, currentPhase: "scroll_find_conv", totalTimeouts: 3)
            let rL = reconcileResultOnAXCircuitBreak(fakeOk, cmd: sub, circuitBroken: true, readSnapshot: { lockedSnap }, currentPhase: "scroll_find_conv", totalTimeouts: 3)
            if rU.ok || rU.code != 13 || rU.ax_ipc_degraded != true || rU.window_unavailable_reason != nil { fakeOkAllGood = false }
            if rL.ok || rL.code != 11 || rL.password_required != true || rL.window_unavailable_reason != "password_locked" || rL.ax_ipc_degraded != true { fakeOkAllGood = false }
            if sub == "stop-conv" && (rU.stopped != false || rL.stopped != false) { fakeOkAllGood = false }
            if sub == "composer-ready" && (rU.composer_ready != false || rL.composer_ready != false) { fakeOkAllGood = false }
            if sub == "read-model" && (rU.model_readable != false || rL.model_readable != false) { fakeOkAllGood = false }
        }

        // 中途锁屏伴随裸 code=14（缺 password_required）-> 覆写 code=11 且补齐 password_required:true
        let fail14 = JSONResult(ok: false, code: 14, error: "切换会话后未就绪", conv_id: "c-t18", continued: false)
        let rMidLock = reconcileResultOnAXCircuitBreak(fail14, cmd: "continue-conv", circuitBroken: true, readSnapshot: { lockedSnap }, currentPhase: "scroll_find_conv", totalTimeouts: 4)
        let midLockOk = !rMidLock.ok && rMidLock.code == 11 && rMidLock.password_required == true && rMidLock.window_unavailable_reason == "password_locked" && rMidLock.ax_ipc_degraded == true

        // 解锁安全态 MAYBE_SENT 保持 code=14 防重派
        let maybeSent = JSONResult(ok: false, code: 14, error: "后台点击发送按钮后输入框未清空，任务可能已发出（MAYBE_SENT）", conv_id: "c-t18")
        let rMaybe = reconcileResultOnAXCircuitBreak(maybeSent, cmd: "dispatch", circuitBroken: true, readSnapshot: { unlockedSnap }, currentPhase: "ax_scan", totalTimeouts: 3)
        let maybeOk = !rMaybe.ok && rMaybe.code == 14 && (rMaybe.error ?? "").contains("MAYBE_SENT") && rMaybe.ax_ipc_degraded == true

        // 已确认发送成功 dispatch 保留 ok:true, code:0 防重派
        let sentOk = JSONResult(ok: true, code: 0, message: "sent", conv_id: "c-t18", dispatch_mode: "reuse")
        let rSent = reconcileResultOnAXCircuitBreak(sentOk, cmd: "dispatch", circuitBroken: true, readSnapshot: { unlockedSnap }, currentPhase: "ax_scan", totalTimeouts: 3)
        let sentPreserved = rSent.ok && rSent.code == 0 && rSent.ax_ipc_degraded == true

        // 免责命令 dismiss-backup-prompt 保持原契约
        let backupOk = JSONResult(ok: true, code: 0, message: "skip", backup_skipped: false)
        let rBackup = reconcileResultOnAXCircuitBreak(backupOk, cmd: "dismiss-backup-prompt", circuitBroken: true, readSnapshot: { unlockedSnap }, currentPhase: "scan_backup_card", totalTimeouts: 3)
        let backupPreserved = rBackup.ok && rBackup.code == 0

        // reconcileResultOnAXCircuitBreak 透传 dispatch_mode
        let modeFake = JSONResult(ok: true, code: 0, message: "mode", conv_id: "c-t18", dispatch_mode: "reuse_failed")
        let rMode = reconcileResultOnAXCircuitBreak(modeFake, cmd: "dispatch", circuitBroken: true, readSnapshot: { unlockedSnap }, currentPhase: "ax_scan", totalTimeouts: 3)
        let modePassthrough = !rMode.ok && rMode.code == 13 && rMode.dispatch_mode == "reuse_failed"

        assertCheck("T18_post_sidebar_circuit_break_and_emit_reconcile", fakeOkAllGood && midLockOk && maybeOk && sentPreserved && backupPreserved && modePassthrough, "fakeOk=\(fakeOkAllGood),midLock=\(midLockOk),maybe=\(maybeOk),sent=\(sentPreserved),backup=\(backupPreserved),mode=\(modePassthrough)")
    }

    let allPassed = checks.allSatisfy { $0.ok }
    let summary = checks.map { "\($0.name)=\($0.ok ? "PASS" : "FAIL")(\($0.detail))" }.joined(separator: "; ")
    emitAndExit(JSONResult(
        ok: allPassed,
        code: allPassed ? 0 : 1,
        message: summary,
        error: allPassed ? nil : "部分离线夹具未通过：\(summary)"
    ))
}

func checkAccessibilityTrustedForGemini() -> Bool {
    if #available(macOS 27.3, *) {
        // macOS 27.3 引入按应用授权（系统与 App 保护覆盖 / 辅助功能）；
        // 仅授权 com.google.GeminiMacOS 时，全局 AXIsProcessTrusted() 会返回 false。
        // 用 dlsym(RTLD_DEFAULT = -2, ...) 动态解析符号，避免低版本 macOS SDK（如 27.2 或 CI runner）编译失败。
        if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "kAXTrustedCheckOptionTargetBundleIdentifier"),
           let keyRef = sym.assumingMemoryBound(to: Unmanaged<CFString>?.self).pointee {
            let key = keyRef.takeUnretainedValue() as String
            let options = [key: kGeminiBundleID] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
    }
    return AXIsProcessTrusted()
}

let trusted = checkAccessibilityTrustedForGemini()

if cmd == "check" {
    let installed = FileManager.default.fileExists(atPath: kGeminiAppPath)
    let running = getGeminiApp() != nil
    let snap = readScreenLockSleepSnapshot()
    let passwordRequired = snap.isPasswordRequiredFailSafe
    let keybagLockState = snap.keybagLockState.map { Int($0) } ?? -1
    let activeUserAlias = resolveActiveUserAlias()
    let connected = readAuthorizedConnectedFolders(activeUserAlias: activeUserAlias)
    let recStatus = recommendedRootsStatus(connected: connected)
    if !trusted {
        var res = JSONResult(
            ok: false,
            code: 10,
            error: "缺少 macOS 辅助功能权限：请打开「系统设置 -> 隐私与安全性 -> 辅助功能」，启用当前终端/宿主应用以及 gemini-ax-helper 的权限后重试（macOS 27.3+ 请在「辅助功能」或「系统与 App 保护覆盖」中授权，支持仅限定给 Gemini.app）。",
            trusted: false,
            gemini_running: running,
            gemini_installed: installed,
            connected_folders: connected,
            active_user_alias: activeUserAlias,
            recommended_roots: recStatus
        )
        applyLockDiag(to: &res, snapshot: snap)
        emitAndExit(res)
    }
    let checkMsg: String = {
        if !installed { return "未找到 /Applications/Gemini.app" }
        if snap.indeterminateDetail != nil { return "辅助功能权限正常，但当前锁屏信号未知（lock_signal_indeterminate，已按 fail-safe 标记需密码，派发将返回退出码 11）" }
        if passwordRequired { return "辅助功能权限正常，但当前 macOS 处于真密码锁屏状态（keybag_lock_state=\(keybagLockState)，已跳过自动唤醒，派发将返回退出码 11）" }
        if snap.isUnwakeableClamshell { return "辅助功能权限正常，但当前处于盒盖且无外接显示器状态（display_asleep_clamshell）" }
        if snap.screenLocked == true { return "辅助功能权限正常，但当前 macOS 处于免密屏保/熄屏宽限期护盾态（派发前将尝试安全唤醒解除护盾）" }
        if snap.displayAsleep { return "辅助功能权限正常，但显示器当前处于息屏状态（派发前将尝试唤醒）" }
        return "辅助功能权限与 Gemini.app 状态正常（纯后台零弹窗复用派发就绪）"
    }()
    var res = JSONResult(
        ok: installed,
        code: installed ? 0 : 11,
        message: checkMsg,
        error: installed ? nil : "未安装 /Applications/Gemini.app",
        trusted: true,
        gemini_running: running,
        gemini_installed: installed,
        connected_folders: connected,
        active_user_alias: activeUserAlias,
        recommended_roots: recStatus
    )
    applyLockDiag(to: &res, snapshot: snap, reason: checkDiagnosticReason(for: snap))
    emitAndExit(res)
}

if !trusted {
    emitAndExit(JSONResult(
        ok: false,
        code: 10,
        error: "缺少 macOS 辅助功能权限：请打开「系统设置 -> 隐私与安全性 -> 辅助功能」，允许当前终端或调用程序控制电脑后重试（macOS 27.3+ 请在「辅助功能」或「系统与 App 保护覆盖」中授权，支持仅限定给 Gemini.app）。",
        trusted: false
    ))
}

if cmd == "composer-ready" {
    configureSystemWideAXTimeout(kAXTimeoutReadOnlySec)
    let includeDraft = args.contains("--include-draft")
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: "Gemini.app 未运行",
            gemini_running: false,
            composer_ready: false,
            composer_has_draft: false,
            composer_draft_len: 0,
            window_unavailable_reason: MainWindowUnavailableReason.appNotRunning.rawValue
        ))
    }
    gCurrentTargetPID = app.processIdentifier
    let axApp = createGeminiAXApp(app.processIdentifier)
    let mw: AXUIElement
    switch acquireMainWindow(axApp, app: app, mode: .readOnly, wakePolicy: .safeWake(profile: .standard)) {
    case .window(let win):
        mw = win
    case .failed(let failure):
        if gAXCircuitBroken {
            let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
            var cb = makeAXCircuitBreakResult(snap: snap, message: "AX IPC 连续超时熔断，未能获取主窗口", geminiRunning: true, lastPhase: gPhaseTracker.currentPhase, timeoutCount: gAXTotalCannotComplete)
            cb.composer_ready = false
            cb.composer_has_draft = false
            cb.composer_draft_len = 0
            emitAndExit(cb)
        }
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未找到 Gemini 主窗口", context: failure),
            gemini_running: true,
            composer_ready: false,
            composer_has_draft: false,
            composer_draft_len: 0
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    }
    let contentRoot = findContentContainer(mw) ?? mw
    let composer = findComposerTextArea(contentRoot) ?? (contentRoot !== mw ? findComposerTextArea(mw) : nil)
    let hasComposer = (composer != nil)
    let draftRaw = composer.map { axString($0, kAXValueAttribute) } ?? ""
    if gAXCircuitBroken {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        var cb = makeAXCircuitBreakResult(snap: snap, message: "AX IPC 连续超时熔断，未能检查输入框状态", geminiRunning: true, lastPhase: gPhaseTracker.currentPhase, timeoutCount: gAXTotalCannotComplete)
        cb.composer_ready = false
        cb.composer_has_draft = false
        cb.composer_draft_len = 0
        emitAndExit(cb)
    }
    let draftTrimmed = draftRaw.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasDraft = !draftTrimmed.isEmpty
    emitAndExit(JSONResult(
        ok: hasComposer,
        code: hasComposer ? 0 : 11,
        message: hasComposer ? "主窗口输入框已就绪" : "主窗口输入框(AXTextArea)尚未就绪",
        error: hasComposer ? nil : "主窗口输入框(AXTextArea)尚未就绪",
        gemini_running: true,
        composer_ready: hasComposer,
        composer_has_draft: hasDraft,
        composer_draft_len: draftTrimmed.count,
        composer_draft_text: (includeDraft && hasDraft) ? draftRaw : nil
    ))
}

if cmd == "dump" {
    configureSystemWideAXTimeout(kAXTimeoutReadOnlySec)
    // dump 严格按 .readOnly 不自动建窗：先锁检再判 app 运行态，避免锁屏下误报或误拉起
    let snap = readScreenLockSleepSnapshot()
    if snap.isPasswordRequiredFailSafe || snap.isUnwakeableClamshell {
        let failure = snapshotFailureContext(snap, didAttemptWake: false)
        let errMsg = mainWindowUnavailableError("未找到 Gemini 主窗口", context: failure)
        let kbState = failure.snapshot.keybagLockState.map { Int($0) } ?? -1
        fputs("\(errMsg) [window_unavailable_reason=\(failure.reason.rawValue), screen_locked=\(String(describing: failure.snapshot.screenLocked)), display_asleep=\(failure.snapshot.displayAsleep), password_required=\(failure.snapshot.isPasswordRequiredFailSafe), keybag_lock_state=\(kbState), saver_probe_mode=\(failure.snapshot.saverProbeMode)]\n", stderr)
        releaseDisplaySleepAssertion()
        exit(11)
    }
    guard let app = getGeminiApp() else {
        fputs("Gemini.app 未运行 [window_unavailable_reason=app_not_running]\n", stderr)
        exit(11)
    }
    gCurrentTargetPID = app.processIdentifier
    let axApp = createGeminiAXApp(app.processIdentifier)
    let mw: AXUIElement
    switch acquireMainWindow(axApp, app: app, mode: .readOnly, wakePolicy: .safeWake(profile: .standard)) {
    case .window(let win):
        mw = win
    case .failed(let failure):
        let snapNow = gAXCircuitBroken ? readScreenLockSleepSnapshot(targetPID: app.processIdentifier) : failure.snapshot
        let exitCode: Int32 = (gAXCircuitBroken && isSafeForConfirmWrite(snapNow)) ? 13 : 11
        let errMsg = gAXCircuitBroken ? "AX IPC 连续超时熔断，未能读取 Gemini 主窗口 [ax_ipc_degraded=true, last_ax_phase=\(gPhaseTracker.currentPhase)]" : mainWindowUnavailableError("未找到 Gemini 主窗口", context: failure)
        let kbState = snapNow.keybagLockState.map { Int($0) } ?? -1
        fputs("\(errMsg) [window_unavailable_reason=\(gAXCircuitBroken && isSafeForConfirmWrite(snapNow) ? "" : failure.reason.rawValue), screen_locked=\(String(describing: snapNow.screenLocked)), display_asleep=\(snapNow.displayAsleep), password_required=\(snapNow.isPasswordRequiredFailSafe), keybag_lock_state=\(kbState), saver_probe_mode=\(snapNow.saverProbeMode)]\n", stderr)
        releaseDisplaySleepAssertion()
        exit(exitCode)
    }
    dumpAXTree(mw, depth: 0, maxDepth: 18)
    // dump 不经 emitAndExit，遍历中途触发熔断严禁 exit(0)，须复读快照输出规范尾部诊断并按安全态退 13/11
    if gAXCircuitBroken {
        let snapNow = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        let safeNow = isSafeForConfirmWrite(snapNow)
        let kb = snapNow.keybagLockState.map { Int($0) } ?? -1
        let reason = safeNow ? "" : snapshotFailureContext(snapNow, didAttemptWake: false).reason.rawValue
        fputs("AX IPC 连续超时熔断，未能完整读取 AX 树 [ax_ipc_degraded=true, last_ax_phase=\(gPhaseTracker.currentPhase)] [window_unavailable_reason=\(reason), screen_locked=\(String(describing: snapNow.screenLocked)), display_asleep=\(snapNow.displayAsleep), password_required=\(snapNow.isPasswordRequiredFailSafe), keybag_lock_state=\(kb), saver_probe_mode=\(snapNow.saverProbeMode)]\n", stderr)
        releaseDisplaySleepAssertion()
        exit(safeNow ? 13 : 11)
    }
    releaseDisplaySleepAssertion()
    exit(0)
}

if cmd == "connect-folder" {
    var targetDir = ""
    var i = 1
    while i < args.count {
        if args[i] == "--dir", i + 1 < args.count {
            targetDir = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }
    if targetDir.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "connect-folder 需要 --dir 参数"))
    }
    var isDir: ObjCBool = false
    let absDir = canonicalPath(targetDir)
    guard FileManager.default.fileExists(atPath: absDir, isDirectory: &isDir), isDir.boolValue else {
        emitAndExit(JSONResult(ok: false, code: 2, error: "目标目录不存在：\(absDir)"))
    }

    let activeUserAlias = resolveActiveUserAlias()
    let connected = readAuthorizedConnectedFolders(activeUserAlias: activeUserAlias)
    if connected.contains(absDir) {
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "目录已在 Gemini Connected folders 中，无需重复连接",
            folder_mode: "already_connected",
            mount_dir: absDir,
            target_dir: absDir,
            foreground_sec: 0.0,
            connected_folders: connected,
            active_user_alias: activeUserAlias
        ))
    }

    // 为彻底避免前景抢占与窗口抬升，不再在代码内拉起 NSOpenPanel 强制切前台
    emitAndExit(JSONResult(
        ok: false,
        code: 13,
        error: "目录 \(absDir) 尚未加入 Gemini「已连接的文件夹」。为防止切前台与窗口浮起，已禁用自动弹 NSOpenPanel；请手动在 Gemini「设置 -> 已连接的文件夹」添加 \(absDir) 一次，随后执行 `gemini-app-run prepare-pool --dir \(absDir)` 即可全程纯后台零弹窗派活。",
        folder_mode: "unconnected",
        target_dir: absDir,
        foreground_sec: 0.0,
        connected_folders: connected,
        active_user_alias: activeUserAlias
    ))
}

if cmd == "prepare-pool-slot" {
    var targetDir = ""
    var i = 1
    while i < args.count {
        if args[i] == "--dir", i + 1 < args.count {
            targetDir = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }
    if targetDir.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "prepare-pool-slot 需要 --dir 参数"))
    }
    let absDir = canonicalPath(targetDir)
    let connected = readAuthorizedConnectedFolders()
    guard let bestRoot = findBestConnectedRoot(targetCanonical: absDir, roots: connected) else {
        emitAndExit(JSONResult(
            ok: false,
            code: 13,
            error: "目录 \(absDir) 未在 Gemini 已连接目录中，请先在 Gemini 设置里添加后再建槽。",
            folder_mode: "unconnected",
            target_dir: absDir
        ))
    }
    configureSystemWideAXTimeout(kAXTimeoutDefaultActionSec)
    enforcePreLaunchLockGateOrExit()
    guard let app = ensureGeminiRunning() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "无法启动或连接 /Applications/Gemini.app", window_unavailable_reason: MainWindowUnavailableReason.appNotRunning.rawValue))
    }
    gCurrentTargetPID = app.processIdentifier
    let axApp = createGeminiAXApp(app.processIdentifier)
    let mw: AXUIElement
    switch acquireMainWindow(axApp, app: app, mode: .allowCreate, wakePolicy: .safeWake(profile: .standard)) {
    case .window(let win):
        mw = win
    case .failed(let failure):
        if gAXCircuitBroken {
            let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
            emitAndExit(makeAXCircuitBreakResult(snap: snap, message: "AX IPC 连续超时熔断，未能获取主窗口", geminiRunning: true, lastPhase: gPhaseTracker.currentPhase, timeoutCount: gAXTotalCannotComplete))
        }
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("Gemini.app 已运行但未能获取主窗口", context: failure)
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    }
    dismissStaleDialogs(axApp)
    let beforeIds = Set(listSidebarConversations(mw).map { $0.id })
    let snapshot = captureDesktopSnapshot(app: app, axApp: axApp, mw: mw)
    var restoreOutcome: (restored: Bool, steps: [String], elapsedSec: Double)? = nil
    func ensureRestored() -> (restored: Bool, steps: [String], elapsedSec: Double) {
        if let existing = restoreOutcome { return existing }
        let r = restoreDesktopAfterFolderMenu(snapshot: snapshot, app: app, axApp: axApp)
        restoreOutcome = r
        return r
    }

    guard startNewTask(axApp, mw) else {
        let r = ensureRestored()
        emitAndExit(JSONResult(ok: false, code: 12, error: "未能新建对话或切换到任务模式", prev_app: snapshot.prevAppName, desktop_restored: r.restored, gemini_prev_state: snapshot.geminiPrevState, restore_steps: r.steps, restore_sec: r.elapsedSec))
    }
    let conn = connectFolderViaMenu(axApp, targetDir: bestRoot, preferredMountDir: bestRoot)
    let r = ensureRestored()
    if !conn.ok {
        emitAndExit(JSONResult(ok: false, code: 13, error: conn.error ?? "挂载父目录失败", target_dir: absDir, prev_app: snapshot.prevAppName, desktop_restored: r.restored, gemini_prev_state: snapshot.geminiPrevState, restore_steps: r.steps, restore_sec: r.elapsedSec))
    }
    let initPrompt = "[gapp-pool] 初始化后台复用会话槽位（mount=\(bestRoot)），请只回复 OK，不要修改任何文件。"
    let sent = inputAndSendPromptBackground(axApp, prompt: initPrompt)
    if !sent.ok {
        emitAndExit(JSONResult(ok: false, code: 14, error: sent.error ?? "初始化槽位发送失败", mount_dir: bestRoot, prev_app: snapshot.prevAppName, desktop_restored: r.restored, gemini_prev_state: snapshot.geminiPrevState, restore_steps: r.steps, restore_sec: r.elapsedSec))
    }
    var newConvId = ""
    _ = waitUntil(timeoutSec: 5.0, intervalMs: 120) {
        guard let w2 = getMainWindow(axApp) else { return false }
        let items = listSidebarConversations(w2)
        if let added = items.first(where: { !beforeIds.contains($0.id) }) {
            newConvId = added.id
            return true
        }
        return false
    }
    var slotIdleReady = false
    if !newConvId.isEmpty {
        let idleWaitSec: Double = {
            if let raw = ProcessInfo.processInfo.environment["GEMINI_APP_RUN_PREPARE_IDLE_WAIT_SEC"],
               let val = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
               val >= 0.0 {
                return val
            }
            return 25.0
        }()
        // 等待 UI 将刚发出的初始化消息状态刷新到侧边栏 / stop_button，再轮询直至 "OK" 回复结束变为真正空闲
        if idleWaitSec > 0.0 {
            usleep(350_000)
            slotIdleReady = waitUntil(timeoutSec: idleWaitSec, intervalMs: 250) {
                guard let w3 = getMainWindow(axApp) else { return false }
                guard let item = findSidebarConversationById(w3, convId: newConvId) else { return false }
                if isSidebarItemBusyOrNeedsAttention(item.desc) { return false }
                let sel = isElementOrRowSelected(item.element)
                let isSelected = sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected
                if isSelected {
                    let stopRoot = findContentContainer(w3) ?? w3
                    let stopDepth = (stopRoot === w3) ? 18 : 14
                    if axFind(stopRoot, maxDepth: stopDepth, pred: { axString($0, "AXIdentifier") == "stop_button" }) != nil {
                        return false
                    }
                }
                return true
            }
        }
    }
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: slotIdleReady ? "已预建挂载 \(bestRoot) 的空闲复用会话槽位" : "已预建挂载 \(bestRoot) 的复用会话槽位（仍在等待初始化回复结束）",
        folder_mode: conn.mode,
        mount_dir: bestRoot,
        target_dir: absDir,
        foreground_sec: 0.0,
        prev_app: snapshot.prevAppName,
        conv_id: newConvId,
        dispatch_mode: "prepare_pool",
        desktop_restored: r.restored,
        gemini_prev_state: snapshot.geminiPrevState,
        restore_steps: r.steps,
        restore_sec: r.elapsedSec,
        slot_idle_ready: slotIdleReady
    ))
}

if cmd == "dismiss-backup-prompt" {
    configureSystemWideAXTimeout(kAXTimeoutDismissBackupSec)
    gPhaseTracker.setPhase("lock_snapshot")
    let snap = readScreenLockSleepSnapshot()
    if snap.isPasswordRequiredFailSafe || snap.isUnwakeableClamshell || snap.screenLocked == true || snap.displayAsleep {
        let failure = snapshotFailureContext(snap, didAttemptWake: false)
        var res = JSONResult(
            ok: true,
            code: 0,
            message: snap.isPasswordRequiredFailSafe ? "真密码锁屏/信号未知，跳过备份上限提示扫描" : "屏幕不可用，跳过备份上限提示扫描",
            gemini_running: getGeminiApp() != nil,
            backup_skipped: false
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    }
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "Gemini.app 未运行，无需处理备份上限提示",
            gemini_running: false,
            backup_skipped: false,
            window_unavailable_reason: MainWindowUnavailableReason.appNotRunning.rawValue
        ))
    }
    let axApp = createGeminiAXApp(app.processIdentifier)
    switch acquireMainWindow(axApp, app: app, mode: .readOnly, wakePolicy: .noWake) {
    case .window:
        break
    case .failed(let failure):
        var res = JSONResult(
            ok: true,
            code: 0,
            message: "Gemini 主窗口不可用，跳过备份上限提示扫描",
            gemini_running: true,
            backup_skipped: false
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    }
    gPhaseTracker.setPhase("scan_backup_card")
    let skipped = dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0)
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: gAXCircuitBroken ? "AX IPC 连续超时熔断，已放弃本次备份提示扫描" : (skipped ? "已后台点击备份上限提示卡片的「继续」按钮" : "未发现备份上限提示卡片"),
        gemini_running: true,
        backup_skipped: skipped
    ))
}

if cmd == "dispatch" {
    var targetDir = ""
    var mountDir: String? = nil
    var prompt = ""
    var targetModel = ""
    var allowFolderMenu = false
    var skipPostWait = false
    var slowDisplay = false
    var preferredConvIds: [String] = []
    var excludedConvIds: Set<String> = []
    var i = 1
    while i < args.count {
        if args[i] == "--dir", i + 1 < args.count {
            targetDir = args[i + 1]
            i += 2
        } else if args[i] == "--mount-dir", i + 1 < args.count {
            mountDir = args[i + 1]
            i += 2
        } else if args[i] == "--prompt", i + 1 < args.count {
            prompt = args[i + 1]
            i += 2
        } else if args[i] == "--model", i + 1 < args.count {
            targetModel = args[i + 1]
            i += 2
        } else if args[i] == "--preferred-conv", i + 1 < args.count {
            preferredConvIds.append(args[i + 1])
            i += 2
        } else if args[i] == "--exclude-conv", i + 1 < args.count {
            excludedConvIds.insert(args[i + 1])
            i += 2
        } else if args[i] == "--allow-folder-menu" {
            allowFolderMenu = true
            i += 1
        } else if args[i] == "--skip-post-wait" {
            skipPostWait = true
            i += 1
        } else if args[i] == "--slow-display" {
            slowDisplay = true
            i += 1
        } else if args[i] == "--allow-open-panel" {
            // 兼容旧 CLI 参数：不再走前台 open-panel
            i += 1
        } else {
            i += 1
        }
    }
    if targetDir.isEmpty || prompt.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "dispatch 需要 --dir 与 --prompt 参数"))
    }
    var isDir: ObjCBool = false
    let absDir = canonicalPath(targetDir)
    guard FileManager.default.fileExists(atPath: absDir, isDirectory: &isDir), isDir.boolValue else {
        emitAndExit(JSONResult(ok: false, code: 2, error: "目标项目文件夹不存在：\(absDir)"))
    }

    let connected = readAuthorizedConnectedFolders()
    let resolvedMount: String
    if let md = mountDir, !md.isEmpty {
        resolvedMount = canonicalPath(md)
    } else if let best = findBestConnectedRoot(targetCanonical: absDir, roots: connected) {
        resolvedMount = best
    } else {
        emitAndExit(JSONResult(
            ok: false,
            code: 13,
            error: "目标目录 \(absDir) 不在任何已连接父目录内。请先在 Gemini「设置 -> 已连接的文件夹」添加父目录，再执行 `gemini-app-run prepare-pool --dir <父目录>`。",
            folder_mode: "unconnected",
            target_dir: absDir,
            foreground_sec: 0.0
        ))
    }

    configureSystemWideAXTimeout(kAXTimeoutDefaultActionSec)
    enforcePreLaunchLockGateOrExit()
    let prevName = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
    guard let app = ensureGeminiRunning() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "无法启动或连接 /Applications/Gemini.app", window_unavailable_reason: MainWindowUnavailableReason.appNotRunning.rawValue))
    }
    gCurrentTargetPID = app.processIdentifier
    let axApp = createGeminiAXApp(app.processIdentifier)
    let mw: AXUIElement
    switch acquireMainWindow(axApp, app: app, mode: .allowCreate, wakePolicy: .safeWake(profile: slowDisplay ? .slowDisplay : .standard)) {
    case .window(let win):
        mw = win
    case .failed(let failure):
        if gAXCircuitBroken {
            let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
            emitAndExit(makeAXCircuitBreakResult(snap: snap, message: "AX IPC 连续超时熔断，未能获取主窗口", mountDir: resolvedMount, geminiRunning: true, lastPhase: gPhaseTracker.currentPhase, timeoutCount: gAXTotalCannotComplete))
        }
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("Gemini.app 已运行但未能获取主窗口", context: failure)
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    }

    dismissStaleDialogs(axApp)
    if gAXCircuitBroken {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        emitAndExit(makeAXCircuitBreakResult(snap: snap, message: "AX IPC 连续超时熔断，关闭残留弹窗中止", mountDir: resolvedMount, geminiRunning: true, lastPhase: gPhaseTracker.currentPhase, timeoutCount: gAXTotalCannotComplete))
    }

    var selectedConvId: String? = nil
    var dispatchMode = "reuse"
    var folderMode = (resolvedMount == absDir) ? "exact" : "parent"

    // 默认仅复用池中已登记的干净空闲槽位；候选为空直接跳过侧边栏扫描
    let effectivePreferred = preferredConvIds.filter { !excludedConvIds.contains($0) }
    let reuse: ReuseSelectionOutcome
    if effectivePreferred.isEmpty {
        reuse = ReuseSelectionOutcome(
            ok: false,
            convId: nil,
            skippedBusyCount: 0,
            preferredBusyCount: 0,
            invalidRegisteredConvIds: [],
            error: "未找到可复用的干净空闲槽位"
        )
    } else {
        reuse = selectReusableMountedConversation(
            axApp,
            mountCanonical: resolvedMount,
            preferredConvIds: effectivePreferred,
            excludedConvIds: excludedConvIds
        )
    }
    if gAXCircuitBroken {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        emitAndExit(makeAXCircuitBreakResult(snap: snap, message: "AX IPC 连续超时熔断，复用会话扫描中止", mountDir: resolvedMount, geminiRunning: true, lastPhase: gPhaseTracker.currentPhase, timeoutCount: gAXTotalCannotComplete))
    }
    if reuse.ok, let cid = reuse.convId {
        selectedConvId = cid
        dispatchMode = "reuse"
    } else if allowFolderMenu {
        // 仅在显式允许 --allow-folder-menu 时才走新建对话 + 文件夹菜单建槽；建槽前先拍桌面快照，菜单收尾后立刻恢复桌面（目标打断 < 1s）
        let beforeIds = Set(listSidebarConversations(mw).map { $0.id })
        let snapshot = captureDesktopSnapshot(app: app, axApp: axApp, mw: mw)
        var restoreOutcome: (restored: Bool, steps: [String], elapsedSec: Double)? = nil
        func ensureRestored() -> (restored: Bool, steps: [String], elapsedSec: Double) {
            if let existing = restoreOutcome { return existing }
            let r = restoreDesktopAfterFolderMenu(snapshot: snapshot, app: app, axApp: axApp)
            restoreOutcome = r
            return r
        }
        guard startNewTask(axApp, mw) else {
            let r = ensureRestored()
            emitAndExit(JSONResult(
                ok: false,
                code: 12,
                error: "未能新建对话或切换到 Gemini 任务模式",
                prev_app: snapshot.prevAppName,
                desktop_restored: r.restored,
                gemini_prev_state: snapshot.geminiPrevState,
                restore_steps: r.steps,
                restore_sec: r.elapsedSec
            ))
        }
        let conn = connectFolderViaMenu(axApp, targetDir: absDir, preferredMountDir: resolvedMount)
        if !conn.ok {
            let r = ensureRestored()
            emitAndExit(JSONResult(
                ok: false,
                code: 13,
                error: conn.error ?? "连接项目文件夹失败",
                folder_mode: conn.mode,
                mount_dir: conn.mountDir,
                target_dir: absDir,
                foreground_sec: 0.0,
                prev_app: snapshot.prevAppName,
                desktop_restored: r.restored,
                gemini_prev_state: snapshot.geminiPrevState,
                restore_steps: r.steps,
                restore_sec: r.elapsedSec
            ))
        }
        folderMode = conn.mode
        dispatchMode = "new_menu"
        var newFinalModel = readCurrentModelName(axApp) ?? ""
        var newModelChanged = false
        if !targetModel.isEmpty {
            let mRes = selectModelIfNeeded(axApp, targetModel: targetModel)
            newFinalModel = mRes.currentModel
            newModelChanged = mRes.changed
            if !mRes.ok {
                let r = ensureRestored()
                emitAndExit(JSONResult(
                    ok: false,
                    code: 14,
                    error: mRes.error ?? "切换模型失败",
                    folder_mode: folderMode,
                    mount_dir: conn.mountDir,
                    target_dir: absDir,
                    foreground_sec: 0.0,
                    prev_app: snapshot.prevAppName,
                    dispatch_mode: dispatchMode,
                    desktop_restored: r.restored,
                    gemini_prev_state: snapshot.geminiPrevState,
                    restore_steps: r.steps,
                    restore_sec: r.elapsedSec,
                    model_tier: newFinalModel,
                    model_readable: !newFinalModel.isEmpty,
                    model_changed: false,
                    available_models: mRes.availableModels.isEmpty ? nil : mRes.availableModels
                ))
            }
        }
        // 文件夹菜单与模型选完即刻恢复桌面，再在后台写入提示词并发送，把窗口/焦点打断压到最低
        let r = ensureRestored()
        let sent = inputAndSendPromptBackground(axApp, prompt: prompt, skipPostWait: skipPostWait)
        if !sent.ok {
            emitAndExit(JSONResult(
                ok: false,
                code: 14,
                error: sent.error ?? "发送任务失败",
                folder_mode: folderMode,
                mount_dir: conn.mountDir,
                target_dir: absDir,
                foreground_sec: 0.0,
                prev_app: snapshot.prevAppName,
                backup_skipped: sent.backupSkipped,
                dispatch_mode: dispatchMode,
                desktop_restored: r.restored,
                gemini_prev_state: snapshot.geminiPrevState,
                restore_steps: r.steps,
                restore_sec: r.elapsedSec,
                model_tier: newFinalModel,
                model_readable: !newFinalModel.isEmpty,
                model_changed: newModelChanged
            ))
        }
        var newCid = ""
        _ = waitUntil(timeoutSec: 3.0, intervalMs: 120) {
            guard let w2 = getMainWindow(axApp) else { return false }
            if let added = listSidebarConversations(w2).first(where: { !beforeIds.contains($0.id) }) {
                newCid = added.id
                return true
            }
            return false
        }
        let title = getMainWindow(axApp).map { axString($0, kAXTitleAttribute) } ?? ""
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "任务已通过显式菜单建槽派发到 Gemini.app",
            folder_mode: folderMode,
            mount_dir: conn.mountDir,
            target_dir: absDir,
            foreground_sec: 0.0,
            prev_app: snapshot.prevAppName,
            window_title: title,
            backup_skipped: sent.backupSkipped,
            conv_id: newCid.isEmpty ? nil : newCid,
            dispatch_mode: dispatchMode,
            desktop_restored: r.restored,
            gemini_prev_state: snapshot.geminiPrevState,
            restore_steps: r.steps,
            restore_sec: r.elapsedSec,
            model_tier: newFinalModel,
            model_readable: !newFinalModel.isEmpty,
            model_changed: newModelChanged
        ))
    } else {
        // 仅当目标目录的已登记槽位真实忙碌时才标 pool_all_busy=true，避免因无关会话或坏槽位触发上层循环重扫
        let allBusy = !effectivePreferred.isEmpty && reuse.preferredBusyCount > 0
        emitAndExit(JSONResult(
            ok: false,
            code: 13,
            error: reuse.error ?? "未找到可复用的空闲已挂载会话",
            folder_mode: folderMode,
            mount_dir: resolvedMount,
            target_dir: absDir,
            foreground_sec: 0.0,
            prev_app: prevName,
            dispatch_mode: "reuse_failed",
            pool_all_busy: allBusy,
            invalid_convs: reuse.invalidRegisteredConvIds.isEmpty ? nil : reuse.invalidRegisteredConvIds
        ))
    }

    var finalModel = readCurrentModelName(axApp) ?? ""
    var modelChanged = false
    if !targetModel.isEmpty {
        let mRes = selectModelIfNeeded(axApp, targetModel: targetModel)
        finalModel = mRes.currentModel
        modelChanged = mRes.changed
        if !mRes.ok {
            emitAndExit(JSONResult(
                ok: false,
                code: 14,
                error: mRes.error ?? "切换模型失败",
                folder_mode: folderMode,
                mount_dir: resolvedMount,
                target_dir: absDir,
                foreground_sec: 0.0,
                prev_app: prevName,
                conv_id: selectedConvId,
                dispatch_mode: dispatchMode,
                model_tier: finalModel,
                model_readable: !finalModel.isEmpty,
                model_changed: false,
                available_models: mRes.availableModels.isEmpty ? nil : mRes.availableModels
            ))
        }
    }

    let sent = inputAndSendPromptBackground(axApp, prompt: prompt, skipPostWait: skipPostWait)
    if !sent.ok {
        emitAndExit(JSONResult(
            ok: false,
            code: 14,
            error: sent.error ?? "发送任务失败",
            folder_mode: folderMode,
            mount_dir: resolvedMount,
            target_dir: absDir,
            foreground_sec: 0.0,
            prev_app: prevName,
            backup_skipped: sent.backupSkipped,
            conv_id: selectedConvId,
            dispatch_mode: dispatchMode,
            model_tier: finalModel,
            model_readable: !finalModel.isEmpty,
            model_changed: modelChanged
        ))
    }

    let title = getMainWindow(axApp).map { axString($0, kAXTitleAttribute) } ?? ""
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: sent.backupSkipped ? "任务已零弹窗复用会话后台派发（已自动跳过备份上限提示）" : "任务已零弹窗复用会话后台派发",
        folder_mode: folderMode,
        mount_dir: resolvedMount,
        target_dir: absDir,
        foreground_sec: 0.0,
        prev_app: prevName,
        window_title: title,
        backup_skipped: sent.backupSkipped,
        conv_id: selectedConvId,
        dispatch_mode: dispatchMode,
        model_tier: finalModel,
        model_readable: !finalModel.isEmpty,
        model_changed: modelChanged
    ))
}

// 匹配工具运行确认的完整标题，避免把「允许」通用按钮当作工具授权。
func toolConfirmationName(_ text: String) -> String? {
    let patterns = [
        #"^要运行\s*[“「『"]([^”」』"\r\n]+)[”」』"]\s*吗\s*[?？]$"#,
        #"^(?:Do you want to run|Run)\s+[“"]([^”"\r\n]+)[”"]\s*[?？]$"#,
    ]
    let title = text.trimmingCharacters(in: .whitespacesAndNewlines)
    for pattern in patterns {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
              let range = Range(match.range(at: 1), in: title) else { continue }
        return String(title[range])
    }
    return nil
}

func isAllowConfirmationButtonLabel(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    for prefix in ["允许", "Allow"] {
        if trimmed == prefix { return true }
        if trimmed.hasPrefix(prefix) {
            let rest = trimmed.dropFirst(prefix.count)
            if rest.hasPrefix("，") || rest.hasPrefix(",") {
                return true
            }
        }
    }
    return false
}

func isAllowConfirmationButton(id: String, title: String, desc: String) -> Bool {
    if id == "tab_stop_允许" || id == "tab_stop_Allow" {
        return true
    }
    return isAllowConfirmationButtonLabel(title) || isAllowConfirmationButtonLabel(desc)
}

func allowToolConfirmation(_ window: AXUIElement) -> String? {
    // 依据: 与 conv-status 的会话正文 AX 扫描同深度。只在含标题和按钮的紧邻容器按。
    let promptDepth = 18
    let isPrompt: (AXUIElement) -> Bool = { el in
        let role = axString(el, kAXRoleAttribute)
        if role != "AXStaticText" && role != "AXHeading" { return false }
        return [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].contains {
            toolConfirmationName(axString(el, $0)) != nil
        }
    }
    var titles: [AXUIElement] = []
    axFindAll(window, maxDepth: promptDepth, pred: isPrompt, out: &titles)
    guard titles.count == 1, let title = titles.first,
          let name = [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].compactMap({
              toolConfirmationName(axString(title, $0))
          }).first else { return nil }
    var container = axParent(title)
    // 依据: 标题、内容与操作区通常同卡或隔一层布局组；再向外可能碰到无关确认。
    let cardParentLimit = 3
    for _ in 0..<cardParentLimit {
        guard let card = container, !CFEqual(card, window) else { return nil }
        let role = axString(card, kAXRoleAttribute)
        if role != "AXGroup" && role != "AXSheet" { return nil }
        var buttons: [AXUIElement] = []
        axFindAll(card, maxDepth: cardParentLimit, pred: { el in
            guard axString(el, kAXRoleAttribute) == "AXButton",
                  axBool(el, kAXEnabledAttribute) == true else { return false }
            return isAllowConfirmationButton(
                id: axString(el, kAXIdentifierAttribute),
                title: axString(el, kAXTitleAttribute),
                desc: axString(el, kAXDescriptionAttribute)
            )
        }, out: &buttons)
        guard buttons.count <= 1 else { return nil }
        if let button = buttons.first {
            return axPress(button) == .success ? name : nil
        }
        container = axParent(card)
    }
    return nil
}



if cmd == "conv-status" {
    configureSystemWideAXTimeout(kAXTimeoutConvStatusSec)
    var convId = ""
    var allowTool = false
    var noWake = false
    var i = 1
    while i < args.count {
        if args[i] == "--conv-id", i + 1 < args.count {
            convId = args[i + 1]
            i += 2
        } else if args[i] == "--allow-tool-confirmation" {
            allowTool = true
            i += 1
        } else if args[i] == "--no-wake" {
            noWake = true
            i += 1
        } else {
            i += 1
        }
    }
    if convId.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "conv-status 需要 --conv-id 参数"))
    }

    // 入口严格先调 readScreenLockSleepSnapshot() 再判 getGeminiApp()（r3 P1-1 / r4 P2-2）
    gPhaseTracker.setPhase("lock_snapshot")
    let tGate0 = CFAbsoluteTimeGetCurrent()
    let maybeApp = getGeminiApp()
    var entrySnap = readScreenLockSleepSnapshot(targetPID: maybeApp?.processIdentifier)
    if entrySnap.isUnwakeableClamshell && !noWake && isACPowerConnected() {
        usleep(kClamshellACRecheckDelayUs)
        entrySnap = readScreenLockSleepSnapshot(targetPID: getGeminiApp()?.processIdentifier)
    }
    gPhaseTracker.recordGateMs((CFAbsoluteTimeGetCurrent() - tGate0) * 1000.0)

    let preGate = evaluateConvStatusPreGate(snap: entrySnap, hasApp: getGeminiApp() != nil, noWake: noWake)
    if !preGate.shouldProceed {
        let appNowRunning = getGeminiApp() != nil
        if preGate.isAppNotRunning {
            var res = JSONResult(
                ok: false,
                code: 11,
                error: "Gemini.app 未运行",
                gemini_running: false,
                conv_id: convId,
                conv_found: false,
                conv_scan_skipped: true,
                in_progress: false,
                needs_attention: false,
                screen_locked: entrySnap.screenLocked,
                display_asleep: entrySnap.displayAsleep,
                password_required: false,
                keybag_lock_state: entrySnap.keybagLockState.map { Int($0) } ?? -1,
                grace_remaining_sec: entrySnap.graceRemainingSec,
                screen_saver_running: entrySnap.screenSaverRunning,
                saver_probe_mode: entrySnap.saverProbeMode,
                window_unavailable_reason: MainWindowUnavailableReason.appNotRunning.rawValue
            )
            if entrySnap.isIndeterminate { res.lock_signal_indeterminate = true }
            emitAndExit(res)
        }
        let failure = MainWindowFailureContext(reason: preGate.reason ?? .passwordLocked, snapshot: entrySnap, detail: preGate.detail)
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏", context: failure),
            gemini_running: appNowRunning,
            conv_id: convId,
            conv_found: false,
            conv_scan_skipped: true,
            in_progress: false,
            needs_attention: false
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    }

    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(
            ok: false,
            code: 11,
            error: "Gemini.app 未运行",
            gemini_running: false,
            conv_id: convId,
            conv_found: false,
            conv_scan_skipped: true,
            in_progress: false,
            needs_attention: false,
            password_required: false,
            window_unavailable_reason: MainWindowUnavailableReason.appNotRunning.rawValue
        ))
    }

    gCurrentTargetPID = app.processIdentifier
    let axApp = createGeminiAXApp(app.processIdentifier)
    let acquireMode: WindowAcquireMode = allowTool ? .confirmWrite : .readOnly
    let wakePolicy: WindowWakePolicy = noWake ? .noWake : .safeWake(profile: .standard)
    switch acquireMainWindow(axApp, app: app, mode: acquireMode, wakePolicy: wakePolicy) {
    case .window:
        break
    case .failed(let failure):
        if gAXCircuitBroken {
            let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
            emitAndExit(makeAXCircuitBreakResult(
                snap: snap,
                message: "AX IPC 连续超时熔断，未能读取主窗口",
                geminiRunning: true,
                convId: convId,
                inProgress: false,
                needsAttention: false,
                lastPhase: gPhaseTracker.currentPhase,
                timeoutCount: gAXTotalCannotComplete
            ))
        }
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏", context: failure),
            gemini_running: true,
            conv_id: convId,
            conv_found: false,
            conv_scan_skipped: true,
            in_progress: false,
            needs_attention: false
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    }

    gPhaseTracker.setPhase("ensure_sidebar")
    let tSidebar0 = CFAbsoluteTimeGetCurrent()
    guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        if gAXCircuitBroken {
            emitAndExit(makeAXCircuitBreakResult(
                snap: snap,
                message: "AX IPC 连续超时熔断，未能读取侧边栏",
                geminiRunning: true,
                convId: convId,
                inProgress: false,
                needsAttention: false,
                lastPhase: gPhaseTracker.currentPhase,
                timeoutCount: gAXTotalCannotComplete
            ))
        }
        let failure = snapshotFailureContext(snap, didAttemptWake: false)
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏", context: failure),
            gemini_running: true,
            conv_id: convId,
            conv_found: false,
            conv_scan_skipped: true,
            in_progress: false,
            needs_attention: false
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    }
    let ensureSidebarMs = round((CFAbsoluteTimeGetCurrent() - tSidebar0) * 10000.0) / 10.0

    gPhaseTracker.setPhase("scroll_find_conv")
    let tFind0 = CFAbsoluteTimeGetCurrent()
    let search = findSidebarConversationWithScroll(axApp, convId: convId)
    let findConvMs = round((CFAbsoluteTimeGetCurrent() - tFind0) * 10000.0) / 10.0
    if gAXCircuitBroken {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        emitAndExit(makeAXCircuitBreakResult(
            snap: snap,
            message: "AX IPC 连续超时熔断，侧边栏扫描中止",
            geminiRunning: true,
            convId: convId,
            inProgress: false,
            needsAttention: false,
            stepTimingsMs: [
                "ensure_sidebar_ms": ensureSidebarMs,
                "find_conv_ms": findConvMs,
            ],
            lastPhase: gPhaseTracker.currentPhase,
            timeoutCount: gAXTotalCannotComplete
        ))
    }
    guard let item = search.item else {
        let tRestore0 = CFAbsoluteTimeGetCurrent()
        let scrollAfter = restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
        let restoreMs = round((CFAbsoluteTimeGetCurrent() - tRestore0) * 10000.0) / 10.0
        emitAndExit(JSONResult(
            ok: true,
            code: 0,
            message: "侧边栏未找到该会话",
            gemini_running: true,
            conv_id: convId,
            conv_found: false,
            conv_scan_skipped: false,
            in_progress: false,
            needs_attention: false,
            sidebar_scrolled: search.scrolled,
            sidebar_scroll_before: search.scrollBefore,
            sidebar_scroll_after: scrollAfter,
            step_timings_ms: [
                "ensure_sidebar_ms": ensureSidebarMs,
                "find_conv_ms": findConvMs,
                "restore_scroll_ms": restoreMs,
            ]
        ))
    }
    let needsAttention = isSidebarItemNeedsAttention(item.desc)
    let sidebarBusy = isSidebarItemBusy(item.desc)
    let sel = isElementOrRowSelected(item.element)
    let isSelected = sel.btnSelected || sel.btnValueSelected || sel.parentRowSelected
    var toolAllowed: String?
    if needsAttention && allowTool {
        // --allow-tool-confirmation 点击前二次锁检，严防扫描期间进入锁屏/免密屏保/息屏/纯盒盖仍误点授权按钮
        let preClickSnap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        if let abortRes = makeConfirmWriteAbortResult(snap: preClickSnap, convId: convId, message: "点击工具确认前检测到锁屏或屏幕不可用，已中止操作") {
            emitAndExit(abortRes)
        }
        if !isSelected { axPress(item.element) }
        let selected = waitUntil(timeoutSec: kConvSwitchTimeoutSec) {
            guard let window = getMainWindow(axApp),
                  let current = findSidebarConversationById(window, convId: convId) else { return false }
            let state = isElementOrRowSelected(current.element)
            return state.btnSelected || state.btnValueSelected || state.parentRowSelected
        }
        if selected, let window = getMainWindow(axApp) {
            let preAllowSnap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
            if let abortRes = makeConfirmWriteAbortResult(snap: preAllowSnap, convId: convId, message: "切换会话后检测到锁屏或屏幕不可用，已中止工具确认") {
                emitAndExit(abortRes)
            }
            toolAllowed = allowToolConfirmation(window)
        }
    }
    let tStop0 = CFAbsoluteTimeGetCurrent()
    let mwNow = getMainWindow(axApp)
    let stopRoot = mwNow.flatMap { findContentContainer($0) } ?? mwNow
    let stopDepth = (mwNow != nil && stopRoot === mwNow!) ? 18 : 14
    let hasStop = (isSelected && stopRoot != nil) ? (axFind(stopRoot!, maxDepth: stopDepth, pred: { axString($0, "AXIdentifier") == "stop_button" }) != nil) : false
    let stopCheckMs = round((CFAbsoluteTimeGetCurrent() - tStop0) * 10000.0) / 10.0
    if gAXCircuitBroken {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        emitAndExit(makeAXCircuitBreakResult(
            snap: snap,
            message: "AX IPC 连续超时熔断，正文区状态探测中止",
            geminiRunning: true,
            convId: convId,
            inProgress: false,
            needsAttention: false,
            stepTimingsMs: [
                "ensure_sidebar_ms": ensureSidebarMs,
                "find_conv_ms": findConvMs,
                "stop_button_ms": stopCheckMs,
            ],
            lastPhase: gPhaseTracker.currentPhase,
            timeoutCount: gAXTotalCannotComplete
        ))
    }
    let inProgress = sidebarBusy || hasStop
    let tRestore0 = CFAbsoluteTimeGetCurrent()
    let scrollAfter = restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
    let restoreMs = round((CFAbsoluteTimeGetCurrent() - tRestore0) * 10000.0) / 10.0
    emitAndExit(JSONResult(
        ok: true,
        code: 0,
        message: needsAttention ? "会话需要注意(等待确认)" : (inProgress ? "会话进行中" : "会话已停止"),
        gemini_running: true,
        conv_id: convId,
        conv_found: true,
        conv_scan_skipped: false,
        in_progress: inProgress,
        needs_attention: needsAttention,
        sidebar_busy: sidebarBusy,
        has_stop_button: hasStop,
        sidebar_desc: item.desc,
        sidebar_scrolled: search.scrolled,
        sidebar_scroll_before: search.scrollBefore,
        sidebar_scroll_after: scrollAfter,
        tool_allowed: toolAllowed,
        step_timings_ms: [
            "ensure_sidebar_ms": ensureSidebarMs,
            "find_conv_ms": findConvMs,
            "stop_button_ms": stopCheckMs,
            "restore_scroll_ms": restoreMs,
        ]
    ))
}

if cmd == "continue-conv" {
    configureSystemWideAXTimeout(kAXTimeoutDefaultActionSec)
    var convId = ""
    var mountDir = ""
    var prompt = ""
    var targetModel = ""
    var slowDisplay = false
    var i = 1
    while i < args.count {
        if args[i] == "--conv-id", i + 1 < args.count {
            convId = args[i + 1]
            i += 2
        } else if args[i] == "--mount-dir", i + 1 < args.count {
            mountDir = args[i + 1]
            i += 2
        } else if args[i] == "--prompt", i + 1 < args.count {
            prompt = args[i + 1]
            i += 2
        } else if args[i] == "--model", i + 1 < args.count {
            targetModel = args[i + 1]
            i += 2
        } else if args[i] == "--slow-display" {
            slowDisplay = true
            i += 1
        } else {
            i += 1
        }
    }
    if convId.isEmpty || mountDir.isEmpty || prompt.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "continue-conv 需要 --conv-id、--mount-dir 与 --prompt 参数"))
    }
    let mountCanonical = canonicalPath(mountDir)
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "Gemini.app 未运行，无法续跑", conv_id: convId, continued: false, window_unavailable_reason: MainWindowUnavailableReason.appNotRunning.rawValue))
    }
    gCurrentTargetPID = app.processIdentifier
    let axApp = createGeminiAXApp(app.processIdentifier)
    switch acquireMainWindow(axApp, app: app, mode: .writeNoCreate, wakePolicy: .safeWake(profile: slowDisplay ? .slowDisplay : .standard)) {
    case .window:
        break
    case .failed(let failure):
        if gAXCircuitBroken {
            let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
            emitAndExit(makeAXCircuitBreakResult(
                snap: snap,
                message: "AX IPC 连续超时熔断，未能获取主窗口，无法续跑会话 \(convId)",
                mountDir: mountCanonical,
                convId: convId,
                continued: false,
                lastPhase: gPhaseTracker.currentPhase,
                timeoutCount: gAXTotalCannotComplete
            ))
        }
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏，无法续跑", context: failure),
            conv_id: convId,
            continued: false
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    }
    gPhaseTracker.setPhase("ensure_sidebar")
    guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        if gAXCircuitBroken {
            emitAndExit(makeAXCircuitBreakResult(
                snap: snap,
                message: "AX IPC 连续超时熔断，未能读取侧边栏，未能续跑会话 \(convId)",
                mountDir: mountCanonical,
                convId: convId,
                continued: false,
                lastPhase: gPhaseTracker.currentPhase,
                timeoutCount: gAXTotalCannotComplete
            ))
        }
        let failure = snapshotFailureContext(snap, didAttemptWake: false)
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏，无法续跑", context: failure),
            conv_id: convId,
            continued: false
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    }
    dismissStaleDialogs(axApp)

    gPhaseTracker.setPhase("scroll_find_conv")
    let search = findSidebarConversationWithScroll(axApp, convId: convId)
    if gAXCircuitBroken {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        emitAndExit(makeAXCircuitBreakResult(
            snap: snap,
            message: "AX IPC 连续超时熔断，侧边栏扫描中止，未能续跑会话 \(convId)",
            mountDir: mountCanonical,
            convId: convId,
            continued: false,
            lastPhase: gPhaseTracker.currentPhase,
            timeoutCount: gAXTotalCannotComplete
        ))
    }
    func finishContinue(_ res: JSONResult) -> Never {
        var out = res
        // 熔断后跳过滚动条位置还原，避免对卡死的 AX 通道再发写操作
        let scrollAfter: Double? = gAXCircuitBroken ? nil : restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
        out.sidebar_scrolled = search.scrolled
        out.sidebar_scroll_before = search.scrollBefore
        out.sidebar_scroll_after = scrollAfter
        emitAndExit(out)
    }

    guard let foundItem = search.item else {
        finishContinue(JSONResult(
            ok: false,
            code: 13,
            error: "防串话护栏拦截：侧边栏未找到本件租用的会话 \(convId)",
            mount_dir: mountCanonical,
            conv_id: convId,
            conv_found: false,
            continued: false
        ))
    }
    let btnNow = foundItem.element

    let descNow = axString(btnNow, kAXDescriptionAttribute)
    if gAXCircuitBroken {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        emitAndExit(makeAXCircuitBreakResult(
            snap: snap,
            message: "AX IPC 连续超时熔断，读取会话状态中止，未能续跑会话 \(convId)",
            mountDir: mountCanonical,
            convId: convId,
            continued: false,
            lastPhase: gPhaseTracker.currentPhase,
            timeoutCount: gAXTotalCannotComplete
        ))
    }
    if isSidebarItemNeedsAttention(descNow) {
        finishContinue(JSONResult(
            ok: true,
            code: 0,
            message: "侧边栏显示会话需要注意(等待确认)，跳过续跑",
            mount_dir: mountCanonical,
            conv_id: convId,
            conv_found: true,
            in_progress: false,
            needs_attention: true,
            sidebar_busy: false,
            sidebar_desc: descNow,
            continued: false
        ))
    }
    if isSidebarItemBusy(descNow) {
        finishContinue(JSONResult(
            ok: true,
            code: 0,
            message: "侧边栏显示会话仍在进行中，跳过续跑",
            mount_dir: mountCanonical,
            conv_id: convId,
            conv_found: true,
            in_progress: true,
            needs_attention: false,
            sidebar_busy: true,
            sidebar_desc: descNow,
            continued: false
        ))
    }

    let allConnected = readAuthorizedConnectedFolders()
    var pressFallbackSelected = false
    let pressErr = axPress(btnNow)
    if pressErr != .success {
        let alreadySelected: Bool
        if let wNow = getMainWindow(axApp) {
            alreadySelected = isSidebarConversationAlreadySelected(
                btnNow,
                convId: convId,
                window: wNow,
                mountCanonical: mountCanonical,
                allConnected: allConnected
            )
        } else {
            alreadySelected = false
        }
        if alreadySelected {
            pressFallbackSelected = true
        } else {
            finishContinue(JSONResult(
                ok: false,
                code: 14,
                error: "后台切换到会话 \(convId) 失败（AXError \(pressErr.rawValue)）",
                mount_dir: mountCanonical,
                conv_id: convId,
                conv_found: true,
                continued: false,
                press_fallback_selected: false
            ))
        }
    }

    let settled = waitUntil(timeoutSec: kConvSwitchTimeoutSec, intervalMs: 60) {
        guard let w2 = getMainWindow(axApp) else { return false }
        return findComposerTextArea(w2) != nil
    }
    guard settled else {
        finishContinue(JSONResult(
            ok: false,
            code: 14,
            error: "切换到会话 \(convId) 后等待输入框就绪超时",
            mount_dir: mountCanonical,
            conv_id: convId,
            conv_found: true,
            continued: false,
            press_fallback_selected: pressFallbackSelected
        ))
    }
    usleep(120_000) // 依据: 等待右侧正文与目录芯片完成渲染; 实测: 80-120ms 稳定

    guard let wCheck = getMainWindow(axApp) else {
        let failure = snapshotFailureContext(readScreenLockSleepSnapshot(targetPID: app.processIdentifier), didAttemptWake: false)
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("切换会话后主窗口句柄失效", context: failure),
            conv_id: convId,
            continued: false
        )
        applyLockDiag(to: &res, failure: failure)
        finishContinue(res)
    }

    // 切入本件会话后二次核对正文 stop_button，防止侧边栏文案滞后导致向仍在跑的会话发续跑
    let continueStopBtn = findStopButton(wCheck)
    if gAXCircuitBroken {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        emitAndExit(makeAXCircuitBreakResult(
            snap: snap,
            message: "AX IPC 连续超时熔断，正文区检查中止，未能续跑会话 \(convId)",
            mountDir: mountCanonical,
            convId: convId,
            continued: false,
            lastPhase: gPhaseTracker.currentPhase,
            timeoutCount: gAXTotalCannotComplete
        ))
    }
    if continueStopBtn != nil {
        finishContinue(JSONResult(
            ok: true,
            code: 0,
            message: "正文检测到 stop_button，会话仍在进行中，跳过续跑",
            mount_dir: mountCanonical,
            conv_id: convId,
            conv_found: true,
            in_progress: true,
            sidebar_busy: false,
            has_stop_button: true,
            sidebar_desc: descNow,
            continued: false,
            press_fallback_selected: pressFallbackSelected
        ))
    }

    if findBackupLimitContinueButton(wCheck) != nil {
        let skipped = dismissBackupLimitCardIfPresent(axApp, waitTimeoutSec: 0.0)
        if skipped {
            finishContinue(JSONResult(
                ok: true,
                code: 0,
                message: "切入本件会话发现备份上限提示并已后台点击继续，暂不消耗续跑次数",
                mount_dir: mountCanonical,
                backup_skipped: true,
                conv_id: convId,
                conv_found: true,
                in_progress: true,
                sidebar_busy: false,
                has_stop_button: false,
                sidebar_desc: descNow,
                continued: false,
                press_fallback_selected: pressFallbackSelected
            ))
        }
    }

    // 防串话护栏：核对目录芯片与正文均含本件 mount_dir 完整路径
    if !conversationMatchesMountDir(wCheck, mountCanonical: mountCanonical, allConnected: allConnected) ||
       !conversationBodyHasMountPath(wCheck, mountCanonical: mountCanonical) {
        finishContinue(JSONResult(
            ok: false,
            code: 13,
            error: "防串话护栏拦截：会话 \(convId) 正文未包含本件挂载路径 \(mountCanonical) 或目录标签不匹配，拒绝发送续跑提示",
            mount_dir: mountCanonical,
            conv_id: convId,
            conv_found: true,
            in_progress: false,
            continued: false,
            press_fallback_selected: pressFallbackSelected
        ))
    }

    if !isConversationIdleAndReady(wCheck) {
        finishContinue(JSONResult(
            ok: false,
            code: 14,
            error: "会话 \(convId) 当前输入框不可用，无法发送续跑提示",
            mount_dir: mountCanonical,
            conv_id: convId,
            conv_found: true,
            in_progress: false,
            continued: false,
            press_fallback_selected: pressFallbackSelected
        ))
    }

    var finalModel = readCurrentModelName(axApp) ?? ""
    var modelChanged = false
    if !targetModel.isEmpty {
        let mRes = selectModelIfNeeded(axApp, targetModel: targetModel)
        finalModel = mRes.currentModel
        modelChanged = mRes.changed
        if !mRes.ok {
            finishContinue(JSONResult(
                ok: false,
                code: 14,
                error: mRes.error ?? "在原会话切换模型失败",
                mount_dir: mountCanonical,
                conv_id: convId,
                conv_found: true,
                in_progress: false,
                continued: false,
                press_fallback_selected: pressFallbackSelected,
                model_tier: finalModel,
                model_readable: !finalModel.isEmpty,
                model_changed: false,
                available_models: mRes.availableModels.isEmpty ? nil : mRes.availableModels
            ))
        }
    }

    if gAXCircuitBroken {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        emitAndExit(makeAXCircuitBreakResult(
            snap: snap,
            message: "AX IPC 连续超时熔断，发送续跑前检查中止，未能续跑会话 \(convId)",
            mountDir: mountCanonical,
            convId: convId,
            continued: false,
            lastPhase: gPhaseTracker.currentPhase,
            timeoutCount: gAXTotalCannotComplete
        ))
    }

    let sent = inputAndSendPromptBackground(axApp, prompt: prompt)
    if !sent.ok {
        finishContinue(JSONResult(
            ok: false,
            code: 14,
            error: sent.error ?? "在原会话发送续跑提示失败",
            mount_dir: mountCanonical,
            backup_skipped: sent.backupSkipped,
            conv_id: convId,
            conv_found: true,
            in_progress: false,
            continued: false,
            press_fallback_selected: pressFallbackSelected,
            model_tier: finalModel,
            model_readable: !finalModel.isEmpty,
            model_changed: modelChanged
        ))
    }

    finishContinue(JSONResult(
        ok: true,
        code: 0,
        message: pressFallbackSelected ? "会话已处于选中态，已在原会话发送续跑提示" : "已在原会话发送续跑提示",
        mount_dir: mountCanonical,
        backup_skipped: sent.backupSkipped,
        conv_id: convId,
        conv_found: true,
        in_progress: false,
        sidebar_busy: false,
        has_stop_button: false,
        sidebar_desc: descNow,
        continued: true,
        press_fallback_selected: pressFallbackSelected,
        model_tier: finalModel,
        model_readable: !finalModel.isEmpty,
        model_changed: modelChanged
    ))
}

if cmd == "stop-conv" || cmd == "click-stop" {
    configureSystemWideAXTimeout(kAXTimeoutStopSec)
    var convId = ""
    var waitSec: Double = 10.0
    var i = 1
    while i < args.count {
        if args[i] == "--conv-id", i + 1 < args.count {
            convId = args[i + 1]
            i += 2
        } else if args[i] == "--wait-sec", i + 1 < args.count {
            if let v = Double(args[i + 1]), v > 0 {
                waitSec = v
            }
            i += 2
        } else {
            i += 1
        }
    }
    if convId.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "\(cmd) 需要 --conv-id 参数", stopped: false))
    }
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "Gemini.app 未运行，无法停止会话", conv_id: convId, stopped: false, window_unavailable_reason: MainWindowUnavailableReason.appNotRunning.rawValue))
    }
    gCurrentTargetPID = app.processIdentifier
    let axApp = createGeminiAXApp(app.processIdentifier)
    switch acquireMainWindow(axApp, app: app, mode: .writeNoCreate, wakePolicy: .safeWake(profile: .standard)) {
    case .window:
        break
    case .failed(let failure):
        if gAXCircuitBroken {
            let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
            emitAndExit(makeAXCircuitBreakResult(
                snap: snap,
                message: "AX IPC 连续超时熔断，未能获取主窗口，无法停止会话 \(convId)",
                convId: convId,
                inProgress: false,
                stopped: false,
                lastPhase: gPhaseTracker.currentPhase,
                timeoutCount: gAXTotalCannotComplete
            ))
        }
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏，无法停止会话", context: failure),
            conv_id: convId,
            stopped: false
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    }
    gPhaseTracker.setPhase("ensure_sidebar")
    guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        if gAXCircuitBroken {
            emitAndExit(makeAXCircuitBreakResult(
                snap: snap,
                message: "AX IPC 连续超时熔断，未能读取侧边栏，未能停止会话 \(convId)",
                convId: convId,
                inProgress: false,
                stopped: false,
                lastPhase: gPhaseTracker.currentPhase,
                timeoutCount: gAXTotalCannotComplete
            ))
        }
        let failure = snapshotFailureContext(snap, didAttemptWake: false)
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏，无法停止会话", context: failure),
            conv_id: convId,
            stopped: false
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    }
    gPhaseTracker.setPhase("scroll_find_conv")
    let search = findSidebarConversationWithScroll(axApp, convId: convId)
    if gAXCircuitBroken {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        emitAndExit(makeAXCircuitBreakResult(
            snap: snap,
            message: "AX IPC 连续超时熔断，侧边栏扫描中止，未能停止会话 \(convId)",
            convId: convId,
            inProgress: false,
            stopped: false,
            lastPhase: gPhaseTracker.currentPhase,
            timeoutCount: gAXTotalCannotComplete
        ))
    }
    func finishStop(_ res: JSONResult) -> Never {
        var out = res
        // 熔断后跳过滚动条位置还原，避免对卡死的 AX 通道再发写操作
        let scrollAfter: Double? = gAXCircuitBroken ? nil : restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
        out.sidebar_scrolled = search.scrolled
        out.sidebar_scroll_before = search.scrollBefore
        out.sidebar_scroll_after = scrollAfter
        emitAndExit(out)
    }
    guard let foundItem = search.item else {
        finishStop(JSONResult(
            ok: false,
            code: 13,
            error: "侧边栏未找到会话 \(convId)，无法停止",
            conv_id: convId,
            conv_found: false,
            in_progress: false,
            stopped: false
        ))
    }
    let btnNow = foundItem.element
    let sel0 = isElementOrRowSelected(btnNow)
    if !(sel0.btnSelected || sel0.btnValueSelected || sel0.parentRowSelected) {
        axPress(btnNow)
        let selected = waitUntil(timeoutSec: kConvSwitchTimeoutSec) {
            guard let mw = getMainWindow(axApp),
                  let current = listSidebarConversations(mw).first(where: { $0.id == convId }) else { return false }
            let state = isElementOrRowSelected(current.element)
            return state.btnSelected || state.btnValueSelected || state.parentRowSelected
        }
        guard selected else {
            finishStop(JSONResult(ok: false, code: 14, error: "未确认已切到目标会话", conv_id: convId, stopped: false))
        }
    }
    guard let mw = getMainWindow(axApp) else {
        let failure = snapshotFailureContext(readScreenLockSleepSnapshot(targetPID: app.processIdentifier), didAttemptWake: false)
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("切换会话后主窗口句柄失效", context: failure),
            conv_id: convId,
            conv_found: true,
            stopped: false
        )
        applyLockDiag(to: &res, failure: failure)
        finishStop(res)
    }
    let stopBtn = findStopButton(mw)
    let descBefore = axString(btnNow, kAXDescriptionAttribute)
    if gAXCircuitBroken {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        emitAndExit(makeAXCircuitBreakResult(
            snap: snap,
            message: "AX IPC 连续超时熔断，正文区停止按钮探测中止，未能停止会话 \(convId)",
            convId: convId,
            inProgress: false,
            stopped: false,
            lastPhase: gPhaseTracker.currentPhase,
            timeoutCount: gAXTotalCannotComplete
        ))
    }
    if stopBtn == nil && !isSidebarItemBusy(descBefore) {
        finishStop(JSONResult(
            ok: true,
            code: 0,
            message: "会话已处于停止状态",
            conv_id: convId,
            conv_found: true,
            in_progress: false,
            sidebar_busy: false,
            has_stop_button: false,
            sidebar_desc: descBefore,
            stopped: true
        ))
    }
    if let sbtn = stopBtn {
        let perr = axPress(sbtn)
        if perr != .success {
            finishStop(JSONResult(
                ok: false,
                code: 14,
                error: "点击 stop_button 失败（AXError \(perr.rawValue)）",
                conv_id: convId,
                conv_found: true,
                in_progress: true,
                has_stop_button: true,
                stopped: false
            ))
        }
    }
    // 依据: 每 200ms 轮询一次 stop_button 与侧边栏忙态，确认会话真正停下。
    let stoppedOk = waitUntil(timeoutSec: waitSec, intervalMs: 200) {
        guard let wNow = getMainWindow(axApp) else { return false }
        let hasStopNow = findStopButton(wNow) != nil
        let descNow = axString(btnNow, kAXDescriptionAttribute)
        return !hasStopNow && !isSidebarItemBusy(descNow)
    }
    let descAfter = axString(btnNow, kAXDescriptionAttribute)
    if gAXCircuitBroken {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        emitAndExit(makeAXCircuitBreakResult(
            snap: snap,
            message: "AX IPC 连续超时熔断，停止确认中止，未能确认会话 \(convId) 已停止",
            convId: convId,
            inProgress: false,
            stopped: false,
            lastPhase: gPhaseTracker.currentPhase,
            timeoutCount: gAXTotalCannotComplete
        ))
    }
    if stoppedOk {
        finishStop(JSONResult(
            ok: true,
            code: 0,
            message: "已点击停止并确认会话停下",
            conv_id: convId,
            conv_found: true,
            in_progress: false,
            sidebar_busy: false,
            has_stop_button: false,
            sidebar_desc: descAfter,
            stopped: true
        ))
    }
    finishStop(JSONResult(
        ok: false,
        code: 14,
        error: "点击停止后等待 \(String(format: "%.1f", waitSec))s 超时，会话仍在运行",
        conv_id: convId,
        conv_found: true,
        in_progress: true,
        sidebar_busy: isSidebarItemBusy(descAfter),
        has_stop_button: true,
        sidebar_desc: descAfter,
        stopped: false
    ))
}

if cmd == "rename-conv" {
    configureSystemWideAXTimeout(kAXTimeoutRenameSec)
    var convId = ""
    var newTitle = ""
    var i = 1
    while i < args.count {
        if args[i] == "--conv-id", i + 1 < args.count {
            convId = args[i + 1]
            i += 2
        } else if args[i] == "--title", i + 1 < args.count {
            newTitle = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }
    newTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    if convId.isEmpty || newTitle.isEmpty {
        emitAndExit(JSONResult(ok: false, code: 2, error: "rename-conv 需要 --conv-id 与 --title 参数", renamed: false))
    }
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "Gemini.app 未运行，无法重命名会话", conv_id: convId, renamed: false, window_unavailable_reason: MainWindowUnavailableReason.appNotRunning.rawValue))
    }
    gCurrentTargetPID = app.processIdentifier
    let axApp = createGeminiAXApp(app.processIdentifier)
    // 严格先过统一门控（真锁密优先返 11，绝不被隐藏态掩盖），通过后再判隐藏/最小化并返回空闲码 20
    let gateOutcome = acquireMainWindow(axApp, app: app, mode: .writeNoCreate, wakePolicy: .safeWake(profile: .standard))
    let isMin: Bool = {
        if case .window(let win) = gateOutcome {
            return axBool(win, kAXMinimizedAttribute) == true
        }
        return false
    }()
    switch evaluateRenameGate(gateOutcome: gateOutcome, isHidden: app.isHidden, isMinimized: isMin) {
    case .proceed:
        break
    case .unavailable(let failure):
        if gAXCircuitBroken {
            let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
            emitAndExit(makeAXCircuitBreakResult(
                snap: snap,
                message: "AX IPC 连续超时熔断，未能获取主窗口，无法重命名会话 \(convId)",
                convId: convId,
                renamed: false,
                lastPhase: gPhaseTracker.currentPhase,
                timeoutCount: gAXTotalCannotComplete
            ))
        }
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏，无法重命名会话", context: failure),
            conv_id: convId,
            renamed: false
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    case .skipped(let code, let reason):
        emitAndExit(JSONResult(
            ok: false,
            code: code,
            error: "Gemini.app 当前处于最小化或隐藏状态，跳过重命名以避免 macOS 滞后弹出 AXSheet（保持普通后台窗口即可正常静默重命名）",
            conv_id: convId,
            renamed: false,
            skipped_reason: reason
        ))
    }
    gPhaseTracker.setPhase("ensure_sidebar")
    guard ensureSidebarVisible(axApp), getMainWindow(axApp) != nil else {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        if gAXCircuitBroken {
            emitAndExit(makeAXCircuitBreakResult(
                snap: snap,
                message: "AX IPC 连续超时熔断，未能读取侧边栏，未能重命名会话 \(convId)",
                convId: convId,
                renamed: false,
                lastPhase: gPhaseTracker.currentPhase,
                timeoutCount: gAXTotalCannotComplete
            ))
        }
        let failure = snapshotFailureContext(snap, didAttemptWake: false)
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口或侧边栏，无法重命名会话", context: failure),
            conv_id: convId,
            renamed: false
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    }
    dismissStaleDialogs(axApp)
    gPhaseTracker.setPhase("scroll_find_conv")
    let search = findSidebarConversationWithScroll(axApp, convId: convId)
    if gAXCircuitBroken {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        emitAndExit(makeAXCircuitBreakResult(
            snap: snap,
            message: "AX IPC 连续超时熔断，侧边栏扫描中止，未能重命名会话 \(convId)",
            convId: convId,
            renamed: false,
            lastPhase: gPhaseTracker.currentPhase,
            timeoutCount: gAXTotalCannotComplete
        ))
    }
    func finishRename(_ res: JSONResult) -> Never {
        var out = res
        // 熔断后跳过滚动条位置还原，避免对卡死的 AX 通道再发写操作
        let scrollAfter: Double? = gAXCircuitBroken ? nil : restoreSidebarScrollPosition(axApp, scrollBefore: search.scrollBefore, didScroll: search.scrolled)
        out.sidebar_scrolled = search.scrolled
        out.sidebar_scroll_before = search.scrollBefore
        out.sidebar_scroll_after = scrollAfter
        emitAndExit(out)
    }
    guard let foundItem = search.item else {
        finishRename(JSONResult(
            ok: false,
            code: 13,
            error: "侧边栏未找到会话 \(convId)，无法重命名",
            conv_id: convId,
            conv_found: false,
            renamed: false
        ))
    }
    let btnNow = foundItem.element

    func findRenameMenuItem(_ menu: AXUIElement) -> AXUIElement? {
        var items: [AXUIElement] = []
        axFindAll(menu, maxDepth: kRenameMenuItemDepth, pred: { axString($0, kAXRoleAttribute) == "AXMenuItem" }, out: &items)
        for it in items {
            let t = axString(it, kAXTitleAttribute)
            let d = axString(it, kAXDescriptionAttribute)
            if isRenameMenuItem(title: t, desc: d) {
                return it
            }
        }
        return nil
    }

    func findOpenContextMenu() -> AXUIElement? {
        // 实测(v1.153): Gemini 侧栏每个会话 AXCell 内自带与按钮同级的 AXMenu（id=sidebar.conversation.<cid>），
        // 优先在 btnNow 同级/父节点内按 convId 精确匹配，避免误命中其他会话的隐藏 AXMenu。
        if let parent = axParent(btnNow) {
            for child in axChildren(parent) {
                if axString(child, kAXRoleAttribute) == "AXMenu" {
                    let mid = axString(child, "AXIdentifier")
                    let hasRename = findRenameMenuItem(child) != nil
                    let fw = Double(axFrame(child)?.size.width ?? 0)
                    if isMatchingConversationContextMenu(
                        menuId: mid,
                        hasRenameItem: hasRename,
                        frameWidth: fw,
                        targetConvId: convId,
                        inTargetCell: true
                    ) {
                        return child
                    }
                }
            }
        }
        if let mw = getMainWindow(axApp) {
            var menus: [AXUIElement] = []
            axFindAll(mw, maxDepth: kRenameMenuScanDepth, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }, out: &menus)
            for m in menus {
                let mid = axString(m, "AXIdentifier")
                let hasRename = findRenameMenuItem(m) != nil
                let fw = Double(axFrame(m)?.size.width ?? 0)
                if isMatchingConversationContextMenu(
                    menuId: mid,
                    hasRenameItem: hasRename,
                    frameWidth: fw,
                    targetConvId: convId,
                    inTargetCell: false
                ) {
                    return m
                }
            }
        }
        for child in axChildren(axApp) {
            if axString(child, kAXRoleAttribute) == "AXMenu" {
                let mid = axString(child, "AXIdentifier")
                let hasRename = findRenameMenuItem(child) != nil
                let fw = Double(axFrame(child)?.size.width ?? 0)
                if isMatchingConversationContextMenu(
                    menuId: mid,
                    hasRenameItem: hasRename,
                    frameWidth: fw,
                    targetConvId: convId,
                    inTargetCell: false
                ) {
                    return child
                }
            }
            var subMenus: [AXUIElement] = []
            axFindAll(child, maxDepth: kRenameMenuItemDepth, pred: { axString($0, kAXRoleAttribute) == "AXMenu" }, out: &subMenus)
            for m in subMenus {
                let mid = axString(m, "AXIdentifier")
                let hasRename = findRenameMenuItem(m) != nil
                let fw = Double(axFrame(m)?.size.width ?? 0)
                if isMatchingConversationContextMenu(
                    menuId: mid,
                    hasRenameItem: hasRename,
                    frameWidth: fw,
                    targetConvId: convId,
                    inTargetCell: false
                ) {
                    return m
                }
            }
        }
        return nil
    }

    func findSidebarMoreButton(_ convBtn: AXUIElement) -> AXUIElement? {
        var cur: AXUIElement? = convBtn
        for _ in 0..<kRenameParentMaxHops {
            guard let parent = cur.flatMap({ axParent($0) }) else { break }
            let role = axString(parent, kAXRoleAttribute)
            if role == "AXOutline" || role == "AXScrollArea" { break }
            var candidates: [AXUIElement] = []
            axFindAll(parent, maxDepth: kRenameParentMaxHops, pred: { el in
                if CFEqual(el, convBtn) { return false }
                let r = axString(el, kAXRoleAttribute)
                if r == "AXMenuButton" { return true }
                guard r == "AXButton" else { return false }
                let id = axString(el, "AXIdentifier").lowercased()
                let desc = axString(el, kAXDescriptionAttribute).lowercased()
                let title = axString(el, kAXTitleAttribute).lowercased()
                let help = axString(el, kAXHelpAttribute).lowercased()
                let all = "\(id) \(desc) \(title) \(help)"
                return all.contains("more") || all.contains("menu") || all.contains("options") ||
                       all.contains("ellipsis") || all.contains("更多") || all.contains("选项") || all.contains("菜单")
            }, out: &candidates)
            if let first = candidates.first {
                return first
            }
            cur = parent
        }
        return nil
    }

    var openedMenu: AXUIElement? = nil
    if let moreBtn = findSidebarMoreButton(btnNow) {
        _ = axPress(moreBtn)
        _ = waitUntil(timeoutSec: kRenameMenuAppearTimeoutSec, intervalMs: kRenamePollIntervalMs) {
            openedMenu = findOpenContextMenu()
            return openedMenu != nil
        }
    }
    if openedMenu == nil {
        // 实测(v1.153): 对侧栏按钮调用 AXShowMenu 可能返回 -25204，但同级 AXMenu 仍可被定位与点击。
        _ = AXUIElementPerformAction(btnNow, kAXShowMenuAction as CFString)
        _ = waitUntil(timeoutSec: kRenameMenuAppearTimeoutSec, intervalMs: kRenamePollIntervalMs) {
            openedMenu = findOpenContextMenu()
            return openedMenu != nil
        }
    }
    if openedMenu == nil, let parent = axParent(btnNow) {
        _ = AXUIElementPerformAction(parent, kAXShowMenuAction as CFString)
        _ = waitUntil(timeoutSec: kRenameMenuAppearTimeoutSec, intervalMs: kRenamePollIntervalMs) {
            openedMenu = findOpenContextMenu()
            return openedMenu != nil
        }
    }

    guard let menu = openedMenu else {
        finishRename(JSONResult(
            ok: false,
            code: 14,
            error: "未能打开侧边栏会话菜单（未找到更多菜单按钮且 AXShowMenu 未弹出菜单）",
            conv_id: convId,
            conv_found: true,
            renamed: false
        ))
    }
    guard let renameItem = findRenameMenuItem(menu) else {
        _ = axCancel(menu)
        finishRename(JSONResult(
            ok: false,
            code: 14,
            error: "侧边栏会话菜单未找到「重命名/Rename」菜单项，已取消不盲点",
            conv_id: convId,
            conv_found: true,
            renamed: false
        ))
    }

    let pressRenameErr = axPress(renameItem)
    if pressRenameErr != .success {
        _ = axCancel(menu)
        finishRename(JSONResult(
            ok: false,
            code: 14,
            error: "点击重命名菜单项失败（AXError \(pressRenameErr.rawValue)）",
            conv_id: convId,
            conv_found: true,
            renamed: false
        ))
    }

    func findRenameSheetOrDialog() -> AXUIElement? {
        if let mw = getMainWindow(axApp),
           let sheet = axFind(mw, maxDepth: kRenameMenuScanDepth, pred: {
               let r = axString($0, kAXRoleAttribute)
               return r == "AXSheet" || r == "AXDialog" || r == "AXPopover"
           }) {
            return sheet
        }
        for win in (axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] ?? []) {
            let sub = axString(win, kAXSubroleAttribute)
            let role = axString(win, kAXRoleAttribute)
            if sub == "AXDialog" || sub == "AXSystemDialog" || role == "AXSheet" || role == "AXDialog" {
                return win
            }
        }
        return nil
    }

    func dismissRenameDialogIfPresent() {
        guard let sheet = findRenameSheetOrDialog() else { return }
        if let cancelBtn = axFind(sheet, maxDepth: kRenameMenuScanDepth, pred: {
            guard axString($0, kAXRoleAttribute) == "AXButton" else { return false }
            let id = axString($0, "AXIdentifier").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let t = axString($0, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let d = axString($0, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if id == "tab_stop_取消" || id == "tab_stop_cancel" { return true }
            return t == "取消" || t == "cancel" || d == "取消" || d == "cancel"
        }) {
            _ = axPress(cancelBtn)
            return
        }
        _ = axCancel(sheet)
    }

    var renameContainer: AXUIElement? = nil
    var renameField: AXUIElement? = nil
    _ = waitUntil(timeoutSec: kRenameFieldAppearTimeoutSec, intervalMs: kRenamePollIntervalMs) {
        if let sheet = findRenameSheetOrDialog(),
           let tf = axFind(sheet, maxDepth: kRenameMenuScanDepth, pred: {
               let r = axString($0, kAXRoleAttribute)
               return r == "AXTextField" || r == "AXTextArea"
           }) {
            renameContainer = sheet
            renameField = tf
            return true
        }
        if let mw = getMainWindow(axApp),
           let area = findSidebarScrollArea(mw),
           let tf = axFind(area, maxDepth: kRenameMenuScanDepth, pred: {
               axString($0, kAXRoleAttribute) == "AXTextField"
           }) {
            renameContainer = area
            renameField = tf
            return true
        }
        return false
    }

    guard let tf = renameField else {
        dismissRenameDialogIfPresent()
        finishRename(JSONResult(
            ok: false,
            code: 14,
            error: "点击重命名后未找到标题输入框(AXTextField)，已自动尝试关闭残留弹窗",
            conv_id: convId,
            conv_found: true,
            renamed: false
        ))
    }

    let setErr = AXUIElementSetAttributeValue(tf, kAXValueAttribute as CFString, newTitle as CFTypeRef)
    if setErr != .success {
        dismissRenameDialogIfPresent()
        finishRename(JSONResult(
            ok: false,
            code: 14,
            error: "写入重命名标题失败（AXError \(setErr.rawValue)）",
            conv_id: convId,
            conv_found: true,
            renamed: false
        ))
    }
    usleep(120_000) // 依据: 等待 SwiftUI AXTextField 绑定同步后再点击确认按钮

    var confirmed = false
    if let container = renameContainer,
       let confirmBtn = axFind(container, maxDepth: kRenameMenuScanDepth, pred: {
           guard axString($0, kAXRoleAttribute) == "AXButton" else { return false }
           return isRenameConfirmButton(
               id: axString($0, "AXIdentifier"),
               title: axString($0, kAXTitleAttribute),
               desc: axString($0, kAXDescriptionAttribute),
               enabled: axBool($0, kAXEnabledAttribute)
           )
       }) {
        if axPress(confirmBtn) == .success {
            confirmed = true
        }
    }
    if !confirmed {
        if AXUIElementPerformAction(tf, kAXConfirmAction as CFString) == .success {
            confirmed = true
        }
    }
    guard confirmed else {
        dismissRenameDialogIfPresent()
        finishRename(JSONResult(
            ok: false,
            code: 14,
            error: "未能确认提交重命名标题（未找到确认按钮且 AXConfirm 失败）",
            conv_id: convId,
            conv_found: true,
            renamed: false
        ))
    }

    _ = waitUntil(timeoutSec: kRenameConfirmWaitSec, intervalMs: kRenamePollIntervalMs) {
        guard let mw = getMainWindow(axApp) else { return false }
        if let current = listSidebarConversations(mw).first(where: { $0.id == convId }) {
            if current.desc.contains(newTitle) || axString(current.element, kAXTitleAttribute).contains(newTitle) {
                return true
            }
        }
        let stillSheet = axFind(mw, maxDepth: kRenameMenuItemDepth, pred: { axString($0, kAXRoleAttribute) == "AXSheet" }) != nil
        return !stillSheet
    }

    let descAfter: String
    if let mw = getMainWindow(axApp), let current = listSidebarConversations(mw).first(where: { $0.id == convId }) {
        descAfter = current.desc
    } else {
        descAfter = axString(btnNow, kAXDescriptionAttribute)
    }
    if gAXCircuitBroken {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        emitAndExit(makeAXCircuitBreakResult(
            snap: snap,
            message: "AX IPC 连续超时熔断，重命名确认中止，未能确认会话 \(convId) 重命名结果",
            convId: convId,
            renamed: false,
            lastPhase: gPhaseTracker.currentPhase,
            timeoutCount: gAXTotalCannotComplete
        ))
    }
    finishRename(JSONResult(
        ok: true,
        code: 0,
        message: "已重命名会话",
        conv_id: convId,
        conv_found: true,
        sidebar_desc: descAfter,
        renamed: true,
        conv_title: newTitle
    ))
}

if cmd == "read-model" {
    configureSystemWideAXTimeout(kAXTimeoutReadOnlySec)
    guard let app = getGeminiApp() else {
        emitAndExit(JSONResult(ok: false, code: 11, error: "Gemini.app 未运行，无法读取模型档位", model_readable: false, window_unavailable_reason: MainWindowUnavailableReason.appNotRunning.rawValue))
    }
    gCurrentTargetPID = app.processIdentifier
    let axApp = createGeminiAXApp(app.processIdentifier)
    if case .failed(let failure) = acquireMainWindow(axApp, app: app, mode: .readOnly, wakePolicy: .safeWake(profile: .standard)) {
        if gAXCircuitBroken {
            let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
            var cb = makeAXCircuitBreakResult(snap: snap, message: "AX IPC 连续超时熔断，未能获取主窗口", geminiRunning: true, lastPhase: gPhaseTracker.currentPhase, timeoutCount: gAXTotalCannotComplete)
            cb.model_readable = false
            emitAndExit(cb)
        }
        var res = JSONResult(
            ok: false,
            code: 11,
            error: mainWindowUnavailableError("未能读取 Gemini 主窗口，无法读取模型档位", context: failure),
            model_readable: false
        )
        applyLockDiag(to: &res, failure: failure)
        emitAndExit(res)
    }
    let modelNameNow = readCurrentModelName(axApp)
    if gAXCircuitBroken {
        let snap = readScreenLockSleepSnapshot(targetPID: app.processIdentifier)
        var cb = makeAXCircuitBreakResult(snap: snap, message: "AX IPC 连续超时熔断，未能读取模型档位", geminiRunning: true, lastPhase: gPhaseTracker.currentPhase, timeoutCount: gAXTotalCannotComplete)
        cb.model_readable = false
        emitAndExit(cb)
    }
    if let name = modelNameNow {
        emitAndExit(JSONResult(ok: true, code: 0, message: "读取到模型档位控件", model_tier: name, model_readable: true))
    }
    emitAndExit(JSONResult(ok: true, code: 0, message: "AX 树未暴露模型/思考档位控件，读不到", model_readable: false))
}

emitAndExit(JSONResult(ok: false, code: 2, error: "未知子命令：\(cmd)"))

import SwiftUI
import AppKit
import Darwin
import UniformTypeIdentifiers

// MARK: - 模型

enum RowState { case pending, ok, warn, fail, skip }

enum ClaudeDesktopStatus: Equatable {
    static let fieldPrefix = "claude_desktop="
    case checking, unavailable, stopped
    case running(background: Int), backgroundOnly(Int)

    var onlyBackground: Bool {
        if case .backgroundOnly = self { return true }
        return false
    }

    init(fields: [Substring]) {
        guard fields.count == 1 else { self = .unavailable; return }
        let counts = fields[0].dropFirst(Self.fieldPrefix.count)
            .split(separator: ",", omittingEmptySubsequences: false)
        guard counts.count == 2, let main = Int(counts[0]), let background = Int(counts[1]),
              main >= 0, background >= 0 else { self = .unavailable; return }
        if main > 0 { self = .running(background: background) }
        else if background > 0 { self = .backgroundOnly(background) }
        else { self = .stopped }
    }
}

struct CheckRow: Identifiable {
    let id = UUID()
    let name: String
    let icon: String
    var state: RowState = .pending
    var detail: String = ""
}

struct IPChange: Decodable {
    static let rowName = "IP 与上次一致"
    static let outputPrefix = "#IP变化="

    struct Field: Decodable, Identifiable {
        enum Key: String, Decodable {
            case ip, prefix, location, asn, org, type

            var title: String {
                switch self {
                case .ip: return "IP 地址"
                case .prefix: return "网段"
                case .location: return "归属地"
                case .asn: return "ASN"
                case .org: return "运营组织"
                case .type: return "网络类型"
                }
            }

            var monospaced: Bool { self == .ip || self == .prefix || self == .asn }
        }

        enum Status: String, Decodable {
            case same, changed, unknown

            var title: String {
                switch self {
                case .same: return "相同"
                case .changed: return "变化"
                case .unknown: return "未确认"
                }
            }
        }

        let key: Key
        let before: String?
        let after: String?
        let status: Status
        var id: Key { key }
    }

    struct Advice: Decodable {
        enum Level: String, Decodable {
            case ok, low, medium, high

            var color: Color {
                switch self {
                case .ok: return ClaudeTheme.success
                case .low, .medium: return ClaudeTheme.warning
                case .high: return ClaudeTheme.error
                }
            }

            var symbol: String {
                switch self {
                case .ok: return "checkmark.shield.fill"
                case .low: return "clock.badge.exclamationmark"
                case .medium: return "hourglass"
                case .high: return "exclamationmark.octagon.fill"
                }
            }
        }

        let level: Level
        let title: String
        let detail: String
    }

    let changedAt: String
    let timestamp: Int?
    let summary: String
    let fields: [Field]
    let distance: String?
    let advice: Advice?

    var historyID: String {
        "\(timestamp ?? 0)-\(changedAt)-\(fields.first?.before ?? "")-\(fields.first?.after ?? "")"
    }

    var beforeIP: String { fields.first?.before ?? "—" }
    var afterIP: String { fields.first?.after ?? "—" }

    var hasValidFields: Bool {
        let keys = fields.map(\.key)
        guard keys == [.ip, .location] || keys == [.ip, .prefix, .location, .asn, .org, .type],
              let address = fields.first, address.status == .changed,
              let before = address.before, let after = address.after else { return false }
        return !before.isEmpty && !after.isEmpty && before != after
    }
}

struct IPHistoryResponse: Decodable {
    let schema: Int
    let retentionDays: Int
    let totalChanges: Int
    let events: [IPChange]
}

enum Phase { case checking, ready, failed, switching, done, fixing }

enum StatusBadgeKind: Equatable { case checking, safe, warning, skipped, failed, switching, fixing, done }

enum NoticePage: String, Identifiable {
    case officialRelease, security
    var id: String { rawValue }
}

enum OfficialReleaseReminder {
    static let seenKey = "officialReleaseReminderSeen.v1"

    static func shouldShow(in defaults: UserDefaults) -> Bool {
        !defaults.bool(forKey: seenKey)
    }

    static func markSeen(in defaults: UserDefaults) {
        defaults.set(true, forKey: seenKey)
    }
}

// MARK: - 空闲自动退出（Claude 桌面版）

enum IdleAutoQuitOption: Int, CaseIterable, Identifiable {
    case off = 0
    case minutes5 = 5
    case minutes10 = 10
    case minutes30 = 30

    var id: Int { rawValue }
    var isEnabled: Bool { self != .off }
    var timeoutSeconds: TimeInterval { TimeInterval(rawValue * 60) }

    var label: String {
        switch self {
        case .off: return "关闭"
        case .minutes5: return "5 分钟"
        case .minutes10: return "10 分钟"
        case .minutes30: return "30 分钟"
        }
    }
}

enum IdleAutoQuitSettings {
    static let minutesKey = "idleAutoQuitMinutes.v1"

    static func load(from defaults: UserDefaults) -> IdleAutoQuitOption {
        let raw = defaults.integer(forKey: minutesKey)
        return IdleAutoQuitOption(rawValue: raw) ?? .off
    }

    static func save(_ option: IdleAutoQuitOption, to defaults: UserDefaults) {
        defaults.set(option.rawValue, forKey: minutesKey)
    }
}

struct ClaudeProcessUsage: Equatable {
    /// 进程累计 CPU 时间（纳秒，user + system）
    let cpuTimeNs: UInt64
    /// 进程累计磁盘写入字节数
    let diskWriteBytes: UInt64
    /// 是否属于 Claude.app 外部衍生的工作子进程（非 Electron 本体与内置 Helper）
    let isExternalChild: Bool
}

struct ClaudeActivitySnapshot: Equatable {
    /// Claude 桌面版主进程 PID；nil 表示未运行
    let mainPID: pid_t?
    /// Claude 桌面版是否为当前前台应用
    let isFrontmost: Bool
    /// 距离上次系统键鼠交互（按键、鼠标点击、滚轮，不含纯鼠标移动）的最小秒数
    let secondsSinceLastHIDInput: TimeInterval?
    /// Claude 桌面版进程树各 PID 的资源占用快照
    let processTree: [pid_t: ClaudeProcessUsage]

    var isRunning: Bool { mainPID != nil }

    static let notRunning = ClaudeActivitySnapshot(
        mainPID: nil, isFrontmost: false, secondsSinceLastHIDInput: nil, processTree: [:]
    )
}

enum IdleAutoQuitState: Equatable {
    case disabled
    case waitingForClaude
    case activeSession
    case countingDown(remainingSeconds: Int)
    case quitting
    case deferred
    case quitTimedOut
}

protocol ClaudeActivityProbing: AnyObject {
    /// 启动 Claude 启停、窗口激活与系统唤醒监听（幂等）
    func startLifecycleMonitors(
        onInteraction: @escaping () -> Void,
        onClaudeLaunched: @escaping () -> Void,
        onClaudeTerminated: @escaping () -> Void,
        onSystemWake: @escaping () -> Void
    )
    /// 按需启停全局鼠标点击/滚轮监听（仅在 Claude 桌面版运行期间挂载，无需辅助功能权限）
    func setPointerMonitorActive(_ active: Bool)
    /// 卸载全部系统监听器
    func stopAllMonitors()
    /// 异步采样 Claude 桌面版运行态、前台态、键鼠空闲秒数及进程树资源
    func sample(completion: @escaping (ClaudeActivitySnapshot) -> Void)
    /// 向当前运行中的 Claude 桌面版发起温和退出（绝不强杀，不触碰 Claude Code CLI）
    func requestGracefulQuit() -> Bool
}

final class SystemClaudeActivityProbe: ClaudeActivityProbing {
    static let claudeBundleID = "com.anthropic.claudefordesktop"
    static let claudeExecutablePath = "/Applications/Claude.app/Contents/MacOS/Claude"

    private let sampleQueue = DispatchQueue(label: "claude-switcher.idle-monitor", qos: .utility)
    private var workspaceObservers: [NSObjectProtocol] = []
    private var pointerMonitor: Any?
    private var onInteractionCallback: (() -> Void)?

    private static let timebaseInfo: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    deinit {
        stopAllMonitors()
    }

    static func isClaudeDesktop(_ app: NSRunningApplication) -> Bool {
        if app.bundleIdentifier == claudeBundleID {
            return true
        }
        return app.executableURL?.path == claudeExecutablePath
    }

    static func runningClaudeDesktopApps() -> [NSRunningApplication] {
        var seen = Set<pid_t>()
        var result: [NSRunningApplication] = []
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: claudeBundleID) {
            if !app.isTerminated, seen.insert(app.processIdentifier).inserted {
                result.append(app)
            }
        }
        for app in NSWorkspace.shared.runningApplications {
            if !app.isTerminated, isClaudeDesktop(app), seen.insert(app.processIdentifier).inserted {
                result.append(app)
            }
        }
        return result
    }

    func startLifecycleMonitors(
        onInteraction: @escaping () -> Void,
        onClaudeLaunched: @escaping () -> Void,
        onClaudeTerminated: @escaping () -> Void,
        onSystemWake: @escaping () -> Void
    ) {
        onInteractionCallback = onInteraction
        guard workspaceObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter

        let activateObserver = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  Self.isClaudeDesktop(app) else { return }
            onInteraction()
        }

        let launchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  Self.isClaudeDesktop(app) else { return }
            onClaudeLaunched()
        }

        let terminateObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  Self.isClaudeDesktop(app) else { return }
            onClaudeTerminated()
        }

        let wakeObserver = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            onSystemWake()
        }

        workspaceObservers = [activateObserver, launchObserver, terminateObserver, wakeObserver]
    }

    func setPointerMonitorActive(_ active: Bool) {
        if !active {
            if let monitor = pointerMonitor {
                NSEvent.removeMonitor(monitor)
                pointerMonitor = nil
            }
            return
        }
        guard pointerMonitor == nil else { return }
        // 仅监听鼠标点击与滚轮，无需辅助功能/输入监控权限，避免 ad-hoc 重签名反复弹窗。
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        pointerMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            guard let self = self else { return }
            if self.isPointerEventTargetingClaude() {
                self.onInteractionCallback?()
            }
        }
    }

    func stopAllMonitors() {
        setPointerMonitorActive(false)
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        onInteractionCallback = nil
    }

    func sample(completion: @escaping (ClaudeActivitySnapshot) -> Void) {
        let apps = Self.runningClaudeDesktopApps()
        guard let primary = apps.first else {
            completion(.notRunning)
            return
        }
        let mainPID = primary.processIdentifier
        let rootPIDs = apps.map(\.processIdentifier)
        let bundlePrefix = Self.appBundlePrefix(for: primary)
        let isFrontmost = NSWorkspace.shared.frontmostApplication.map(Self.isClaudeDesktop) ?? false
        let hidIdle = isFrontmost ? Self.secondsSinceLastHIDInput() : nil

        sampleQueue.async {
            let tree = Self.sampleProcessTree(rootPIDs: rootPIDs, appBundlePrefix: bundlePrefix)
            let snapshot = ClaudeActivitySnapshot(
                mainPID: mainPID,
                isFrontmost: isFrontmost,
                secondsSinceLastHIDInput: hidIdle,
                processTree: tree
            )
            DispatchQueue.main.async {
                completion(snapshot)
            }
        }
    }

    func requestGracefulQuit() -> Bool {
        let apps = Self.runningClaudeDesktopApps()
        guard !apps.isEmpty else { return false }
        var requested = false
        for app in apps {
            if app.terminate() {
                requested = true
            }
        }
        return requested
    }

    private func isPointerEventTargetingClaude() -> Bool {
        let apps = Self.runningClaudeDesktopApps()
        guard !apps.isEmpty else { return false }
        if let front = NSWorkspace.shared.frontmostApplication, Self.isClaudeDesktop(front) {
            return true
        }
        let claudePIDs = Set(apps.map(\.processIdentifier))
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return false }
        let mouse = NSEvent.mouseLocation
        let cgPoint = CGPoint(x: mouse.x, y: primaryHeight - mouse.y)
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else {
            return false
        }
        // 按系统 Z-order 从顶到底找鼠标下方最顶层的普通应用窗口，避免穿透遮挡误判。
        for window in infoList {
            let layer = (window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            let alpha = (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0 else { continue }
            guard let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.contains(cgPoint) else { continue }
            let ownerPID = pid_t((window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? -1)
            return claudePIDs.contains(ownerPID)
        }
        return false
    }

    private static func appBundlePrefix(for app: NSRunningApplication) -> String? {
        if let path = app.bundleURL?.standardizedFileURL.path, !path.isEmpty {
            return path.hasSuffix("/") ? path : path + "/"
        }
        if let execPath = app.executableURL?.standardizedFileURL.path,
           let range = execPath.range(of: ".app/") {
            return String(execPath[..<range.upperBound])
        }
        return nil
    }

    static func secondsSinceLastHIDInput() -> TimeInterval? {
        let eventTypes: [CGEventType] = [
            .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
        ]
        var minimum: TimeInterval?
        for type in eventTypes {
            let value = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
            guard value.isFinite, value >= 0 else { continue }
            minimum = minimum.map { min($0, value) } ?? value
        }
        return minimum
    }

    static func machTicksToNanoseconds(_ ticks: UInt64) -> UInt64 {
        let numer = UInt64(timebaseInfo.numer)
        let denom = UInt64(timebaseInfo.denom)
        guard denom > 0 else { return ticks }
        if numer == denom { return ticks }
        let (q, r) = ticks.quotientAndRemainder(dividingBy: denom)
        let (high, overflow) = q.multipliedReportingOverflow(by: numer)
        if overflow { return UInt64.max }
        let (total, addOverflow) = high.addingReportingOverflow((r * numer) / denom)
        return addOverflow ? UInt64.max : total
    }

    static func sampleProcessTree(rootPIDs: [pid_t], appBundlePrefix: String?) -> [pid_t: ClaudeProcessUsage] {
        guard !rootPIDs.isEmpty else { return [:] }
        let currentUID = getuid()
        let estimated = proc_listallpids(nil, 0)
        guard estimated > 0 else { return [:] }
        let capacity = Int(estimated) + 64
        var allPIDs = [pid_t](repeating: 0, count: capacity)
        let byteSize = Int32(capacity * MemoryLayout<pid_t>.stride)
        let count = Int(proc_listallpids(&allPIDs, byteSize))
        guard count > 0 else { return [:] }

        var childrenByParent: [pid_t: [pid_t]] = [:]
        var bsdInfo = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let actualCount = min(count, allPIDs.count)
        for i in 0..<actualCount {
            let pid = allPIDs[i]
            guard pid > 0 else { continue }
            let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize)
            guard ret == bsdSize, bsdInfo.pbi_uid == currentUID else { continue }
            let ppid = pid_t(bsdInfo.pbi_ppid)
            childrenByParent[ppid, default: []].append(pid)
        }

        // 从 Claude 主进程出发广度优先遍历整棵进程树（含 Helper 与衍生工具子进程）。
        var treePIDs = Set<pid_t>()
        var queue: [pid_t] = []
        for root in rootPIDs where root > 0 && treePIDs.insert(root).inserted {
            queue.append(root)
        }
        var cursor = 0
        while cursor < queue.count {
            let pid = queue[cursor]
            cursor += 1
            for child in childrenByParent[pid] ?? [] where treePIDs.insert(child).inserted {
                queue.append(child)
            }
        }

        let rootSet = Set(rootPIDs)
        var result: [pid_t: ClaudeProcessUsage] = [:]
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        for pid in treePIDs {
            var rusage = rusage_info_v4()
            let rc = withUnsafeMutablePointer(to: &rusage) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                }
            }
            guard rc == 0 else { continue }
            let totalTicks = rusage.ri_user_time &+ rusage.ri_system_time
            let cpuNs = machTicksToNanoseconds(totalTicks)
            let diskWrite = rusage.ri_diskio_byteswritten
            let externalChild: Bool
            if rootSet.contains(pid) {
                externalChild = false
            } else {
                pathBuffer.withUnsafeMutableBytes { raw in
                    _ = raw.initializeMemory(as: UInt8.self, repeating: 0)
                }
                let pathLen = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count - 1))
                let path = pathLen > 0 ? String(cString: pathBuffer) : ""
                externalChild = isExternalWorkingChild(path: path, appBundlePrefix: appBundlePrefix)
            }
            result[pid] = ClaudeProcessUsage(
                cpuTimeNs: cpuNs,
                diskWriteBytes: diskWrite,
                isExternalChild: externalChild
            )
        }
        return result
    }

    static func isExternalWorkingChild(path: String, appBundlePrefix: String?) -> Bool {
        guard !path.isEmpty else { return false }
        if let prefix = appBundlePrefix, path.hasPrefix(prefix) {
            return false
        }
        if path.contains("/Claude.app/Contents/") {
            return false
        }
        return true
    }
}

final class IdleAutoQuitMonitor {
    private let defaults: UserDefaults
    private let probe: ClaudeActivityProbing
    private let nowProvider: () -> Date
    private let canAutoQuit: () -> Bool
    private let pollInterval: TimeInterval
    private let cpuActiveRatioThreshold: Double
    private let diskWriteActiveBytesThreshold: UInt64
    private let wakeGraceSeconds: TimeInterval
    private let quitVerifyTimeout: TimeInterval

    private(set) var option: IdleAutoQuitOption
    private(set) var state: IdleAutoQuitState = .disabled
    private(set) var lastAutoQuitSummary = ""

    private var timer: Timer?
    private var running = false
    private var sampleGeneration: UInt64 = 0
    private var trackedMainPID: pid_t?
    private var lastProcessTree: [pid_t: ClaudeProcessUsage] = [:]
    private var lastSampleAt: Date?
    private var lastActivityAt: Date?
    private var quitStartedAt: Date?

    var onChange: (() -> Void)?

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    init(
        defaults: UserDefaults = .standard,
        probe: ClaudeActivityProbing = SystemClaudeActivityProbe(),
        nowProvider: @escaping () -> Date = Date.init,
        canAutoQuit: @escaping () -> Bool,
        pollInterval: TimeInterval = 5.0,
        cpuActiveRatioThreshold: Double = 0.06,
        diskWriteActiveBytesThreshold: UInt64 = 64 * 1024,
        wakeGraceSeconds: TimeInterval = 30.0,
        quitVerifyTimeout: TimeInterval = 15.0
    ) {
        self.defaults = defaults
        self.probe = probe
        self.nowProvider = nowProvider
        self.canAutoQuit = canAutoQuit
        self.pollInterval = pollInterval
        self.cpuActiveRatioThreshold = cpuActiveRatioThreshold
        self.diskWriteActiveBytesThreshold = diskWriteActiveBytesThreshold
        self.wakeGraceSeconds = wakeGraceSeconds
        self.quitVerifyTimeout = quitVerifyTimeout
        self.option = IdleAutoQuitSettings.load(from: defaults)
        self.state = self.option.isEnabled ? .waitingForClaude : .disabled
    }

    deinit {
        stop()
    }

    var statusLine: String {
        guard option.isEnabled else { return "" }
        switch state {
        case .disabled:
            return ""
        case .waitingForClaude:
            return "空闲自动退出：\(option.label)（等待 Claude 启动）"
        case .activeSession:
            return "空闲自动退出：\(option.label)（检测到活动）"
        case .countingDown(let remaining):
            return "空闲自动退出：\(option.label)（剩余 \(Self.formatRemaining(remaining))）"
        case .quitting:
            return "空闲自动退出：正在温和退出 Claude…"
        case .deferred:
            return "空闲自动退出：\(option.label)（切换器忙碌，暂缓退出）"
        case .quitTimedOut:
            return "空闲自动退出：Claude 未响应退出，下个周期重试"
        }
    }

    static func formatRemaining(_ seconds: Int) -> String {
        let clamped = max(1, seconds)
        if clamped < 60 {
            return "\(clamped) 秒"
        }
        let minutes = clamped / 60
        let secs = clamped % 60
        if secs == 0 {
            return "\(minutes) 分钟"
        }
        return "\(minutes) 分 \(secs) 秒"
    }

    func startIfEnabled() {
        guard option.isEnabled else { return }
        startMonitoring()
    }

    func setOption(_ newOption: IdleAutoQuitOption) {
        IdleAutoQuitSettings.save(newOption, to: defaults)
        option = newOption
        if !newOption.isEnabled {
            lastAutoQuitSummary = ""
            stop()
            state = .disabled
            notifyChange()
            return
        }
        // 启用或切换档位时从当前时刻重新计时，避免将旧空闲时间直接套用更短阈值导致误退。
        let now = nowProvider()
        quitStartedAt = nil
        if trackedMainPID != nil {
            lastActivityAt = now
            state = .countingDown(remainingSeconds: Int(newOption.timeoutSeconds))
        } else {
            state = .waitingForClaude
        }
        startMonitoring()
        notifyChange()
    }

    func stop() {
        running = false
        sampleGeneration &+= 1
        timer?.invalidate()
        timer = nil
        probe.stopAllMonitors()
        resetTracking()
    }

    func recordInteraction(at time: Date? = nil) {
        guard option.isEnabled else { return }
        let now = time ?? nowProvider()
        lastActivityAt = lastActivityAt.map { max($0, now) } ?? now
        if state == .quitting {
            // 用户在温和退出等待期间重新点击或激活 Claude，立即取消本次等待并恢复计时。
            quitStartedAt = nil
        }
        if trackedMainPID != nil {
            state = .activeSession
            notifyChange()
        }
    }

    func handleSystemWake(at time: Date? = nil) {
        guard option.isEnabled, trackedMainPID != nil else { return }
        let now = time ?? nowProvider()
        // 系统唤醒后至少预留一段缓冲，避免合盖唤醒瞬间误关闭桌面端。
        let minActivityForGrace = now.addingTimeInterval(-(option.timeoutSeconds - min(wakeGraceSeconds, option.timeoutSeconds)))
        if let last = lastActivityAt {
            if last < minActivityForGrace {
                lastActivityAt = minActivityForGrace
            }
        } else {
            lastActivityAt = now
        }
        lastSampleAt = now
        let remaining = max(1, Int(ceil(option.timeoutSeconds - max(0, now.timeIntervalSince(lastActivityAt ?? now)))))
        if state != .quitting {
            state = .countingDown(remainingSeconds: remaining)
            notifyChange()
        }
    }

    func handleClaudeTerminated(at time: Date? = nil) {
        guard option.isEnabled else { return }
        let now = time ?? nowProvider()
        if state == .quitting {
            recordAutoQuitCompleted(at: now)
        }
        probe.setPointerMonitorActive(false)
        resetTracking()
        state = .waitingForClaude
        notifyChange()
    }

    func pollNow() {
        guard running, option.isEnabled else { return }
        sampleGeneration &+= 1
        let expectedGeneration = sampleGeneration
        probe.sample { [weak self] snapshot in
            guard let self = self, self.running, self.option.isEnabled,
                  self.sampleGeneration == expectedGeneration else { return }
            self.evaluate(snapshot: snapshot, now: self.nowProvider())
        }
    }

    func evaluate(snapshot: ClaudeActivitySnapshot, now: Date) {
        guard option.isEnabled else {
            state = .disabled
            notifyChange()
            return
        }

        guard let mainPID = snapshot.mainPID else {
            if state == .quitting {
                recordAutoQuitCompleted(at: now)
            }
            probe.setPointerMonitorActive(false)
            resetTracking()
            state = .waitingForClaude
            notifyChange()
            return
        }

        probe.setPointerMonitorActive(true)

        // 首次观测到运行实例，或 Claude 重启更换了主 PID：重新建立资源基线并从现在起计满周期。
        if trackedMainPID != mainPID {
            trackedMainPID = mainPID
            lastProcessTree = snapshot.processTree
            lastSampleAt = now
            lastActivityAt = now
            quitStartedAt = nil
            state = .countingDown(remainingSeconds: Int(option.timeoutSeconds))
            notifyChange()
            return
        }

        // 正在等待温和退出确认。
        if state == .quitting {
            if snapshot.isFrontmost, let hidIdle = snapshot.secondsSinceLastHIDInput,
               let started = quitStartedAt {
                let estimatedInputAt = now.addingTimeInterval(-hidIdle)
                if estimatedInputAt > started.addingTimeInterval(0.5) {
                    quitStartedAt = nil
                    lastProcessTree = snapshot.processTree
                    lastSampleAt = now
                    lastActivityAt = min(now, estimatedInputAt)
                    state = .activeSession
                    notifyChange()
                    return
                }
            }
            if let started = quitStartedAt, now.timeIntervalSince(started) >= quitVerifyTimeout {
                // 温和退出超时：绝不强杀，退回冷却并在下个完整空闲周期再尝试。
                quitStartedAt = nil
                lastProcessTree = snapshot.processTree
                lastSampleAt = now
                lastActivityAt = now
                state = .quitTimedOut
                notifyChange()
            }
            return
        }

        var activityDetected = false

        // 1) 前台窗口内的键鼠交互（利用系统事件时间戳差，无需输入监控权限）。
        if snapshot.isFrontmost, let hidIdle = snapshot.secondsSinceLastHIDInput {
            let estimatedInputAt = now.addingTimeInterval(-hidIdle)
            let baseline = lastActivityAt ?? now
            if estimatedInputAt > baseline.addingTimeInterval(0.5) {
                lastActivityAt = max(baseline, min(now, estimatedInputAt))
                activityDetected = true
            }
        }

        // 2) 进行中会话启发式检测：按单 PID 统计进程树 CPU / 磁盘写入增量及新增外部工作子进程。
        if let prevSampleAt = lastSampleAt {
            let deltaWall = now.timeIntervalSince(prevSampleAt)
            if deltaWall > 0.1 {
                var deltaCPUNs: UInt64 = 0
                var deltaDiskBytes: UInt64 = 0
                var spawnedExternalChild = false

                for (pid, usage) in snapshot.processTree {
                    if let prev = lastProcessTree[pid] {
                        if usage.cpuTimeNs > prev.cpuTimeNs {
                            deltaCPUNs &+= (usage.cpuTimeNs - prev.cpuTimeNs)
                        }
                        if usage.diskWriteBytes > prev.diskWriteBytes {
                            deltaDiskBytes &+= (usage.diskWriteBytes - prev.diskWriteBytes)
                        }
                    } else {
                        deltaCPUNs &+= usage.cpuTimeNs
                        deltaDiskBytes &+= usage.diskWriteBytes
                        if usage.isExternalChild {
                            spawnedExternalChild = true
                        }
                    }
                }

                let cpuRatio = (Double(deltaCPUNs) / 1_000_000_000.0) / deltaWall
                if spawnedExternalChild
                    || cpuRatio >= cpuActiveRatioThreshold
                    || deltaDiskBytes >= diskWriteActiveBytesThreshold {
                    lastActivityAt = now
                    activityDetected = true
                }
            }
        }

        lastProcessTree = snapshot.processTree
        lastSampleAt = now

        if activityDetected {
            state = .activeSession
            notifyChange()
            return
        }

        let anchor = lastActivityAt ?? now
        let elapsed = max(0, now.timeIntervalSince(anchor))
        let remaining = option.timeoutSeconds - elapsed
        if remaining > 0 {
            state = .countingDown(remainingSeconds: Int(ceil(remaining)))
            notifyChange()
            return
        }

        guard canAutoQuit() else {
            state = .deferred
            notifyChange()
            return
        }

        if probe.requestGracefulQuit() {
            quitStartedAt = now
            state = .quitting
            notifyChange()
        } else {
            // 未能发出退出请求，重置倒计时避免高频重试。
            lastActivityAt = now
            state = .quitTimedOut
            notifyChange()
        }
    }

    private func startMonitoring() {
        guard !running else {
            pollNow()
            return
        }
        running = true
        probe.startLifecycleMonitors(
            onInteraction: { [weak self] in self?.recordInteraction() },
            onClaudeLaunched: { [weak self] in self?.pollNow() },
            onClaudeTerminated: { [weak self] in self?.handleClaudeTerminated() },
            onSystemWake: { [weak self] in self?.handleSystemWake() }
        )
        let scheduled = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            self?.pollNow()
        }
        RunLoop.main.add(scheduled, forMode: .common)
        timer = scheduled
        pollNow()
    }

    private func recordAutoQuitCompleted(at now: Date) {
        let clock = Self.timeFormatter.string(from: now)
        lastAutoQuitSummary = "上次自动退出：\(clock)（空闲 \(option.label)）"
    }

    private func resetTracking() {
        trackedMainPID = nil
        lastProcessTree = [:]
        lastSampleAt = nil
        lastActivityAt = nil
        quitStartedAt = nil
    }

    private func notifyChange() {
        onChange?()
    }
}

struct CoreResult {
    let output: String
    let succeeded: Bool
}

struct ExitIPAlert: Equatable {
    let reason: String
    let before: String
    let after: String
    let loc: String
    let targetLoc: String
    let disconnected: Bool
    let disconnectIncomplete: Bool

    var dedupeKey: String { "\(reason)|\(before)|\(after)|\(loc)|\(targetLoc)" }
}

struct AccountStamp: Equatable {
    let size: String
    let date: String
}

struct NetworkRebuildPlan: Decodable {
    struct Service: Decodable, Identifiable {
        let name: String
        let device: String
        let enabled: Bool
        var id: String { name + ":" + device }
    }
    let schema: Int
    let kind: String
    let level: Int
    let token: String
    let location: String
    let services: [Service]
    let automatic: [String]
    let manual: [String]
    let blocked: [String]
    let preserved: [String]
    let canApply: Bool
    let pending: Bool
}

struct NICLockReport: Decodable, Equatable {
    let schema: Int
    let kind: String
    let success: Bool
    let locked: Bool
    let allowLan: Bool?
    let interfaces: [String]?
    let proxyRootReady: Bool?
    let tunReady: Bool?
    let message: String
}

// 超时回调与 waitUntilExit 在不同队列上执行。
private final class ProcessDeadline {
    private let lock = NSLock()
    private var expired = false

    func expire(_ process: Process) {
        lock.lock()
        defer { lock.unlock() }
        guard process.isRunning else { return }
        expired = true
        process.terminate()
    }

    var timedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return expired
    }
}

final class VM: ObservableObject {
    @Published var rows: [CheckRow] = [
        CheckRow(name: "代理内核", icon: "cpu"),
        CheckRow(name: "TUN 网卡", icon: "cable.connector"),
        CheckRow(name: "全局规则 + TUN", icon: "lock.shield"),
        CheckRow(name: "出口 IP", icon: "globe.americas"),
        CheckRow(name: IPChange.rowName, icon: "checkmark.seal"),
        CheckRow(name: "时区", icon: "clock"),
        CheckRow(name: "地区", icon: "flag"),
        CheckRow(name: "IPv6 关闭", icon: "6.circle"),
        CheckRow(name: "DNS 走隧道", icon: "magnifyingglass"),
        CheckRow(name: "WebRTC", icon: "eye.slash"),
        CheckRow(name: "保镖在线", icon: "hand.raised"),
        CheckRow(name: "规则置顶", icon: "list.number"),
        CheckRow(name: "客户端语言", icon: "abc"),
        CheckRow(name: "ASN 属性", icon: "building.columns"),
        CheckRow(name: "生态可达性", icon: "antenna.radiowaves.left.and.right"),
    ]
    @Published var phase: Phase = .checking
    @Published var current = "?"
    @Published var desktopAppVersion = ""
    @Published var cliVersion = "未知"
    @Published var redundantVersions: [String] = []
    @Published var redundantSizeMB: Double = 0
    @Published var isCleaningCli = false
    @Published var cliCleanResultNotice = ""
    @Published var archived: Set<String> = []
    @Published var stamps: [String: AccountStamp] = [:]
    @Published var banner = ""
    @Published var note = ""
    @Published var fingerprint = ""
    @Published private(set) var guardLastEvent = ""
    @Published private(set) var ipChange: IPChange?
    @Published var ipHistory: [IPChange] = []
    @Published private(set) var ipHistoryTotal = 0
    @Published private(set) var ipHistoryRetentionDays = 7
    @Published private(set) var ipHistoryLoading = false
    @Published var ipHistoryError = ""
    @Published var showIPHistory = false
    @Published private(set) var isBusy = false
    @Published private(set) var lastCheckSummary = "尚未检查"
    @Published var updateText = ""
    @Published var showUpdateSheet = false
    @Published private(set) var checkingUpdate = false
    @Published private(set) var updating = false
    @Published private(set) var coreMissing = false
    @Published private(set) var currentClient = ""
    @Published private(set) var claudeDesktopStatus: ClaudeDesktopStatus = .checking
    @Published private(set) var isQuittingClaudeDesktop = false
    @Published private(set) var desktopQuitMessage = ""
    @Published private(set) var isSwitchingClient = false
    @Published private(set) var isQuittingWithClaude = false
    @Published var disabledChecks: Set<String> = []
    @Published var allowOptionalFailures = false
    @Published var loggingEnabled = true
    @Published var settingsMessage = ""
    @Published private(set) var settingsBusy = false
    @Published var showSettingsSheet = false
    @Published var showToolsSheet = false
    @Published private(set) var toolRunning = false
    @Published private(set) var toolOutput = ""
    @Published private(set) var toolFailed = false
    @Published var keepPaths = ""
    @Published var webrtcPolicy = "proxy"
    @Published private(set) var regionTarget = "尚未读取"
    @Published var networkLevel = 1 {
        didSet { if oldValue != networkLevel { networkPlan = nil } }
    }
    @Published private(set) var networkPlan: NetworkRebuildPlan?
    @Published private(set) var networkPending = false
    @Published private(set) var networkCanRollback = false
    @Published private(set) var nicLockLocked = false
    @Published var nicLockAllowLan = true
    @Published private(set) var nicLockInterfaces: [String] = []
    @Published private(set) var nicLockProxyRootReady = false
    @Published private(set) var nicLockTunReady = false
    @Published private(set) var isUnlockingNIC = false
    var terminalLauncher: ((String, @escaping (CoreResult) -> Void) -> Void)?
    @Published var activeNotice: NoticePage?
    @Published var showFingerprint = false
    @Published var showAIPrompt = false
    @Published private(set) var idleAutoQuitOption: IdleAutoQuitOption = .off
    @Published private(set) var idleAutoQuitState: IdleAutoQuitState = .disabled
    @Published private(set) var idleAutoQuitStatusLine = ""
    @Published private(set) var lastAutoQuitSummary = ""

    static let optionalChecks: [(key: String, label: String)] = [
        ("IP一致", "IP 与上次一致"),
        ("DNS", "DNS 走隧道"),
        ("WebRTC", "WebRTC"),
        ("客户端语言", "客户端语言"),
        ("ASN属性", "ASN 属性"),
        ("生态可达性", "生态可达性"),
    ]

    static let clientChoices: [(key: String, label: String)] = [
        ("tag", "TAG"),
        ("clash-verge", "Clash Verge"),
        ("clash-party", "Clash Party"),
        ("flclash", "FlClash"),
        ("bettbox", "Bettbox"),
        ("shadowrocket", "Shadowrocket"),
        ("sing-box", "sing-box"),
        ("clashx", "ClashX"),
        ("surge", "Surge"),
    ]

    let core: String
    let nicLockStatePath: String
    private let checkTimeout: TimeInterval
    private let operationTimeout: TimeInterval
    private let updateTimeout: TimeInterval
    private let noticeDefaults: UserDefaults
    private let desktopQuitRequest: () -> Bool
    private var desktopQuitCheck: (deadline: Date, helpers: Bool)?
    private var consideredStartupNotice = false
    private var started = false
    private var switchRequested = false
    private var hideAfterSwitch: DispatchWorkItem?
    var onSwitchCompleted: (() -> Void)?
    var onRelaunchRequested: (() -> Void)?
    var onIPChangeWindowReveal: (() -> Void)?
    var onIPChangeDetected: ((ExitIPAlert) -> Void)?
    private(set) var idleAutoQuitMonitor: IdleAutoQuitMonitor!

    init(core: String = NSHomeDirectory() + "/.local/bin/claude-switch.sh",
         nicLockStatePath: String = "/var/run/claude-switcher-nic-lock/state.json",
         checkTimeout: TimeInterval = 65, operationTimeout: TimeInterval = 180,
         updateTimeout: TimeInterval = 600, noticeDefaults: UserDefaults = .standard,
         desktopQuitRequest: (() -> Bool)? = nil,
         activityProbe: ClaudeActivityProbing? = nil,
         nowProvider: @escaping () -> Date = Date.init,
         idlePollInterval: TimeInterval = 5.0) {
        self.core = core
        self.nicLockStatePath = nicLockStatePath
        self.checkTimeout = checkTimeout
        self.operationTimeout = operationTimeout
        self.updateTimeout = updateTimeout
        self.noticeDefaults = noticeDefaults
        self.desktopQuitRequest = desktopQuitRequest ?? Self.requestRegisteredDesktopQuit
        let probe = activityProbe ?? SystemClaudeActivityProbe()
        self.idleAutoQuitMonitor = IdleAutoQuitMonitor(
            defaults: noticeDefaults,
            probe: probe,
            nowProvider: nowProvider,
            canAutoQuit: { [weak self] in
                guard let self = self else { return false }
                return self.canQuit && !self.isBusy
            },
            pollInterval: idlePollInterval
        )
        self.idleAutoQuitMonitor.onChange = { [weak self] in
            self?.syncIdleAutoQuitState()
        }
        syncIdleAutoQuitState()
        syncNICLockFromDisk()
    }

    deinit {
        idleAutoQuitMonitor?.stop()
    }

    private func syncIdleAutoQuitState() {
        idleAutoQuitOption = idleAutoQuitMonitor.option
        idleAutoQuitState = idleAutoQuitMonitor.state
        idleAutoQuitStatusLine = idleAutoQuitMonitor.statusLine
        lastAutoQuitSummary = idleAutoQuitMonitor.lastAutoQuitSummary
    }

    func setIdleAutoQuit(_ option: IdleAutoQuitOption) {
        idleAutoQuitMonitor.setOption(option)
    }

    func stopIdleAutoQuitMonitoring() {
        idleAutoQuitMonitor.stop()
    }

    var canQuit: Bool { !toolRunning && !switchRequested && !updating && !isQuittingClaudeDesktop && !isQuittingWithClaude && !isUnlockingNIC && phase != .fixing && phase != .switching }

    var hasActiveNICLock: Bool {
        if nicLockLocked { return true }
        return readDiskNICLockState() != nil
    }

    private func readDiskNICLockState() -> [String: Any]? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: nicLockStatePath, isDirectory: &isDir), !isDir.boolValue,
              let attrs = try? FileManager.default.attributesOfItem(atPath: nicLockStatePath),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let data = try? Data(contentsOf: URL(fileURLWithPath: nicLockStatePath)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["schema"] as? Int == 1, obj["locked"] as? Bool == true else {
            return nil
        }
        if let keeperPid = (obj["keeperPid"] as? NSNumber)?.int32Value, keeperPid > 1 {
            if kill(keeperPid, 0) != 0 && errno == ESRCH {
                return nil
            }
        }
        return obj
    }

    func syncNICLockFromDisk() {
        if let disk = readDiskNICLockState() {
            nicLockLocked = true
            if let allow = disk["allowLan"] as? Bool { nicLockAllowLan = allow }
            if let ifaces = disk["interfaces"] as? [String], !ifaces.isEmpty { nicLockInterfaces = ifaces }
        } else {
            nicLockLocked = false
        }
    }

    var statusBadge: (title: String, kind: StatusBadgeKind) {
        if networkPending { return ("待验收", .failed) }
        switch phase {
        case .checking: return ("检查中", .checking)
        case .ready:
            if rows.contains(where: { $0.state == .warn }) { return ("有警告", .warning) }
            if rows.contains(where: { $0.state == .skip }) { return ("通过（含跳过）", .skipped) }
            return ("环境安全", .safe)
        case .failed: return ("检查未过", .failed)
        case .switching: return ("切换中", .switching)
        case .fixing: return ("修复中", .fixing)
        case .done: return ("完成", .done)
        }
    }

    func quitWithClaude(
        onTerminated: @escaping () -> Void = { NSApplication.shared.terminate(nil) },
        onFailure: ((String) -> Void)? = nil
    ) {
        guard canQuit, !isBusy else { return }
        guard coreAvailable() else {
            markCoreMissing()
            onFailure?("未安装核心脚本，请手动退出 Claude")
            return
        }
        isBusy = true
        isQuittingWithClaude = true
        banner = "正在温和退出 Claude 桌面版与 Claude Code CLI…"
        run(["quit-claude"], timeout: operationTimeout) { result in
            self.isQuittingWithClaude = false
            self.isBusy = false
            let ok = result.succeeded && result.output.split(separator: "\n").contains { $0.hasPrefix("OK:") }
            if ok {
                onTerminated()
                return
            }
            let message: String
            if result.output.contains("用法:") {
                message = "当前核心脚本版本不支持联动关闭，请先更新核心脚本或手动退出 Claude"
            } else {
                let failLine = result.output.split(separator: "\n").first { $0.hasPrefix("FAIL:") }.map(String.init)
                message = failLine ?? (result.output.isEmpty ? "未能退出 Claude，已取消退出切换器" : result.output)
            }
            self.banner = message
            if let onFailure {
                onFailure(message)
            } else {
                let alert = NSAlert()
                alert.messageText = "未能关闭 Claude"
                alert.informativeText = message
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }

    func start() {
        guard !started else { return }
        started = true
        readCLIVersionFromDisk()
        idleAutoQuitMonitor.startIfEnabled()
        refresh()
    }

    // 递归计算目录占用字节数
    private func directorySizeBytes(at path: String) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: path) else { return 0 }
        var total: Int64 = 0
        while let file = enumerator.nextObject() as? String {
            let full = (path as NSString).appendingPathComponent(file)
            if let attrs = try? fm.attributesOfItem(atPath: full),
               attrs[.type] as? FileAttributeType == .typeRegular {
                total += (attrs[.size] as? Int64) ?? 0
            }
        }
        return total
    }

    // 扫描桌面版 App 版本与内置 Claude Code 版本目录，识别最新版与历史残留旧版（只读分析，不强删）
    func readCLIVersionFromDisk() {
        if let dict = NSDictionary(contentsOfFile: "/Applications/Claude.app/Contents/Info.plist"),
           let ver = (dict["CFBundleShortVersionString"] as? String ?? dict["CFBundleVersion"] as? String)?
               .trimmingCharacters(in: .whitespacesAndNewlines),
           !ver.isEmpty {
            desktopAppVersion = ver
        } else {
            desktopAppVersion = ""
        }
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let liveRoot = home + "/Library/Application Support/Claude/claude-code"
        let accountsRoot = home + "/.claude-switcher/accounts"

        var allVersionDirs: [(version: String, parts: [Int], path: String)] = []

        // 1. 扫描当前活动目录
        if let liveEntries = try? fm.contentsOfDirectory(atPath: liveRoot) {
            for name in liveEntries {
                let parts = name.split(separator: ".").compactMap { Int($0) }
                guard parts.count == 3 else { continue }
                let fullPath = (liveRoot as NSString).appendingPathComponent(name)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: fullPath, isDirectory: &isDir), isDir.boolValue {
                    let attrs = try? fm.attributesOfItem(atPath: fullPath)
                    if attrs?[.type] as? FileAttributeType != .typeSymbolicLink {
                        allVersionDirs.append((name, parts, fullPath))
                    }
                }
            }
        }

        // 2. 扫描快照库 accounts/*/claude-code
        if let accEntries = try? fm.contentsOfDirectory(atPath: accountsRoot) {
            for acc in accEntries {
                let accCli = "\(accountsRoot)/\(acc)/claude-code"
                if let entries = try? fm.contentsOfDirectory(atPath: accCli) {
                    for name in entries {
                        let parts = name.split(separator: ".").compactMap { Int($0) }
                        guard parts.count == 3 else { continue }
                        let fullPath = (accCli as NSString).appendingPathComponent(name)
                        var isDir: ObjCBool = false
                        if fm.fileExists(atPath: fullPath, isDirectory: &isDir), isDir.boolValue {
                            let attrs = try? fm.attributesOfItem(atPath: fullPath)
                            if attrs?[.type] as? FileAttributeType != .typeSymbolicLink {
                                allVersionDirs.append((name, parts, fullPath))
                            }
                        }
                    }
                }
            }
        }

        // 3. 找出全机最新版本
        var best = ""
        var bestParts: [Int] = []
        for item in allVersionDirs {
            if bestParts.isEmpty || (item.parts.lexicographicallyPrecedes(bestParts) == false) {
                best = item.version
                bestParts = item.parts
            }
        }
        if !best.isEmpty {
            cliVersion = best
        }

        // 4. 统计早于最新版的历史旧版本及占用大小
        var oldSet = Set<String>()
        var totalOldBytes: Int64 = 0
        for item in allVersionDirs {
            if item.version != best {
                oldSet.insert(item.version)
                totalOldBytes += directorySizeBytes(at: item.path)
            }
        }

        redundantVersions = Array(oldSet).sorted { a, b in
            let ap = a.split(separator: ".").compactMap { Int($0) }
            let bp = b.split(separator: ".").compactMap { Int($0) }
            return bp.lexicographicallyPrecedes(ap)
        }
        redundantSizeMB = Double(totalOldBytes) / (1024.0 * 1024.0)
    }

    // 手动清理所有历史残留旧版本（活动目录与快照库），只保留最新版
    func cleanRedundantVersions() {
        guard !isCleaningCli, !redundantVersions.isEmpty else { return }
        isCleaningCli = true
        cliCleanResultNotice = ""
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let fm = FileManager.default
            let home = NSHomeDirectory()
            let liveRoot = home + "/Library/Application Support/Claude/claude-code"
            let accountsRoot = home + "/.claude-switcher/accounts"

            var targets: [String] = []
            if let entries = try? fm.contentsOfDirectory(atPath: liveRoot) {
                for name in entries where self.redundantVersions.contains(name) {
                    targets.append((liveRoot as NSString).appendingPathComponent(name))
                }
            }
            if let accEntries = try? fm.contentsOfDirectory(atPath: accountsRoot) {
                for acc in accEntries {
                    let accCli = "\(accountsRoot)/\(acc)/claude-code"
                    if let entries = try? fm.contentsOfDirectory(atPath: accCli) {
                        for name in entries where self.redundantVersions.contains(name) {
                            targets.append((accCli as NSString).appendingPathComponent(name))
                        }
                    }
                }
            }

            let freedMB = self.redundantSizeMB
            for path in targets {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                    let attrs = try? fm.attributesOfItem(atPath: path)
                    if attrs?[.type] as? FileAttributeType != .typeSymbolicLink {
                        try? fm.removeItem(atPath: path)
                    }
                }
            }

            DispatchQueue.main.async {
                self.isCleaningCli = false
                self.cliCleanResultNotice = String(format: "已清理历史旧版本，释放约 %.1f MB 空间", freedMB)
                self.readCLIVersionFromDisk()
            }
        }
    }

    func prepareToShow() {
        hideAfterSwitch?.cancel()
        if phase == .done { phase = .ready }
    }

    var hasPresentedSheet: Bool {
        activeNotice != nil || showToolsSheet || showSettingsSheet || showUpdateSheet || showFingerprint || showIPHistory || showAIPrompt
    }

    func prepareOfficialReleaseNotice() {
        guard !consideredStartupNotice else { return }
        consideredStartupNotice = true
        if OfficialReleaseReminder.shouldShow(in: noticeDefaults) {
            presentNotice(.officialRelease)
        }
    }

    func presentNotice(_ page: NoticePage) {
        guard !hasPresentedSheet else { return }
        activeNotice = page
    }

    func acknowledgeOfficialReleaseNotice() {
        guard activeNotice == .officialRelease else { return }
        OfficialReleaseReminder.markSeen(in: noticeDefaults)
        activeNotice = nil
    }

    private func run(_ args: [String], timeout: TimeInterval? = 45, input: Data? = nil,
                     environment: [String: String] = [:], done: @escaping (CoreResult) -> Void) {
        execute("/bin/bash", [core] + args, timeout: timeout, input: input, environment: environment, done: done)
    }

    private func execute(_ executable: String, _ args: [String], timeout: TimeInterval? = 45,
                         input: Data? = nil, environment: [String: String] = [:],
                         done: @escaping (CoreResult) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("switcher-out-\(UUID().uuidString).txt")
            guard FileManager.default.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                  let fh = try? FileHandle(forWritingTo: tmp) else {
                DispatchQueue.main.async { done(CoreResult(output: "无法创建检查输出文件", succeeded: false)) }
                return
            }
            defer {
                try? fh.close()
                try? FileManager.default.removeItem(at: tmp)
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: executable)
            p.arguments = args
            var env = ProcessInfo.processInfo.environment
            env.removeValue(forKey: "BASH_ENV")
            env.removeValue(forKey: "ENV")
            env.merge(environment) { _, new in new }
            p.environment = env
            p.standardInput = FileHandle.nullDevice
            // Snapshot passwords are bounded by the form and never enter argv or files.
            let stdin = input.map { _ in Pipe() }
            if let input = input, let stdin = stdin {
                guard input.count <= 4096 else {
                    DispatchQueue.main.async { done(CoreResult(output: "输入内容过长", succeeded: false)) }
                    return
                }
                p.standardInput = stdin.fileHandleForReading
                stdin.fileHandleForWriting.write(input)
                try? stdin.fileHandleForWriting.close()
            }
            defer { try? stdin?.fileHandleForReading.close() }
            p.standardOutput = fh
            p.standardError = fh
            do { try p.run() } catch {
                DispatchQueue.main.async { done(CoreResult(output: "无法启动脚本：\(error.localizedDescription)", succeeded: false)) }
                return
            }
            let deadline = ProcessDeadline()
            let watchdog = DispatchWorkItem { deadline.expire(p) }
            if let timeout = timeout {
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
            }
            p.waitUntilExit()
            watchdog.cancel()
            let data = (try? Data(contentsOf: tmp)) ?? Data()
            let out = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let result: CoreResult
            if deadline.timedOut {
                result = CoreResult(output: "操作超时，请重试", succeeded: false)
            } else if p.terminationStatus != 0 {
                result = CoreResult(output: "脚本执行失败（退出码 \(p.terminationStatus)）\n\(out)", succeeded: false)
            } else {
                result = CoreResult(output: out, succeeded: true)
            }
            DispatchQueue.main.async { done(result) }
        }
    }

    private var isPollingClient = false
    private(set) var isPollingExitIP = false
    private var lastObservedState = ""
    private var lastHandledExitIPKey = ""

    func refresh() {
        guard !isBusy else { return }
        hideAfterSwitch?.cancel()
        cliCleanResultNotice = ""
        if !coreAvailable() { markCoreMissing(); return }
        isBusy = true
        checkEnvironment { _ in self.isBusy = false }
    }

    private var canObserveProxyChanges: Bool { !isBusy && !updating && !networkPending && !isSwitchingClient }

    var canQuitClaudeDesktop: Bool {
        guard started, !isBusy, !checkingUpdate, !updating else { return false }
        switch claudeDesktopStatus {
        case .running, .backgroundOnly: return true
        default: return false
        }
    }

    private static func requestRegisteredDesktopQuit() -> Bool {
        // Target running AppKit instances; a quit request must never open Claude.
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.anthropic.claudefordesktop")
        return apps.filter {
            !$0.isTerminated && $0.executableURL?.path.hasSuffix("/Claude.app/Contents/MacOS/Claude") == true
        }.map { $0.terminate() }.contains(true)
    }

    func quitClaudeDesktop() {
        guard canQuitClaudeDesktop else { return }
        hideAfterSwitch?.cancel()
        isBusy = true
        isQuittingClaudeDesktop = true
        desktopQuitMessage = ""
        if claudeDesktopStatus.onlyBackground {
            requestDesktopHelpersQuit()
        } else if desktopQuitRequest() {
            beginDesktopQuitCheck(helpers: false)
        } else {
            finishDesktopQuit("无法请求退出，请从 Claude 菜单退出")
            pollClientStateIfNeeded()
        }
    }

    private func requestDesktopHelpersQuit() {
        desktopQuitCheck = nil
        run(["quit-desktop-helpers"], timeout: 10) { result in
            if result.succeeded {
                self.beginDesktopQuitCheck(helpers: true)
            } else {
                let reason = result.output.split(whereSeparator: \.isNewline).first { $0.hasPrefix("FAIL:") }
                self.finishDesktopQuit(reason.map { String($0.dropFirst(5)) } ?? "未能结束后台进程，请重试")
                self.pollClientStateIfNeeded()
            }
        }
    }

    private func beginDesktopQuitCheck(helpers: Bool) {
        desktopQuitCheck = (Date().addingTimeInterval(8), helpers)
        pollClientStateIfNeeded()
    }

    private func finishDesktopQuit(_ message: String = "") {
        desktopQuitCheck = nil
        desktopQuitMessage = message
        isQuittingClaudeDesktop = false
        isBusy = false
    }

    // 复用代理轮询获取 Claude 进程状态；只有代理状态变化才重跑环境检查。
    func pollClientStateIfNeeded() {
        guard started, !updating, !isPollingClient else { return }
        guard !isQuittingClaudeDesktop || desktopQuitCheck != nil else { return }
        guard coreAvailable() else {
            if claudeDesktopStatus != .unavailable { claudeDesktopStatus = .unavailable }
            if desktopQuitCheck != nil { finishDesktopQuit("无法确认退出结果") }
            return
        }
        let observeProxy = canObserveProxyChanges
        let quitCheck = desktopQuitCheck  // An observation begun before the request cannot confirm it.
        isPollingClient = true
        run(["detect-client"], timeout: 5) { result in
            self.isPollingClient = false
            guard !self.updating, !self.isQuittingClaudeDesktop || quitCheck != nil else { return }
            let lines = result.output.split(whereSeparator: \.isNewline)
            let desktopFields = lines.filter { $0.hasPrefix(ClaudeDesktopStatus.fieldPrefix) }
            let desktop = result.succeeded && !lines.contains("process_probe=error")
                ? ClaudeDesktopStatus(fields: desktopFields) : .unavailable
            if self.claudeDesktopStatus != desktop { self.claudeDesktopStatus = desktop }
            if let check = quitCheck {
                if desktop == .stopped {
                    self.finishDesktopQuit()
                } else if !check.helpers && desktop.onlyBackground {
                    self.requestDesktopHelpersQuit()
                } else if Date() >= check.deadline {
                    self.finishDesktopQuit(desktop == .unavailable ? "无法确认退出结果" : "仍检测到进程，可重试")
                }
            } else if desktop == .stopped && !self.isQuittingClaudeDesktop && !self.desktopQuitMessage.isEmpty {
                self.desktopQuitMessage = ""
            }

            guard observeProxy, self.canObserveProxyChanges, result.succeeded else { return }
            let snapshot = lines.filter { !$0.hasPrefix(ClaudeDesktopStatus.fieldPrefix) }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !snapshot.isEmpty else { return }
            if self.lastObservedState.isEmpty {
                self.lastObservedState = snapshot
                return
            }
            if snapshot != self.lastObservedState {
                self.lastObservedState = snapshot
                self.refresh()
            }
        }
    }

    // 后台周期巡检出口 IP / 国家变化；一旦检测到异常，核心先急停 Claude，界面立即唤起并重跑审计后弹窗告警。
    func pollExitIPIfNeeded() {
        guard started, canObserveProxyChanges, !isPollingExitIP else { return }
        guard coreAvailable() else { return }
        isPollingExitIP = true
        run(["guard-exit-ip"], timeout: 25) { result in
            self.isPollingExitIP = false
            guard self.canObserveProxyChanges, !self.isBusy, result.succeeded else { return }
            var fields: [String: String] = [:]
            for line in result.output.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    fields[String(parts[0])] = String(parts[1])
                }
            }
            if fields["status"] == "same" {
                self.lastHandledExitIPKey = ""
                return
            }
            guard fields["status"] == "changed" else { return }
            let reason = fields["reason"] ?? "ip_changed"
            let before = fields["before"] ?? ""
            let after = fields["after"] ?? ""
            let loc = fields["loc"] ?? "?"
            let targetLoc = fields["target_loc"] ?? ""
            let disconnectedField = fields["disconnected"] ?? "0"
            let disconnected = disconnectedField == "1" || disconnectedField == "partial"
            let disconnectIncomplete = disconnectedField == "partial"
            let ipChanged = !before.isEmpty && !after.isEmpty && before != after
            let countryMismatch = loc != "?" && !targetLoc.isEmpty && loc != targetLoc
            guard ipChanged || countryMismatch else { return }

            let alert = ExitIPAlert(reason: reason, before: before, after: after,
                                    loc: loc, targetLoc: targetLoc,
                                    disconnected: disconnected,
                                    disconnectIncomplete: disconnectIncomplete)
            let isNewAnomaly = self.lastHandledExitIPKey != alert.dedupeKey
            // 若仍是同一未解决的异常且本次未再次断开 Claude，则不每轮重复刷新与弹窗，避免死循环。
            guard isNewAnomaly || disconnected else { return }
            self.lastHandledExitIPKey = alert.dedupeKey

            self.hideAfterSwitch?.cancel()
            self.cliCleanResultNotice = ""
            if ipChanged && (!self.hasPresentedSheet || self.showIPHistory) { self.openIPHistory() }
            self.isBusy = true
            self.onIPChangeWindowReveal?()
            self.pollClientStateIfNeeded()
            // 先非阻塞刷新 14 项环境检查，拿到完整新对比数据后再弹出告警窗。
            self.checkEnvironment { _ in
                if ipChanged && (!self.hasPresentedSheet || self.showIPHistory) { self.openIPHistory() }
                self.isBusy = false
                self.onIPChangeDetected?(alert)
            }
        }
    }

    private func coreAvailable() -> Bool {
        FileManager.default.isReadableFile(atPath: core)
    }

    private func markCoreMissing() {
        coreMissing = true
        phase = .failed
        lastCheckSummary = "未安装核心脚本"
        banner = "未安装核心脚本：请下载 installer-kit 安装包并双击 installer/安装.command，或运行源码安装"
        for i in rows.indices {
            rows[i].state = .fail
            rows[i].detail = "未安装核心脚本"
        }
    }

    func refreshAccountStatus() {
        // 菜单展开时只读取本地账号状态，不触发网络审计；启动审计优先。
        guard started, !isBusy else { return }
        isBusy = true
        run(["status"], timeout: checkTimeout) { result in
            self.updateStatus(result)
            self.isBusy = false
        }
    }

    private func checkEnvironment(done: @escaping (Bool) -> Void) {
        if !coreAvailable() {
            markCoreMissing()
            done(false)
            return
        }
        coreMissing = false
        phase = .checking
        lastCheckSummary = "检查中"
        banner = ""
        note = ""
        guardLastEvent = ""
        ipChange = nil
        for i in rows.indices { rows[i].state = .pending; rows[i].detail = "" }
        run(["checkdetail"], timeout: checkTimeout, environment: ["CLAUDE_SWITCHER_IP_COMPARISON": "1"]) { result in
            var allOk = result.succeeded
            var matched = Set<Int>()
            var duplicated = false
            let keyMap: [String: String] = [
                "代理内核": "代理内核", "TUN网卡": "TUN 网卡", "全局规则TUN": "全局规则 + TUN", "出口IP": "出口 IP",
                "IP一致": IPChange.rowName, "时区": "时区", "地区": "地区",
                "IPv6": "IPv6 关闭", "DNS": "DNS 走隧道", "WebRTC": "WebRTC",
                "保镖": "保镖在线", "规则置顶": "规则置顶",
                "客户端语言": "客户端语言", "ASN属性": "ASN 属性", "生态可达性": "生态可达性",
            ]
            let lines = result.output.split(separator: "\n", omittingEmptySubsequences: false)
            let comparisonLines = lines.filter { $0.hasPrefix(IPChange.outputPrefix) }
            let reportLines = lines.filter { !$0.hasPrefix(IPChange.outputPrefix) }
            for line in reportLines {
                if line.hasPrefix("#保镖事件=") {
                    self.guardLastEvent = String(line.dropFirst("#保镖事件=".count))
                    continue
                }
                let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 2, let rowName = keyMap[parts[0]],
                      let idx = self.rows.firstIndex(where: { $0.name == rowName }) else { continue }
                // 重复行不能补齐缺失项，也不能用后来的 ok 覆盖先前的 fail。
                guard matched.insert(idx).inserted else { allOk = false; duplicated = true; continue }
                let status = parts[1].split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                switch status.first ?? "" {
                case "ok": self.rows[idx].state = .ok
                case "warn": self.rows[idx].state = .warn
                case "skip": self.rows[idx].state = .skip
                default: self.rows[idx].state = .fail; allOk = false
                }
                let detail = status.count > 1 ? status[1] : ""
                self.rows[idx].detail = rowName == IPChange.rowName
                    ? detail.replacingOccurrences(of: "\t", with: "\n") : detail
                if rowName == "保镖在线", self.rows[idx].state == .warn || self.rows[idx].state == .skip {
                    self.rows[idx].state = .fail
                    self.rows[idx].detail = "保镖必须在线，不能跳过或降级为警告"
                    allOk = false
                }
                if rowName == "全局规则 + TUN", self.rows[idx].state == .warn || self.rows[idx].state == .skip {
                    self.rows[idx].state = .fail
                    self.rows[idx].detail = "全局规则 + TUN 为硬性检查，不能跳过或降级为警告"
                    allOk = false
                }
                if rowName == "保镖在线", self.rows[idx].state == .ok,
                   (self.rows[idx].detail == "待命" ||
                    self.rows[idx].detail.range(of: #"^\d{4}-\d{2}-\d{2} "#, options: .regularExpression) != nil) {
                    self.guardLastEvent = self.rows[idx].detail == "待命" ? "" : self.rows[idx].detail
                    self.rows[idx].state = .fail
                    self.rows[idx].detail = "旧核心未验证巡检在线，请更新核心后重查"
                    allOk = false
                }
            }
            if result.succeeded, !duplicated, matched.count == self.rows.count,
               self.rows.first(where: { $0.name == IPChange.rowName })?.state == .warn,
               comparisonLines.count == 1, let line = comparisonLines.first,
               let change = try? JSONDecoder().decode(IPChange.self, from: Data(line.dropFirst(IPChange.outputPrefix.count).utf8)),
               change.hasValidFields {
                self.ipChange = change
            }
            if !result.succeeded {
                let report = reportLines.joined(separator: "\n")
                self.banner = report.isEmpty ? "核心脚本执行失败" : report
                for i in self.rows.indices where self.rows[i].state == .pending {
                    self.rows[i].state = .fail
                    self.rows[i].detail = "核心脚本执行失败"
                }
            } else if duplicated {
                self.banner = "检测输出存在重复项，请重新检查"
            } else if matched.count != self.rows.count {
                self.banner = "检测输出不完整(\(matched.count)/\(self.rows.count))，请点重新检查"
            }
            let passed = allOk && matched.count == self.rows.count
            self.lastCheckSummary = passed
                ? (self.rows.contains { $0.state == .warn }
                    ? "有警告"
                    : (self.rows.contains { $0.state == .skip } ? "通过（含跳过）" : "通过"))
                : "失败"
            self.run(["get-client"], timeout: self.checkTimeout) { clientResult in
                self.updateClient(clientResult)
                self.run(["status"], timeout: self.checkTimeout) { status in
                    let statusOK = self.updateStatus(status)
                    if !statusOK {
                        if !passed || self.banner.isEmpty {
                            self.banner = "无法读取账号状态，请重新检查"
                        }
                        self.lastCheckSummary = "失败"
                    }
                    if self.networkPending {
                        self.banner = "网络重建尚未验收。请在“工具 → Mac 网络重建”恢复并检查保护环境。"
                        self.lastCheckSummary = "待验收"
                    }
                    self.phase = passed && statusOK && !self.networkPending ? .ready : .failed
                    done(passed && statusOK && !self.networkPending)
                }
            }
        }
    }

    @discardableResult
    private func updateStatus(_ result: CoreResult) -> Bool {
        let fields = result.output.split(whereSeparator: { $0.isWhitespace }).reduce(into: [String: String]()) { values, field in
            let pair = field.split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2 { values[pair[0]] = pair[1] }
        }
        func reset() -> Bool {
            current = "未知"; archived = []; stamps = [:]
            return false
        }
        guard result.succeeded, let account = fields["current"],
              ["A", "B", "C", "D", "none"].contains(account) else {
            return reset()
        }
        var known = Set<String>()
        if let list = fields["accounts"] {
            if list != "none" {
                for piece in list.split(separator: ",", omittingEmptySubsequences: true) {
                    let letter = String(piece)
                    guard Self.accountLetters.contains(letter) else { return reset() }
                    known.insert(letter)
                }
            }
        } else {
            // 旧版核心只输出 current/hasA/hasB,继续兼容已安装的旧脚本。
            for letter in ["A", "B"] {
                guard let flag = fields["has\(letter)"], ["0", "1"].contains(flag) else { return reset() }
                if flag == "1" { known.insert(letter) }
            }
        }
        var parsed: [String: AccountStamp] = [:]
        for letter in Self.accountLetters {
            guard let raw = fields["acc\(letter)"] else { continue }
            let parts = raw.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return reset() }
            parsed[letter] = AccountStamp(size: String(parts[0]), date: String(parts[1]))
        }
        current = account == "none" ? "未初始化" : account
        stamps = parsed
        archived = known
        guard ["0", "1"].contains(fields["network_rebuild"] ?? "0") else { return reset() }
        networkPending = fields["network_rebuild"] == "1"
        if networkPending { phase = .failed }
        readCLIVersionFromDisk()
        return true
    }

    static let accountLetters = ["A", "B", "C", "D"]

    private func updateClient(_ result: CoreResult) {
        guard result.succeeded else { return }
        for line in result.output.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2 && parts[0] == "client" {
                currentClient = parts[1]
            }
        }
    }

    func loadCheckConfig() {
        guard !settingsBusy, coreAvailable() else { return }
        settingsBusy = true
        settingsMessage = "正在读取设置…"
        run(["get-check-config"]) { result in
            self.settingsBusy = false
            guard result.succeeded,
                  let data = result.output.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let config = object as? [String: Any],
                  let disabled = config["disabled"] as? [String],
                  let allow = config["allowOptionalFailures"] as? Bool,
                  let logging = config["logging"] as? Bool,
                  Set(disabled).count == disabled.count,
                  disabled.allSatisfy({ name in Self.optionalChecks.contains { $0.key == name } }) else {
                self.settingsMessage = "读取检查设置失败，请恢复默认后重试"
                return
            }
            self.disabledChecks = Set(disabled)
            self.allowOptionalFailures = allow
            self.loggingEnabled = logging
            self.settingsMessage = ""
        }
    }

    func saveCheckConfig() {
        guard !isBusy, !settingsBusy, coreAvailable() else { return }
        let allowed = Set(Self.optionalChecks.map { $0.key })
        guard disabledChecks.isSubset(of: allowed) else {
            settingsMessage = "包含不允许关闭的安全检查"
            return
        }
        let config: [String: Any] = [
            "disabled": Self.optionalChecks.map { $0.key }.filter { disabledChecks.contains($0) },
            "allowOptionalFailures": allowOptionalFailures,
            "logging": loggingEnabled,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return }
        settingsBusy = true
        settingsMessage = "正在保存…"
        run(["set-check-config", json]) { result in
            self.settingsBusy = false
            self.settingsMessage = result.succeeded ? "设置已保存，正在重新检查" : result.output
            if result.succeeded { self.refresh() }
        }
    }

    func restoreCheckDefaults() {
        disabledChecks = []
        allowOptionalFailures = false
        loggingEnabled = true
        settingsMessage = "已恢复默认选项，点击保存后生效"
    }

    func exportDiagnostics() {
        guard !settingsBusy, coreAvailable() else { return }
        let panel = NSSavePanel()
        panel.title = "导出脱敏诊断日志"
        panel.message = "仅包含检查状态、设置和脱敏操作日志，不含 IP、凭据、账号或代理配置。"
        panel.nameFieldStringValue = "claude-switcher-diagnostics.zip"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        settingsBusy = true
        settingsMessage = "正在导出诊断日志…"
        run(["export-diagnostics", destination.path], timeout: operationTimeout) { result in
            self.settingsBusy = false
            let message = result.succeeded ? result.output : "导出失败：\(result.output)"
            self.settingsMessage = message
            let alert = NSAlert()
            alert.messageText = result.succeeded ? "诊断日志已导出" : "诊断日志导出失败"
            alert.informativeText = message
            alert.alertStyle = result.succeeded ? .informational : .warning
            alert.runModal()
        }
    }

    func setClient(_ key: String) {
        guard !isBusy, !isSwitchingClient else { return }
        guard Self.clientChoices.contains(where: { $0.key == key }) else { return }
        guard key != currentClient else { return }
        if hasActiveNICLock {
            banner = "请先关闭物理网卡硬锁，再切换代理客户端（防止新客户端非 root 模式被断网）"
            return
        }
        guard coreAvailable() else { markCoreMissing(); return }
        isBusy = true
        isSwitchingClient = true
        banner = "正在切换代理客户端（若弹出密码框请授权同步系统保镖）…"
        run(["set-client", key, "--gui"], timeout: operationTimeout) { result in
            self.isSwitchingClient = false
            guard result.succeeded else {
                self.banner = result.output
                self.isBusy = false
                return
            }
            // 切换后重新完成环境审计,刷新「代理内核」等检查项
            self.currentClient = key
            self.lastObservedState = ""
            self.checkEnvironment { _ in self.isBusy = false }
        }
    }

    func fixAll() {
        guard !isBusy else { return }
        guard coreAvailable() else { markCoreMissing(); return }
        hideAfterSwitch?.cancel()
        isBusy = true
        phase = .fixing
        banner = "正在修复…（若弹出密码框请输入开机密码）"
        run(["fix"], timeout: operationTimeout) { result in
            guard result.succeeded else {
                self.banner = result.output; self.phase = .failed; self.isBusy = false
                return
            }
            self.lastObservedState = ""
            self.checkEnvironment { _ in self.isBusy = false }
        }
    }

    func inspectFingerprint() {
        guard !isBusy else { return }
        isBusy = true
        fingerprint = "正在体检…"
        run(["fingerprint"], timeout: 90) { result in
            self.fingerprint = result.output
            self.isBusy = false
        }
    }

    var legacyIPComparison: String? {
        rows.first { $0.name == IPChange.rowName && $0.state == .warn && $0.detail.contains("\n") }?.detail
    }

    func openIPHistory() {
        showIPHistory = true
        loadIPHistory()
    }

    func loadIPHistory() {
        guard !ipHistoryLoading else { return }
        guard coreAvailable() else {
            ipHistoryError = "未安装核心脚本，无法读取 IP 变化历史"
            return
        }
        ipHistoryLoading = true
        ipHistoryError = ""
        run(["get-ip-history"], timeout: 15) { result in
            self.ipHistoryLoading = false
            guard result.succeeded,
                  let data = result.output.data(using: .utf8),
                  let response = try? JSONDecoder().decode(IPHistoryResponse.self, from: data),
                  response.schema == 1, response.retentionDays > 0, response.totalChanges >= 0 else {
                self.ipHistoryError = "无法读取 IP 变化历史，请确认核心脚本已更新"
                return
            }
            self.ipHistoryRetentionDays = response.retentionDays
            self.ipHistory = response.events.filter(\.hasValidFields)
            self.ipHistoryTotal = max(response.totalChanges, self.ipHistory.count)
        }
    }

    private var needsInstalledAppRelaunch: Bool {
        guard let runningSHA = (Bundle.main.object(forInfoDictionaryKey: "ClaudeSwitcherSourceSHA256") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !runningSHA.isEmpty,
              let dict = NSDictionary(contentsOfFile: "/Applications/Claude Switcher.app/Contents/Info.plist"),
              let installedSHA = (dict["ClaudeSwitcherSourceSHA256"] as? String)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !installedSHA.isEmpty else {
            return false
        }
        return runningSHA != installedSHA
    }

    func checkUpdate() {
        guard !checkingUpdate, !updating else { return }
        checkingUpdate = true
        updateText = "正在检查更新…"
        run(["update-check"], timeout: 120) { result in
            var text = result.output.isEmpty
                ? (result.succeeded ? "检查完成，核心脚本没有返回结果" : "检查失败，请重试")
                : result.output
            if result.succeeded, text.contains("已是最新版本"), self.needsInstalledAppRelaunch {
                text += "\n检测到磁盘上的界面 App 已更新，点击「立即更新」即可重启生效。"
            }
            self.updateText = text
            self.checkingUpdate = false
        }
    }

    func performUpdate() {
        guard !isBusy, !checkingUpdate, !updating else { return }
        guard coreAvailable() else { markCoreMissing(); return }
        hideAfterSwitch?.cancel()
        isBusy = true
        updating = true
        updateText = "正在更新（下载校验、按需重编界面与同步守护，若弹出密码框请输入开机密码）…"
        run(["update", "--gui"], timeout: updateTimeout) { result in
            self.updating = false
            self.isBusy = false
            self.updateText = result.output.isEmpty
                ? (result.succeeded ? "更新完成" : "更新失败，请重试")
                : result.output
            guard result.succeeded else { return }
            // 界面 App 本次被替换，或磁盘上的 App 已比当前内存进程新时，触发自动重启。
            let appReplaced = result.output.contains("已同步更新：") && result.output.contains("界面App")
            if appReplaced || self.needsInstalledAppRelaunch {
                self.updateText += "\n正在重启 Claude 切换器…"
                if let relaunch = self.onRelaunchRequested {
                    relaunch()
                } else {
                    self.updateText += "\n无法自动重启，请退出并重新打开切换器。"
                }
            } else if !result.output.contains("已是最新版本") {
                // 核心或守护发生变化时刷新界面结果，等同于原先重启后的首次检查。
                self.lastObservedState = ""
                self.refresh()
            }
        }
    }

    private func rejectTool(_ message: String) {
        toolOutput = message
        toolFailed = true
    }

    private func finishTool(_ result: CoreResult) {
        toolOutput = result.output.isEmpty ? "操作未返回结果" : result.output
        toolFailed = !result.succeeded
        toolRunning = false
        isBusy = false
    }

    private func tool(_ args: [String], timeout: TimeInterval? = 180, input: Data? = nil,
                      environment: [String: String] = [:], reaudit: Bool = false,
                      reloadStatus: Bool = false, completed: ((CoreResult) -> Void)? = nil) {
        guard !isBusy, !checkingUpdate, coreAvailable() else { return }
        hideAfterSwitch?.cancel()
        isBusy = true
        toolRunning = true
        toolFailed = false
        toolOutput = "正在处理，请稍候…"
        run(args, timeout: timeout, input: input, environment: environment) { result in
            self.toolOutput = result.output.isEmpty ? "操作未返回结果" : result.output
            self.toolFailed = !result.succeeded
            completed?(result)
            if reaudit {
                self.checkEnvironment { _ in self.toolRunning = false; self.isBusy = false }
            } else if reloadStatus && result.succeeded {
                self.run(["status"]) { status in
                    if !self.updateStatus(status) {
                        self.toolFailed = true
                        self.toolOutput += "\n账号状态刷新失败，请重新检查。"
                    }
                    self.toolRunning = false; self.isBusy = false
                }
            } else {
                self.toolRunning = false; self.isBusy = false
            }
        }
    }

    func loadTools() {
        tool(["get-tool-config"]) { result in
            guard result.succeeded, let data = result.output.data(using: .utf8),
                  let value = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                  let keep = value["keepPaths"], let policy = value["policy"],
                  ["proxy", "reject"].contains(policy), let country = value["country"],
                  let timezone = value["timezone"], let locale = value["locale"] else {
                self.rejectTool("工具配置读取失败；请确认核心已更新并重试。")
                return
            }
            self.keepPaths = keep
            self.webrtcPolicy = policy
            self.regionTarget = "\(country) · \(timezone) · \(locale)"
            if let client = value["client"], Self.clientChoices.contains(where: { $0.key == client }) {
                self.currentClient = client
            }
            self.toolOutput = "工具已就绪。选择功能后查看执行结果。"
        }
    }

    func inspectCLI() {
        let home = NSHomeDirectory()
        let path = [home + "/.local/bin", home + "/.bun/bin", "/opt/homebrew/bin", "/usr/local/bin",
                    ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"].joined(separator: ":")
        tool(["cli-info"], environment: ["PATH": path])
    }

    func inspectCLISlot() { tool(["cli-current"]) }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    func launchCLI(project: URL, resume: Bool) {
        guard !isBusy, !networkPending, !checkingUpdate, coreAvailable() else { return }
        guard Self.accountLetters.contains(current) else {
            rejectTool("请先在主窗口初始化并确认当前账号。")
            return
        }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: project.path, isDirectory: &directory), directory.boolValue else {
            rejectTool("请选择存在的项目文件夹。")
            return
        }
        let command = "cd -- \(Self.shellQuote(project.path)) && /bin/bash \(Self.shellQuote(core)) cli" + (resume ? " --resume" : "")
        hideAfterSwitch?.cancel()
        isBusy = true; toolRunning = true; toolFailed = false
        toolOutput = "正在打开终端…"
        let done: (CoreResult) -> Void = { result in
            self.finishTool(result.succeeded
                ? CoreResult(output: "已打开终端。Claude Code 会先检查环境，再启动当前槽位；首次使用需在终端登录。", succeeded: true)
                : result)
        }
        if let terminalLauncher = terminalLauncher {
            terminalLauncher(command, done)
        } else {
            let script = "on run argv\ntell application \"Terminal\"\nactivate\ndo script (item 1 of argv)\nend tell\nend run"
            execute("/usr/bin/osascript", ["-e", script, command], timeout: 30, done: done)
        }
    }

    func resetRegion() { tool(["set-region"], reaudit: true) }

    private static func networkObject(_ output: String) -> [String: Any]? {
        guard let start = output.firstIndex(of: "{"), let data = String(output[start...]).data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              value["schema"] as? Int == 1, value["kind"] as? String == "network_rebuild" else { return nil }
        return value
    }

    func loadNetworkState() {
        tool(["network-rebuild", "state"]) { result in
            guard result.succeeded, let value = Self.networkObject(result.output),
                  let pending = value["pending"] as? Bool else {
                self.rejectTool("无法读取网络重建状态。请更新核心后重试；不会执行清理。")
                return
            }
            self.networkPending = pending
            self.networkCanRollback = value["canRollback"] as? Bool ?? false
            self.toolOutput = pending
                ? "存在待验收的网络重建。请先恢复网络、启用代理，再检查保护环境。"
                : "尚未执行网络重建。选择层级后，先预检并查看清单。"
        }
    }

    func previewNetworkRebuild() {
        guard !isBusy, (1...3).contains(networkLevel) else { return }
        networkPlan = nil
        let level = networkLevel
        tool(["network-rebuild", "preview", String(level)]) { result in
            guard result.succeeded, let value = Self.networkObject(result.output),
                  let data = try? JSONSerialization.data(withJSONObject: value),
                  let plan = try? JSONDecoder().decode(NetworkRebuildPlan.self, from: data),
                  plan.level == level, self.networkLevel == level,
                  plan.token.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
                  !plan.services.isEmpty, plan.canApply == plan.blocked.isEmpty else {
                let message = Self.networkObject(result.output)?["message"] as? String
                self.rejectTool(message ?? "预检结果不完整，不能执行。请重新预检。")
                return
            }
            self.networkPlan = plan
            self.networkPending = plan.pending
            self.toolOutput = plan.canApply ? "预检完成。请核对自动处理项、手动事项与保留项，再确认执行。"
                : plan.blocked.joined(separator: "\n")
        }
    }

    func applyNetworkRebuild(confirmed: Bool) {
        guard !isBusy, !checkingUpdate, coreAvailable() else { return }
        guard confirmed, let plan = networkPlan, plan.canApply, !plan.pending,
              plan.level == networkLevel, !networkPending else {
            rejectTool("请先完成当前层级预检，并确认已了解断网和参数变化。")
            return
        }
        networkPlan = nil
        networkPending = true
        phase = .failed
        lastCheckSummary = "待验收"
        for i in rows.indices { rows[i].state = .pending; rows[i].detail = "网络重建后需重新检查" }
        banner = "网络重建期间及验收前，暂不允许启动 Claude。"
        // Never terminate an authorized network operation midway through service reconfiguration.
        tool(["network-rebuild", "apply", String(plan.level), plan.token], timeout: nil) { result in
            self.receiveNetworkResult(result)
        }
    }

    private func receiveNetworkResult(_ result: CoreResult) {
        guard let value = Self.networkObject(result.output), let message = value["message"] as? String else {
            rejectTool("未收到完整的网络操作结果。请读取重建状态；启动保护暂不解除。")
            return
        }
        if let pending = value["pending"] as? Bool { networkPending = pending }
        networkCanRollback = value["canRollback"] as? Bool ?? networkCanRollback
        if !networkPending { networkCanRollback = false }
        toolOutput = message
        toolFailed = !result.succeeded || value["success"] as? Bool != true
        if networkPending { phase = .failed; lastCheckSummary = "待验收" }
    }

    func rollbackNetworkRebuild() {
        guard networkPending, networkCanRollback else { rejectTool("没有可以切回的旧位置。"); return }
        networkPlan = nil
        tool(["network-rebuild", "rollback"], timeout: nil) { result in self.receiveNetworkResult(result) }
    }

    func validateNetworkProtection() {
        guard networkPending else { rejectTool("当前没有待验收的网络重建。"); return }
        tool(["network-rebuild", "validate"], timeout: nil, reaudit: true) { result in
            self.receiveNetworkResult(result)
        }
    }

    private static func decodeNICLockReport(_ output: String) -> NICLockReport? {
        guard let start = output.firstIndex(of: "{"),
              let data = String(output[start...]).data(using: .utf8),
              let report = try? JSONDecoder().decode(NICLockReport.self, from: data),
              report.schema == 1, report.kind == "nic_lock" else {
            return nil
        }
        return report
    }

    private func applyNICLockReport(_ report: NICLockReport, succeeded: Bool) {
        nicLockLocked = report.locked
        if let allowLan = report.allowLan { nicLockAllowLan = allowLan }
        if let interfaces = report.interfaces { nicLockInterfaces = interfaces }
        if let proxyRoot = report.proxyRootReady { nicLockProxyRootReady = proxyRoot }
        if let tun = report.tunReady { nicLockTunReady = tun }
        toolOutput = report.message
        toolFailed = !succeeded || !report.success
    }

    func loadNICLockState() {
        tool(["nic-lock", "status"]) { result in
            guard let report = Self.decodeNICLockReport(result.output) else {
                self.rejectTool("无法读取物理网卡硬锁状态，请确认核心脚本已更新。")
                return
            }
            self.applyNICLockReport(report, succeeded: result.succeeded)
        }
    }

    func enableNICLock() {
        guard !isBusy, !checkingUpdate, !networkPending, coreAvailable() else { return }
        let allowFlag = nicLockAllowLan ? "1" : "0"
        let ownerPid = String(ProcessInfo.processInfo.processIdentifier)
        tool(["nic-lock", "on", "--allow-lan", allowFlag, "--owner-pid", ownerPid], timeout: nil) { result in
            guard let report = Self.decodeNICLockReport(result.output) else {
                self.rejectTool("开启物理网卡硬锁未返回有效结果，物理网卡保持原状。")
                return
            }
            self.applyNICLockReport(report, succeeded: result.succeeded)
        }
    }

    func disableNICLock(force: Bool = false, completion: ((Bool, String) -> Void)? = nil) {
        guard !isUnlockingNIC else { return }
        guard coreAvailable() else {
            let msg = "未找到核心脚本，请重启电脑自动恢复或确认核心脚本路径。"
            rejectTool(msg)
            completion?(false, msg)
            return
        }
        hideAfterSwitch?.cancel()
        isUnlockingNIC = true
        let ownsToolPanel = !toolRunning
        if ownsToolPanel {
            toolRunning = true
            toolFailed = false
            toolOutput = force ? "正在请求管理员权限强制清空物理网卡硬锁…" : "正在免密关闭物理网卡硬锁…"
        }
        let subcommand = force ? "force-off" : "off"
        run(["nic-lock", subcommand], timeout: force ? nil : 30) { result in
            self.isUnlockingNIC = false
            if ownsToolPanel { self.toolRunning = false }
            if let report = Self.decodeNICLockReport(result.output) {
                self.nicLockLocked = report.locked
                if let allowLan = report.allowLan { self.nicLockAllowLan = allowLan }
                if let interfaces = report.interfaces { self.nicLockInterfaces = interfaces }
                if let proxyRoot = report.proxyRootReady { self.nicLockProxyRootReady = proxyRoot }
                if let tun = report.tunReady { self.nicLockTunReady = tun }
                if ownsToolPanel {
                    self.toolOutput = report.message
                    self.toolFailed = !result.succeeded || !report.success
                }
                let unlocked = result.succeeded && report.success && !report.locked
                if unlocked { self.banner = "物理网卡硬锁已关闭" }
                completion?(unlocked, report.message)
            } else {
                let diskStillLocked = self.readDiskNICLockState() != nil
                self.nicLockLocked = diskStillLocked
                let msg = result.output.isEmpty ? "关闭物理网卡硬锁未返回结果。" : result.output
                if ownsToolPanel {
                    self.toolOutput = msg
                    self.toolFailed = !result.succeeded || diskStillLocked
                }
                completion?(result.succeeded && !diskStillLocked, msg)
            }
        }
    }

    func openIsolated(_ address: String) {
        guard !isBusy, !networkPending else { return }
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URLComponents(string: address), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), !(url.host ?? "").isEmpty,
              url.user == nil, url.password == nil, !address.contains("\n"), !address.contains("\r") else {
            rejectTool("请输入完整的 http 或 https 网址。")
            return
        }
        tool(["open-safe", address])
    }

    func diagnoseProxy(address: String, config: URL?) {
        guard !isBusy else { return }
        let summarize: (CoreResult) -> Void = { result in
            if let text = Self.proxySummary(result.output) { self.toolOutput = text }
        }
        if let config = config {
            tool(["diagnose-proxy", "--config", config.path], completed: summarize)
        } else {
            let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !address.isEmpty else { rejectTool("请输入代理地址或选择私有 JSON 配置。") ; return }
            tool(["diagnose-proxy"], environment: ["CLAUDE_SWITCHER_PROXY_URL": address], completed: summarize)
        }
    }

    static func proxySummary(_ output: String) -> String? {
        guard let start = output.firstIndex(of: "{"), let data = String(output[start...]).data(using: .utf8),
              let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              report["mode"] as? String == "proxy_diagnostics" else { return nil }
        if report["state"] as? String == "configuration_error" {
            return "代理配置无效：请确认协议、地址、端口或私有 JSON 内容。"
        }
        guard let checks = report["checks"] as? [[String: Any]], checks.count == 2 else { return nil }
        let lines = checks.map { check -> String in
            let name = check["name"] as? String == "claude_web" ? "Claude 网页" : "Claude API"
            guard check["transport_reached"] as? Bool == true else { return name + "：传输未确认，请检查代理和网络。" }
            let status = check["http_status"] as? Int ?? 0
            let access = status == 401 ? "，尚未认证" : (status == 403 || status == 407 ? "，访问受限" : "")
            return "\(name)：已收到响应（HTTP \(status)\(access)）"
        }
        return (lines + ["仅验证传输，未验证账号登录或完整防泄漏保护。"]).joined(separator: "\n")
    }

    func transferSnapshot(importing: Bool, account: String, file: URL, password: String, confirmation: String = "") {
        guard !isBusy else { return }
        guard Self.accountLetters.contains(account), account != current else {
            rejectTool("请选择当前未使用的 A–D 槽位。")
            return
        }
        guard importing ? !archived.contains(account) : archived.contains(account) else {
            rejectTool(importing ? "目标槽位已有存档，不能覆盖。" : "此槽位还没有归档快照。")
            return
        }
        guard !password.isEmpty, password.utf8.count <= 1024,
              !password.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" }),
              importing || (password.count >= 8 && password == confirmation) else {
            rejectTool(importing ? "请输入有效的镜像密码。" : "密码至少 8 位，两次输入须一致。")
            return
        }
        let args = importing ? ["snapshot-import", file.path, account, "--password-stdin"]
                             : ["snapshot-export", account, file.path, "--password-stdin"]
        // Do not terminate a disk-image operation midway through copy/mount/cleanup.
        tool(args, timeout: nil, input: Data((password + "\n").utf8), reloadStatus: importing)
    }

    func saveKeepPaths() {
        guard let data = try? JSONSerialization.data(withJSONObject: keepPaths, options: [.fragmentsAllowed]),
              let json = String(data: data, encoding: .utf8) else { return }
        tool(["set-keep-paths", json])
    }

    var supportsWebRTCPolicy: Bool { ["clash-verge", "flclash"].contains(currentClient) }

    func applyWebRTCPolicy() {
        guard !isBusy else { return }
        guard supportsWebRTCPolicy, ["proxy", "reject"].contains(webrtcPolicy) else {
            rejectTool("当前客户端不支持由切换器修改 WebRTC 策略，请在代理客户端中管理。")
            return
        }
        tool(["fix"], environment: ["WEBRTC_POLICY": webrtcPolicy], reaudit: true)
    }

    var aiPrompt: String {
        let home = NSHomeDirectory()
        let agents = home + "/.claude-switcher/AGENTS.md"
        let agentsLine = FileManager.default.fileExists(atPath: agents)
            ? "本机交接文档：\(agents)"
            : "本机交接文档：\(agents)（~/.claude-switcher 不存在或其中没有 AGENTS.md，请从仓库根目录读取 AGENTS.md）"
        return """
        这是「Claude 切换器」的 AI 交接提示词。请先完整阅读交接文档，再开始安装、配置或排障。

        仓库地址：https://github.com/anyun-hy/claude-switcher
        \(agentsLine)

        执行要求：
        1. 先读 AGENTS.md，按其中的安装步骤、验收标准与安全红线执行，不要只凭本段提示词猜测。
        2. 安装或排障时先跑环境审计：硬性安全项必须通过；只有显式配置的非关键项可跳过或降为警告，skip 不表示检查通过。
        3. 账号切换前先完全退出 Claude；账号快照按 AGENTS.md 的规则保留，不要改动 ~/.claude-switcher/accounts/ 的结构。
        4. 保镖等常驻脚本只放在 root 所有的系统目录，不要改回用户可写路径；需要变更时引导我重跑安装器。
        5. 不要未经我明确同意更新、覆盖或重装已安装版本（~/.local/bin、应用程序及旧版桌面 App、launchd 与系统目录），也不要执行 update 或安装器；先说明影响并征得同意。
        6. 检查新版本只运行 `~/.local/bin/claude-switch.sh update-check`，看到结果后先问我是否执行更新。
        7. 不要在日志、文档或回复里暴露我的出口 IP、代理地址或任何凭据。
        """
    }

    func switchTo(_ target: String) {
        guard !isBusy, !networkPending, Self.accountLetters.contains(target) else { return }
        hideAfterSwitch?.cancel()
        isBusy = true
        switchRequested = true
        // 常驻后旧检查可能已经过期。每次切换都重新审计，不使用落盘的旧结果放行。
        checkEnvironment { passed in
            guard passed else {
                self.switchRequested = false; self.isBusy = false
                return
            }
            self.performSwitch(target)
        }
    }

    private func performSwitch(_ target: String) {
        phase = .switching
        banner = "正在切换到账号 \(target)…"
        run(["switch", target], timeout: operationTimeout) { [self] result in
            let lines = result.output.split(separator: "\n").map(String.init)
            let failure = lines.first { $0.hasPrefix("FAIL:") }
            let success = lines.contains { $0.hasPrefix("OK:") || $0.hasPrefix("INFO:") }
            guard result.succeeded, failure == nil, success else {
                self.phase = .failed
                self.banner = failure.map { String($0.dropFirst(5)) } ?? (result.output.isEmpty ? "切换未返回成功结果，请重新检查" : result.output)
                self.switchRequested = false; self.isBusy = false
                return
            }
            let wasArchived = self.archived.contains(target)
            let prevArchived = self.archived
            let prevStamps = self.stamps
            var extra = ""
            if target != "A" && !wasArchived {
                extra = "\(target) 号首次使用：请在打开的 Claude 里登录 \(target) 账号，登录一次即可。"
            }
            let unchanged = lines.contains { $0.hasPrefix("INFO:") }
            if unchanged { extra = "" }
            // 切换过程中旧槽位刚完成归档落盘，立即重读一次 status 以刷新各卡槽已归档标记、体积与日期。
            self.run(["status"], timeout: self.checkTimeout) { statusResult in
                if !self.updateStatus(statusResult) {
                    self.archived = prevArchived
                    self.stamps = prevStamps
                }
                self.current = target
                self.phase = .done
                self.banner = unchanged ? "当前已是账号 \(target)" : "已切换到账号 \(target)"
                self.note = extra
                self.switchRequested = false; self.isBusy = false
                let hide = DispatchWorkItem { [weak self] in
                    guard let self = self, self.phase == .done, !self.isBusy else { return }
                    self.onSwitchCompleted?()
                    self.phase = .ready
                }
                self.hideAfterSwitch = hide
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: hide)
            }
        }
    }
}

// MARK: - Claude 风格外观

enum ClaudeTheme {
    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: Double((hex >> 16) & 255) / 255,
                           green: Double((hex >> 8) & 255) / 255,
                           blue: Double(hex & 255) / 255, alpha: 1)
        })
    }
    static let bgTop = adaptive(0xF6F5F1, 0x1E211F)
    static let bgBottom = bgTop
    static let card = adaptive(0xFFFEFC, 0x292D29)
    static let cardBorder = adaptive(0xDFE2DB, 0x444A43)
    static let divider = adaptive(0xEBEDE7, 0x3A403A)
    static let iconWell = adaptive(0xEFEFE9, 0x343A33)
    static let sidebar = adaptive(0xEEEFE9, 0x242823)
    static let ink = adaptive(0x292F29, 0xECEDE7)
    static let muted = adaptive(0x687166, 0xB0B9AD)
    static let terracotta = adaptive(0xB45A42, 0xDC947B)
    static let terracottaDeep = adaptive(0xA94E38, 0xE4A38D)
    static let terracottaTint = adaptive(0xF4E5DD, 0x44332B)
    static let onAccent = adaptive(0xFFFFFF, 0x242823)
    static let success = adaptive(0x326B4C, 0x92C5A2)
    static let warning = adaptive(0x94661D, 0xE1BA78)
    static let warningBorder = adaptive(0xE8D7B4, 0x645436)
    static let error = adaptive(0xB0463C, 0xF0A096)
}

// MARK: - Claude 优雅背景

struct ClaudeBackground: View {
    var body: some View {
        ClaudeTheme.bgTop
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - 辅助样式组件

struct ClaudeIconButton: View {
    let systemName: String
    let help: String
    var disabled: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(isHovered ? ClaudeTheme.ink : ClaudeTheme.muted)
                .frame(width: 36, height: 36)
                .background(isHovered ? ClaudeTheme.iconWell : ClaudeTheme.card.opacity(0.85))
                .clipShape(RoundedRectangle(cornerRadius: 7.5))
                .overlay(
                    RoundedRectangle(cornerRadius: 7.5)
                        .stroke(isHovered ? ClaudeTheme.cardBorder : ClaudeTheme.divider, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(help)
        .help(help)
        .onHover { isHovered = $0 }
    }
}

struct ClaudeActionStyle: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, 14)
            .frame(minHeight: 36)
            .foregroundColor(!isEnabled ? ClaudeTheme.muted : (primary ? ClaudeTheme.onAccent : ClaudeTheme.ink))
            .background(!isEnabled ? ClaudeTheme.iconWell : (primary ? ClaudeTheme.terracotta : ClaudeTheme.card))
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(primary ? Color.clear : ClaudeTheme.cardBorder))
            .opacity(configuration.isPressed && isEnabled ? 0.72 : 1)
    }
}

struct ClaudeSurface<Content: View>: View {
    var title: String
    var subtitle: String = ""
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !title.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundColor(ClaudeTheme.muted) }
                }
            }
            content
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(ClaudeTheme.cardBorder))
    }
}

extension RowState {
    var label: String {
        switch self { case .pending: return "检查中"; case .ok: return "通过"; case .warn: return "警告"; case .fail: return "未通过"; case .skip: return "已跳过" }
    }
    var color: Color {
        switch self { case .ok: return ClaudeTheme.success; case .warn: return ClaudeTheme.warning; case .fail: return ClaudeTheme.error; case .pending, .skip: return ClaudeTheme.muted }
    }
    var symbol: String {
        switch self { case .ok: return "checkmark.circle.fill"; case .warn: return "exclamationmark.triangle.fill"; case .fail: return "xmark.circle.fill"; case .skip: return "minus.circle"; case .pending: return "clock" }
    }
}

// MARK: - 视图

struct IPChangeSummary: View {
    let summary: String
    var changedAt: String? = nil
    var advice: IPChange.Advice? = nil
    let openDetails: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: RowState.warn.symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(ClaudeTheme.warning)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("出口 IP 已变化")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(ClaudeTheme.warning)
                Text(displayText)
                    .font(.caption)
                    .foregroundColor(ClaudeTheme.muted)
                if let advice {
                    HStack(spacing: 5) {
                        Image(systemName: advice.level.symbol)
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(advice.title)
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(advice.level.color)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: openDetails) {
                Label("查看对比", systemImage: "chevron.right")
            }
            .buttonStyle(ClaudeActionStyle())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(ClaudeTheme.warning.opacity(0.08))
    }

    private var displayText: String {
        if let changedAt, !changedAt.isEmpty, !summary.contains(changedAt) {
            return "\(summary)（最近：\(changedAt)）"
        }
        return summary
    }
}

struct ContentView: View {
    @ObservedObject var vm: VM
    var height: CGFloat = 760

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(alignment: .leading, spacing: 20) {
                header
                overview
                ScrollView {
                    HStack(alignment: .top, spacing: 20) {
                        checksCard.frame(maxWidth: .infinity)
                        VStack(spacing: 16) {
                            clientCard
                            if vm.coreMissing { setupCard }
                            else {
                                if vm.phase == .failed || vm.phase == .fixing { retryCard }
                                accountCard
                                claudeDesktopCard
                            }
                        }
                        .frame(width: 292)
                    }
                    .padding(1)
                }
                footer
            }
            .padding(24)
        }
        .font(.system(size: 13))
        .foregroundColor(ClaudeTheme.ink)
        .buttonStyle(ClaudeActionStyle())
        .tint(ClaudeTheme.terracottaDeep)
        .sheet(isPresented: $vm.showAIPrompt) { AIPromptSheet(text: vm.aiPrompt) }
        .sheet(isPresented: $vm.showSettingsSheet) { CheckSettingsView(vm: vm) }
        .sheet(isPresented: $vm.showToolsSheet) { ToolsView(vm: vm) }
        .sheet(item: $vm.activeNotice) { page in
            switch page {
            case .officialRelease:
                OfficialReleaseNoticeView(onAcknowledge: vm.acknowledgeOfficialReleaseNotice)
            case .security:
                NoticeView()
            }
        }
        .sheet(isPresented: $vm.showFingerprint) { FingerprintView(text: vm.fingerprint) }
        .sheet(isPresented: $vm.showIPHistory) { IPHistorySheet(vm: vm) }
        .sheet(isPresented: $vm.showUpdateSheet) { UpdateSheet(vm: vm) }
        .frame(minWidth: 860, idealWidth: 1060, maxWidth: .infinity,
               minHeight: 620, idealHeight: height, maxHeight: .infinity)
    }

    var summaryState: RowState {
        if vm.phase == .checking || vm.phase == .fixing || vm.phase == .switching { return .pending }
        if vm.phase == .failed { return .fail }
        if vm.rows.contains(where: { $0.state == .fail }) { return .fail }
        if vm.rows.contains(where: { $0.state == .warn }) { return .warn }
        if vm.rows.contains(where: { $0.state == .pending }) { return .pending }
        if vm.rows.contains(where: { $0.state == .skip }) { return .skip }
        return .ok
    }

    var summaryTitle: String {
        if vm.networkPending { return "网络重建后等待验收" }
        switch vm.phase {
        case .checking: return "正在检查环境"
        case .failed: return vm.coreMissing ? "需要安装核心脚本" : "环境检查未通过"
        case .switching: return "正在切换账号"
        case .fixing: return "正在修复环境"
        default:
            switch summaryState {
            case .warn: return "检查完成，有项目需要留意"
            case .skip: return "硬性检查通过，部分项目已跳过"
            case .ok: return "检查通过，可以选择账号"
            case .pending: return "等待检查结果"
            case .fail: return "环境检查未通过"
            }
        }
    }

    var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 23, weight: .medium))
                .foregroundColor(ClaudeTheme.terracottaDeep)
                .frame(width: 48, height: 48)
                .background(ClaudeTheme.terracottaTint)
                .clipShape(RoundedRectangle(cornerRadius: 14))
            VStack(alignment: .leading, spacing: 4) {
                Text("Claude 切换器").font(.system(size: 24, weight: .bold, design: .serif))
                Text("环境检查与账号启动").font(.caption).foregroundColor(ClaudeTheme.muted)
            }
            Spacer()
            Button { vm.refresh() } label: { Label("重新检查", systemImage: "arrow.clockwise") }
                .disabled(vm.isBusy)
            Button { vm.showToolsSheet = true } label: { Label("工具箱", systemImage: "square.grid.2x2") }
                .buttonStyle(ClaudeActionStyle(primary: true))
                .disabled(vm.isBusy || vm.checkingUpdate || vm.hasPresentedSheet)
            ClaudeIconButton(systemName: "gearshape", help: "检查设置与诊断日志", disabled: vm.hasPresentedSheet) { vm.showSettingsSheet = true }
        }
    }

    private var overview: some View {
        HStack(spacing: 16) {
            if summaryState == .pending {
                ProgressView().controlSize(.regular).frame(width: 28, height: 28)
            } else {
                Image(systemName: summaryState.symbol).font(.system(size: 26)).foregroundColor(summaryState.color)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(summaryTitle).font(.system(size: 16, weight: .semibold))
                Text("最近检查：\(vm.lastCheckSummary)").font(.caption).foregroundColor(ClaudeTheme.muted)
            }
            Spacer()
            ForEach([RowState.ok, .warn, .fail, .skip], id: \.label) { state in
                VStack(spacing: 4) {
                    Text("\(vm.rows.filter { $0.state == state }.count)")
                        .font(.system(size: 20, weight: .semibold, design: .rounded)).monospacedDigit()
                    Text(state.label).font(.caption2)
                }
                .foregroundColor(state.color)
                .frame(width: 52)
            }
        }
        .padding(20)
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(ClaudeTheme.cardBorder))
    }

    var checksCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("环境检查").font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("\(vm.rows.count) 项").font(.caption).foregroundColor(ClaudeTheme.muted)
                Button { vm.openIPHistory() } label: {
                    Label("IP 历史", systemImage: "clock.arrow.circlepath")
                }.disabled(vm.hasPresentedSheet || vm.coreMissing)
                 .help("查看最近 \(vm.ipHistoryRetentionDays) 天的出口 IP 变化记录（仅本地只读）")
                Button { vm.showFingerprint = true; vm.inspectFingerprint() } label: {
                    Label("设备指纹", systemImage: "waveform.path.ecg")
                }.disabled(vm.isBusy || vm.hasPresentedSheet)
            }.padding(.horizontal, 16).padding(.vertical, 10)
            Divider().overlay(ClaudeTheme.divider)
            ForEach(Array(vm.rows.enumerated()), id: \.element.id) { index, row in
                if row.name == IPChange.rowName, row.state == .warn,
                   let summary = vm.ipChange?.summary ?? vm.legacyIPComparison.map({ $0.components(separatedBy: "\n").first ?? $0 }) {
                    IPChangeSummary(summary: summary, changedAt: vm.ipChange?.changedAt,
                                    advice: vm.ipChange?.advice) {
                        vm.openIPHistory()
                    }
                } else {
                    HStack(spacing: 12) {
                        Image(systemName: row.icon)
                            .font(.system(size: 13)).foregroundColor(ClaudeTheme.muted)
                            .frame(width: 20)
                        Text(row.name).font(.system(size: 12.5, weight: .medium))
                            .frame(width: 116, alignment: .leading)
                        Text(row.detail.isEmpty ? "—" : row.detail)
                            .font(.system(size: 12))
                            .foregroundColor(row.state == .warn ? ClaudeTheme.warning : ClaudeTheme.muted)
                            .lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(row.name == "保镖在线" && !vm.guardLastEvent.isEmpty
                                  ? row.detail + "\n上次保护事件：" + vm.guardLastEvent : row.detail)
                        Label(row.state.label, systemImage: row.state.symbol)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(row.state.color)
                            .frame(width: 62, alignment: .leading)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 31)
                    .accessibilityElement(children: .combine)
                }
                if index < vm.rows.count - 1 {
                    Divider().overlay(ClaudeTheme.divider).padding(.leading, 48)
                }
            }
            cliVersionNoticeBar
        }
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(ClaudeTheme.cardBorder))
    }

    @ViewBuilder
    private var cliVersionNoticeBar: some View {
        if !vm.redundantVersions.isEmpty {
            VStack(spacing: 0) {
                Divider().overlay(ClaudeTheme.divider)
                HStack(spacing: 12) {
                    Image(systemName: "trash.circle.fill")
                        .font(.system(size: 20))
                        .foregroundColor(ClaudeTheme.terracottaDeep)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("内置 Claude Code 存在 \(vm.redundantVersions.count) 个历史版本残留")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(ClaudeTheme.ink)
                        Text("旧版本：\(vm.redundantVersions.joined(separator: ", "))（约占用 \(String(format: "%.1f", vm.redundantSizeMB)) MB）")
                            .font(.system(size: 11))
                            .foregroundColor(ClaudeTheme.muted)
                    }
                    Spacer()
                    Button {
                        vm.cleanRedundantVersions()
                    } label: {
                        if vm.isCleaningCli {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("一键清理").font(.system(size: 11, weight: .medium))
                        }
                    }
                    .buttonStyle(ClaudeActionStyle(primary: true))
                    .disabled(vm.isCleaningCli || vm.isBusy)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(ClaudeTheme.terracottaTint.opacity(0.35))
            }
        } else if !vm.cliCleanResultNotice.isEmpty {
            VStack(spacing: 0) {
                Divider().overlay(ClaudeTheme.divider)
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundColor(ClaudeTheme.success)
                    Text(vm.cliCleanResultNotice)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(ClaudeTheme.success)
                    Spacer()
                    if !vm.desktopAppVersion.isEmpty {
                        Text("桌面版 v\(vm.desktopAppVersion)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundColor(ClaudeTheme.muted)
                    }
                    if !vm.cliVersion.isEmpty && vm.cliVersion != "未知" {
                        Text("· 内置 Claude Code v\(vm.cliVersion)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundColor(ClaudeTheme.muted)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(ClaudeTheme.success.opacity(0.08))
            }
        } else {
            VStack(spacing: 0) {
                Divider().overlay(ClaudeTheme.divider)
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(ClaudeTheme.success)
                    if !vm.desktopAppVersion.isEmpty {
                        Text("桌面版")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(ClaudeTheme.ink)
                        Text("v\(vm.desktopAppVersion)")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(ClaudeTheme.terracottaDeep)
                        Text("·")
                            .font(.system(size: 12))
                            .foregroundColor(ClaudeTheme.muted)
                    }
                    Text("内置 Claude Code")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(ClaudeTheme.ink)
                    if !vm.cliVersion.isEmpty && vm.cliVersion != "未知" {
                        Text("v\(vm.cliVersion)")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(ClaudeTheme.terracottaDeep)
                    }
                    Spacer()
                    Text("版本管理正常 · 无冗余残留")
                        .font(.caption2)
                        .foregroundColor(ClaudeTheme.muted)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(ClaudeTheme.card)
            }
        }
    }

    var clientCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("代理客户端").font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 0)
                Picker("代理客户端", selection: Binding(get: { vm.currentClient }, set: { vm.setClient($0) })) {
                    ForEach(VM.clientChoices, id: \.key) { Text($0.label).tag($0.key) }
                }
                .labelsHidden().pickerStyle(.menu).frame(width: 142).controlSize(.regular)
                .disabled(vm.isBusy || vm.isSwitchingClient)
            }
            if vm.isSwitchingClient { Label("正在同步客户端…", systemImage: "clock").font(.caption) }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(ClaudeTheme.cardBorder))
    }

    var accountCard: some View {
        ClaudeSurface(title: "账号", subtitle: "每次启动前重新完成环境检查") {
            HStack {
                Text("当前账号").font(.caption).foregroundColor(ClaudeTheme.muted)
                Spacer()
                Text(VM.accountLetters.contains(vm.current) ? "账号 \(vm.current)" : "待确认")
                    .font(.system(size: 13, weight: .semibold)).foregroundColor(ClaudeTheme.terracottaDeep)
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(VM.accountLetters, id: \.self) { accountButton($0, subtitle: accountSubtitle($0)) }
            }
            HStack {
                Text("内置 Claude Code").font(.caption).foregroundColor(ClaudeTheme.muted)
                Spacer()
                Text(vm.cliVersion).font(.caption).foregroundColor(ClaudeTheme.terracottaDeep)
            }
            if vm.phase == .switching || vm.phase == .done {
                Text(vm.banner).font(.caption).foregroundColor(vm.phase == .done ? ClaudeTheme.success : ClaudeTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if !vm.note.isEmpty { Text(vm.note).font(.caption).foregroundColor(ClaudeTheme.warning) }
            }
        }
    }

    private var claudeDesktopCard: some View {
        let status: (label: String, detail: String, symbol: String, color: Color)
        switch (vm.isQuittingClaudeDesktop, vm.claudeDesktopStatus) {
        case (true, _):
            status = ("正在退出", "等待主程序和后台助手退出", "clock", ClaudeTheme.muted)
        case (false, .checking):
            status = ("检测中", "正在读取桌面进程状态", "clock", ClaudeTheme.muted)
        case (false, .unavailable):
            status = ("无法确认", "未能读取桌面进程状态", "questionmark.circle", ClaudeTheme.warning)
        case (false, .running(let background)):
            status = ("运行中", "主程序运行中 · 后台进程 \(background) 个", "circle.fill", ClaudeTheme.success)
        case (false, .backgroundOnly(let count)):
            status = ("仅后台运行", "主程序已退出 · 仍有 \(count) 个后台进程", "exclamationmark.triangle.fill", ClaudeTheme.warning)
        case (false, .stopped):
            status = ("已退出", "未检测到主程序或后台进程", "stop.circle", ClaudeTheme.muted)
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Claude 桌面版").font(.system(size: 13, weight: .semibold))
                if !vm.desktopAppVersion.isEmpty {
                    Text("v\(vm.desktopAppVersion)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(ClaudeTheme.terracottaDeep)
                }
                Spacer(minLength: 8)
                Label(status.label, systemImage: status.symbol)
                    .font(.system(size: 11, weight: .semibold)).foregroundColor(status.color)
            }
            Text(status.detail).font(.caption).foregroundColor(ClaudeTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            if !vm.desktopQuitMessage.isEmpty {
                Text(vm.desktopQuitMessage).font(.caption).foregroundColor(ClaudeTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button { vm.quitClaudeDesktop() } label: { Label("退出 Claude", systemImage: "power") }
                .disabled(!vm.canQuitClaudeDesktop)
                .help("正常退出 Claude 桌面版并结束残留的桌面助手")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(ClaudeTheme.cardBorder))
        .accessibilityElement(children: .contain)
        .help("读取 Claude.app 内的主程序和后台进程，不含单独运行的 Claude Code CLI。")
    }

    func accountSubtitle(_ t: String) -> String {
        if vm.current == t { return "当前" }
        guard vm.archived.contains(t) else { return "未初始化" }
        guard let stamp = vm.stamps[t] else { return "已建档" }
        return "已建档 · \(stamp.size) · \(shortDate(stamp.date))"
    }

    func shortDate(_ value: String) -> String {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4 else { return value }
        return "\(parts[1])-\(parts[2])"
    }

    func accountButton(_ t: String, subtitle: String) -> some View {
        Button { vm.switchTo(t) } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(t).font(.system(size: 24, weight: .medium, design: .serif))
                    Spacer()
                    if vm.current == t { Image(systemName: "checkmark.circle.fill").font(.caption) }
                }
                Text(subtitle).font(.system(size: 10.5)).lineLimit(2).frame(minHeight: 26, alignment: .topLeading)
            }
            .foregroundColor(vm.current == t ? ClaudeTheme.terracottaDeep : ClaudeTheme.ink)
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(vm.current == t ? ClaudeTheme.terracottaTint : ClaudeTheme.iconWell)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(vm.current == t ? ClaudeTheme.terracotta.opacity(0.4) : Color.clear))
        }
        .buttonStyle(.plain)
        .disabled(vm.isBusy || vm.phase == .failed || vm.phase == .checking || vm.coreMissing)
        .opacity(vm.isBusy || vm.phase == .failed || vm.phase == .checking || vm.coreMissing ? 0.5 : 1)
        .accessibilityLabel("账号 \(t)，\(subtitle)")
        .help(vm.current == t ? "启动当前账号" : "切换到账号 \(t)")
    }

    var setupCard: some View {
        ClaudeSurface(title: "需要安装核心脚本", subtitle: "安装完成后重新检查") {
            Text(vm.banner).font(.caption).foregroundColor(ClaudeTheme.muted)
            Button("打开安装说明") { openURL("https://github.com/anyun-hy/claude-switcher#安装") }
        }
    }

    private func openURL(_ text: String) {
        if let url = URL(string: text) { NSWorkspace.shared.open(url) }
    }

    var retryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if vm.phase == .fixing { ProgressView().controlSize(.small) }
                Text(vm.phase == .fixing ? "正在修复" : "检查未通过")
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 0)
                Button("一键修复") { vm.fixAll() }.buttonStyle(ClaudeActionStyle(primary: true))
                Button("重查") { vm.refresh() }
            }
            .controlSize(.small)
            .disabled(vm.isBusy)
            if !vm.banner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(vm.banner).font(.caption).foregroundColor(ClaudeTheme.error)
                    .lineLimit(2).truncationMode(.tail).help(vm.banner)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(ClaudeTheme.cardBorder))
    }

    var footer: some View {
        HStack(spacing: 16) {
            Label("硬性安全项必须通过；跳过不表示通过", systemImage: "lock.shield")
                .font(.system(size: 11)).foregroundColor(ClaudeTheme.muted)
            Spacer()
            Menu("关于") {
                Button("官方版本免费与举报") { vm.presentNotice(.officialRelease) }
                Button("安全防护体系公告") { vm.presentNotice(.security) }
            }
            .fixedSize()
            .disabled(vm.hasPresentedSheet)
            .help("官方版本免费与举报 · 安全防护体系公告")
            Button("AI 交接") { vm.showAIPrompt = true }
                .disabled(vm.hasPresentedSheet)
            Button("检查更新") { vm.checkUpdate(); vm.showUpdateSheet = true }
                .disabled(vm.isBusy || vm.checkingUpdate || vm.hasPresentedSheet)
        }
        .font(.caption)
        .buttonStyle(.plain)
        .foregroundColor(ClaudeTheme.muted)
    }
}

// MARK: - 检查设置与诊断

struct ToolsView: View {
    @ObservedObject var vm: VM
    @Environment(\.dismiss) private var dismiss
    @State private var section = "cli"
    @State private var project: URL?
    @State private var importing = false
    @State private var account = "B"
    @State private var password = ""
    @State private var repeatedPassword = ""
    @State private var address = ""
    @State private var proxyAddress = ""
    @State private var proxyConfig: URL?
    @State private var pending: Confirmation?
    @State private var networkAcknowledged = false

    static let destinations: [(id: String, title: String, icon: String, subtitle: String)] = [
        ("cli", "Claude Code", "terminal", "检查命令行环境，选择项目并启动会话。"),
        ("snapshot", "加密账号快照", "externaldrive", "在不同设备之间迁移已归档的桌面账号。"),
        ("region", "地区设置", "globe.asia.australia", "更换国家节点后，重新锁定地区目标。"),
        ("proxy", "代理诊断", "network", "通过指定代理检查 Claude 网页与 API 的传输。"),
        ("niclock", "物理网卡硬锁", "lock.shield", "内核级阻断非白名单进程直连物理网卡（默认关闭，随时可关）。"),
        ("rebuild", "Mac 网络重建", "arrow.triangle.2.circlepath", "分级刷新、复位或重建整台 Mac 的系统网络。"),
        ("browser", "隔离浏览器", "safari", "用独立的临时浏览器会话打开链接。"),
        ("keep", "跨账号保留", "doc.on.doc", "管理切换账号时共享的通用文件。"),
        ("policy", "WebRTC 策略", "waveform.path", "为支持的客户端选择 UDP 修复策略。")
    ]

    private enum Confirmation: String, Identifiable {
        case region, policy, keep, networkApply, networkRollback, nicLockEnable
        var id: String { rawValue }
    }

    init(vm: VM, initialSection: String = "cli") {
        self.vm = vm
        _section = State(initialValue: initialSection == "network" ? "region" : initialSection)
    }

    private var destination: (id: String, title: String, icon: String, subtitle: String) {
        Self.destinations.first { $0.id == section } ?? Self.destinations[0]
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(ClaudeTheme.cardBorder).frame(width: 1)
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(destination.title).font(.system(size: 24, weight: .bold, design: .serif))
                        Text(destination.subtitle).font(.system(size: 12)).foregroundColor(ClaudeTheme.muted)
                    }
                    Spacer()
                    ClaudeIconButton(systemName: "xmark", help: "关闭工具箱", disabled: vm.toolRunning) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            switch section {
                            case "cli": cliSection
                            case "snapshot": snapshotSection
                            case "region": regionSection
                            case "proxy": proxySection
                            case "niclock": nicLockSection
                            case "rebuild": networkSection
                            case "browser": browserSection
                            case "policy": policySection
                            default: keepSection
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(1)
                        .disabled(section != "niclock" && (vm.isBusy || vm.checkingUpdate || vm.coreMissing))
                    }
                    .onChange(of: vm.networkPlan?.token) { token in
                        if section == "rebuild", token != nil, !vm.networkPending {
                            scroll.scrollTo("network-plan", anchor: .top)
                        }
                    }
                    .onAppear {
                        if section == "rebuild", vm.networkPlan != nil, !vm.networkPending {
                            DispatchQueue.main.async { scroll.scrollTo("network-plan", anchor: .top) }
                        }
                    }
                }
                resultPanel
            }
            .padding(24)
            .background(ClaudeTheme.bgTop)
        }
        .frame(width: 900, height: 700)
        .font(.system(size: 13))
        .foregroundColor(ClaudeTheme.ink)
        .buttonStyle(ClaudeActionStyle())
        .tint(ClaudeTheme.terracottaDeep)
        .controlSize(.large)
        .interactiveDismissDisabled(vm.toolRunning || vm.isUnlockingNIC)
        .onAppear {
            if section == "rebuild" { vm.loadNetworkState() }
            else if section == "niclock" { vm.loadNICLockState() }
            else { vm.loadTools() }
        }
        .onChange(of: section) {
            if $0 == "rebuild" { vm.loadNetworkState() }
            else if $0 == "niclock" { vm.loadNICLockState() }
        }
        .onChange(of: vm.networkLevel) { _ in networkAcknowledged = false }
        .onDisappear { password = ""; repeatedPassword = ""; proxyAddress = "" }
        .alert(item: $pending) { action in
            switch action {
            case .networkApply:
                return Alert(title: Text("执行第 \(vm.networkLevel) 层网络重置？"),
                             message: Text("将修改预检清单中的全机网络服务，可能断网。Wi-Fi 已保存网络、密码和自动加入偏好保留。第 3 层将建立新位置并使用 DHCP／自动 IPv6；原位置保留供回退。恢复代理并验收前，切换器不会启动 Claude。"),
                             primaryButton: .destructive(Text("确认并请求授权")) { vm.applyNetworkRebuild(confirmed: networkAcknowledged); networkAcknowledged = false },
                             secondaryButton: .cancel())
            case .networkRollback:
                return Alert(title: Text("切回旧网络位置？"),
                             message: Text("请先退出代理／VPN 软件。切回后仍需重新检查保护环境，不会自动启动 Claude。"),
                             primaryButton: .default(Text("切回旧位置")) { vm.rollbackNetworkRebuild() },
                             secondaryButton: .cancel())
            case .region:
                return Alert(title: Text("按当前出口重设地区？"),
                             message: Text("将探测当前出口，修改目标国家、系统地区格式和时区，并同步时区看门狗。可能请求管理员授权；完成后会重新检查。"),
                             primaryButton: .default(Text("重设地区")) { vm.resetRegion() }, secondaryButton: .cancel())
            case .policy:
                return Alert(title: Text("应用 WebRTC 策略并修复？"),
                             message: Text("将调用一键修复，可能修改当前客户端的规则、重启代理并请求管理员授权。拒绝 UDP 策略可能影响语音、视频或 P2P。"),
                             primaryButton: .default(Text("应用并修复")) { vm.applyWebRTCPolicy() }, secondaryButton: .cancel())
            case .keep:
                return Alert(title: Text("保存跨账号保留列表？"),
                             message: Text("列出的文件将在以后切换账号时共享。请只保留通用配置，不要加入登录凭据、Cookie、设备标识或缓存。留空表示关闭。"),
                             primaryButton: .default(Text("保存列表")) { vm.saveKeepPaths() }, secondaryButton: .cancel())
            case .nicLockEnable:
                return Alert(title: Text("开启物理网卡硬锁？"),
                             message: Text("将在 macOS 内核防火墙（pf）内存锚点中拦截非 root 普通软件直连物理网卡，0 毫秒防止代理掉线瞬间漏真实 IP。\n\n• 随时点击「立即关闭」即可免密秒关\n• 退出 Claude 切换器或重启电脑时 100% 自动解锁"),
                             primaryButton: .default(Text("开启硬锁")) { vm.enableNICLock() }, secondaryButton: .cancel())
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 10) {
                Image(systemName: "square.grid.2x2.fill").font(.title3).foregroundColor(ClaudeTheme.terracottaDeep)
                Text("工具箱").font(.system(size: 18, weight: .semibold, design: .serif))
            }.padding(.horizontal, 12)
            VStack(spacing: 5) {
                ForEach(Self.destinations, id: \.id) { item in
                    Button { section = item.id } label: {
                        HStack(spacing: 10) {
                            Image(systemName: item.icon).frame(width: 18)
                            Text(item.title).font(.system(size: 13, weight: section == item.id ? .semibold : .regular))
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12).frame(height: 42)
                        .foregroundColor(section == item.id ? ClaudeTheme.terracottaDeep : ClaudeTheme.ink)
                        .background(section == item.id ? ClaudeTheme.terracottaTint : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(section == item.id ? .isSelected : [])
                }
            }
            Spacer()
            VStack(alignment: .leading, spacing: 8) {
                Text("当前工作环境").font(.system(size: 10, weight: .semibold)).foregroundColor(ClaudeTheme.muted)
                Label(VM.accountLetters.contains(vm.current) ? "桌面账号 \(vm.current)" : "账号待确认", systemImage: "person.crop.circle")
                Label(VM.clientChoices.first { $0.key == vm.currentClient }?.label ?? "客户端待确认", systemImage: "network")
            }
            .font(.caption).padding(12)
            Divider()
            Button("刷新工具配置") { vm.loadTools() }
                .disabled(vm.isBusy || vm.checkingUpdate)
                .font(.caption).padding(.horizontal, 12)
        }
        .padding(.horizontal, 12).padding(.vertical, 24)
        .frame(width: 188)
        .background(ClaudeTheme.sidebar)
    }

    private var resultPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if vm.toolRunning { ProgressView().controlSize(.small) }
                else { Image(systemName: vm.toolFailed ? "exclamationmark.circle" : "text.alignleft") }
                Text(vm.toolRunning ? "正在执行，请稍候" : (vm.toolFailed ? "操作未完成" : "最近一次操作"))
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if vm.toolRunning { Text("完成后在这里显示结果").font(.caption) }
            }
            .foregroundColor(vm.toolFailed ? ClaudeTheme.error : ClaudeTheme.muted)
            ScrollView {
                Text(vm.coreMissing ? "请先在主窗口安装核心脚本，再使用这些工具。" : (vm.toolOutput.isEmpty ? "选择功能并执行后，这里会显示结果。" : vm.toolOutput))
                    .font(.system(size: 12, design: .monospaced)).lineSpacing(4)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 86)
        }
        .padding(16)
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(vm.toolFailed ? ClaudeTheme.warningBorder : ClaudeTheme.cardBorder))
    }

    private func description(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).lineSpacing(3).foregroundColor(ClaudeTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var cliSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            ClaudeSurface(title: "安装与账号", subtitle: "CLI 槽位表示目录映射，不代表已登录") {
                HStack {
                    Button("检查安装与版本") { vm.inspectCLI() }
                    Button("查看当前 CLI 槽位") { vm.inspectCLISlot() }
                }
                description("B–D 的 CLI 需要分别登录；桌面账号快照不包含独立 CLI 数据。")
            }
            ClaudeSurface(title: "打开项目") {
                HStack(spacing: 12) {
                    Image(systemName: "folder").font(.title3).foregroundColor(ClaudeTheme.muted)
                    Text(project?.path ?? "尚未选择项目文件夹")
                        .font(.system(size: 12)).lineLimit(2).textSelection(.enabled).help(project?.path ?? "")
                    Spacer()
                    Button("选择文件夹…") { project = selectFile(directory: true) ?? project }
                }
                HStack {
                    Button("启动 Claude Code") { if let project = project { vm.launchCLI(project: project, resume: false) } }
                        .buttonStyle(ClaudeActionStyle(primary: true))
                    Button("选择历史会话") { if let project = project { vm.launchCLI(project: project, resume: true) } }
                }.disabled(project == nil)
                description("对话和登录在终端完成。首次可能需要允许控制终端，启动前仍执行环境检查。")
            }
        }
    }

    private var snapshotSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            ClaudeSurface(title: importing ? "导入加密快照" : "导出加密快照") {
                Picker("操作", selection: $importing) {
                    Text("导出快照").tag(false)
                    Text("导入快照").tag(true)
                }.pickerStyle(.segmented).labelsHidden()
                Picker("账号槽位", selection: $account) {
                    ForEach(VM.accountLetters, id: \.self) { slot in
                        Text("账号 \(slot) · \(slot == vm.current ? "当前" : (vm.archived.contains(slot) ? "已归档" : "未归档"))").tag(slot)
                    }
                }
                description(importing
                    ? "目标须为当前未使用的空槽位，且与镜像的账号标记一致。不会覆盖已有快照。"
                    : "只能导出当前未使用的已归档槽位。当前账号需先在主窗口切换到其他账号。")
                VStack(alignment: .leading, spacing: 8) {
                    Text(importing ? "镜像密码" : "设置镜像密码").font(.system(size: 12, weight: .medium))
                    SecureField(importing ? "输入镜像密码" : "至少 8 位", text: $password)
                    if !importing { SecureField("再次输入密码", text: $repeatedPassword) }
                }
                Button(importing ? "选择镜像并导入…" : "选择位置并导出…") { transferSnapshot() }
                    .buttonStyle(ClaudeActionStyle(primary: true))
                    .disabled(account == vm.current || (importing ? vm.archived.contains(account) : !vm.archived.contains(account)) || password.isEmpty || (!importing && (password.count < 8 || password != repeatedPassword)))
            }
            description("macOS 加密 DMG · 密码无法找回 · 不包含独立 CLI 数据。导入或导出期间请等待完成。")
        }
        .textFieldStyle(.roundedBorder)
        .onChange(of: importing) { _ in password = ""; repeatedPassword = "" }
    }

    private var regionSection: some View {
        ClaudeSurface(title: "当前地区目标") {
            Label(vm.regionTarget, systemImage: "globe.asia.australia")
                .font(.system(size: 15, weight: .medium)).textSelection(.enabled)
            description("更换其他国家的代理节点后，按当前出口重新锁定国家、时区与地区格式。")
            Divider()
            description("将修改系统地区设置，并可能请求管理员授权。操作完成后自动重新检查环境。")
            Button("按当前出口重设地区…") { pending = .region }
                .buttonStyle(ClaudeActionStyle(primary: true))
        }
    }

    private var browserSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            ClaudeSurface(title: "打开链接", subtitle: "支持 http 和 https") {
                TextField("https://…", text: $address).accessibilityLabel("要隔离打开的网址")
                Button("隔离打开链接") { vm.openIsolated(address); address = "" }
                    .buttonStyle(ClaudeActionStyle(primary: true)).disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                description("使用独立的临时浏览器配置。退出隔离浏览器后清理本次会话，不保留本次登录。")
            }
            ClaudeSurface(title: "Web 指纹检测", subtitle: "补充 Canvas 与 WebGL 的浏览器检测") {
                Button("打开 Web 指纹检测页") { vm.openIsolated("https://yoursjeyo.github.io/claude-switcher/") }
            }
        }.textFieldStyle(.roundedBorder)
    }

    private var networkSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            ClaudeSurface(title: "保留 Wi-Fi 连接信息", subtitle: "覆盖整台 Mac 的系统网络服务") {
                Label("已保存网络、密码和自动加入偏好始终保留", systemImage: "lock.shield")
                    .font(.system(size: 13, weight: .medium))
                description("不忽略 Wi-Fi，不清空钥匙串，不删除代理订阅、节点或 Claude 账号。执行前请正常退出 Claude 和 Claude Code。")
            }
            if vm.networkPending {
                ClaudeSurface(title: "网络操作待验收", subtitle: "普通联网与代理保护分别检查") {
                    description("先恢复网络，再重新开启代理、TUN 和原有安全设置。完成检查前，启动和账号切换保持锁定；关闭窗口或重启切换器不会解除锁定。")
                    HStack {
                        Button("检查保护环境") { vm.validateNetworkProtection() }
                            .buttonStyle(ClaudeActionStyle(primary: true))
                        if vm.networkCanRollback {
                            Button("切回旧位置…") { pending = .networkRollback }
                        }
                    }
                    Button("重新读取重建状态") { vm.loadNetworkState() }
                }
            }
            ClaudeSurface(title: "选择重置深度", subtitle: "层级不会自动升级，预检不会修改网络") {
                Picker("重置层级", selection: $vm.networkLevel) {
                    Text("1 · 连接刷新 — 按原有配置重新连接").tag(1)
                    Text("2 · 参数复位 — 清除全机手动 DNS 与代理设置").tag(2)
                    Text("3 · 深度重建 — 新网络位置与默认网络服务").tag(3)
                }
                .pickerStyle(.radioGroup)
                .disabled(vm.networkPending)
                if vm.networkLevel == 3 {
                    description("第 3 层将 IPv4 改为 DHCP、IPv6 改为自动配置，并保留旧位置供回退。静态地址和特殊虚拟服务可能需要手动重新配置。恢复 Claude 保护前仍须按原有要求处理 IPv6。")
                }
                HStack {
                    Button("只读预检") { networkAcknowledged = false; vm.previewNetworkRebuild() }
                        .buttonStyle(ClaudeActionStyle(primary: true))
                        .disabled(vm.networkPending)
                    Button("打开系统网络设置") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.network") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }
            if let plan = vm.networkPlan {
                ClaudeSurface(title: "本次执行清单", subtitle: "当前位置：\(plan.location) · \(plan.services.count) 个服务") {
                    ForEach(plan.services) { service in
                        HStack {
                            Label(service.name, systemImage: service.device == "en0" ? "network" : "cable.connector")
                            Spacer()
                            Text("\(service.device) · \(service.enabled ? "启用" : "停用")")
                                .font(.system(size: 11, design: .monospaced)).foregroundColor(ClaudeTheme.muted)
                        }
                    }
                    Divider()
                    Text("自动处理").font(.system(size: 12, weight: .semibold))
                    networkLines(plan.automatic, symbol: "arrow.triangle.2.circlepath", color: ClaudeTheme.ink)
                    Text("需要手动处理／确认").font(.system(size: 12, weight: .semibold))
                    networkLines(plan.manual, symbol: "hand.raised", color: ClaudeTheme.muted)
                    if !plan.blocked.isEmpty {
                        Divider()
                        networkLines(plan.blocked, symbol: "exclamationmark.triangle", color: ClaudeTheme.error)
                    }
                    Toggle("我已核对清单，了解断网和参数变化，并确认保留 Wi-Fi 信息",
                           isOn: $networkAcknowledged)
                        .toggleStyle(.checkbox)
                        .disabled(!plan.canApply)
                    Button("执行第 \(plan.level) 层重置…") { pending = .networkApply }
                        .buttonStyle(ClaudeActionStyle(primary: true))
                        .disabled(!plan.canApply || !networkAcknowledged || vm.networkPending)
                }
                .id("network-plan")
            }
        }
    }

    private func networkLines(_ lines: [String], symbol: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Label(line, systemImage: symbol)
                    .font(.system(size: 12)).foregroundColor(color)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var nicLockSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            ClaudeSurface(
                title: vm.nicLockLocked ? "硬锁运行中 · 物理网卡已受内核保护" : "硬锁已关闭（默认不启用）",
                subtitle: vm.nicLockInterfaces.isEmpty ? "物理网卡待识别" : "目标物理网卡：\(vm.nicLockInterfaces.joined(separator: ", "))"
            ) {
                HStack(spacing: 12) {
                    Label(vm.nicLockLocked ? "已开启内核 pf 锚点拦截" : "当前未拦截物理网卡",
                          systemImage: vm.nicLockLocked ? "lock.shield.fill" : "lock.open")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(vm.nicLockLocked ? ClaudeTheme.success : ClaudeTheme.muted)
                    Spacer()
                    Button("刷新状态") { vm.loadNICLockState() }
                        .disabled(vm.isBusy || vm.isUnlockingNIC || vm.coreMissing)
                }
                if vm.nicLockLocked || vm.hasActiveNICLock {
                    HStack(spacing: 10) {
                        Button("立即关闭物理网卡硬锁") { vm.disableNICLock(force: false) }
                            .buttonStyle(ClaudeActionStyle(primary: true))
                            .disabled(vm.isUnlockingNIC || vm.coreMissing)
                        Button("管理员强制清空") { vm.disableNICLock(force: true) }
                            .disabled(vm.isUnlockingNIC || vm.coreMissing)
                    }
                    description("关闭无需再次输入密码（约 0.2 秒生效）。当你退出 Claude 切换器、切换器异常闪退或重启 Mac 时，内核锁也会自动清空。")
                } else {
                    HStack(spacing: 16) {
                        Label(vm.nicLockProxyRootReady ? "root 代理内核已就绪" : "需 root 服务模式代理内核",
                              systemImage: vm.nicLockProxyRootReady ? "checkmark.circle.fill" : "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundColor(vm.nicLockProxyRootReady ? ClaudeTheme.success : ClaudeTheme.warning)
                        Label(vm.nicLockTunReady ? "TUN 虚拟网卡在线" : "需开启 TUN 虚拟网卡",
                              systemImage: vm.nicLockTunReady ? "checkmark.circle.fill" : "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundColor(vm.nicLockTunReady ? ClaudeTheme.success : ClaudeTheme.warning)
                    }
                    Toggle("放行局域网通信（路由器网关、本地设备与打印机）", isOn: $vm.nicLockAllowLan)
                        .toggleStyle(.checkbox)
                        .disabled(vm.isBusy || vm.isUnlockingNIC || vm.coreMissing)
                    HStack(spacing: 10) {
                        Button("开启物理网卡硬锁…") { pending = .nicLockEnable }
                            .buttonStyle(ClaudeActionStyle(primary: true))
                            .disabled(vm.isBusy || vm.checkingUpdate || vm.networkPending || vm.coreMissing
                                      || !vm.nicLockProxyRootReady || !vm.nicLockTunReady)
                        Button("管理员强制清空残留") { vm.disableNICLock(force: true) }
                            .disabled(vm.isUnlockingNIC || vm.coreMissing)
                    }
                    description("仅放行 root 代理内核访问物理网卡，所有普通软件只能走 TUN 虚拟隧道；Claude 等应用无法探测到此系统内核规则，也不会修改代理自身配置。")
                }
            }
            ClaudeSurface(title: "安全与恢复保障", subtitle: "三重解锁机制确保不会把电脑锁死") {
                description("1. 随时一键免密关闭：开启后可在工具箱或顶部盾牌菜单随时一键关闭。\n2. 退出切换器必关锁：退出 Claude 切换器前自动解除并核验，即使切换器被强制结束也会在 0.2 秒内自动清空规则。\n3. 内存态不写死开机：不改动 /etc/pf.conf，重启电脑 100% 自动恢复原状。")
            }
        }
    }

    private var proxySection: some View {
        ClaudeSurface(title: "指定诊断入口", subtitle: "填写代理地址，或选择包含代理地址的私有 JSON 文件") {
            VStack(alignment: .leading, spacing: 8) {
                Text("代理地址").font(.system(size: 12, weight: .medium))
                SecureField("协议://地址:端口", text: $proxyAddress)
                    .disabled(proxyConfig != nil).accessibilityLabel("用于诊断的代理地址")
            }
            HStack {
                Button("选择私有 JSON…") { proxyConfig = selectFile(directory: false, types: [.json]) ?? proxyConfig }
                if let config = proxyConfig {
                    Label(config.lastPathComponent, systemImage: "doc").font(.caption).lineLimit(1)
                    Button("清除文件") { proxyConfig = nil }
                }
            }
            Divider()
            description("只测试 Claude 网页和 API 的网络传输。401 表示尚未认证，403 表示访问受限，均不代表账号已可用。")
            Button("开始诊断") { vm.diagnoseProxy(address: proxyAddress, config: proxyConfig); proxyAddress = "" }
                .buttonStyle(ClaudeActionStyle(primary: true))
                .disabled(proxyConfig == nil && proxyAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.textFieldStyle(.roundedBorder)
    }

    private var policySection: some View {
        ClaudeSurface(title: "UDP 修复策略") {
            if !vm.supportsWebRTCPolicy {
                Label("当前客户端需自行管理规则", systemImage: "info.circle")
                    .font(.system(size: 13, weight: .medium)).foregroundColor(ClaudeTheme.warning)
                description("此入口仅适用于 Clash Verge 和 FlClash。切换器不会通过这里改写 TAG 等客户端的规则。")
            }
            VStack(alignment: .leading, spacing: 16) {
                Picker("UDP 策略", selection: $vm.webrtcPolicy) {
                    Text("走代理 · 保留通话能力").tag("proxy")
                    Text("拒绝相关端口 · 可能影响通话").tag("reject")
                }.pickerStyle(.radioGroup)
                Button("应用策略并修复…") { pending = .policy }
                    .buttonStyle(ClaudeActionStyle(primary: true))
            }.disabled(!vm.supportsWebRTCPolicy)
            description("应用会执行一键修复，可能修改规则、重启代理并请求管理员授权，结束后重新检查环境。")
        }
    }

    private var keepSection: some View {
        ClaudeSurface(title: "保留路径", subtitle: "每行一个相对于 Claude 数据目录的路径；留空关闭") {
            TextEditor(text: $vm.keepPaths)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8).frame(height: 150)
                .background(ClaudeTheme.bgTop)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(ClaudeTheme.cardBorder))
                .accessibilityLabel("跨账号保留路径列表")
            description("例如 settings.json、skills/。仅共享通用配置，不要加入登录凭据、Cookie、设备标识或缓存。绝对路径、.. 和符号链接会被拒绝。")
            HStack {
                Button("保存保留列表…") { pending = .keep }.buttonStyle(ClaudeActionStyle(primary: true))
                Text("从下次切换开始生效").font(.caption).foregroundColor(ClaudeTheme.muted)
            }
        }
    }

    private func selectFile(directory: Bool, types: [UTType]? = nil) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = directory
        panel.canChooseFiles = !directory
        panel.allowsMultipleSelection = false
        if let types = types { panel.allowedContentTypes = types }
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func transferSnapshot() {
        let destination: URL?
        if importing {
            destination = selectFile(directory: false, types: [.diskImage])
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "account-\(account.lowercased()).dmg"
            panel.allowedContentTypes = [.diskImage]
            panel.canCreateDirectories = true
            destination = panel.runModal() == .OK ? panel.url : nil
        }
        guard let destination = destination else { return }
        vm.transferSnapshot(importing: importing, account: account, file: destination,
                            password: password, confirmation: repeatedPassword)
        password = ""; repeatedPassword = ""
    }
}

struct CheckSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var vm: VM

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("检查设置").font(.system(size: 24, weight: .bold, design: .serif))
                        Text("硬性检查始终执行；跳过不表示通过").font(.caption).foregroundColor(ClaudeTheme.muted)
                    }
                    Spacer()
                    ClaudeIconButton(systemName: "xmark", help: "关闭检查设置") { dismiss() }
                }
                ScrollView {
                    VStack(spacing: 16) {
                        ClaudeSurface(title: "可选检查", subtitle: "关闭后停止对应探测，并显示为“已跳过”") {
                            ForEach(VM.optionalChecks, id: \.key) { item in
                                HStack {
                                    Text(item.label)
                                    Spacer()
                                    Text(vm.disabledChecks.contains(item.key) ? "关闭" : "开启")
                                        .font(.caption).foregroundColor(ClaudeTheme.muted)
                                    Toggle(item.label, isOn: Binding(
                                        get: { !vm.disabledChecks.contains(item.key) },
                                        set: { enabled in
                                            if enabled { vm.disabledChecks.remove(item.key) }
                                            else { vm.disabledChecks.insert(item.key) }
                                        }
                                    ))
                                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                                }
                            }
                        }
                        ClaudeSurface(title: "失败处理与日志") {
                            HStack {
                                Text("将非关键项失败降为警告")
                                Spacer()
                                Toggle("将非关键项失败降为警告", isOn: $vm.allowOptionalFailures)
                                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                            }
                            Text("仅影响上面的六项；代理、TUN、出口国家、保镖等硬性检查始终强制执行。")
                                .font(.caption).foregroundColor(ClaudeTheme.muted)
                            Divider()
                            HStack {
                                Text("记录脱敏客户端日志")
                                Spacer()
                                Toggle("记录脱敏客户端日志", isOn: $vm.loggingEnabled)
                                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                            }
                            Text("仅记录操作、耗时和状态，不包含 IP、凭据、账号内容或代理配置。")
                                .font(.caption).foregroundColor(ClaudeTheme.muted)
                            Button("导出脱敏诊断日志…") { vm.exportDiagnostics() }.disabled(vm.settingsBusy)
                        }
                        ClaudeSurface(title: "空闲自动退出（Claude 桌面版）", subtitle: "仅监控桌面版，不影响终端 Claude Code CLI") {
                            Picker("无活动自动退出", selection: Binding(
                                get: { vm.idleAutoQuitOption },
                                set: { vm.setIdleAutoQuit($0) }
                            )) {
                                ForEach(IdleAutoQuitOption.allCases) { option in
                                    Text(option.label).tag(option)
                                }
                            }
                            .pickerStyle(.segmented)
                            if !vm.idleAutoQuitStatusLine.isEmpty {
                                Text(vm.idleAutoQuitStatusLine)
                                    .font(.caption)
                                    .foregroundColor(ClaudeTheme.ink)
                            }
                            if !vm.lastAutoQuitSummary.isEmpty {
                                Text(vm.lastAutoQuitSummary)
                                    .font(.caption2)
                                    .foregroundColor(ClaudeTheme.muted)
                            }
                            Text("立即生效，仅在切换器常驻菜单栏运行期间生效。连续无界面交互且未检测到会话进程活跃达到设定时长后温和退出；若常有超过 5 分钟的服务端静默等待任务，建议选择 10 或 30 分钟。")
                                .font(.caption)
                                .foregroundColor(ClaudeTheme.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }.padding(1)
                }
                if !vm.settingsMessage.isEmpty {
                    Text(vm.settingsMessage).font(.caption).foregroundColor(ClaudeTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("恢复默认选项") { vm.restoreCheckDefaults() }.disabled(vm.settingsBusy)
                    Spacer()
                    if vm.settingsBusy { ProgressView().controlSize(.small) }
                    Button("保存并重新检查") { vm.saveCheckConfig() }
                        .buttonStyle(ClaudeActionStyle(primary: true))
                        .disabled(vm.settingsBusy || vm.isBusy)
                }
            }.padding(24)
        }
        .font(.system(size: 13)).foregroundColor(ClaudeTheme.ink)
        .buttonStyle(ClaudeActionStyle()).tint(ClaudeTheme.terracottaDeep)
        .frame(width: 640, height: 680)
        .onAppear { vm.loadCheckConfig() }
    }
}

// MARK: - 出口 IP 变化与历史

struct IPHistorySheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var vm: VM
    @State private var expandedID: String?

    private var hasCurrentChange: Bool {
        vm.ipChange != nil || vm.legacyIPComparison != nil
    }

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("IP 变化与历史")
                            .font(.system(size: 24, weight: .bold, design: .serif))
                            .foregroundColor(ClaudeTheme.ink)
                        Text("仅本地只读读取最近 \(vm.ipHistoryRetentionDays) 天记录（共 \(vm.ipHistoryTotal) 次，最多展示 30 条）· 不会写入诊断日志")
                            .font(.caption)
                            .foregroundColor(ClaudeTheme.muted)
                    }
                    Spacer()
                    ClaudeIconButton(systemName: "arrow.clockwise", help: "刷新 IP 历史", disabled: vm.ipHistoryLoading) {
                        vm.loadIPHistory()
                    }
                    ClaudeIconButton(systemName: "xmark", help: "关闭 IP 变化与历史") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }

                if !hasCurrentChange && vm.ipHistoryLoading && vm.ipHistory.isEmpty {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在读取本地 IP 变化记录…").font(.caption).foregroundColor(ClaudeTheme.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !hasCurrentChange && !vm.ipHistoryError.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title2).foregroundColor(ClaudeTheme.warning)
                        Text(vm.ipHistoryError).font(.callout).foregroundColor(ClaudeTheme.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !hasCurrentChange && vm.ipHistory.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.shield")
                            .font(.title2).foregroundColor(ClaudeTheme.success)
                        Text("最近 \(vm.ipHistoryRetentionDays) 天暂无 IP 变化记录")
                            .font(.callout).foregroundColor(ClaudeTheme.ink)
                        Text("后续每次环境检查检测到出口 IP 变动时，会自动记录在本地私有日志中（权限 600）。")
                            .font(.caption).foregroundColor(ClaudeTheme.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            if let change = vm.ipChange {
                                currentChangeCard(change)
                            } else if let legacyDetail = vm.legacyIPComparison {
                                legacyChangeCard(legacyDetail)
                            }

                            VStack(alignment: .leading, spacing: 10) {
                                if hasCurrentChange {
                                    HStack {
                                        Text("近 \(vm.ipHistoryRetentionDays) 天变化记录")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundColor(ClaudeTheme.ink)
                                        Spacer()
                                        if vm.ipHistoryTotal > 0 {
                                            Text("共 \(vm.ipHistoryTotal) 次")
                                                .font(.caption)
                                                .foregroundColor(ClaudeTheme.muted)
                                        }
                                    }
                                }

                                if vm.ipHistoryLoading && vm.ipHistory.isEmpty {
                                    HStack(spacing: 8) {
                                        ProgressView().controlSize(.small)
                                        Text("正在读取本地 IP 变化记录…").font(.caption).foregroundColor(ClaudeTheme.muted)
                                    }
                                    .padding(14)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(ClaudeTheme.card)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(ClaudeTheme.cardBorder))
                                } else if !vm.ipHistoryError.isEmpty {
                                    HStack(spacing: 8) {
                                        Image(systemName: "exclamationmark.triangle")
                                            .foregroundColor(ClaudeTheme.warning)
                                        Text(vm.ipHistoryError)
                                            .font(.caption)
                                            .foregroundColor(ClaudeTheme.muted)
                                    }
                                    .padding(14)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(ClaudeTheme.card)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(ClaudeTheme.cardBorder))
                                } else if vm.ipHistory.isEmpty {
                                    Text("最近 \(vm.ipHistoryRetentionDays) 天暂无更多历史记录")
                                        .font(.caption)
                                        .foregroundColor(ClaudeTheme.muted)
                                        .padding(14)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(ClaudeTheme.card)
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(ClaudeTheme.cardBorder))
                                } else {
                                    ForEach(vm.ipHistory, id: \.historyID) { item in
                                        historyCard(item)
                                    }
                                }
                            }
                        }
                        .padding(1)
                    }
                }
            }
            .padding(24)
        }
        .font(.system(size: 13))
        .foregroundColor(ClaudeTheme.ink)
        .frame(width: 680, height: 580)
    }

    private func currentChangeCard(_ change: IPChange) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label("本次变化对比", systemImage: RowState.warn.symbol)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(ClaudeTheme.warning)
                Text(change.summary)
                    .font(.caption)
                    .foregroundColor(ClaudeTheme.muted)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if !change.changedAt.isEmpty {
                    Text(change.changedAt)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(ClaudeTheme.muted)
                }
            }

            if let advice = change.advice {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: advice.level.symbol)
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(advice.title)
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(advice.level.color)
                    Text(advice.detail)
                        .font(.system(size: 11.5))
                        .foregroundColor(ClaudeTheme.muted)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(advice.level.color.opacity(0.09))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(advice.level.color.opacity(0.28)))
            }

            ForEach(change.fields) { field in
                Divider().overlay(ClaudeTheme.divider)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(field.key.title)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(ClaudeTheme.ink)
                        Spacer()
                        Text(field.status.title)
                            .font(.caption2)
                            .foregroundColor(field.status == .changed ? ClaudeTheme.warning : ClaudeTheme.muted)
                    }
                    comparisonValue(field.before, field: field, current: false)
                    comparisonValue(field.after, field: field, current: true,
                                    timeLabel: field.key == .ip ? change.changedAt : nil)
                    if field.key == .location, let distance = change.distance, !distance.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("距离")
                                .font(.caption2)
                                .foregroundColor(ClaudeTheme.muted)
                                .frame(width: 40, alignment: .leading)
                                .accessibilityHidden(true)
                            Text(distance)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(ClaudeTheme.ink)
                                .textSelection(.enabled)
                                .accessibilityLabel("估算距离 \(distance)")
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(ClaudeTheme.warning.opacity(0.45)))
    }

    private func legacyChangeCard(_ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("本次变化对比", systemImage: RowState.warn.symbol)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(ClaudeTheme.warning)
            Text(detail)
                .font(.caption)
                .foregroundColor(ClaudeTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(ClaudeTheme.warning.opacity(0.45)))
    }

    private func comparisonValue(_ value: String?, field: IPChange.Field, current: Bool, timeLabel: String? = nil) -> some View {
        let different = current && field.status == .changed
        let label = current ? "当前" : "变化前"
        var text = Text(value ?? "未采集")
            .font(.system(size: 12, weight: different ? .semibold : .regular,
                          design: field.key.monospaced ? .monospaced : .default))
            .foregroundColor(different ? ClaudeTheme.warning : (current && value != nil ? ClaudeTheme.ink : ClaudeTheme.muted))
        if let timeLabel, !timeLabel.isEmpty {
            text = text + Text(" (\(timeLabel))")
                .font(.caption2)
                .foregroundColor(ClaudeTheme.muted)
        }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundColor(ClaudeTheme.muted)
                .frame(width: 40, alignment: .leading)
                .accessibilityHidden(true)
            text
                .fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .accessibilityLabel("\(label)\(field.key.title) \(value ?? "未采集")\(timeLabel.map { " 记录时间 \($0)" } ?? "")")
        }
    }

    private func historyCard(_ item: IPChange) -> some View {
        let isExpanded = expandedID == item.historyID
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                expandedID = isExpanded ? nil : item.historyID
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(item.changedAt)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundColor(ClaudeTheme.ink)
                        Text(item.summary)
                            .font(.system(size: 12))
                            .foregroundColor(ClaudeTheme.muted)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if let distance = item.distance, !distance.isEmpty {
                            Text(distance)
                                .font(.caption2)
                                .foregroundColor(ClaudeTheme.terracottaDeep)
                        }
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2)
                            .foregroundColor(ClaudeTheme.muted)
                    }
                    Text("\(item.beforeIP)  →  \(item.afterIP)")
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(ClaudeTheme.warning)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                if let advice = item.advice {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: advice.level.symbol).font(.caption2)
                        Text("\(advice.title)：\(advice.detail)")
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundColor(advice.level.color)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(advice.level.color.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                Divider().overlay(ClaudeTheme.divider)
                ForEach(item.fields) { field in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(field.key.title)
                            .font(.caption)
                            .foregroundColor(ClaudeTheme.muted)
                            .frame(width: 56, alignment: .leading)
                        Text("\(field.before ?? "未采集") → \(field.after ?? "未采集")")
                            .font(.system(size: 11.5, design: field.key.monospaced ? .monospaced : .default))
                            .foregroundColor(field.status == .changed ? ClaudeTheme.warning : ClaudeTheme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        Spacer(minLength: 0)
                        Text(field.status.title)
                            .font(.caption2)
                            .foregroundColor(field.status == .changed ? ClaudeTheme.warning : ClaudeTheme.muted)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ClaudeTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(ClaudeTheme.cardBorder))
    }
}

// MARK: - 设备指纹体检

struct FingerprintView: View {
    @Environment(\.dismiss) private var dismiss
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("设备指纹体检").font(.system(size: 24, weight: .bold, design: .serif)).foregroundColor(ClaudeTheme.ink)
                Spacer()
                ClaudeIconButton(systemName: "xmark", help: "关闭设备指纹体检") { dismiss() }
            }
            Text("字体地区特征 + GPU/虚拟机特征；Canvas/WebGL 请用 Web 检测页")
                .font(.caption).foregroundColor(ClaudeTheme.muted)
            ScrollView {
                Text(text.isEmpty ? "正在体检…" : text)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(ClaudeTheme.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(24)
        .frame(width: 640, height: 460)
        .background(ClaudeTheme.bgTop)
    }
}

// MARK: - 版本更新

struct UpdateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var vm: VM
    @State private var copied = false

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("版本更新").font(.system(size: 24, weight: .bold, design: .serif))
                        Text("更新核心、界面与系统守护").font(.caption).foregroundColor(ClaudeTheme.muted)
                    }
                    Spacer()
                    ClaudeIconButton(systemName: "xmark", help: "关闭版本更新", disabled: vm.updating) { dismiss() }
                }
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        if vm.checkingUpdate || vm.updating { ProgressView().controlSize(.small) }
                        Text(vm.updating ? "正在更新，请等待完成" : (vm.checkingUpdate ? "正在检查版本" : "更新结果"))
                            .font(.system(size: 12, weight: .semibold)).foregroundColor(ClaudeTheme.muted)
                    }
                    ScrollView {
                        Text(vm.updateText.isEmpty ? "点击“重新检查”获取版本状态。" : vm.updateText)
                            .font(.system(size: 12, design: .monospaced)).lineSpacing(4)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: 138)
                }
                .padding(16).background(ClaudeTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(ClaudeTheme.cardBorder))
                HStack {
                    Button { vm.performUpdate() } label: {
                        Label(vm.updating ? "正在更新…" : "立即更新", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(ClaudeActionStyle(primary: true))
                    .disabled(vm.checkingUpdate || vm.updating || vm.isBusy)
                    Button("重新检查") { vm.checkUpdate() }.disabled(vm.checkingUpdate || vm.updating || vm.isBusy)
                    Spacer()
                    Button(copied ? "命令已复制" : "复制更新命令") { copyUpdateCommand() }
                }
                Text("会先校验文件并自检；自检失败自动回滚。需要同步系统守护时请求管理员授权，仅界面 App 更新后自动重启。")
                    .font(.caption).foregroundColor(ClaudeTheme.muted).fixedSize(horizontal: false, vertical: true)
            }.padding(24)
        }
        .font(.system(size: 13)).foregroundColor(ClaudeTheme.ink)
        .buttonStyle(ClaudeActionStyle()).tint(ClaudeTheme.terracottaDeep)
        .frame(width: 640, height: 400)
    }

    private func copyUpdateCommand() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        _ = pasteboard.setString("~/.local/bin/claude-switch.sh update", forType: .string)
        copied = true
    }
}

// MARK: - AI 交接提示词

struct AIPromptSheet: View {
    @Environment(\.dismiss) private var dismiss
    let text: String
    @State private var copied = false

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("AI 交接提示词").font(.system(size: 24, weight: .bold, design: .serif)).foregroundColor(ClaudeTheme.ink)
                        Text("复制后粘贴给本地 AI，让它先读 AGENTS.md 再动手").font(.caption).foregroundColor(ClaudeTheme.muted)
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill").font(.title2).foregroundColor(ClaudeTheme.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭")
                }

                ScrollView {
                    Text(text)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(ClaudeTheme.ink)
                        .textSelection(.enabled)
                        .lineSpacing(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
                .background(ClaudeTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(ClaudeTheme.cardBorder))

                HStack {
                    Button { copyPrompt() } label: {
                        Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(ClaudeActionStyle(primary: true))
                    Spacer()
                }
            }
            .padding(20)
        }
        .frame(width: 640, height: 520)
    }

    private func copyPrompt() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        _ = pasteboard.setString(text, forType: .string)
        copied = true
    }
}

// MARK: - 公告页

struct OfficialReleaseNoticeView: View {
    @Environment(\.dismiss) private var dismiss
    let onAcknowledge: () -> Void

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("官方版本免费与举报")
                        .font(.title3.bold())
                        .foregroundColor(ClaudeTheme.ink)
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title2)
                            .foregroundColor(ClaudeTheme.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭提醒")
                    .help("关闭不会标记已读")
                    .keyboardShortcut(.cancelAction)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("官方版本免费提供")
                            .font(.headline)
                            .foregroundColor(ClaudeTheme.terracottaDeep)
                        Text("维护者不会出售官方安装包或账号服务。请勿冒充官方、维护者或授权渠道收费销售。")
                        Text("发现冒充官方销售、删除版权或许可证声明、隐瞒修改，或未按许可证要求提供对应源码等疑似违规行为，欢迎举报。")
                        Text("本项目采用 AGPL-3.0-only。履行许可证义务后可以再分发和收费，单纯收费不自动等于违规。")
                        Text("举报时请附商品链接、页面截图和版本信息。请勿公开买家个人信息、订单信息或账号凭据。")
                            .foregroundColor(ClaudeTheme.muted)
                    }
                    .font(.callout)
                    .foregroundColor(ClaudeTheme.ink)
                    .lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Text("点击「知道了」后不再自动提醒，可从「关于」菜单或菜单栏再次查看。")
                    .font(.caption)
                    .foregroundColor(ClaudeTheme.muted)
                HStack {
                    Button("前往 Issues 举报") {
                        if let url = URL(string: "https://github.com/YOURSJEYO/claude-switcher/issues") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    Spacer()
                    Button("知道了", action: onAcknowledge)
                        .buttonStyle(.borderedProminent)
                        .tint(ClaudeTheme.terracottaDeep)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
        }
        .frame(width: 420, height: 460)
    }
}

struct NoticeView: View {
    @Environment(\.dismiss) private var dismiss

    let sections: [(String, String)] = [
        ("Full-Tunnel 全流量接管", "基于 TUN 虚拟网卡的内核级流量劫持，配合 Fake-IP DNS 解析机制，包括 UDP 在内的全部出站流量在网络栈底层被强制路由至加密隧道，应用层无法旁路。"),
        ("Environment Audit 环境一致性审计", "每次启动前执行 15 项环境指纹审计：Egress IP 归属地与 ASN 属性、全局模式与 TUN 接管、时区与 Geo-location 一致性、Locale、IPv6 双栈旁路、DNS Leak、WebRTC/STUN 多节点交叉探测等。硬性安全项失败即 Block-on-Fail；仅显式配置的非关键项可跳过或降级，skip 不表示通过。"),
        ("Kill-Switch 断网急停", "macOS 保镖按 1 秒间隔调度巡检隧道健康度，发现异常后终止受保护进程。实际响应受系统调度与执行耗时影响；进程级急停，非防火墙级保证，边界详见 SECURITY.md。已有安装需同步系统守护调度配置后生效。"),
        ("Pinned Routing 域名置顶路由", "目标服务全家族域名及其生态依赖（Turnstile 人机验证、Telemetry 遥测、Payment 支付、Support 组件）置顶锁定代理路由，优先级高于任何第三方分流规则集，免疫规则库误判。"),
        ("Session Isolation 会话隔离快照", "多账号采用完整快照隔离：各账号持有独立的 Device Fingerprint、OAuth Credential 与本地状态，切换即物理交换数据卷，账号间零交叉污染。"),
        ("Drift Self-Healing 配置漂移自愈", "针对系统时区漂移、代理组件升级导致的配置重置等常见问题，内置 Watchdog 周期性校验并自动回滚至基线状态，全程留痕、可审计。"),
        ("Anti-Tracking 反追踪卫生", "验证链接（Magic Link）闭环于受保护环境内打开；邮件追踪像素（Tracking Pixel）经由邮箱服务商代理层屏蔽；全程固定单一住宅出口，不产生 Geo 跳变。"),
    ]

    var body: some View {
        ZStack {
            ClaudeBackground()
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("安全防护体系公告").font(.system(size: 24, weight: .bold, design: .serif)).foregroundColor(ClaudeTheme.ink)
                        Text("Security Architecture Bulletin").font(.caption).foregroundColor(ClaudeTheme.muted)
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill").font(.title2).foregroundColor(ClaudeTheme.muted)
                    }
                    .buttonStyle(.plain)
                }
                .padding(20)

                ScrollView {
                    VStack(spacing: 10) {
                        Text("本产品面向对账号环境一致性有严格要求的专业用户，基于 Fail-Closed（故障即断）原则构建，针对目标平台的 Risk Control 体系提供全链路防护，确保本地真实出口在任何场景下零暴露。")
                            .font(.callout)
                            .foregroundColor(ClaudeTheme.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.bottom, 6)

                        ForEach(Array(sections.enumerated()), id: \.offset) { idx, s in
                            VStack(alignment: .leading, spacing: 5) {
                                Text("\(idx + 1). \(s.0)").font(.callout.bold()).foregroundColor(ClaudeTheme.terracottaDeep)
                                Text(s.1).font(.caption).foregroundColor(ClaudeTheme.muted).lineSpacing(3)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(ClaudeTheme.card)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }

                        Text("本防护体系基于对目标平台风控机制的持续逆向分析与实战经验迭代。")
                            .font(.caption2)
                            .foregroundColor(ClaudeTheme.muted)
                            .padding(.top, 8)
                    }
                    .padding(.horizontal, 20).padding(.bottom, 20)
                }
            }
        }
        .frame(width: 460, height: 620)
    }
}

// MARK: - App

class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let vm: VM
    private(set) var mainWindow: NSWindow?
    private var monitorTimer: Timer?
    private var ipPollTickCounter = 0
    private var relaunchProcess: Process?

    override init() {
        vm = VM()
        super.init()
    }

    // 隔离测试可注入假核心脚本，不需要修改 HOME 或接触真实账号。
    init(vm: VM) {
        self.vm = vm
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.accessory)
        vm.onSwitchCompleted = { [weak self] in self?.mainWindow?.orderOut(nil) }
        vm.onRelaunchRequested = { [weak self] in self?.relaunchApp() }
        vm.onIPChangeWindowReveal = { [weak self] in self?.showMainWindow() }
        vm.onIPChangeDetected = { [weak self] alert in
            self?.handleIPChangeAlert(alert)
        }
        showMainWindow()
        vm.start()
        startClientMonitor()
        // 等窗口与 SwiftUI 宿主就绪后展示；重开隐藏窗口不走此启动路径。
        DispatchQueue.main.async { [weak self] in
            self?.vm.prepareOfficialReleaseNotice()
        }
    }

    private func startClientMonitor() {
        monitorTimer?.invalidate()
        ipPollTickCounter = 0
        vm.pollClientStateIfNeeded()
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.vm.pollClientStateIfNeeded()
            self.ipPollTickCounter += 1
            let activeUse: Bool
            switch self.vm.claudeDesktopStatus {
            case .running, .backgroundOnly: activeUse = true
            default: activeUse = self.mainWindow?.isVisible == true
            }
            // 活跃使用或主窗口打开时每 21 秒巡检；空闲隐藏时降频为每 60 秒。
            let threshold = activeUse ? 7 : 20
            if self.ipPollTickCounter >= threshold {
                self.ipPollTickCounter = 0
                self.vm.pollExitIPIfNeeded()
            }
        }
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    self?.vm.pollClientStateIfNeeded()
                }
            }
        }
    }

    func handleIPChangeAlert(_ payload: ExitIPAlert) {
        showMainWindow()
        NSSound.beep()
        let alert = NSAlert()
        alert.alertStyle = .critical
        let titlePrefix: String
        let detailLine: String
        switch payload.reason {
        case "country_mismatch":
            titlePrefix = "检测到出口国家不符"
            detailLine = "当前出口 IP（\(payload.after)）归属国家/地区为 \(payload.loc)，与锁定目标 \(payload.targetLoc) 不一致。"
        case "ip_and_country_changed":
            titlePrefix = "检测到出口 IP 与国家变化"
            detailLine = "出口 IP 已从 \(payload.before) 变为 \(payload.after)，归属国家/地区为 \(payload.loc)（锁定目标 \(payload.targetLoc)）。"
        default:
            titlePrefix = "检测到出口 IP 变化"
            detailLine = "出口 IP 已从 \(payload.before) 变为 \(payload.after)（国家/地区：\(payload.loc)）。"
        }
        if payload.disconnectIncomplete {
            alert.messageText = "\(titlePrefix)，仍有 Claude 残留进程"
            alert.informativeText = "\(detailLine)\n\n已发送强制终止信号，但仍检测到残留进程。请立即手动彻底退出 Claude，再核对右侧「出口 IP 对比」与 15 项环境检查结果。"
        } else if payload.disconnected {
            alert.messageText = "\(titlePrefix)，已立即强制断开 Claude"
            alert.informativeText = "\(detailLine)\n\n为防止同一会话在新旧 IP 或跨区之间跳变触发风控，已立即强制终止 Claude 桌面版、全部后台助手与 CLI。请核对右侧「出口 IP 对比」与 15 项环境检查结果，确认安全后再重新启动。"
        } else {
            alert.messageText = titlePrefix
            alert.informativeText = "\(detailLine)\n\n已自动重新执行环境检查，请留意当前节点与网络环境变化。"
        }
        alert.addButton(withTitle: "我知道了")
        if let window = mainWindow, window.isVisible, window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: nil)
        } else {
            alert.runModal()
        }
    }

    func relaunchApp() {
        guard vm.canQuit else {
            vm.updateText += "\n当前操作尚未结束，无法自动重启；请稍后退出并重新打开切换器。"
            return
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let installed = "/Applications/Claude Switcher.app"
        let appPath = FileManager.default.fileExists(atPath: installed) ? installed : Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        // 旧进程未退出时不能 open，否则只会重新激活旧实例。
        p.arguments = ["-c", "for i in $(seq 1 50); do if ! kill -0 \(pid) 2>/dev/null; then open \"$1\"; exit $?; fi; sleep 0.1; done; exit 1", "_", appPath]
        p.terminationHandler = { [weak self] process in
            guard process.terminationReason != .exit || process.terminationStatus != 0 else { return }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.relaunchProcess = nil
                self.vm.updateText += "\n自动重启未完成，请从菜单栏退出并重新打开切换器。"
                self.vm.showUpdateSheet = true
            }
        }
        relaunchProcess = p
        do {
            try p.run()
        } catch {
            relaunchProcess = nil
            vm.updateText += "\n无法启动自动重启，请从菜单栏退出并重新打开切换器。"
            return
        }
        // 活动 sheet 会让 AppKit 的退出请求无法完成；先结束 sheet，再在下一轮主循环退出。
        vm.showUpdateSheet = false
        if let window = mainWindow, let sheet = window.attachedSheet { window.endSheet(sheet) }
        DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
    }

    func showMainWindow() {
        vm.syncNICLockFromDisk()
        vm.prepareToShow()
        if mainWindow == nil {
            let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
            let titleHeight = NSWindow.frameRect(forContentRect: .zero, styleMask: style).height
            let height = min(CGFloat(760), (NSScreen.main?.visibleFrame.height ?? 840) - titleHeight - 24)
            let width = min(CGFloat(1060), (NSScreen.main?.visibleFrame.width ?? 1100) - 32)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                styleMask: style,
                backing: .buffered, defer: false
            )
            window.title = "Claude切换器"
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.contentMinSize = NSSize(width: 860, height: 620)
            window.contentView = NSHostingView(rootView: ContentView(vm: vm, height: height))
            window.delegate = self
            window.center()
            mainWindow = window
        }
        if mainWindow?.isMiniaturized == true { mainWindow?.deminiaturize(nil) }
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    var onTerminationReply: ((Bool) -> Void)?
    var onTerminationUnlockFailed: ((String, @escaping () -> Void) -> Void)?

    func dismissAllPresentedSheets() {
        vm.activeNotice = nil
        vm.showToolsSheet = false
        vm.showSettingsSheet = false
        vm.showUpdateSheet = false
        vm.showFingerprint = false
        vm.showIPHistory = false
        vm.showAIPrompt = false
        if let window = mainWindow, let sheet = window.attachedSheet {
            window.endSheet(sheet)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard vm.canQuit else { return .terminateCancel }
        guard vm.hasActiveNICLock else {
            if vm.hasPresentedSheet || mainWindow?.attachedSheet != nil {
                dismissAllPresentedSheets()
            }
            return .terminateNow
        }
        dismissAllPresentedSheets()
        let reply: (Bool) -> Void = { [weak self] allow in
            DispatchQueue.main.async {
                if let handler = self?.onTerminationReply {
                    handler(allow)
                } else {
                    sender.reply(toApplicationShouldTerminate: allow)
                }
            }
        }
        vm.disableNICLock(force: false) { [weak self] unlocked, message in
            if unlocked {
                reply(true)
                return
            }
            guard let self = self else { reply(false); return }
            let retryForce: () -> Void = {
                self.vm.disableNICLock(force: true) { forcedUnlocked, _ in
                    reply(forcedUnlocked)
                }
            }
            if let prompt = self.onTerminationUnlockFailed {
                prompt(message, retryForce)
                return
            }
            NSApplication.shared.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "物理网卡硬锁尚未解除，已阻止退出"
            alert.informativeText = "\(message)\n\n为确保退出切换器后物理网卡恢复正常联网，已暂停退出。是否请求管理员权限强制解除硬锁并退出？"
            alert.addButton(withTitle: "强制解锁并退出")
            alert.addButton(withTitle: "取消退出")
            if alert.runModal() == .alertFirstButtonReturn {
                retryForce()
            } else {
                reply(false)
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        vm.stopIdleAutoQuitMonitoring()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return false
    }
}

struct MenuBarContent: View {
    @ObservedObject var vm: VM
    let showWindow: () -> Void

    var body: some View {
        Text("Claude 切换器")
        Text("当前账号：\(vm.current)")
        Text("最近检查：\(vm.lastCheckSummary)")
        if vm.nicLockLocked {
            Text("物理网卡硬锁：已开启")
            Button("立即关闭物理网卡硬锁") { vm.disableNICLock(force: false) }
                .disabled(vm.isUnlockingNIC)
        }
        if !vm.idleAutoQuitStatusLine.isEmpty { Text(vm.idleAutoQuitStatusLine) }
        if !vm.lastAutoQuitSummary.isEmpty { Text(vm.lastAutoQuitSummary) }
        if vm.phase == .fixing { Text("正在修复…") }
        if vm.phase == .switching { Text("正在切换账号…") }
        if vm.isQuittingWithClaude { Text("正在关闭 Claude…") }
        Divider()
        Button("打开主窗口", action: showWindow)
            .keyboardShortcut("o")
        Button("重新检查") {
            showWindow()
            vm.refresh()
        }
        .disabled(vm.isBusy)
        Button("官方版本免费与举报") {
            showWindow()
            vm.presentNotice(.officialRelease)
        }
        .disabled(vm.hasPresentedSheet)
        Button("检查更新") {
            showWindow()
            vm.checkUpdate()
            vm.showUpdateSheet = true
        }
        .disabled(vm.hasPresentedSheet)
        Button("检查设置") {
            showWindow()
            vm.showSettingsSheet = true
        }
        .disabled(vm.hasPresentedSheet)
        Button("工具…") {
            showWindow()
            vm.showToolsSheet = true
        }
        .disabled(vm.isBusy || vm.checkingUpdate || vm.hasPresentedSheet)
        Menu("空闲自动退出：\(vm.idleAutoQuitOption.label)") {
            ForEach(IdleAutoQuitOption.allCases) { option in
                Button {
                    vm.setIdleAutoQuit(option)
                } label: {
                    if vm.idleAutoQuitOption == option {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
        }
        Button("导出诊断日志") { vm.exportDiagnostics() }
            .disabled(vm.settingsBusy || vm.hasPresentedSheet)
        Divider()
        Button("退出并关闭 Claude…") { confirmQuitWithClaude(vm: vm) }
            .disabled(!vm.canQuit || vm.isBusy)
        Button("退出 Claude 切换器") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
            .disabled(!vm.canQuit)
            .onAppear { vm.syncNICLockFromDisk(); vm.refreshAccountStatus() }
    }
}

private func confirmQuitWithClaude(vm: VM) {
    guard vm.canQuit, !vm.isBusy else { return }
    NSApplication.shared.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "退出并关闭 Claude？"
    alert.informativeText = "将依次温和退出 Claude 桌面版、当前用户的 Claude Code CLI 以及 Claude 切换器。未保存的对话或终端任务可能中断；后台保镖与时区看门狗服务不受影响。"
    alert.alertStyle = .warning
    alert.addButton(withTitle: "退出并关闭")
    alert.addButton(withTitle: "取消")
    if alert.runModal() == .alertFirstButtonReturn {
        vm.quitWithClaude()
    }
}

// 生产应用与 UI 测试共用完全相同的菜单和窗口管理。
struct SwitcherMenu: Scene {
    @ObservedObject var vm: VM
    let controller: AppDelegate

    private static let statusImage: NSImage = {
        let image = NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: "Claude 切换器")!
        image.isTemplate = true
        return image
    }()

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent(vm: vm, showWindow: controller.showMainWindow)
        } label: {
            Image(nsImage: Self.statusImage)
                .accessibilityLabel("Claude 切换器")
        }
        .menuBarExtraStyle(.menu)
        .commands {
            CommandGroup(replacing: .appTermination) {
                Button("退出并关闭 Claude…") { confirmQuitWithClaude(vm: vm) }
                    .disabled(!vm.canQuit || vm.isBusy)
                Button("退出 Claude 切换器") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q")
                    .disabled(!vm.canQuit)
            }
        }
    }
}

#if !CLAUDE_SWITCHER_TESTS
@main
struct SwitcherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        SwitcherMenu(vm: appDelegate.vm, controller: appDelegate)
    }
}
#endif

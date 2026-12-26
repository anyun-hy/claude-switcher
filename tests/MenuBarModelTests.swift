import Foundation
import AppKit
import SwiftUI

private let auditKeys = ["代理内核", "TUN网卡", "全局规则TUN", "出口IP", "IP一致", "时区", "地区", "IPv6", "DNS", "WebRTC", "保镖", "规则置顶", "客户端语言", "ASN属性", "生态可达性"]

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure(description: message) }
}

private func spin(until condition: () -> Bool, timeout: TimeInterval = 6) throws {
    let limit = Date().addingTimeInterval(timeout)
    while !condition(), Date() < limit {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    try expect(condition(), "等待异步结果超时")
}

private func pump(_ seconds: TimeInterval) {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

private func render<V: View>(_ root: V, name: String, size: NSSize, dark: Bool = false) throws {
    _ = NSApplication.shared
    let view = NSHostingView(rootView: root.environment(\.colorScheme, dark ? .dark : .light))
    let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = appearance
    view.appearance = appearance
    window.contentView = view
    pump(0.1)
    view.layoutSubtreeIfNeeded()
    try expect(view.fittingSize.width <= size.width + 1 && view.fittingSize.height <= size.height + 1, "界面不能撑出窗口：\(name)")
    if let directory = ProcessInfo.processInfo.environment["CLAUDE_SWITCHER_TEST_RENDER_DIR"],
       let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw TestFailure(description: "无法渲染：\(name)") }
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }
    window.contentView = nil
    window.close()
}

private final class FakeClock {
    var now: Date
    init(_ start: Date = Date(timeIntervalSince1970: 1_760_000_000)) {
        self.now = start
    }
    func advance(by seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
    }
}

private final class FakeClaudeActivityProbe: ClaudeActivityProbing {
    var snapshot: ClaudeActivitySnapshot = .notRunning
    var quitResult = true
    private(set) var lifecycleStartedCount = 0
    private(set) var stopAllCount = 0
    private(set) var pointerMonitorActive = false
    private(set) var quitRequestCount = 0

    private var onInteraction: (() -> Void)?
    private var onClaudeLaunched: (() -> Void)?
    private var onClaudeTerminated: (() -> Void)?
    private var onSystemWake: (() -> Void)?

    func startLifecycleMonitors(
        onInteraction: @escaping () -> Void,
        onClaudeLaunched: @escaping () -> Void,
        onClaudeTerminated: @escaping () -> Void,
        onSystemWake: @escaping () -> Void
    ) {
        lifecycleStartedCount += 1
        self.onInteraction = onInteraction
        self.onClaudeLaunched = onClaudeLaunched
        self.onClaudeTerminated = onClaudeTerminated
        self.onSystemWake = onSystemWake
    }

    func setPointerMonitorActive(_ active: Bool) {
        pointerMonitorActive = active
    }

    func stopAllMonitors() {
        stopAllCount += 1
        pointerMonitorActive = false
        onInteraction = nil
        onClaudeLaunched = nil
        onClaudeTerminated = nil
        onSystemWake = nil
    }

    func sample(completion: @escaping (ClaudeActivitySnapshot) -> Void) {
        completion(snapshot)
    }

    func requestGracefulQuit() -> Bool {
        quitRequestCount += 1
        return quitResult
    }

    func emitInteraction() { onInteraction?() }
    func emitLaunch() { onClaudeLaunched?() }
    func emitTerminate() { onClaudeTerminated?() }
    func emitWake() { onSystemWake?() }
}

private final class Fixture {
    let root: URL
    let core: URL
    let suiteName = "claude-switcher-tests.\(UUID().uuidString)"
    let noticeDefaults: UserDefaults

    init() throws {
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw TestFailure(description: "无法创建隔离偏好存储")
        }
        noticeDefaults = defaults
        noticeDefaults.removePersistentDomain(forName: suiteName)
        let trash = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("_trash")
        root = trash.appendingPathComponent("menu-bar-model-\(UUID().uuidString)")
        core = root.appendingPathComponent("fake-core.sh")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try write("audit", auditKeys.map { "\($0)=ok" }.joined(separator: "\n") + "\n")
        try write("status", "current=A hasA=1 hasB=0\n")
        try write("switch-output", "OK:已切换到账号 B\n")
        try write("network-state", "{\"schema\":1,\"kind\":\"network_rebuild\",\"pending\":false,\"canRollback\":false}")
        try networkPlan()
        try write("core-script", """
        #!/bin/bash
        root="$(cd "$(dirname "$0")" && pwd)"
        printf '%s\\n' "$*" >> "$root/calls"
        delay() { if [ -f "$root/$1-delay" ]; then /bin/sleep "$(cat "$root/$1-delay")"; fi; }
        result() { if [ -f "$root/$1-exit" ]; then exit "$(cat "$root/$1-exit")"; fi; }
        case "$1" in
          checkdetail) delay check; cat "$root/audit"; result check ;;
          status) cat "$root/status"; result status ;;
          detect-client) cat "$root/client-probe"; result client-probe ;;
          guard-exit-ip) if [ -f "$root/guard-ip" ]; then cat "$root/guard-ip"; else echo 'status=same'; fi; result guard-ip ;;
          quit-desktop-helpers) result desktop-quit ;;
          get-client) if [ -f "$root/client" ]; then cat "$root/client"; else echo 'client=clash-verge'; fi ;;
          set-client) printf 'client=%s\\n' "$2" > "$root/client"; echo 'OK:已切换客户端' ;;
          get-check-config) cat "$root/check-config"; result get-config ;;
          set-check-config) printf '%s\n' "$2" > "$root/saved-config"; result set-config ;;
          switch) delay switch; cat "$root/switch-output"; result switch ;;
          update) delay update; cat "$root/update-output"; result update ;;
          fix) delay fix; echo 'FIX:演示修复完成'; result fix ;;
          fingerprint) delay fingerprint; echo 'GPU=ok:演示设备' ;;
          get-tool-config) cat "$root/tool-config"; result tool-config ;;
          get-ip-history) if [ -f "$root/ip-history" ]; then cat "$root/ip-history"; else echo '{"schema":1,"retentionDays":7,"totalChanges":0,"events":[]}'; fi; result ip-history ;;
          set-keep-paths) printf '%s' "$2" > "$root/saved-keep"; echo 'OK:已保存' ;;
          cli-info|cli-current) delay tools; echo 'current=A config=fixture'; result tools ;;
          cli) pwd > "$root/cli-pwd"; printf '%s' "$2" > "$root/cli-args" ;;
          quit-claude) delay quit-claude; if [ -f "$root/quit-claude-output" ]; then cat "$root/quit-claude-output"; else echo 'OK:已退出 Claude 桌面版与 Claude Code CLI'; fi; result quit-claude ;;
          snapshot-export|snapshot-import) cat > "$root/snapshot-input"; echo 'OK:快照操作完成' ;;
          open-safe) echo 'OK:已打开' ;;
          diagnose-proxy) printf '%s' "$CLAUDE_SWITCHER_PROXY_URL" > "$root/proxy-env"; cat "$root/diagnostics" ;;
          set-region) delay tools; echo 'OK:地区已更新'; result tools ;;
          network-rebuild)
            case "$2" in
              state) cat "$root/network-state"; result network-state ;;
              preview) delay network-preview; cat "$root/network-preview"; result network-preview ;;
              apply)
                delay network-apply
                if [ -f "$root/network-apply-output" ]; then cat "$root/network-apply-output"; else
                  echo '{"schema":1,"kind":"network_rebuild","success":true,"pending":true,"canRollback":true,"message":"所选网络操作已完成，等待验收"}'
                  echo 'current=A hasA=1 hasB=0 network_rebuild=1' > "$root/status"
                  echo '{"schema":1,"kind":"network_rebuild","pending":true,"canRollback":true}' > "$root/network-state"
                fi
                result network-apply ;;
              rollback) echo '{"schema":1,"kind":"network_rebuild","success":true,"pending":true,"message":"已切回旧位置"}'; result network-rollback ;;
              validate)
                if [ -f "$root/network-validate-exit" ]; then
                  echo '{"schema":1,"kind":"network_rebuild","success":false,"pending":true,"message":"保护环境尚未恢复"}'
                else
                  echo '{"schema":1,"kind":"network_rebuild","success":true,"pending":false,"message":"保护检查通过"}'
                  echo 'current=A hasA=1 hasB=0' > "$root/status"
                fi
                result network-validate ;;
              *) exit 2 ;;
            esac ;;
          nic-lock)
            case "$2" in
              status)
                if [ -f "$root/nic-lock-status-output" ]; then cat "$root/nic-lock-status-output"
                elif [ -f "$root/nic-lock-state.json" ]; then
                  echo '{"schema":1,"kind":"nic_lock","success":true,"locked":true,"allowLan":true,"interfaces":["en0"],"proxyRootReady":true,"tunReady":true,"message":"物理网卡硬锁运行中"}'
                else
                  echo '{"schema":1,"kind":"nic_lock","success":true,"locked":false,"allowLan":true,"interfaces":["en0"],"proxyRootReady":true,"tunReady":true,"message":"物理网卡硬锁已关闭"}'
                fi
                result nic-lock-status ;;
              on)
                delay nic-lock-on
                if [ -f "$root/nic-lock-on-output" ]; then cat "$root/nic-lock-on-output"; else
                  printf '{"schema":1,"locked":true,"allowLan":true,"interfaces":["en0"],"keeperPid":%s}\n' "$$" > "$root/nic-lock-state.json"
                  echo '{"schema":1,"kind":"nic_lock","success":true,"locked":true,"allowLan":true,"interfaces":["en0"],"proxyRootReady":true,"tunReady":true,"message":"物理网卡硬锁运行中"}'
                fi
                result nic-lock-on ;;
              off)
                delay nic-lock-off
                if [ -f "$root/nic-lock-off-fail" ]; then
                  echo '{"schema":1,"kind":"nic_lock","success":false,"locked":true,"message":"模拟免密解锁异常"}'
                  exit 1
                fi
                rm -f "$root/nic-lock-state.json"
                echo '{"schema":1,"kind":"nic_lock","success":true,"locked":false,"allowLan":true,"interfaces":["en0"],"proxyRootReady":true,"tunReady":true,"message":"物理网卡硬锁已关闭"}'
                result nic-lock-off ;;
              force-off)
                rm -f "$root/nic-lock-state.json" "$root/nic-lock-off-fail"
                echo '{"schema":1,"kind":"nic_lock","success":true,"locked":false,"allowLan":true,"interfaces":["en0"],"proxyRootReady":true,"tunReady":true,"message":"已强制清空物理网卡硬锁"}'
                result nic-lock-force-off ;;
              *) exit 2 ;;
            esac ;;
          *) exit 2 ;;
        esac
        """)
        try FileManager.default.moveItem(at: root.appendingPathComponent("core-script"), to: core)
    }

    deinit {
        noticeDefaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }

    func write(_ name: String, _ value: String) throws {
        try value.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    func networkPlan(level: Int = 1, blocked: [String] = []) throws {
        let value: [String: Any] = [
            "schema": 1, "kind": "network_rebuild", "level": level, "token": String(repeating: "a", count: 64),
            "location": "Automatic", "services": [
                ["name": "Wi-Fi", "device": "en0", "enabled": true],
                ["name": "USB Ethernet", "device": "en7", "enabled": true],
                ["name": "Spare LAN", "device": "en3", "enabled": false],
            ],
            "automatic": ["刷新系统 DNS 缓存", "重新连接 Wi-Fi 与以太网服务；保持停用服务的原状态",
                          "第 3 层建立干净网络位置，使用 DHCP 和自动 IPv6，旧位置保留供回退"],
            "manual": ["特殊虚拟接口需要在所属软件中重新启用", "恢复代理与原有保护策略，再检查出口、DNS 和原生 UDP",
                       "确认联网正常后，可在系统设置中移除旧网络位置"],
            "blocked": blocked, "preserved": ["Wi-Fi 已保存网络、密码、自动加入偏好", "代理订阅与节点", "Claude 账号"],
            "canApply": blocked.isEmpty, "pending": false
        ]
        let data = try JSONSerialization.data(withJSONObject: value)
        try data.write(to: root.appendingPathComponent("network-preview"))
    }

    func audit(_ changes: [String: String] = [:]) throws {
        try write("audit", auditKeys.map { "\($0)=\(changes[$0] ?? "ok")" }.joined(separator: "\n") + "\n")
    }

    func vm(checkTimeout: TimeInterval = 2, operationTimeout: TimeInterval = 2,
            activityProbe: ClaudeActivityProbing? = nil,
            nowProvider: @escaping () -> Date = Date.init,
            idlePollInterval: TimeInterval = 60) -> VM {
        VM(core: core.path,
           nicLockStatePath: root.appendingPathComponent("nic-lock-state.json").path,
           checkTimeout: checkTimeout, operationTimeout: operationTimeout,
           noticeDefaults: noticeDefaults, activityProbe: activityProbe,
           nowProvider: nowProvider, idlePollInterval: idlePollInterval)
    }

    var calls: [String] {
        ((try? String(contentsOf: root.appendingPathComponent("calls"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    func idle(_ vm: VM) throws { try spin { !vm.isBusy } }

    func deniedSwitch(_ vm: VM) throws {
        vm.switchTo("B")
        try idle(vm)
        try expect(vm.phase == .failed, "审计异常应阻断切换")
        try expect(!calls.contains { $0.hasPrefix("switch ") }, "审计异常仍执行了 switch")
        try expect(vm.canQuit, "失败后应该可以退出")
    }
}

@main
struct MenuBarModelTests {
    static func main() {
        do {
            guard CommandLine.arguments.count == 2 else { throw TestFailure(description: "缺少测试场景") }
            let name = CommandLine.arguments[1]
            let f = try Fixture()
            switch name {
            case "bodyguard_history":
                try f.audit(["保镖": "ok:巡检在线（2秒前完成）"])
                let audit = try String(contentsOf: f.root.appendingPathComponent("audit"), encoding: .utf8)
                try f.write("audit", audit + "#保镖事件=2026-11-07 01:19:15 检测到代理或TUN异常，执行关闭保护\n")
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                try expect(vm.phase == .ready && vm.rows.count == 15, "历史事件不能新增检查或覆盖在线状态")
                try expect(vm.rows.first { $0.name == "保镖在线" }?.detail == "巡检在线（2秒前完成）", "当前状态不能混入历史离线事件")
                try expect(vm.guardLastEvent.contains("2026-11-07 01:19:15"), "历史保护事件应可单独查看")
                try f.audit(["保镖": "ok:巡检在线（1秒前完成）"])
                vm.refresh(); try f.idle(vm)
                try expect(vm.guardLastEvent.isEmpty, "重查不能残留上一轮的事件说明")
            case "bodyguard_offline":
                try f.audit(["保镖": "fail:保镖离线或巡检超时"])
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                try expect(vm.phase == .failed && vm.rows.first { $0.name == "保镖在线" }?.state == .fail, "离线保镖必须显示失败")
                try expect(ContentView(vm: vm).summaryState == .fail, "离线保镖不能显示绿色总览")
                try f.deniedSwitch(vm)
            case "bodyguard_legacy":
                let vm = f.vm()
                for detail in ["待命", "2026-11-07 01:19:15 代理离线(内核或TUN丢失),已自动关闭"] {
                    try f.audit(["保镖": "ok:" + detail])
                    vm.refresh(); try f.idle(vm)
                    try expect(vm.phase == .failed, "旧核心仅凭注册或历史日志不能通过")
                    try expect(vm.rows.first { $0.name == "保镖在线" }?.detail.contains("旧核心") == true, "应提示更新核心")
                    try expect(vm.guardLastEvent.isEmpty == (detail == "待命"), "旧历史日志应与当前状态分开")
                }
            case "bodyguard_not_optional":
                let vm = f.vm()
                for status in ["warn:临时异常", "skip:用户已禁用"] {
                    try f.audit(["保镖": status])
                    vm.refresh(); try f.idle(vm)
                    try expect(vm.phase == .failed && vm.rows.first { $0.name == "保镖在线" }?.state == .fail, "保镖不能跳过或降级")
                }
            case "startup_once":
                let vm = f.vm()
                vm.start(); vm.start()
                try f.idle(vm)
                try expect(f.calls == ["checkdetail", "get-client", "status"], "启动不应重复检查")
                try expect(vm.phase == .ready && vm.lastCheckSummary == "通过" && vm.current == "A", "初始状态不一致")
            case "ip_history_sheet":
                let vm = f.vm()
                vm.loadIPHistory()
                try spin { !vm.ipHistoryLoading }
                try expect(vm.ipHistory.isEmpty && vm.ipHistoryError.isEmpty, "空历史应正常显示")
                let historyPayload: [String: Any] = [
                    "schema": 1,
                    "retentionDays": 7,
                    "totalChanges": 2,
                    "events": [
                        [
                            "changedAt": "12-23 18:00:00",
                            "timestamp": 1766480400,
                            "summary": "跨网段 · 城市变化",
                            "distance": "约 210 km",
                            "advice": ["level": "medium", "title": "跨城约 210 km · 建议关闭静置 2 小时", "detail": "请暂时退出 Claude 等待冷却"],
                            "fields": [
                                ["key": "ip", "before": "203.0.113.10", "after": "198.51.100.20", "status": "changed"],
                                ["key": "prefix", "before": "203.0.113.0/24", "after": "198.51.100.0/24", "status": "changed"],
                                ["key": "location", "before": "JP / Tokyo / Shibuya", "after": "JP / Osaka / Umeda", "status": "changed"],
                                ["key": "asn", "before": "AS2516", "after": "AS2516", "status": "same"],
                                ["key": "org", "before": "KDDI", "after": "KDDI", "status": "same"],
                                ["key": "type", "before": "NSP", "after": "NSP", "status": "same"],
                            ],
                        ],
                        [
                            "changedAt": "12-21 09:15:00",
                            "timestamp": 1766276100,
                            "summary": "同网段换 IP · 国家相同",
                            "fields": [
                                ["key": "ip", "before": "203.0.113.9", "after": "203.0.113.10", "status": "changed"],
                                ["key": "location", "before": "JP", "after": "JP", "status": "same"],
                            ],
                        ],
                    ],
                ]
                let historyData = try JSONSerialization.data(withJSONObject: historyPayload)
                try f.write("ip-history", String(decoding: historyData, as: UTF8.self))
                vm.loadIPHistory()
                try spin { !vm.ipHistoryLoading }
                try expect(vm.ipHistory.count == 2 && vm.ipHistoryTotal == 2 && vm.ipHistoryRetentionDays == 7,
                           "应解码全部 IP 变化历史事件")
                try expect(vm.ipHistory[0].beforeIP == "203.0.113.10" && vm.ipHistory[0].afterIP == "198.51.100.20",
                           "最新事件 IP 对不正确")
                vm.showIPHistory = true
                try expect(vm.hasPresentedSheet, "IP 历史弹窗应参与互斥锁")
                for dark in [false, true] {
                    try render(IPHistorySheet(vm: vm), name: "ip-history-\(dark ? "dark" : "light")",
                               size: NSSize(width: 680, height: 580), dark: dark)
                }
                try f.write("ip-history-exit", "1")
                vm.loadIPHistory()
                try spin { !vm.ipHistoryLoading }
                try expect(!vm.ipHistoryError.isEmpty, "读取失败时应展示错误提示")
            case "audit_success_details":
                try f.audit(["TUN网卡": "ok:检测通过", "全局规则TUN": "ok:全局模式+TUN已接管",
                             "IP一致": "ok:与上次一致", "时区": "ok:Asia/Tokyo", "地区": "ok:ja_JP"])
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                for (name, detail) in [("TUN 网卡", "检测通过"), ("全局规则 + TUN", "全局模式+TUN已接管"),
                                       ("IP 与上次一致", "与上次一致"),
                                       ("时区", "Asia/Tokyo"), ("地区", "ja_JP")] {
                    guard let row = vm.rows.first(where: { $0.name == name }) else {
                        throw TestFailure(description: "缺少检查项：\(name)")
                    }
                    try expect(row.state == .ok && row.detail == detail, "检查项详情不正确：\(name)")
                }
                for status in ["warn:临时异常", "skip:用户已禁用"] {
                    try f.audit(["全局规则TUN": status])
                    vm.refresh(); try f.idle(vm)
                    try expect(vm.phase == .failed && vm.rows.first { $0.name == "全局规则 + TUN" }?.state == .fail,
                               "全局规则 + TUN 不能跳过或降级")
                }
                try f.audit(["全局规则TUN": "fail:当前为 rule 模式，要求 global 全局模式"])
                try f.deniedSwitch(vm)
            case "tools_config":
                try f.write("tool-config", "{\"keepPaths\":\"settings.json\\n\",\"policy\":\"proxy\",\"country\":\"JP\",\"timezone\":\"Asia/Tokyo\",\"locale\":\"ja_JP\",\"client\":\"tag\"}")
                let vm = f.vm()
                vm.loadTools(); try f.idle(vm)
                try expect(f.calls == ["get-tool-config"], "打开工具不能触发修复、网络检查或启动")
                try expect(vm.keepPaths == "settings.json\n" && vm.regionTarget == "JP · Asia/Tokyo · ja_JP", "工具配置应来自核心")
                try expect(!vm.supportsWebRTCPolicy, "TAG 不能使用托管策略")
                vm.saveKeepPaths(); try f.idle(vm)
                let saved = try String(contentsOf: f.root.appendingPathComponent("saved-keep"), encoding: .utf8)
                let decoded = try JSONSerialization.jsonObject(with: Data(saved.utf8), options: [.fragmentsAllowed]) as? String
                try expect(decoded == "settings.json\n", "列表必须作为一个 JSON 参数传递")
            case "network_preview_readonly":
                let vm = f.vm()
                vm.previewNetworkRebuild(); try f.idle(vm)
                try expect(f.calls == ["network-rebuild preview 1"], "预检不能执行修改或环境审计")
                try expect(vm.networkPlan?.services.count == 3 && vm.networkPlan?.canApply == true, "应包含全机不同网卡")
                vm.applyNetworkRebuild(confirmed: false)
                try expect(f.calls.count == 1 && vm.toolFailed, "没有确认不能执行")
            case "network_level_invalidates_plan":
                let vm = f.vm()
                vm.previewNetworkRebuild(); try f.idle(vm)
                vm.networkLevel = 3
                try expect(vm.networkPlan == nil, "改变层级必须作废旧预检")
                vm.applyNetworkRebuild(confirmed: true)
                try expect(f.calls.count == 1 && !vm.networkPending, "旧清单不能执行另一层级")
                try f.networkPlan(level: 3, blocked: ["请先退出 FlClash"])
                vm.previewNetworkRebuild(); try f.idle(vm)
                vm.applyNetworkRebuild(confirmed: true)
                try expect(f.calls.count == 2 && vm.toolFailed, "存在阻塞事项不得执行")
            case "network_apply_and_validate":
                try f.write("network-apply-delay", "0.15")
                let vm = f.vm(operationTimeout: 0.01)
                vm.start(); try f.idle(vm)
                vm.previewNetworkRebuild(); try f.idle(vm)
                vm.applyNetworkRebuild(confirmed: true)
                try expect(!vm.canQuit, "执行中不能退出界面")
                try f.idle(vm)
                try expect(vm.networkPending && vm.phase == .failed && !vm.toolFailed, "执行结束不能冒充保护恢复")
                let before = f.calls.count
                vm.switchTo("B")
                vm.openIsolated("https://example.test")
                vm.launchCLI(project: f.root, resume: false)
                try expect(f.calls.count == before, "待验收时不得启动桌面、CLI 或隔离浏览器")
                vm.validateNetworkProtection(); try f.idle(vm)
                try expect(!vm.networkPending && vm.phase == .ready, "完整检查通过后才能解除锁定")
            case "network_restart_keeps_interlock":
                try f.write("status", "current=A hasA=1 hasB=0 network_rebuild=1")
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                try expect(vm.networkPending && vm.phase == .failed && vm.lastCheckSummary == "待验收", "重启不能绕过待验收状态")
                try expect(ContentView(vm: vm).summaryTitle == "网络重建后等待验收", "主界面应显示维护状态")
                let before = f.calls.count
                vm.switchTo("B")
                try expect(f.calls.count == before, "重启后不得调用切换")
            case "network_failed_validation_and_rollback":
                try f.write("network-state", "{\"schema\":1,\"kind\":\"network_rebuild\",\"pending\":true,\"canRollback\":true}")
                try f.write("status", "current=A hasA=1 hasB=0 network_rebuild=1")
                let vm = f.vm()
                vm.loadNetworkState(); try f.idle(vm)
                vm.rollbackNetworkRebuild(); try f.idle(vm)
                try expect(vm.networkPending && vm.toolOutput == "已切回旧位置", "切回位置也不能跳过验收")
                try f.write("network-validate-exit", "1")
                vm.validateNetworkProtection(); try f.idle(vm)
                try expect(vm.networkPending && vm.phase == .failed && vm.toolFailed, "检查失败必须保留锁定")
            case "network_cancel_and_invalid_report":
                let vm = f.vm()
                vm.previewNetworkRebuild(); try f.idle(vm)
                try f.write("network-apply-output", "{\"schema\":1,\"kind\":\"network_rebuild\",\"success\":false,\"pending\":false,\"message\":\"已取消授权\"}")
                try f.write("network-apply-exit", "1")
                vm.applyNetworkRebuild(confirmed: true); try f.idle(vm)
                try expect(!vm.networkPending && vm.toolFailed && vm.toolOutput == "已取消授权", "取消应显示未执行")
                try f.write("network-preview", "{\"schema\":1,\"kind\":\"network_rebuild\",\"level\":1}")
                vm.previewNetworkRebuild(); try f.idle(vm)
                try expect(vm.networkPlan == nil && vm.toolFailed, "不完整清单不能被接受")
            case "network_layout":
                let vm = f.vm()
                for level in [1, 2, 3] {
                    vm.networkLevel = level
                    try f.networkPlan(level: level)
                    vm.previewNetworkRebuild(); try f.idle(vm)
                    for dark in [false, true] {
                        try render(ToolsView(vm: vm, initialSection: "rebuild"),
                                   name: "network-level-\(level)-\(dark ? "dark" : "light")",
                                   size: NSSize(width: 900, height: 700), dark: dark)
                        try f.idle(vm)
                    }
                }
                try f.write("network-state", "{\"schema\":1,\"kind\":\"network_rebuild\",\"pending\":true,\"canRollback\":true}")
                vm.loadNetworkState(); try f.idle(vm)
                try render(ToolsView(vm: vm, initialSection: "rebuild"), name: "network-pending",
                           size: NSSize(width: 900, height: 700))
                try f.idle(vm)
                try expect(f.calls.allSatisfy { $0.hasPrefix("network-rebuild state") || $0.hasPrefix("network-rebuild preview") },
                           "渲染只能读取预检与状态，不能修改网络")
            case "tools_snapshot_password":
                try f.write("status", "current=A hasA=1 hasB=1 hasC=0 hasD=0 accounts=A,B\n")
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                vm.transferSnapshot(importing: false, account: "B", file: f.root.appendingPathComponent("snapshot.dmg"), password: "secret pass", confirmation: "secret pass")
                try f.idle(vm)
                let input = try String(contentsOf: f.root.appendingPathComponent("snapshot-input"), encoding: .utf8)
                try expect(input == "secret pass\n", "密码必须经标准输入传递")
                try expect(!f.calls.joined().contains("secret pass") && !vm.toolOutput.contains("secret pass"), "密码不能进入参数或结果")
                try expect(f.calls.last?.hasSuffix("--password-stdin") == true, "必须选择非交互密码入口")
                try f.write("status", "current=A hasA=1 hasB=1 hasC=1 hasD=0 accounts=A,B,C\n")
                vm.transferSnapshot(importing: true, account: "C", file: f.root.appendingPathComponent("snapshot-c.dmg"), password: "secret pass")
                try f.idle(vm)
                try expect(vm.archived.contains("C") && f.calls.last == "status", "导入成功后必须刷新账号状态")
            case "tools_invalid_inputs":
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                let before = f.calls
                for address in ["file:///etc/passwd", "https://", "https://user:password@example.com", "https://example.com\n"] {
                    // Trailing whitespace is intentionally normalized; embedded newlines are rejected.
                    vm.openIsolated(address == "https://example.com\n" ? "https://example.com\npath" : address)
                }
                vm.transferSnapshot(importing: false, account: "A", file: f.root, password: "secret pass", confirmation: "secret pass")
                vm.transferSnapshot(importing: true, account: "A", file: f.root, password: "secret pass")
                vm.transferSnapshot(importing: true, account: "C", file: f.root, password: "one\ntwo")
                try expect(f.calls == before, "无效或危险输入不能启动核心")
                try f.write("tool-config", "{\"keepPaths\":\"\",\"policy\":\"proxy\",\"country\":\"JP\",\"timezone\":\"Asia/Tokyo\",\"locale\":\"ja_JP\",\"client\":\"tag\"}")
                vm.loadTools(); try f.idle(vm)
                let tagCalls = f.calls
                vm.webrtcPolicy = "reject"; vm.applyWebRTCPolicy()
                try expect(f.calls == tagCalls && vm.toolFailed, "TAG 必须在启动修复前拒绝策略修改")
            case "tools_proxy_privacy":
                try f.write("diagnostics", "{\"mode\":\"proxy_diagnostics\",\"checks\":[{\"name\":\"anthropic_api\",\"transport_reached\":true,\"http_status\":401},{\"name\":\"claude_web\",\"transport_reached\":true,\"http_status\":403}]}")
                let vm = f.vm()
                let proxy = "http://user:private-password@127.0.0.1:18080"
                vm.diagnoseProxy(address: proxy, config: nil); try f.idle(vm)
                let value = try String(contentsOf: f.root.appendingPathComponent("proxy-env"), encoding: .utf8)
                try expect(value == proxy && f.calls == ["diagnose-proxy"], "代理凭据只能经环境传给脱敏诊断")
                try expect(!vm.toolOutput.contains("private-password") && vm.toolOutput.contains("尚未认证") && vm.toolOutput.contains("访问受限"), "认证和访问限制不能显示为账号可用")
            case "tools_mutation_reaudit":
                try f.write("tools-delay", "0.1")
                let vm = f.vm()
                vm.resetRegion()
                try expect(vm.toolRunning && !vm.canQuit, "配置变更期间不能退出")
                vm.refresh(); vm.fixAll()
                try f.idle(vm)
                try expect(f.calls == ["set-region", "checkdetail", "get-client", "status"], "地区变更要串行完成再重新审计")
                try f.write("tools-exit", "1")
                vm.resetRegion(); try f.idle(vm)
                try expect(vm.toolFailed && f.calls.last == "status", "失败可能部分写入，仍须重新审计且保留失败状态")
            case "tools_terminal_quoting":
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                let project = f.root.appendingPathComponent("project ' $(touch INJECTED)")
                try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
                var command = ""
                vm.terminalLauncher = { value, done in command = value; done(CoreResult(output: "", succeeded: true)) }
                vm.launchCLI(project: project, resume: true)
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/bash"); p.arguments = ["-c", command]
                try p.run(); p.waitUntilExit()
                let cwd = try String(contentsOf: f.root.appendingPathComponent("cli-pwd"), encoding: .utf8).trimmingCharacters(in: .newlines)
                let args = try String(contentsOf: f.root.appendingPathComponent("cli-args"), encoding: .utf8)
                try expect(p.terminationStatus == 0 && cwd == project.path && args == "--resume", "项目路径必须原样引用且保留会话参数")
                try expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent("INJECTED").path), "项目路径不得执行命令替换")
                vm.terminalLauncher = { _, done in done(CoreResult(output: "终端授权被拒绝", succeeded: false)) }
                vm.launchCLI(project: project, resume: false)
                try expect(vm.toolFailed && vm.toolOutput == "终端授权被拒绝" && vm.canQuit, "终端失败不能显示为启动成功")
            case "tools_shell_isolation":
                let startup = f.root.appendingPathComponent("startup.sh")
                let marker = f.root.appendingPathComponent("startup-ran")
                try "touch \(VM.shellQuote(marker.path))\n".write(to: startup, atomically: true, encoding: .utf8)
                setenv("BASH_ENV", startup.path, 1)
                defer { unsetenv("BASH_ENV") }
                let vm = f.vm()
                vm.inspectCLISlot(); try f.idle(vm)
                try expect(f.calls == ["cli-current"] && !FileManager.default.fileExists(atPath: marker.path), "界面子进程不能继承覆盖命令的 Bash 启动配置")
            case "tools_layout":
                try f.write("tool-config", "{\"keepPaths\":\"# 通用配置\\nsettings.json\\nskills/\\n\",\"policy\":\"proxy\",\"country\":\"JP\",\"timezone\":\"Asia/Tokyo\",\"locale\":\"ja_JP\",\"client\":\"tag\"}")
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                let before = f.calls.count
                for dark in [false, true] {
                    for destination in ToolsView.destinations {
                        try render(ToolsView(vm: vm, initialSection: destination.id),
                                   name: "tools-\(destination.id)-\(dark ? "dark" : "light")", size: NSSize(width: 900, height: 700), dark: dark)
                        try f.idle(vm)
                    }
                }
                try expect(f.calls.dropFirst(before).allSatisfy {
                    $0 == "get-tool-config" || $0 == "network-rebuild state" || $0 == "nic-lock status"
                }, "浏览工具页面只能读取配置和状态")
            case "dashboard_layout":
                try f.write("client", "client=tag\n")
                try f.write("client-probe", "configured=tag\nalive=1\ntun_count=1\nothers=none\nclaude_desktop=0,2\n")
                try f.write("status", "current=A hasA=1 hasB=1 hasC=0 hasD=0 accounts=A,B accB=900M@2026-11-05\n")
                let details = ["代理内核": "ok:TAG 运行中", "TUN网卡": "ok:检测通过", "全局规则TUN": "ok:全局模式+TUN已接管", "出口IP": "ok:203.0.113.10/JP", "IP一致": "ok:与上次一致", "时区": "ok:Asia/Tokyo", "地区": "ok:ja_JP", "IPv6": "ok:已关闭", "DNS": "ok:走隧道", "WebRTC": "ok:STUN 仅返回代理出口地址", "保镖": "ok:巡检在线（2秒前完成）", "规则置顶": "ok:行为检测通过", "客户端语言": "ok:跟随系统（英文）", "ASN属性": "ok:Example Residential", "生态可达性": "ok:claude.ai:403 api:401"]
                try f.audit(details)
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                vm.pollClientStateIfNeeded()
                try spin { vm.claudeDesktopStatus == .backgroundOnly(2) }
                for dark in [false, true] {
                    try render(ContentView(vm: vm).frame(width: 1060, height: 760), name: "dashboard-\(dark ? "dark" : "light")", size: NSSize(width: 1060, height: 760), dark: dark)
                }
                try render(ContentView(vm: vm).frame(width: 860, height: 620), name: "dashboard-compact", size: NSSize(width: 860, height: 620))
                var warning = details
                let ipWarning = [
                    "48小时内出口IP有变化（最近：11-12 09:30:00）",
                    "变化前 IP：2001:db8:1234:5678:90ab:cdef:1234:5678 · 网段 2001:db8:1234::/48 · 归属地 US / California / Palo Alto · ASN AS64512 Example Fiber · 类型 Cable/DSL/ISP",
                    "当前 IP：203.0.113.10 · 网段 203.0.113.0/24 · 归属地 JP / Tokyo / Shinjuku · ASN AS64513 Example Hosting · 类型 Content",
                    "网段变化 · ASN 变化 · 运营组织变化 · 网络类型变化 · 国家变化",
                ]
                warning["IP一致"] = "warn:" + ipWarning.joined(separator: "\t")
                warning["WebRTC"] = "skip:用户已禁用"
                try f.audit(warning); vm.refresh(); try f.idle(vm)
                try expect(vm.rows.first(where: { $0.name == "IP 与上次一致" })?.detail == ipWarning.joined(separator: "\n"),
                           "旧核心的警告仍应显示完整文本")
                try expect(vm.ipChange == nil, "未带结构化数据时应走原有警告视图")

                warning["IP一致"] = "warn:\(ipWarning[0])"
                let comparison: [String: Any] = [
                    "changedAt": "11-12 09:30:00",
                    "summary": "跨网段 · 国家变化 · ASN 变化",
                    "fields": [
                        ["key": "ip", "before": "2001:db8:1234:5678:90ab:cdef:1234:5678", "after": "203.0.113.10", "status": "changed"],
                        ["key": "prefix", "before": "2001:db8:1234::/48 (RIPEstat BGP)", "after": "203.0.113.0/24 (RIPEstat BGP)", "status": "changed"],
                        ["key": "location", "before": "US / California / Palo Alto", "after": "JP / Tokyo / Shinjuku", "status": "changed"],
                        ["key": "asn", "before": "AS64512", "after": "AS64513", "status": "changed"],
                        ["key": "org", "before": "Example Fiber", "after": "Example Hosting", "status": "changed"],
                        ["key": "type", "before": NSNull(), "after": "Content", "status": "unknown"],
                    ],
                ]
                let event = try JSONSerialization.data(withJSONObject: comparison)
                try f.audit(warning)
                let audit = try String(contentsOf: f.root.appendingPathComponent("audit"), encoding: .utf8)
                try f.write("audit", audit + IPChange.outputPrefix + String(decoding: event, as: UTF8.self) + "\n")
                vm.refresh(); try f.idle(vm)
                guard let change = vm.ipChange else { throw TestFailure(description: "未识别出口对比") }
                try expect(vm.rows.count == 15 && vm.phase == .ready && vm.lastCheckSummary == "有警告",
                           "对比详情应附属于原有警告检查项")
                try expect(change.fields.first?.before == "2001:db8:1234:5678:90ab:cdef:1234:5678",
                           "对照表应收到完整的 IPv6 地址")
                try expect(change.fields.last?.before == nil && change.fields.last?.status == .unknown,
                           "旧样本缺失的类型应显示未确认")
                let width: CGFloat = 480
                let collapsed = NSHostingView(rootView: ContentView(vm: vm).checksCard.frame(width: width))
                let collapsedHeight = collapsed.fittingSize.height
                try render(ContentView(vm: vm).frame(width: 860, height: 620),
                           name: "dashboard-warning-compact", size: NSSize(width: 860, height: 620))
                vm.openIPHistory()
                let showingDetails = NSHostingView(rootView: ContentView(vm: vm).checksCard.frame(width: width))
                try expect(abs(showingDetails.fittingSize.height - collapsedHeight) < 1,
                           "打开 IP 对比与历史弹窗时，左侧检查列表高度不能变化")
                try expect(vm.showIPHistory && vm.hasPresentedSheet, "打开对比应弹出统一的 IP 变化与历史弹窗")
                let combinedSheet = NSHostingView(rootView: IPHistorySheet(vm: vm))
                try expect(combinedSheet.fittingSize.width <= 680, "合并后的弹窗宽度应保持在 680pt")
                var enrichedComparison = comparison
                enrichedComparison["distance"] = "约 397 km"
                enrichedComparison["advice"] = [
                    "level": "medium",
                    "title": "跨城约 397 km · 建议关闭静置 2 小时",
                    "detail": "物理距离跨度较大，建议退出 Claude 再等待约 1 小时 50 分钟（已过 10 分钟），或切回原城市节点。",
                ]
                let enrichedData = try JSONSerialization.data(withJSONObject: enrichedComparison)
                try f.audit(warning)
                let baseAudit = try String(contentsOf: f.root.appendingPathComponent("audit"), encoding: .utf8)
                try f.write("audit", baseAudit + IPChange.outputPrefix + String(decoding: enrichedData, as: UTF8.self) + "\n")
                vm.refresh(); try f.idle(vm)
                guard let enrichedChange = vm.ipChange else { throw TestFailure(description: "未识别含距离建议的出口对比") }
                try expect(enrichedChange.distance == "约 397 km" && enrichedChange.advice?.level == .medium,
                           "应解析估算距离与静置建议")
                for dark in [false, true] {
                    try render(IPHistorySheet(vm: vm),
                               name: "ip-history-with-comparison-\(dark ? "dark" : "light")",
                               size: NSSize(width: 680, height: 580), dark: dark)
                }
                vm.showIPHistory = false
                warning["DNS"] = "fail:未走隧道，请检查客户端 DNS 配置"
                try f.audit(warning); vm.refresh(); try f.idle(vm)
                try expect(vm.ipChange == nil, "下一轮缺少对比时不能残留旧数据")
                let clientHeight = NSHostingView(rootView: ContentView(vm: vm).clientCard.frame(width: 292)).fittingSize.height
                let retryHeight = NSHostingView(rootView: ContentView(vm: vm).retryCard.frame(width: 292).buttonStyle(ClaudeActionStyle())).fittingSize.height
                try expect(clientHeight <= 70 && retryHeight <= 76, "代理选择与空错误提示不能挤占账号区域")
                for dark in [false, true] {
                    try render(ContentView(vm: vm).frame(width: 1060, height: 760), name: "dashboard-failed-\(dark ? "dark" : "light")", size: NSSize(width: 1060, height: 760), dark: dark)
                }
                vm.banner = String(repeating: "错误详情较长时应保持卡片紧凑，可悬停查看完整信息。", count: 12)
                let longHeight = NSHostingView(rootView: ContentView(vm: vm).retryCard.frame(width: 292).buttonStyle(ClaudeActionStyle())).fittingSize.height
                try expect(longHeight <= 110, "长错误内容不能无限撑高右侧卡片")
                try render(ContentView(vm: vm).frame(width: 1060, height: 760), name: "dashboard-long-error", size: NSSize(width: 1060, height: 760))
                try f.write("check-delay", "0.8")
                vm.refresh()
                try render(ContentView(vm: vm).frame(width: 1060, height: 760), name: "dashboard-loading", size: NSSize(width: 1060, height: 760))
                try f.idle(vm)
                try f.write("check-config", "{\"disabled\":[],\"allowOptionalFailures\":false,\"logging\":true}")
                vm.updateText = "OK:已是最新版本（隔离界面示例）\n核心、界面与校验清单一致。"
                for dark in [false, true] {
                    let suffix = dark ? "dark" : "light"
                    try render(CheckSettingsView(vm: vm), name: "settings-\(suffix)", size: NSSize(width: 640, height: 680), dark: dark)
                    try render(UpdateSheet(vm: vm), name: "update-\(suffix)", size: NSSize(width: 640, height: 400), dark: dark)
                    try render(FingerprintView(text: "字体=ok:示例结果\nGPU=ok:示例设备\n显示=ok:示例分辨率\n虚拟机=ok:示例结果"), name: "fingerprint-\(suffix)", size: NSSize(width: 640, height: 460), dark: dark)
                    try render(AIPromptSheet(text: "这是隔离界面验证使用的示例提示词。\n\n请先阅读 AGENTS.md，再按授权范围执行操作。"), name: "handoff-\(suffix)", size: NSSize(width: 640, height: 520), dark: dark)
                }
            case "dashboard_status":
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                try expect(ContentView(vm: vm).summaryState == .ok, "全部通过时应显示通过状态")
                try f.audit(["IP一致": "warn:示例警告"])
                vm.refresh(); try f.idle(vm)
                try expect(ContentView(vm: vm).summaryState == .warn && ContentView(vm: vm).summaryTitle.contains("留意"), "警告不能显示为环境全部正常")
                try f.audit(["WebRTC": "skip:用户已禁用"])
                vm.refresh(); try f.idle(vm)
                try expect(ContentView(vm: vm).summaryState == .skip && ContentView(vm: vm).summaryTitle.contains("跳过"), "跳过必须在总览明确说明")
                try f.audit(["TUN网卡": "fail:示例断开"])
                vm.refresh(); try f.idle(vm)
                try expect(ContentView(vm: vm).summaryState == .fail && ContentView(vm: vm).summaryTitle.contains("未通过"), "硬性失败必须显示未通过")
            case "desktop_process_status":
                let proxy = "configured=tag\nalive=1\ntun_count=1\nothers=none\n"
                let vm = f.vm(checkTimeout: 4)
                try f.write("check-delay", "1.5")
                try f.write("client-probe", proxy + "claude_desktop=1,2\n")
                vm.start()
                vm.pollClientStateIfNeeded()
                try spin { vm.claudeDesktopStatus == .running(background: 2) }
                try expect(vm.isBusy, "桌面状态不用等环境检查结束")
                try f.idle(vm)

                func poll(_ snapshot: String, _ expected: ClaudeDesktopStatus) throws {
                    try f.write("client-probe", snapshot)
                    vm.pollClientStateIfNeeded()
                    try spin { vm.claudeDesktopStatus == expected }
                }
                try poll(proxy + "claude_desktop=0,2\n", .backgroundOnly(2))
                try poll(proxy + "claude_desktop=0,0\n", .stopped)
                try poll(proxy, .unavailable)
                try expect(f.calls.filter { $0 == "checkdetail" }.count == 1, "Claude 状态变化不能触发环境检查")

                let changedProxy = proxy.replacingOccurrences(of: "tun_count=1", with: "tun_count=0")
                try poll(changedProxy + "claude_desktop=0,0\n", .stopped)
                try spin { f.calls.filter { $0 == "checkdetail" }.count == 2 }
                try f.idle(vm)
            case "desktop_quit_controls":
                let proxy = "configured=tag\nalive=1\ntun_count=1\nothers=none\n"
                var quitRequests = 0
                var mainAcceptsQuit = true
                let vm = VM(core: f.core.path, checkTimeout: 2, operationTimeout: 2,
                            noticeDefaults: f.noticeDefaults, desktopQuitRequest: { quitRequests += 1; return mainAcceptsQuit })
                func snapshot(_ counts: String) throws {
                    try f.write("client-probe", proxy + "claude_desktop=\(counts)\n")
                }
                func pollUntil(_ condition: () -> Bool) throws {
                    try spin {
                        if condition() { return true }
                        vm.pollClientStateIfNeeded()
                        return false
                    }
                }
                func helperRequests() -> Int { f.calls.filter { $0 == "quit-desktop-helpers" }.count }

                try snapshot("1,2")
                vm.start(); try f.idle(vm)
                try pollUntil { vm.claudeDesktopStatus == .running(background: 2) }
                try expect(vm.canQuitClaudeDesktop, "主程序运行时可正常退出")
                try render(ContentView(vm: vm).frame(width: 1060, height: 760), name: "dashboard-desktop-quit", size: NSSize(width: 1060, height: 760))
                let probesBefore = f.calls.filter { $0 == "detect-client" }.count
                vm.quitClaudeDesktop()
                vm.quitClaudeDesktop()
                try pollUntil { f.calls.filter { $0 == "detect-client" }.count > probesBefore }
                try expect(quitRequests == 1 && vm.isQuittingClaudeDesktop && helperRequests() == 0,
                           "确认主程序退出前，不得清理助手或重复发送退出请求")

                try snapshot("0,2")
                try pollUntil {
                    let calls = f.calls
                    guard let cleanup = calls.firstIndex(of: "quit-desktop-helpers") else { return false }
                    return calls.dropFirst(cleanup + 1).contains("detect-client")
                }
                try expect(helperRequests() == 1 && vm.isQuittingClaudeDesktop && vm.claudeDesktopStatus == .backgroundOnly(2),
                           "自动处理残留助手后仍需等待确认")
                try snapshot("0,0")
                try pollUntil { !vm.isQuittingClaudeDesktop && vm.claudeDesktopStatus == .stopped }
                try expect(!vm.canQuitClaudeDesktop && helperRequests() == 1 && vm.desktopQuitMessage.isEmpty,
                           "一次点击足够，确认已退出后停用按钮")

                try snapshot("1,0")
                try pollUntil { vm.claudeDesktopStatus == .running(background: 0) }
                vm.quitClaudeDesktop()
                try snapshot("0,0")
                try pollUntil { !vm.isQuittingClaudeDesktop && vm.claudeDesktopStatus == .stopped }
                try expect(quitRequests == 2 && helperRequests() == 1, "正常退出未留助手时不执行清理")

                try snapshot("0,2")
                try pollUntil { vm.claudeDesktopStatus == .backgroundOnly(2) }
                try f.write("desktop-quit-exit", "1\n")
                vm.quitClaudeDesktop()
                try f.idle(vm)
                try expect(!vm.desktopQuitMessage.isEmpty && vm.claudeDesktopStatus == .backgroundOnly(2), "结束后台失败必须保留实际状态")
                try f.write("desktop-quit-exit", "0\n")
                vm.quitClaudeDesktop()
                try snapshot("0,0")
                try pollUntil { !vm.isQuittingClaudeDesktop && vm.claudeDesktopStatus == .stopped }
                try expect(quitRequests == 2 && helperRequests() == 3, "仅剩助手时复用同一退出按钮")

                try snapshot("1,2")
                try pollUntil { vm.claudeDesktopStatus == .running(background: 2) }
                mainAcceptsQuit = false
                vm.quitClaudeDesktop()
                try expect(quitRequests == 3 && helperRequests() == 3 && !vm.desktopQuitMessage.isEmpty,
                           "无法请求主程序正常退出时，不自动结束助手")
                try expect(f.calls.filter { $0 == "checkdetail" }.count == 1, "退出 Claude 不重跑网络环境检查")
            case "tag_client_recognized":
                try f.write("client", "client=tag\n")
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                try expect(vm.currentClient == "tag", "应读取 TAG 客户端")
                try expect(VM.clientChoices.contains { $0.key == "tag" && $0.label == "TAG" }, "客户端列表应包含 TAG")
            case "in_app_update_relaunch":
                try f.write("update-output", "OK:已是最新版本\n")
                let vm = f.vm()
                var relaunches = 0
                vm.onRelaunchRequested = { relaunches += 1 }
                vm.performUpdate(); try f.idle(vm)
                try expect(f.calls == ["update --gui"], "立即更新应调用 update --gui")
                try expect(relaunches == 0, "已是最新版本时不应重启应用")
                try f.write("update-output", "OK:核心脚本更新完成 2026-11-05；App 与系统守护由安装器更新\n")
                vm.performUpdate(); try f.idle(vm)
                try expect(relaunches == 0, "仅更新核心时不应重启界面")
                try expect(!vm.updateText.contains("正在重启"), "仅更新核心不应显示正在重启")
                try expect(Array(f.calls.suffix(4)) == ["update --gui", "checkdetail", "get-client", "status"],
                           "更新核心后应刷新检查和账号状态")
                try f.write("update-output", "OK:核心脚本更新完成 2026-11-04（已同步更新：界面App）\n")
                vm.performUpdate(); try f.idle(vm)
                try expect(relaunches == 1, "更新成功后应请求自动重启应用")
                try expect(vm.updateText.contains("正在重启 Claude 切换器"), "应提示正在重启")
                try f.write("update-exit", "1")
                try f.write("update-output", "FAIL:新版自检未通过,已自动回滚\n")
                vm.performUpdate(); try f.idle(vm)
                try expect(relaunches == 1, "更新失败时不应重启应用")
                try f.write("update-exit", "0")
                try f.write("update-output", "OK:核心脚本更新完成（已同步更新：界面App）\n")
                let withoutRelaunch = f.vm()
                withoutRelaunch.performUpdate(); try f.idle(withoutRelaunch)
                try expect(withoutRelaunch.updateText.contains("无法自动重启"), "缺少重启处理时应提示用户")
            case "bettbox_client_integration":
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                let before = f.calls.count
                vm.setClient("bettbox"); try f.idle(vm)
                try expect(vm.phase == .ready && vm.currentClient == "bettbox", "Bettbox 切换后必须重新完成审计")
                try expect(Array(f.calls.dropFirst(before)) == ["set-client bettbox --gui", "checkdetail", "get-client", "status"], "新客户端必须同步保镖并重查")
                try expect(VM.clientChoices.contains { $0.key == "tag" } && VM.clientChoices.contains { $0.key == "bettbox" }, "新增客户端不能丢掉 TAG")
                try expect(!vm.supportsWebRTCPolicy, "Bettbox 不能误用其他客户端的规则改写")
            case "official_release_layout":
                for dark in [false, true] {
                    try render(OfficialReleaseNoticeView(onAcknowledge: {}),
                               name: "official-release-\(dark ? "dark" : "light")",
                               size: NSSize(width: 420, height: 460), dark: dark)
                }
            case "official_release_acknowledgement":
                let vm = f.vm()
                vm.prepareOfficialReleaseNotice()
                try expect(vm.activeNotice == .officialRelease, "首次应展示免费提醒")
                try expect(OfficialReleaseReminder.shouldShow(in: f.noticeDefaults), "显示不等于已读")
                vm.activeNotice = nil // 关闭按钮或系统关闭，不等于点击「知道了」。
                vm.prepareOfficialReleaseNotice()
                try expect(vm.activeNotice == nil, "同次运行不应重复自动提醒")

                let restarted = f.vm()
                restarted.prepareOfficialReleaseNotice()
                try expect(restarted.activeNotice == .officialRelease, "未确认时下次启动仍应提醒")
                restarted.acknowledgeOfficialReleaseNotice()
                try expect(restarted.activeNotice == nil, "确认应关闭提醒")

                guard let freshDefaults = UserDefaults(suiteName: f.suiteName) else {
                    throw TestFailure(description: "无法重新打开隔离偏好存储")
                }
                let acknowledged = VM(core: f.core.path, noticeDefaults: freshDefaults)
                acknowledged.prepareOfficialReleaseNotice()
                try expect(acknowledged.activeNotice == nil, "新模型和偏好实例应保留确认状态")
                acknowledged.presentNotice(.officialRelease)
                try expect(acknowledged.activeNotice == .officialRelease, "已读后仍可手动复看")
                acknowledged.activeNotice = nil
                acknowledged.presentNotice(.security)
                try expect(acknowledged.activeNotice == .security, "安全公告仍应可访问")
                try expect(f.calls.isEmpty, "查看提醒不应调用核心脚本")
            case "official_release_modal_guard":
                let vm = f.vm()
                vm.showToolsSheet = true
                vm.presentNotice(.officialRelease)
                try expect(vm.activeNotice == nil, "工具箱未关闭时不能叠加公告")
                vm.showToolsSheet = false
                vm.showSettingsSheet = true
                vm.presentNotice(.officialRelease)
                try expect(vm.activeNotice == nil, "设置未关闭时不能叠加公告")
                vm.showSettingsSheet = false
                vm.showUpdateSheet = true
                vm.presentNotice(.officialRelease)
                try expect(vm.activeNotice == nil, "更新未关闭时不能叠加公告")
                vm.showUpdateSheet = false
                vm.showFingerprint = true
                vm.presentNotice(.officialRelease)
                try expect(vm.activeNotice == nil, "指纹未关闭时不能叠加公告")
                vm.showFingerprint = false
                vm.showAIPrompt = true
                vm.presentNotice(.officialRelease)
                try expect(vm.activeNotice == nil, "提示词未关闭时不能叠加公告")
                vm.showAIPrompt = false
                vm.presentNotice(.security)
                vm.presentNotice(.officialRelease)
                try expect(vm.activeNotice == .security, "不能覆盖已打开的安全公告")
                vm.activeNotice = nil
                vm.presentNotice(.officialRelease)
                try expect(vm.activeNotice == .officialRelease, "其他面板关闭后可查看提醒")
                try expect(OfficialReleaseReminder.shouldShow(in: f.noticeDefaults), "手动查看不应自动标记已读")
            case "official_release_window_lifecycle":
                try f.write("client-probe", "configured=clash-verge\nalive=1\ntun_count=1\nothers=none\nclaude_desktop=0,0\n")
                let auditCalls = ["checkdetail", "get-client", "status"]
                let vm = f.vm()
                let delegate = AppDelegate(vm: vm)
                delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
                try spin { vm.activeNotice == .officialRelease }
                try spin { delegate.mainWindow?.attachedSheet != nil }
                try f.idle(vm)
                try spin { f.calls.contains("detect-client") }
                try expect(delegate.mainWindow?.isVisible == true, "首次提醒需要可见窗口")
                try expect(f.calls.filter { $0 != "detect-client" } == auditCalls, "提醒不得中断或重复启动检查")
                vm.acknowledgeOfficialReleaseNotice()
                try spin { delegate.mainWindow?.attachedSheet == nil }
                let first = delegate.mainWindow
                first?.performClose(nil)
                delegate.showMainWindow()
                _ = delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: false)
                try expect(delegate.mainWindow === first && first?.isVisible == true, "重开仍应复用窗口")
                try expect(vm.activeNotice == nil, "确认后重开不自动提醒")
                first?.orderOut(nil)
                delegate.showMainWindow()
                vm.presentNotice(.officialRelease)
                try spin { first?.attachedSheet != nil }
                try expect(first?.isVisible == true && vm.activeNotice == .officialRelease, "隐藏窗口后可手动复看")
                try expect(f.calls.filter { $0 != "detect-client" } == auditCalls, "手动查看不得重复审计")
                vm.activeNotice = nil
                try spin { first?.attachedSheet == nil }
                first?.orderOut(nil)
            case "multi_account_status":
                try f.write("status", "current=A hasA=1 hasB=1 hasC=1 hasD=0 accounts=A,B,C accA=1.2G@2026-10-20 accB=900M@2026-10-19 accC=2.0G@2026-10-18\n")
                try f.write("switch-output", "OK:已切换到账号 C\n")
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                try expect(vm.archived == Set(["A", "B", "C"]), "应解析三个已建档账号")
                try expect(vm.stamps["A"] == AccountStamp(size: "1.2G", date: "2026-10-20"), "应解析账号大小与日期")
                let card = ContentView(vm: vm)
                try expect(card.accountSubtitle("A") == "当前", "当前账号副标题不正确")
                try expect(card.accountSubtitle("B") == "已建档 · 900M · 10-19", "已建档副标题应带大小与日期")
                try expect(card.accountSubtitle("D") == "未初始化", "空槽位副标题不正确")
                vm.switchTo("C"); try f.idle(vm)
                try expect(vm.current == "C" && vm.note.isEmpty, "已建档的 C 不应提示首次登录")
                try expect(f.calls.contains("switch C"), "C 应被允许切换")
            case "first_use_cd_note":
                try f.write("status", "current=A hasA=1 hasB=1 hasC=1 hasD=0 accounts=A,B,C\n")
                try f.write("switch-output", "OK:已切换到账号 D\n")
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                vm.switchTo("D"); try f.idle(vm)
                try expect(vm.current == "D", "D 应被允许切换")
                try expect(vm.note.contains("D 号首次使用") && vm.note.contains("登录"), "D 首次使用应提示登录")
            case "legacy_status_fallback":
                try f.write("status", "current=B hasA=1 hasB=1\n")
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                try expect(vm.current == "B" && vm.archived == Set(["A", "B"]), "旧版 status 应回退为 A/B")
            case "invalid_multi_account_status":
                try f.write("status", "current=A hasA=1 hasB=0 hasC=0 hasD=0 accounts=A,E\n")
                let vm = f.vm()
                try f.deniedSwitch(vm)
                try expect(vm.current == "未知", "非法账号列表不可进入界面")
            case "warnings_allowed":
                try f.audit(["ASN属性": "warn:演示机房"])
                let vm = f.vm()
                vm.switchTo("B")
                try f.idle(vm)
                try expect(vm.lastCheckSummary == "有警告" && vm.current == "B", "警告应展示并允许切换")
                try expect(f.calls == ["checkdetail", "get-client", "status", "switch B"], "切换前必须先完整审计")
            case "skipped_optional_allowed":
                try f.audit(["DNS": "skip:用户已禁用", "WebRTC": "skip:用户已禁用"])
                let vm = f.vm()
                vm.switchTo("B")
                try f.idle(vm)
                try expect(vm.phase == .done && vm.current == "B", "显式跳过的非关键项不应阻断切换")
                try expect(vm.rows.first { $0.name == "DNS 走隧道" }?.state == .skip, "跳过项必须显示 skip")
            case "settings_round_trip":
                try f.write("check-config", #"{"disabled":["DNS"],"allowOptionalFailures":true,"logging":false}"#)
                let vm = f.vm()
                vm.loadCheckConfig()
                try spin { !vm.settingsBusy }
                try expect(vm.disabledChecks == Set(["DNS"]), "应读取已禁用的 DNS 检查")
                try expect(vm.allowOptionalFailures && !vm.loggingEnabled, "应读取非关键失败与日志设置")
                vm.disabledChecks.insert("WebRTC")
                vm.saveCheckConfig()
                try spin { !vm.settingsBusy }
                try f.idle(vm)
                let saved = try String(contentsOf: f.root.appendingPathComponent("saved-config"), encoding: .utf8)
                guard let data = saved.data(using: .utf8) else { throw TestFailure(description: "配置不是有效 UTF-8") }
                let config = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                let disabled = config?["disabled"] as? [String]
                try expect(Set(disabled ?? []) == Set(["DNS", "WebRTC"]), "保存必须保留已有禁用项并加入 WebRTC")
                try expect(config?["allowOptionalFailures"] as? Bool == true, "保存必须保留非关键失败设置")
                try expect(config?["logging"] as? Bool == false, "保存必须保留日志开关")
                try expect(f.calls.contains("checkdetail"), "保存成功后必须重新检查")
            case "local_status_refresh":
                let vm = f.vm()
                vm.refreshAccountStatus()
                try expect(f.calls.isEmpty, "菜单提前出现时不可抢占启动审计")
                vm.start(); try f.idle(vm)
                try f.write("status", "current=B hasA=1 hasB=1\n")
                vm.refreshAccountStatus(); try f.idle(vm)
                try expect(f.calls == ["checkdetail", "get-client", "status", "status"], "展开菜单只应读取本地状态")
                try expect(vm.current == "B" && vm.lastCheckSummary == "通过", "账号更新不应改变上次审计结果")
            case "fresh_audit":
                let vm = f.vm()
                vm.refresh(); try f.idle(vm)
                try f.audit(["TUN网卡": "fail:已断开"])
                try f.deniedSwitch(vm)
                try expect(f.calls.filter { $0 == "checkdetail" }.count == 2, "不可复用上次通过结果")
            case "failed_check":
                try f.audit(["WebRTC": "fail:演示失败"])
                try f.deniedSwitch(f.vm())
            case "incomplete_check":
                try f.write("audit", auditKeys.dropLast().map { "\($0)=ok" }.joined(separator: "\n"))
                try f.deniedSwitch(f.vm())
            case "duplicate_check":
                try f.write("audit", auditKeys.dropLast().map { "\($0)=ok" }.joined(separator: "\n") + "\n代理内核=ok\n")
                try f.deniedSwitch(f.vm())
            case "duplicate_overwrite":
                try f.audit(["TUN网卡": "fail:断开"])
                let s = try String(contentsOf: f.root.appendingPathComponent("audit"), encoding: .utf8)
                try f.write("audit", s + "TUN网卡=ok\n")
                try f.deniedSwitch(f.vm())
            case "empty_check":
                try f.write("audit", "")
                try f.deniedSwitch(f.vm())
            case "unknown_check_code":
                try f.audit(["TUN网卡": "unknown"])
                try f.deniedSwitch(f.vm())
            case "empty_check_code":
                try f.audit(["TUN网卡": ""])
                try f.deniedSwitch(f.vm())
            case "nonzero_check":
                try f.write("check-exit", "7")
                try f.deniedSwitch(f.vm())
            case "timeout_check":
                try f.write("check-delay", "3")
                let vm = f.vm(checkTimeout: 0.1)
                try f.deniedSwitch(vm)
                try expect(vm.lastCheckSummary == "失败" && vm.banner.contains("超时"), "超时不可展示通过")
            case "invalid_status":
                try f.write("status", "current=B hasB=1")
                let vm = f.vm()
                try f.deniedSwitch(vm)
                try expect(vm.current == "未知", "账号读取失败不可沿用旧状态")
                try expect(vm.lastCheckSummary == "失败", "账号读取失败时菜单不可显示通过")
            case "nonzero_status":
                try f.write("status-exit", "1")
                try f.deniedSwitch(f.vm())
            case "switch_note_then_failure":
                try f.write("switch-output", "NOTE:开始切换\nFAIL:模拟归档失败\n")
                let vm = f.vm()
                vm.switchTo("B"); try f.idle(vm)
                try expect(vm.phase == .failed && vm.current == "A", "NOTE 后的 FAIL 不可当作成功")
            case "empty_switch":
                try f.write("switch-output", "")
                let vm = f.vm()
                vm.switchTo("B"); try f.idle(vm)
                try expect(vm.phase == .failed && vm.current == "A", "空切换结果不可当作成功")
            case "nonzero_switch":
                try f.write("switch-exit", "4")
                let vm = f.vm()
                vm.switchTo("B"); try f.idle(vm)
                try expect(vm.phase == .failed && vm.current == "A", "非零退出即使打印 OK 也不可当作成功")
            case "timeout_switch":
                try f.write("switch-delay", "3")
                let vm = f.vm(operationTimeout: 0.1)
                vm.switchTo("B"); try f.idle(vm)
                try expect(vm.phase == .failed && vm.current == "A" && vm.canQuit, "切换超时应恢复可操作状态")
            case "busy_guard":
                try f.write("switch-delay", "0.2")
                let vm = f.vm()
                vm.switchTo("B")
                try expect(!vm.canQuit, "切换请求开始后不可退出")
                vm.switchTo("A"); vm.refresh(); vm.fixAll(); vm.inspectFingerprint()
                try f.idle(vm)
                try expect(f.calls == ["checkdetail", "get-client", "status", "switch B"], "忙碌时应忽略重复操作")
                try expect(vm.canQuit && vm.current == "B", "切换完成后应允许退出")
            case "fix_guard":
                try f.write("fix-delay", "0.2")
                let vm = f.vm()
                vm.fixAll()
                try expect(!vm.canQuit, "修复期间不可退出")
                vm.refresh(); vm.switchTo("B"); vm.fixAll()
                try f.idle(vm)
                try expect(f.calls == ["fix", "checkdetail", "get-client", "status"], "修复结束必须重新检查，不能并行执行")
                try expect(vm.canQuit && vm.phase == .ready, "修复后应该可以退出")
            case "failed_fix":
                try f.write("fix-exit", "1")
                let vm = f.vm()
                vm.fixAll(); try f.idle(vm)
                try expect(vm.phase == .failed && vm.canQuit && f.calls == ["fix"], "修复失败不可被后续状态覆盖")
            case "checking_allows_quit":
                try f.write("check-delay", "0.2")
                let vm = f.vm()
                vm.refresh()
                try expect(vm.canQuit, "普通检查期间应允许退出")
                try f.idle(vm)
            case "hide_after_success":
                let vm = f.vm()
                var hidden = false
                vm.onSwitchCompleted = { hidden = true }
                vm.switchTo("B"); try f.idle(vm)
                try expect(vm.phase == .done && !hidden, "成功提示应该短暂保留")
                try spin(until: { hidden })
                try expect(vm.phase == .ready && vm.current == "B", "成功后应恢复就绪，不应退出进程")
            case "reopen_cancels_hide":
                let vm = f.vm()
                var hidden = false
                vm.onSwitchCompleted = { hidden = true }
                vm.switchTo("B"); try f.idle(vm)
                vm.prepareToShow()
                pump(2.4)
                try expect(!hidden && vm.phase == .ready, "主动重开窗口后不能被旧回调隐藏")
            case "window_lifecycle":
                let vm = f.vm()
                let app = NSApplication.shared
                let delegate = AppDelegate(vm: vm)
                app.setActivationPolicy(.accessory)
                delegate.showMainWindow()
                let first = delegate.mainWindow
                try expect(first?.isVisible == true, "首次启动应该显示窗口")
                first?.performClose(nil)
                try expect(first?.isVisible == false, "关窗应该隐藏")
                try expect(!delegate.applicationShouldTerminateAfterLastWindowClosed(app), "关窗不应退出")
                delegate.showMainWindow()
                try expect(delegate.mainWindow === first && first?.isVisible == true, "重开应该复用同一窗口")
                delegate.mainWindow?.miniaturize(nil)
                delegate.showMainWindow()
                try expect(first?.isMiniaturized == false, "重开应该恢复最小化窗口")
                first?.orderOut(nil)
            case "termination_guard":
                let vm = f.vm()
                let delegate = AppDelegate(vm: vm)
                let app = NSApplication.shared
                try expect(delegate.applicationShouldTerminate(app) == .terminateNow, "空闲时应该允许退出")
                try f.write("fix-delay", "0.2")
                vm.fixAll()
                try expect(delegate.applicationShouldTerminate(app) == .terminateCancel, "系统退出也必须保护修复操作")
                try f.idle(vm)
                try expect(delegate.applicationShouldTerminate(app) == .terminateNow, "修复结束应该解除退出保护")
            case "status_badge_states":
                let vm = f.vm()
                vm.start(); try f.idle(vm)
                try expect(vm.statusBadge.title == "环境安全" && vm.statusBadge.kind == .safe, "全部通过时应显示环境安全")
                try f.audit(["ASN属性": "warn:未获取(ipinfo:HTTP 429)"])
                vm.refresh(); try f.idle(vm)
                try expect(vm.phase == .ready && vm.statusBadge.title == "有警告" && vm.statusBadge.kind == .warning, "存在警告项时总评不应显示环境安全")
                try f.audit(["DNS": "skip:用户已禁用"])
                vm.refresh(); try f.idle(vm)
                try expect(vm.phase == .ready && vm.statusBadge.title == "通过（含跳过）" && vm.statusBadge.kind == .skipped, "存在跳过项时总评应标明含跳过")
                try f.audit(["出口IP": "fail:CN"])
                vm.refresh(); try f.idle(vm)
                try expect(vm.phase == .failed && vm.statusBadge.title == "检查未过" && vm.statusBadge.kind == .failed, "硬性失败应显示检查未过")
            case "quit_with_claude_success":
                try f.write("quit-claude-delay", "0.15")
                let vm = f.vm()
                var terminated = false
                var failedMessage = ""
                vm.quitWithClaude(onTerminated: { terminated = true }, onFailure: { failedMessage = $0 })
                try expect(!vm.canQuit && vm.isQuittingWithClaude, "联动关闭期间不可重复退出")
                try spin { terminated }
                try expect(failedMessage.isEmpty && f.calls == ["quit-claude"], "成功后应调用 quit-claude 并退出")
                try expect(vm.canQuit && !vm.isQuittingWithClaude, "结束后应恢复状态")
            case "quit_with_claude_failure":
                try f.write("quit-claude-exit", "1")
                try f.write("quit-claude-output", "FAIL:Claude Code CLI 未能退出，请手动退出后重试\n")
                let vm = f.vm()
                var terminated = false
                var failedMessage = ""
                vm.quitWithClaude(onTerminated: { terminated = true }, onFailure: { failedMessage = $0 })
                try spin { !failedMessage.isEmpty }
                try expect(!terminated && failedMessage.contains("FAIL:"), "关闭失败时绝不能静默退出")
                try expect(vm.canQuit && !vm.isBusy, "失败后应恢复可操作状态")
                try f.write("quit-claude-exit", "2")
                try f.write("quit-claude-output", "用法: claude-switch.sh check|status\n")
                failedMessage = ""
                vm.quitWithClaude(onTerminated: { terminated = true }, onFailure: { failedMessage = $0 })
                try spin { !failedMessage.isEmpty }
                try expect(!terminated && failedMessage.contains("不支持联动关闭"), "旧版核心应明确提示不支持")
            case "exit_ip_monitor":
                let vm = f.vm()
                var reveals = 0
                var alerts: [ExitIPAlert] = []
                vm.onIPChangeWindowReveal = { reveals += 1 }
                vm.onIPChangeDetected = { alerts.append($0) }
                vm.start(); try f.idle(vm)
                let initialChecks = f.calls.filter { $0 == "checkdetail" }.count
                // 1. 同一 IP 时不触发重查与告警
                try f.write("guard-ip", "status=same\nip=106.178.150.201\nloc=JP\n")
                vm.pollExitIPIfNeeded()
                try spin { !vm.isPollingExitIP }
                try f.idle(vm)
                try expect(f.calls.contains("guard-exit-ip") && alerts.isEmpty && reveals == 0 && f.calls.filter { $0 == "checkdetail" }.count == initialChecks,
                           "出口 IP 未变化时不应触发告警或重查")
                // 2. IP 变化且断开 Claude -> 立即唤起窗口、展开对比、刷新审计并告警
                try f.write("guard-ip", "status=changed\nreason=ip_changed\nbefore=106.178.150.201\nafter=106.178.149.35\nloc=JP\ntarget_loc=JP\ndisconnected=1\n")
                vm.pollExitIPIfNeeded()
                try spin { !vm.isPollingExitIP && alerts.count == 1 }
                try f.idle(vm)
                try expect(reveals == 1 && vm.showIPHistory, "检测到 IP 变化应立即唤起主窗口并打开合并弹窗")
                try expect(alerts[0].disconnected && alerts[0].before == "106.178.150.201" && alerts[0].after == "106.178.149.35",
                           "告警应包含完整的新旧 IP 与断连状态")
                try expect(f.calls.filter { $0 == "checkdetail" }.count == initialChecks + 1, "IP 变化应触发一次完整环境重查")
                // 3. 持续国家不符且未再次断开 Claude 时应去重，避免每轮死循环刷新
                try f.write("guard-ip", "status=changed\nreason=country_mismatch\nbefore=1.2.3.4\nafter=1.2.3.4\nloc=US\ntarget_loc=JP\ndisconnected=0\n")
                vm.pollExitIPIfNeeded()
                try spin { !vm.isPollingExitIP && alerts.count == 2 }
                try f.idle(vm)
                try expect(alerts[1].reason == "country_mismatch", "同 IP 跨国不符也必须触发告警")
                let checksAfterMismatch = f.calls.filter { $0 == "checkdetail" }.count
                let guardCallsBefore = f.calls.filter { $0 == "guard-exit-ip" }.count
                vm.pollExitIPIfNeeded()
                try spin { !vm.isPollingExitIP && f.calls.filter { $0 == "guard-exit-ip" }.count > guardCallsBefore }
                try f.idle(vm)
                try expect(alerts.count == 2 && f.calls.filter { $0 == "checkdetail" }.count == checksAfterMismatch,
                           "同一未解决的国家不符且未再次断开时不应重复刷新与弹窗")
                // 4. 恢复正常 (status=same) 后重置去重键，再次异常可重新告警
                try f.write("guard-ip", "status=same\nip=106.178.149.35\nloc=JP\n")
                let guardCallsSame = f.calls.filter { $0 == "guard-exit-ip" }.count
                vm.pollExitIPIfNeeded()
                try spin { !vm.isPollingExitIP && f.calls.filter { $0 == "guard-exit-ip" }.count > guardCallsSame }
                try f.idle(vm)
                try f.write("guard-ip", "status=changed\nreason=country_mismatch\nbefore=1.2.3.4\nafter=1.2.3.4\nloc=US\ntarget_loc=JP\ndisconnected=0\n")
                vm.pollExitIPIfNeeded()
                try spin { !vm.isPollingExitIP && alerts.count == 3 }
                try f.idle(vm)
            case "idle_auto_quit_settings_persistence":
                let clock = FakeClock()
                let probe = FakeClaudeActivityProbe()
                let vm = f.vm(activityProbe: probe, nowProvider: { clock.now })
                try expect(vm.idleAutoQuitOption == .off && vm.idleAutoQuitState == .disabled, "默认应关闭空闲自动退出")
                try expect(vm.idleAutoQuitStatusLine.isEmpty && probe.lifecycleStartedCount == 0, "关闭时不应启动监听或显示状态")

                f.noticeDefaults.set(-5, forKey: IdleAutoQuitSettings.minutesKey)
                try expect(IdleAutoQuitSettings.load(from: f.noticeDefaults) == .off, "负数配置应安全回退关闭")
                f.noticeDefaults.set(99, forKey: IdleAutoQuitSettings.minutesKey)
                try expect(IdleAutoQuitSettings.load(from: f.noticeDefaults) == .off, "非白名单分钟数应安全回退关闭")

                vm.setIdleAutoQuit(.minutes10)
                try expect(vm.idleAutoQuitOption == .minutes10 && vm.idleAutoQuitState == .waitingForClaude, "启用后应立即进入等待 Claude 状态")
                try expect(probe.lifecycleStartedCount == 1 && !probe.pointerMonitorActive, "未运行 Claude 时不应挂载指针监听")
                try expect(f.calls.isEmpty, "调整空闲自动退出不应触发核心脚本检查")

                guard let freshDefaults = UserDefaults(suiteName: f.suiteName) else {
                    throw TestFailure(description: "无法重新打开隔离偏好存储")
                }
                let restoredProbe = FakeClaudeActivityProbe()
                let restored = VM(core: f.core.path, noticeDefaults: freshDefaults,
                                  activityProbe: restoredProbe, nowProvider: { clock.now }, idlePollInterval: 60)
                try expect(restored.idleAutoQuitOption == .minutes10, "新实例应保留持久化档位")
                restored.setIdleAutoQuit(.off)
                try expect(restored.idleAutoQuitState == .disabled && restoredProbe.stopAllCount >= 1, "关闭时必须停止监听")
                vm.stopIdleAutoQuitMonitoring()
            case "idle_auto_quit_triggers_after_timeout_and_records_summary":
                let clock = FakeClock()
                let probe = FakeClaudeActivityProbe()
                let vm = f.vm(activityProbe: probe, nowProvider: { clock.now })
                vm.setIdleAutoQuit(.minutes5)

                // Claude 启动：建立基线并挂载指针监听
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [1001: ClaudeProcessUsage(cpuTimeNs: 1_000_000_000, diskWriteBytes: 0, isExternalChild: false)]
                )
                probe.emitLaunch()
                try expect(probe.pointerMonitorActive, "Claude 运行时应挂载全局鼠标监听")
                try expect(vm.idleAutoQuitState == .countingDown(remainingSeconds: 300), "启动首帧应开始 5 分钟倒计时")

                // 经过 295 秒，期间仅有极低 Electron 空闲 CPU (~1%) 与微量写入 (2 KiB)
                clock.advance(by: 295)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [1001: ClaudeProcessUsage(cpuTimeNs: 3_950_000_000, diskWriteBytes: 2048, isExternalChild: false)]
                )
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 0, "未满 5 分钟绝不能提前退出")
                try expect(vm.idleAutoQuitState == .countingDown(remainingSeconds: 5), "应准确显示剩余 5 秒")

                // 满 300 秒无活动，触发温和退出
                clock.advance(by: 5)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 1 && vm.idleAutoQuitState == .quitting, "满 5 分钟应发起一次温和退出")

                // Claude 退出后记录上次自动退出摘要并卸载指针监听
                probe.snapshot = .notRunning
                probe.emitTerminate()
                try expect(vm.idleAutoQuitState == .waitingForClaude && !probe.pointerMonitorActive, "退出后应回到等待状态并卸载指针监听")
                try expect(vm.lastAutoQuitSummary.contains("上次自动退出") && vm.lastAutoQuitSummary.contains("5 分钟"), "应记录自动退出时间与档位")

                // 验证 30 分钟档位需要完整 1800 秒
                vm.setIdleAutoQuit(.minutes30)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 2002, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [2002: ClaudeProcessUsage(cpuTimeNs: 0, diskWriteBytes: 0, isExternalChild: false)]
                )
                probe.emitLaunch()
                clock.advance(by: 1790)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 1, "30 分钟档位在 1790 秒时不应退出")
                clock.advance(by: 10)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 2 && vm.idleAutoQuitState == .quitting, "满 30 分钟应发起温和退出")
                vm.stopIdleAutoQuitMonitoring()
            case "idle_auto_quit_resets_on_ui_interaction_and_frontmost_input":
                let clock = FakeClock()
                let probe = FakeClaudeActivityProbe()
                let vm = f.vm(activityProbe: probe, nowProvider: { clock.now })
                vm.setIdleAutoQuit(.minutes5)

                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: true, secondsSinceLastHIDInput: 0,
                    processTree: [1001: ClaudeProcessUsage(cpuTimeNs: 0, diskWriteBytes: 0, isExternalChild: false)]
                )
                probe.emitLaunch()

                // 200 秒后收到点击/激活 Claude 界面事件
                clock.advance(by: 200)
                probe.emitInteraction()
                try expect(vm.idleAutoQuitState == .activeSession, "点击 Claude 窗口应标记活跃")

                // 再过 110 秒（距启动 310 秒，但距点击仅 110 秒），不可退出
                clock.advance(by: 110)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: true, secondsSinceLastHIDInput: 110,
                    processTree: [1001: ClaudeProcessUsage(cpuTimeNs: 0, diskWriteBytes: 0, isExternalChild: false)]
                )
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 0 && vm.idleAutoQuitState == .countingDown(remainingSeconds: 190), "交互后应重新计满 5 分钟")

                // 前台窗口内用户打字（hidIdle 变为 2 秒），应重置计时
                clock.advance(by: 185)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: true, secondsSinceLastHIDInput: 2,
                    processTree: [1001: ClaudeProcessUsage(cpuTimeNs: 0, diskWriteBytes: 0, isExternalChild: false)]
                )
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 0 && vm.idleAutoQuitState == .activeSession, "Claude 在前台时新的键盘输入应重置计时")

                // 切到后台后，即使系统键鼠空闲秒数为 0.1（用户在其他 App 操作），绝不能算作 Claude 活动
                clock.advance(by: 299)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: 0.1,
                    processTree: [1001: ClaudeProcessUsage(cpuTimeNs: 0, diskWriteBytes: 0, isExternalChild: false)]
                )
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 1 && vm.idleAutoQuitState == .quitting, "后台时其他应用的键鼠输入不应阻止 Claude 自动退出")
                vm.stopIdleAutoQuitMonitoring()
            case "idle_auto_quit_pauses_during_active_session_signals":
                let clock = FakeClock()
                let probe = FakeClaudeActivityProbe()
                let vm = f.vm(activityProbe: probe, nowProvider: { clock.now })
                vm.setIdleAutoQuit(.minutes5)

                // 首帧已包含一个常驻 MCP 外部子进程 (PID 1002)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [
                        1001: ClaudeProcessUsage(cpuTimeNs: 1_000_000_000, diskWriteBytes: 0, isExternalChild: false),
                        1002: ClaudeProcessUsage(cpuTimeNs: 500_000_000, diskWriteBytes: 0, isExternalChild: true),
                    ]
                )
                probe.emitLaunch()

                // 1) CPU 活跃（5 秒内增长 0.6s CPU = 12% > 6%）：模拟流式回复
                clock.advance(by: 295)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [
                        1001: ClaudeProcessUsage(cpuTimeNs: 1_000_000_000, diskWriteBytes: 0, isExternalChild: false),
                        1002: ClaudeProcessUsage(cpuTimeNs: 500_000_000, diskWriteBytes: 0, isExternalChild: true),
                    ]
                )
                vm.idleAutoQuitMonitor.pollNow()
                clock.advance(by: 5)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [
                        1001: ClaudeProcessUsage(cpuTimeNs: 1_600_000_000, diskWriteBytes: 0, isExternalChild: false),
                        1002: ClaudeProcessUsage(cpuTimeNs: 500_000_000, diskWriteBytes: 0, isExternalChild: true),
                    ]
                )
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 0 && vm.idleAutoQuitState == .activeSession, "流式回复期间高 CPU 活跃必须暂停倒计时")

                // 2) 磁盘写入活跃（增量 >= 64 KiB）
                clock.advance(by: 295)
                vm.idleAutoQuitMonitor.pollNow()
                clock.advance(by: 5)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [
                        1001: ClaudeProcessUsage(cpuTimeNs: 1_600_000_000, diskWriteBytes: 128 * 1024, isExternalChild: false),
                        1002: ClaudeProcessUsage(cpuTimeNs: 500_000_000, diskWriteBytes: 0, isExternalChild: true),
                    ]
                )
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 0 && vm.idleAutoQuitState == .activeSession, "显著磁盘写入应视为进行中会话")

                // 3) 新增外部工作子进程（PID 1003）：模拟工具或命令执行
                clock.advance(by: 295)
                vm.idleAutoQuitMonitor.pollNow()
                clock.advance(by: 5)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [
                        1001: ClaudeProcessUsage(cpuTimeNs: 1_600_000_000, diskWriteBytes: 128 * 1024, isExternalChild: false),
                        1002: ClaudeProcessUsage(cpuTimeNs: 500_000_000, diskWriteBytes: 0, isExternalChild: true),
                        1003: ClaudeProcessUsage(cpuTimeNs: 10_000_000, diskWriteBytes: 0, isExternalChild: true),
                    ]
                )
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 0 && vm.idleAutoQuitState == .activeSession, "新拉起外部工作子进程应视为进行中会话")

                // 4) 临时子进程退出后，常驻空闲 MCP 子进程 (1002) 不应永久阻断自动退出
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [
                        1001: ClaudeProcessUsage(cpuTimeNs: 1_600_000_000, diskWriteBytes: 128 * 1024, isExternalChild: false),
                        1002: ClaudeProcessUsage(cpuTimeNs: 500_000_000, diskWriteBytes: 0, isExternalChild: true),
                    ]
                )
                clock.advance(by: 300)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 1 && vm.idleAutoQuitState == .quitting, "仅剩空闲常驻 MCP 子进程时满 5 分钟应正常退出")

                // 5) 缩短档位时重新计时，避免瞬间误退
                vm.setIdleAutoQuit(.minutes30)
                clock.advance(by: 480) // 空闲 8 分钟
                vm.idleAutoQuitMonitor.pollNow()
                vm.setIdleAutoQuit(.minutes5)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 1 && vm.idleAutoQuitState == .countingDown(remainingSeconds: 300), "从 30 分钟缩短到 5 分钟时必须重新计时")
                vm.stopIdleAutoQuitMonitoring()
            case "idle_auto_quit_guards_busy_timeout_cancel_and_wake":
                let clock = FakeClock()
                let probe = FakeClaudeActivityProbe()
                try f.write("fix-delay", "0.3")
                let vm = f.vm(activityProbe: probe, nowProvider: { clock.now })
                vm.setIdleAutoQuit(.minutes5)
                probe.snapshot = ClaudeActivitySnapshot(
                    mainPID: 1001, isFrontmost: false, secondsSinceLastHIDInput: nil,
                    processTree: [1001: ClaudeProcessUsage(cpuTimeNs: 0, diskWriteBytes: 0, isExternalChild: false)]
                )
                probe.emitLaunch()

                // 切换器正在修复时必须暂缓退出
                vm.fixAll()
                clock.advance(by: 310)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 0 && vm.idleAutoQuitState == .deferred, "切换器忙碌期间不可自动退出 Claude")
                try f.idle(vm)

                // 空闲后允许触发温和退出，进入 quitting
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 1 && vm.idleAutoQuitState == .quitting, "忙碌结束后可正常触发温和退出")

                // 等待退出期间用户点击取消，恢复活跃
                clock.advance(by: 3)
                probe.emitInteraction()
                try expect(vm.idleAutoQuitState == .activeSession, "退出等待期间发生交互应取消等待")

                // 再次满 5 分钟触发退出，但 Claude 阻塞拒退超过 15 秒：绝不强杀，退回冷却
                clock.advance(by: 300)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 2 && vm.idleAutoQuitState == .quitting, "再次到期应发起温和退出")
                clock.advance(by: 16)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(vm.idleAutoQuitState == .quitTimedOut && probe.quitRequestCount == 2, "超时后应标记未响应并冷却，不可高频重试")
                clock.advance(by: 60)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 2, "冷却期内不可重复发送退出请求")

                // 系统休眠唤醒：距上次活动已超过 5 分钟，唤醒后至少宽限 30 秒
                clock.advance(by: 400)
                probe.emitWake()
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 2, "系统唤醒瞬间应给予宽限期，不可立刻关闭")
                clock.advance(by: 31)
                vm.idleAutoQuitMonitor.pollNow()
                try expect(probe.quitRequestCount == 3 && vm.idleAutoQuitState == .quitting, "宽限期过后仍无活动应自动退出")
                vm.stopIdleAutoQuitMonitoring()

                // 真实 Darwin libproc 进程树采样冒烟与外部子进程路径分类验证
                let selfPID = getpid()
                let tree = SystemClaudeActivityProbe.sampleProcessTree(rootPIDs: [selfPID], appBundlePrefix: nil)
                try expect(tree[selfPID] != nil, "libproc 进程树采样应包含当前进程自身")
                try expect(!SystemClaudeActivityProbe.isExternalWorkingChild(
                    path: "/Applications/Claude.app/Contents/Frameworks/Claude Helper (Renderer).app/Contents/MacOS/Claude Helper (Renderer)",
                    appBundlePrefix: "/Applications/Claude.app/"
                ), "Electron Helper 不应被判为外部子进程")
                try expect(SystemClaudeActivityProbe.isExternalWorkingChild(
                    path: "/bin/zsh",
                    appBundlePrefix: "/Applications/Claude.app/"
                ), "外部 Shell 工具进程应被判为外部工作子进程")
            case "nic_lock_lifecycle_and_termination":
                let vm = f.vm()
                let delegate = AppDelegate(vm: vm)
                let app = NSApplication.shared
                try expect(!vm.nicLockLocked && !vm.hasActiveNICLock, "物理网卡硬锁默认必须关闭")
                try expect(delegate.applicationShouldTerminate(app) == .terminateNow, "未开硬锁时应允许立即退出")

                vm.loadNICLockState()
                try f.idle(vm)
                try expect(vm.nicLockProxyRootReady && vm.nicLockTunReady && vm.nicLockInterfaces == ["en0"],
                           "应读取物理网卡与代理 root 就绪状态")

                let myPID = ProcessInfo.processInfo.processIdentifier
                vm.nicLockAllowLan = true
                vm.enableNICLock()
                try f.idle(vm)
                try expect(vm.nicLockLocked && vm.hasActiveNICLock, "开启后应处于锁定状态")
                try expect(f.calls.contains("nic-lock on --allow-lan 1 --owner-pid \(myPID)"),
                           "开启硬锁必须绑定当前切换器进程 PID 作为崩溃自动解锁生命线")

                let callsBeforeSetClient = f.calls.count
                vm.setClient("flclash")
                try expect(f.calls.count == callsBeforeSetClient && vm.banner.contains("请先关闭物理网卡硬锁"),
                           "硬锁开启期间必须拒绝切换代理客户端，防止新客户端被锁断网")

                try f.write("tools-delay", "0.25")
                vm.inspectCLISlot()
                try expect(vm.toolRunning && !vm.canQuit, "其他工具应处于执行中")
                vm.disableNICLock()
                try spin { !vm.isUnlockingNIC }
                try expect(!vm.nicLockLocked && vm.toolRunning, "并发关闭硬锁不应提前清空其他运行中工具的保护锁")
                try f.idle(vm)
                try expect(!vm.toolRunning && vm.canQuit, "其他工具结束后应正常解除保护锁")

                try f.write("network-state", "{\"schema\":1,\"kind\":\"network_rebuild\",\"pending\":true,\"canRollback\":false}")
                vm.loadNetworkState()
                try f.idle(vm)
                try expect(vm.networkPending, "应进入网络重建锁定态")
                vm.disableNICLock()
                try spin { !vm.isUnlockingNIC }
                try expect(!vm.nicLockLocked && !vm.hasActiveNICLock, "任何状态下都必须能随时关闭物理网卡硬锁")

                try f.write("network-state", "{\"schema\":1,\"kind\":\"network_rebuild\",\"pending\":false,\"canRollback\":false}")
                vm.loadNetworkState()
                try f.idle(vm)
                vm.enableNICLock()
                try f.idle(vm)
                vm.showToolsSheet = true
                try expect(vm.hasPresentedSheet, "模拟工具箱弹窗打开中")
                var terminationReplies: [Bool] = []
                delegate.onTerminationReply = { allow in terminationReplies.append(allow) }
                let reply1 = delegate.applicationShouldTerminate(app)
                try expect(reply1 == .terminateLater && !vm.hasPresentedSheet,
                           "硬锁开启时即使工具箱弹窗正开着，退出切换器也必须先收起弹窗并暂缓退出执行关锁")
                try spin { !terminationReplies.isEmpty }
                try expect(terminationReplies == [true] && !vm.nicLockLocked && !vm.hasActiveNICLock,
                           "退出切换器前必须自动关闭硬锁并确认清空后放行退出")

                try f.write("nic-lock-state.json", "{\"schema\":1,\"locked\":true,\"allowLan\":true,\"interfaces\":[\"en0\"],\"keeperPid\":\(myPID)}\n")
                try f.write("nic-lock-off-fail", "1")
                terminationReplies.removeAll()
                var forceRetryAction: (() -> Void)?
                delegate.onTerminationUnlockFailed = { _, retry in forceRetryAction = retry }
                let reply2 = delegate.applicationShouldTerminate(app)
                try expect(reply2 == .terminateLater, "磁盘检测到硬锁开启时退出也必须拦截")
                try spin { forceRetryAction != nil }
                try expect(terminationReplies.isEmpty && vm.hasActiveNICLock, "解锁未确认成功前绝不能放行退出切换器")
                forceRetryAction?()
                try spin { !terminationReplies.isEmpty }
                try expect(terminationReplies == [true] && !vm.nicLockLocked && !vm.hasActiveNICLock,
                           "用户确认强制解锁后应清空硬锁并放行退出")
            default:
                throw TestFailure(description: "未知测试场景：\(name)")
            }
            print("PASS \(name)")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}

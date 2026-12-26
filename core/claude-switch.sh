#!/bin/bash
# Claude 账号切换器 - 核心脚本 (通用版)
# 用法: claude-switch.sh check | status | switch A|B|C|D | checkdetail | fix | set-region | update [--check|--auto] | diagnose-proxy | network-rebuild
set -u
export LC_ALL=en_US.UTF-8

if [ "${1:-}" = "_network-rebuild" ]; then
    shift
    exec "${CLAUDE_SWITCHER_PYTHON:-python3}" - "$@" <<'PY_NETWORK_REBUILD'
"""Mac-wide maintenance. Only fixed Apple binaries run with administrator privileges.

Wi-Fi profiles/passwords are never edited. Tests inject Runner; production has no test mode.
"""
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import stat
import subprocess
import sys
import tempfile

NET = "/usr/sbin/networksetup"
ROOT_LOCK = Path("/var/run/local.claude-switcher.network-rebuild.lock")
PRESERVED = ["Wi-Fi 已保存网络、密码、自动加入偏好", "代理订阅和节点", "Claude 账号与个人文件"]
QUERIES = ("-getinfo", "-getdnsservers", "-getsearchdomains", "-getwebproxy",
           "-getsecurewebproxy", "-getsocksfirewallproxy", "-getautoproxyurl",
           "-getproxyautodiscovery", "-getproxybypassdomains")
MUTATIONS = {"-setnetworkserviceenabled", "-setdnsservers", "-setsearchdomains",
             "-setwebproxystate", "-setsecurewebproxystate", "-setsocksfirewallproxystate",
             "-setautoproxystate", "-setproxyautodiscovery", "-setproxybypassdomains",
             "-createlocation", "-switchtolocation", "-createnetworkservice",
             "-setdhcp", "-setv6automatic", "-deletelocation"}
NETWORK_APPS = {"FlClash": "FlClash", "FlClashCore": "FlClash", "verge-mihomo": "Clash Verge",
                "Clash Verge": "Clash Verge", "clash-verge": "Clash Verge", "TAG": "TAG",
                "Clash Party": "Clash Party", "Mihomo Party": "Clash Party",
                "Shadowrocket": "Shadowrocket", "Surge": "Surge", "ClashX": "ClashX",
                "sing-box": "sing-box", "mihomo": "Mihomo", "clash": "Clash 内核",
                "clash-meta": "Clash 内核"}


class NetworkError(Exception):
    pass


def safe_name(value):
    if (not isinstance(value, str) or not value or len(value.encode("utf-8")) > 240
            or value.startswith(("-", "*")) or any(ord(c) < 32 or ord(c) == 127 for c in value)):
        raise NetworkError("网络服务名称无法安全识别，请在系统设置中手动处理。")
    return value


def command_error(output):
    return bool(re.search(r"(?mi)^(?:\*\* [Ee]rror|Error:|You cannot|.* is not a recognized network)", output))


class Runner:
    def __init__(self):
        if platform.system() != "Darwin" or os.geteuid() == 0:
            raise NetworkError("请在 Mac 上以普通用户运行，由系统对重置操作请求管理员授权。")

    @staticmethod
    def environment():
        return {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C", "LANG": "C",
                "HOME": str(Path.home())}

    def query(self, args):
        try:
            result = subprocess.run(args, env=self.environment(), stdin=subprocess.DEVNULL,
                                    capture_output=True, text=True, timeout=12)
        except (OSError, subprocess.SubprocessError):
            raise NetworkError("系统网络信息读取失败，请检查权限后重新预检。")
        if result.returncode or command_error(result.stdout):
            raise NetworkError("系统未能完整读取网络配置，未生成可执行计划。")
        return result.stdout.rstrip("\n")

    def authorize(self, shell):
        # Never save an elevated helper in a user-writable directory.
        literal = shell.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")
        script = ('do shell script "' + literal
                  + '" with prompt "Mac 网络重建将修改全机网络设置，并保留 Wi-Fi 密码"'
                  + ' with administrator privileges\n')
        try:
            result = subprocess.run(["/usr/bin/osascript"], input=script, env=self.environment(),
                                    capture_output=True, text=True)
        except (OSError, subprocess.SubprocessError):
            return {"ok": False, "output": "", "cancelled": False}
        return {"ok": result.returncode == 0, "output": result.stdout,
                "cancelled": result.returncode != 0 and "(-128)" in result.stderr}

    def root_busy(self):
        return ROOT_LOCK.exists()


class NetworkRebuild:
    def __init__(self, runner, home=None, uid=None):
        self.runner = runner
        self.home = Path.home() if home is None else Path(home)
        self.uid = os.getuid() if uid is None else uid
        self.base = self.home / ".claude-switcher"
        self.pending = self.base / "network-rebuild-pending.json"
        self.lock = self.base / "network-rebuild.lock"

    def _safe_file(self, path):
        for item in (self.home, self.base):
            if item.is_symlink():
                raise NetworkError("网络重建状态目录不能是符号链接。")
        if self.base.exists() and (not self.base.is_dir() or self.base.stat().st_uid != self.uid):
            raise NetworkError("网络重建状态目录的权限无效。")
        if path.exists() or path.is_symlink():
            value = path.lstat()
            if (not stat.S_ISREG(value.st_mode) or value.st_uid != self.uid
                    or stat.S_IMODE(value.st_mode) & 0o077):
                raise NetworkError("网络重建状态文件的权限无效。")

    def state(self):
        self._safe_file(self.pending)
        if not self.pending.exists():
            return {"pending": False, "phase": "idle", "canRollback": False}
        try:
            value = json.loads(self.pending.read_text(encoding="utf-8"))
            if (value["schema"] != 1 or value["level"] not in (1, 2, 3)
                    or not re.fullmatch(r"[0-9a-f]{64}", value["token"])
                    or value["phase"] not in ("authorizing", "awaiting_validation", "failed")):
                raise ValueError()
            for key in ("oldLocation", "newLocation"):
                if value.get(key):
                    safe_name(value[key])
        except (OSError, ValueError, KeyError, TypeError):
            raise NetworkError("网络重建记录无效，启动保护保持锁定；请手动检查记录。")
        return dict(value, pending=True, canRollback=value["level"] == 3
                    and bool(value.get("newLocation")))

    def busy(self):
        self._safe_file(self.lock)
        operation_lock = self.base / "cli-operation.lock"
        if self.runner.root_busy() or operation_lock.exists() or operation_lock.is_symlink():
            return True
        if not self.lock.exists():
            return False
        with self.lock.open("r") as handle:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                fcntl.flock(handle, fcntl.LOCK_UN)
                return False
            except BlockingIOError:
                return True

    @contextlib.contextmanager
    def exclusive(self):
        self._safe_file(self.lock)
        self.base.mkdir(mode=0o700, exist_ok=True)
        descriptor = os.open(self.lock, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        with os.fdopen(descriptor, "w") as handle:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise NetworkError("另一个网络重建操作正在进行。")
            if self.runner.root_busy():
                raise NetworkError("系统网络重建仍在进行；若上次异常中断，请重启 Mac 后再检查。")
            # Share the existing desktop/CLI/browser launch lock. This closes the
            # race where a launch passed its first guard just before preview/apply.
            operation_lock = self.base / "cli-operation.lock"
            try:
                operation_lock.mkdir(mode=0o700)
            except FileExistsError:
                raise NetworkError("账号切换或启动正在进行，请等待完成后重新预检。")
            try:
                yield
            finally:
                operation_lock.rmdir()

    def save(self, value):
        self._safe_file(self.pending)
        descriptor, name = tempfile.mkstemp(prefix=".network-rebuild-", dir=self.base)
        try:
            with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
                json.dump(value, handle, ensure_ascii=False)
                handle.write("\n")
            os.replace(name, self.pending)
        finally:
            if os.path.exists(name):
                os.unlink(name)

    def inventory(self):
        captured = []

        def query(args):
            output = self.runner.query(args)
            captured.append((args, output))
            return output

        location = safe_name(query([NET, "-getcurrentlocation"]))
        locations = query([NET, "-listlocations"]).splitlines()
        if location not in locations:
            raise NetworkError("无法确认当前网络位置，未生成可执行计划。")
        all_services = query([NET, "-listallnetworkservices"]).splitlines()
        if not all_services or "asterisk" not in all_services[0].lower():
            raise NetworkError("系统网络服务列表格式不受支持。")
        enabled = {}
        for name in all_services[1:]:
            if not name:
                continue
            disabled = name.startswith("*")
            name = safe_name(name[1:] if disabled else name)
            if name in enabled:
                raise NetworkError("系统网络服务名称重复，需手动检查。")
            enabled[name] = not disabled
        order = query([NET, "-listnetworkserviceorder"])
        services = []
        name = None
        for line in order.splitlines():
            entry = re.fullmatch(r"\((?:\d+|\*)\)\s+(.+)", line)
            if entry:
                candidate = entry[1]
                name = candidate if candidate in enabled else candidate.lstrip("*")
            port = re.fullmatch(r"\(Hardware Port: (.*), Device:\s*([^)]*)\)", line)
            if port and name in enabled:
                services.append({"name": name, "hardware": safe_name(port[1] or "Unknown"), "device": port[2],
                                 "enabled": enabled[name]})
                name = None
        if not services or len(services) != len(enabled) or {s["name"] for s in services} != set(enabled):
            raise NetworkError("网络服务与接口无法完整对应，请在系统设置中检查。")
        physical = [s for s in services if re.fullmatch(r"en\d+", s["device"])
                    and "bluetooth" not in s["hardware"].lower()]
        manual = [s["name"] + "：虚拟或特殊网络服务需在所属软件中处理。"
                  for s in services if s not in physical]
        if not physical:
            raise NetworkError("未识别到可以安全重建的 Wi-Fi／以太网服务。")
        wifi_queries = []
        for device in sorted({s["device"] for s in physical
                              if s["hardware"].lower() in ("wi-fi", "airport")}):
            args = [NET, "-listpreferredwirelessnetworks", device]
            output = query(args)
            if "Preferred networks on" not in output:
                raise NetworkError("无法验证 Wi-Fi 已保存网络，已禁止自动重建。")
            wifi_queries.append((args, output))
        for service in physical:
            values = {option: query([NET, option, service["name"]]) for option in QUERIES}
            service["staticAddress"] = bool(re.search(r"(?mi)^(?:Manual|BOOTP|DHCP with manual)", values["-getinfo"]))
        process_output = self.runner.query(["/bin/ps", "-axww", "-o", "uid=,comm="])
        claude_running = False
        running_apps = set()
        for line in process_output.splitlines():
            fields = line.strip().split(None, 1)
            if len(fields) != 2 or not fields[0].isdigit():
                continue
            executable = Path(fields[1]).name
            if int(fields[0]) == self.uid and (executable in ("Claude", "claude")
                                              or "/.local/share/claude/versions/" in fields[1]):
                claude_running = True
            if executable in NETWORK_APPS:
                running_apps.add(NETWORK_APPS[executable])
        # npm/bun installations use node/bun as comm; inspect args only in memory.
        cli_output = self.runner.query(["/bin/ps", "-axww", "-o", "uid=,args="])
        isolated_running = False
        for line in cli_output.splitlines():
            fields = line.strip().split(None, 1)
            if (len(fields) == 2 and fields[0] == str(self.uid)
                    and re.search(r"@anthropic-ai/claude-code/(?:cli\.js|bin/claude(?:\.exe)?)", fields[1])):
                claude_running = True
            if (len(fields) == 2 and fields[0] == str(self.uid)
                    and "--user-data-dir=" in fields[1] and "claude-switcher-safe." in fields[1]):
                isolated_running = True
        vpn = self.runner.query(["/usr/sbin/scutil", "--nc", "list"])
        connected_vpn = bool(re.search(r"\((?:Connected|Connecting|Disconnecting)\)", vpn))
        if connected_vpn:
            manual.append("系统 VPN 正在连接：请先在系统设置中断开，确认不会自动重连。")
        interfaces = self.runner.query(["/sbin/ifconfig", "-l"]).split()
        if any(re.fullmatch(r"(?:utun|tun|tap|bridge)\d+", device) for device in interfaces):
            manual.append("检测到虚拟网络接口：由所属软件管理；本功能不强行删除系统隧道或网桥。")
        return {"location": location, "services": physical, "captured": captured,
                "wifi": wifi_queries, "manual": manual, "claudeRunning": claude_running,
                "runningApps": sorted(running_apps), "connectedVPN": connected_vpn,
                "isolatedRunning": isolated_running}

    @staticmethod
    def digest(captured):
        value = "".join(str(i) + "\n" + output + "\n" for i, (_, output) in enumerate(captured))
        return hashlib.sha256(value.encode("utf-8")).hexdigest()

    def token(self, inventory, level):
        return hashlib.sha256((str(self.uid) + ":" + str(level) + ":v1:"
                               + self.digest(inventory["captured"])).encode()).hexdigest()

    def preview(self, level):
        inventory = self.inventory()
        current = self.state()
        blocked = []
        if inventory["claudeRunning"]:
            blocked.append("请先正常退出 Claude 和 Claude Code；本功能不会强制终止会话。")
        if inventory["isolatedRunning"]:
            blocked.append("请先关闭切换器打开的隔离浏览器窗口，避免重建时失去代理保护。")
        if self.busy() or current["pending"]:
            blocked.append("已有网络重建尚未验收，请先恢复网络并检查，或切回旧位置。")
        if level >= 2 and inventory["runningApps"]:
            blocked.append("请先退出会重新写入网络设置的软件：" + "、".join(inventory["runningApps"]) + "。")
        if level >= 2 and inventory["connectedVPN"]:
            blocked.append("请先断开系统 VPN，避免重建时自动恢复旧配置。")
        manual = list(inventory["manual"])
        automatic = ["刷新全机 DNS 缓存", "按原配置重新连接所有已启用的 Wi-Fi／以太网服务"]
        if level >= 2:
            automatic = ["清除全部已识别服务的手动 DNS 和搜索域",
                         "关闭 HTTP／HTTPS／SOCKS、PAC 和自动代理发现，清空代理绕过列表",
                         "刷新 DNS 缓存并重新连接；保留服务名称、IP 接入方式和启停状态"]
        if level == 3:
            automatic = ["建立干净网络位置，重新创建全部已识别的 Wi-Fi／以太网服务",
                         "IPv4 使用 DHCP、IPv6 使用自动配置；代理与手动 DNS 回到新服务默认值",
                         "保留接口顺序、原启停状态和旧网络位置，供失败或验收前切回",
                         "由系统重新建立动态路由，刷新 DNS 缓存"]
            manual.append("特殊虚拟服务不复制到新位置；如需使用，请在所属软件中重新启用。")
            manual.append("确认联网正常后，可在系统网络位置设置中手动移除不再需要的旧位置。")
            if any(s["staticAddress"] for s in inventory["services"]):
                manual.append("存在手动地址：此层将改为 DHCP，请先确认网络支持自动获取并记下所需参数。")
        manual.append("若系统要求登录网络或重新授权连接，请手动完成；必要时重启 Mac。")
        return {"schema": 1, "kind": "network_rebuild", "level": level,
                "token": self.token(inventory, level), "location": inventory["location"],
                "services": [{"name": s["name"], "device": s["device"], "enabled": s["enabled"]}
                             for s in inventory["services"]],
                "automatic": automatic, "manual": manual, "blocked": blocked,
                "preserved": PRESERVED, "canApply": not blocked, "pending": current["pending"]}

    @staticmethod
    def shell_digest(captured):
        lines = ["{"]
        for i, (args, _) in enumerate(captured):
            lines.append("v=$(" + shlex.join(args) + ") || exit 71")
            lines.append("printf '%s\\n%s\\n' " + shlex.quote(str(i)) + ' "$v"')
        lines.append("} | /usr/bin/shasum -a 256 | /usr/bin/awk '{print $1}'")
        return "\n".join(lines)

    def script(self, inventory, level, new_location="", rollback=""):
        def net(action, *args):
            if action not in MUTATIONS:
                raise NetworkError("未授权的网络操作。")
            return shlex.join([NET, action, *args])

        lines = [
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH",
            "LC_ALL=C; LANG=C; export LC_ALL LANG", "unset BASH_ENV ENV CDPATH", "set -eu",
            "/bin/mkdir " + shlex.quote(str(ROOT_LOCK)) + " || exit 72",
            "restore_service=''; created=''",
            "cleanup() {", "rc=$?; trap - EXIT HUP INT TERM; set +e",
            'if [ -n "$restore_service" ]; then ' + NET + ' -setnetworkserviceenabled "$restore_service" on >/dev/null 2>&1; fi',
        ]
        if new_location:
            lines += [
                'if [ "$rc" -ne 0 ] && [ -n "$created" ]; then',
                "if " + net("-switchtolocation", inventory["location"]) + " >/dev/null 2>&1; then",
                net("-deletelocation", new_location) + " >/dev/null 2>&1",
                "printf 'NETWORK_ROLLBACK_OK\\n'",
                "else printf 'NETWORK_ROLLBACK_FAILED\\n'; fi; fi",
            ]
        lines += ["/bin/rmdir " + shlex.quote(str(ROOT_LOCK)) + ' >/dev/null 2>&1; exit "$rc"; }',
                  "trap cleanup EXIT; trap 'exit 130' HUP INT TERM",
                  "current=$(" + self.shell_digest(inventory["captured"]) + ")",
                  '[ "$current" = ' + shlex.quote(self.digest(inventory["captured"])) + " ] || exit 73",
                  "if /usr/bin/pgrep -u " + str(self.uid) + " -x 'Claude|claude' >/dev/null; then exit 74; else rc=$?; [ \"$rc\" -eq 1 ] || exit 74; fi",
                  "processes=$(/bin/ps -axww -o uid=,comm=,args=) || exit 74",
                  'if printf "%s\\n" "$processes" | /usr/bin/awk -v uid=' + str(self.uid)
                  + r""" '$1 == uid && ($0 ~ /\/\.local\/share\/claude\/versions\// || $0 ~ /@anthropic-ai\/claude-code\/(cli\.js|bin\/claude)/ || ($0 ~ /--user-data-dir=/ && $0 ~ /claude-switcher-safe\./)) { found=1 } END { exit(found ? 0 : 1) }'; then exit 74; fi""",
                  "step() {",
                  'index=$1; shift; if out=$("$@" 2>&1); then :; else printf "NETWORK_STEP:%s:fail\\n" "$index"; return 1; fi',
                  'case "$out" in *"** Error"*|*"Error:"*|*"not a recognized network"*|*"You cannot"*) printf "NETWORK_STEP:%s:fail\\n" "$index"; return 1;; esac',
                  'printf "NETWORK_STEP:%s:ok\\n" "$index"; }', "printf 'NETWORK_STARTED\\n'"]
        # Check again after the administrator dialog; a preview is not a lasting lock.
        if level >= 2:
            check = ("if /usr/bin/pgrep -x " + shlex.quote("|".join(re.escape(name) for name in NETWORK_APPS))
                     + ' >/dev/null; then exit 74; else rc=$?; [ "$rc" -eq 1 ] || exit 74; fi')
            lines.insert(-1, check)
            lines.insert(-1, 'vpn=$(/usr/sbin/scutil --nc list) || exit 74')
            lines.insert(-1, 'if printf "%s" "$vpn" | /usr/bin/grep -Eq "\\((Connected|Connecting|Disconnecting)\\)"; then exit 74; fi')
        count = 0

        def step(command):
            nonlocal count
            count += 1
            lines.append("step " + str(count) + " " + command)

        if rollback:
            step(net("-switchtolocation", rollback))
        elif level == 3:
            step(net("-createlocation", new_location))
            lines.append("created=1")
            step(net("-switchtolocation", new_location))
            for service in inventory["services"]:
                name = service["name"]
                step(net("-createnetworkservice", name, service["hardware"]))
                step(net("-setdhcp", name))
                step(net("-setv6automatic", name))
                if not service["enabled"]:
                    step(net("-setnetworkserviceenabled", name, "off"))
        else:
            for service in inventory["services"]:
                name = service["name"]
                if level == 2:
                    for action in ("-setdnsservers", "-setsearchdomains", "-setproxybypassdomains"):
                        step(net(action, name, "Empty"))
                    for action in ("-setwebproxystate", "-setsecurewebproxystate",
                                   "-setsocksfirewallproxystate", "-setautoproxystate", "-setproxyautodiscovery"):
                        step(net(action, name, "off"))
                if service["enabled"]:
                    lines.append("restore_service=" + shlex.quote(name))
                    step(net("-setnetworkserviceenabled", name, "off"))
                    step(net("-setnetworkserviceenabled", name, "on"))
                    lines.append("restore_service=''")
        step("/usr/bin/dscacheutil -flushcache")
        step("/usr/bin/killall -HUP mDNSResponder")
        if inventory["wifi"]:
            lines += ["wifi=$(" + self.shell_digest(inventory["wifi"]) + ")",
                      '[ "$wifi" = ' + shlex.quote(self.digest(inventory["wifi"])) + " ] || exit 75"]
        lines.append("printf 'NETWORK_DONE\\n'")
        return "\n".join(lines) + "\n"

    def apply(self, level, token):
        if not re.fullmatch(r"[0-9a-f]{64}", token):
            raise NetworkError("请先预检，再确认对应层级的执行清单。")
        with self.exclusive():
            if self.state()["pending"]:
                raise NetworkError("上一次网络重建尚未验收，不能覆盖恢复记录。")
            inventory = self.inventory()
            if token != self.token(inventory, level):
                raise NetworkError("网络配置或所选层级已变化，请重新预检；未执行修改。")
            if (inventory["claudeRunning"] or inventory["isolatedRunning"]
                    or (level >= 2 and (inventory["runningApps"] or inventory["connectedVPN"]))):
                raise NetworkError("请先退出 Claude／Claude Code，以及会写回设置的代理或 VPN 软件，再重新预检。")
            new_location = "Claude-Network-" + os.urandom(8).hex() if level == 3 else ""
            record = {"schema": 1, "level": level, "token": token, "phase": "authorizing",
                      "oldLocation": inventory["location"], "newLocation": new_location}
            self.save(record)
            result = self.runner.authorize(self.script(inventory, level, new_location))
            started = "NETWORK_STARTED" in result["output"]
            successful = result["ok"] and "NETWORK_DONE" in result["output"]
            if not started:
                self.pending.unlink()
                return {"schema": 1, "kind": "network_rebuild", "success": False, "pending": False,
                        "message": ("已取消管理员授权，未修改网络。"
                                    if result["cancelled"] else "授权或执行前复核未通过，未修改网络；请重新预检。")}
            record["phase"] = "awaiting_validation" if successful else "failed"
            self.save(record)
            completed = len(re.findall(r"(?m)^NETWORK_STEP:\d+:ok$", result["output"]))
            return {"schema": 1, "kind": "network_rebuild", "success": successful, "pending": True,
                    "completedSteps": completed, "canRollback": level == 3,
                    "message": ("所选网络操作已完成，Wi-Fi 已保存网络列表复核一致。请恢复代理，再检查保护环境；尚未允许启动 Claude。"
                                if successful else "网络操作未全部完成，启动保护保持锁定。请检查网络；已启用服务会尽力恢复，第 3 层失败会尝试切回旧位置。")}

    def rollback(self):
        with self.exclusive():
            state = self.state()
            if not state["pending"] or not state["canRollback"]:
                raise NetworkError("没有可以自动切回的旧网络位置。")
            inventory = self.inventory()
            if (inventory["location"] != state["newLocation"] or inventory["claudeRunning"]
                    or inventory["isolatedRunning"] or inventory["runningApps"] or inventory["connectedVPN"]):
                raise NetworkError("当前网络位置已变化，或相关软件仍在运行；请退出软件并在系统设置中确认。")
            result = self.runner.authorize(self.script(inventory, 1, rollback=state["oldLocation"]))
            successful = result["ok"] and "NETWORK_DONE" in result["output"]
            state = {key: value for key, value in state.items() if key not in ("pending", "canRollback")}
            state["phase"] = "awaiting_validation" if successful else "failed"
            self.save(state)
            return {"schema": 1, "kind": "network_rebuild", "success": successful, "pending": True,
                    "message": ("已切回旧网络位置，请重新检查保护环境。" if successful
                                else "未能完成切回，记录已保留；请在系统网络位置设置中手动切回。")}

    def finish(self):
        # The shell bridge calls this only after its ordinary full safety check succeeds.
        with self.exclusive():
            if not self.state()["pending"]:
                raise NetworkError("当前没有待验收的网络重建。")
            self.pending.unlink()
        return {"schema": 1, "kind": "network_rebuild", "success": True, "pending": False,
                "message": "已通过现有安全检查并解除重建锁定；跳过项仍表示未验证。"}


def network_main(args):
    if (not args or args[0] not in ("preview", "apply", "state", "busy", "has-pending", "finish", "rollback")
            or (args[0] in ("preview", "apply") and (len(args) < 2 or args[1] not in ("1", "2", "3")))
            or len(args) != {"preview": 2, "apply": 3, "state": 1, "busy": 1,
                            "has-pending": 1, "finish": 1, "rollback": 1}.get(args[0], 0)):
        raise NetworkError("用法：network-rebuild preview <1|2|3>；apply <层级> <预检令牌>；state；validate；rollback")
    backend = NetworkRebuild(Runner())
    if args[0] == "busy":
        return 0 if backend.busy() else 1
    if args[0] == "has-pending":
        return 0 if backend.state()["pending"] else 1
    if args[0] == "preview":
        value = backend.preview(int(args[1]))
    elif args[0] == "apply":
        value = backend.apply(int(args[1]), args[2])
    elif args[0] == "state":
        value = dict(backend.state(), schema=1, kind="network_rebuild")
    elif args[0] == "rollback":
        value = backend.rollback()
    else:
        value = backend.finish()
    print(json.dumps(value, ensure_ascii=False))
    return 0 if value.get("success", True) else 1


if __name__ == "__main__":
    try:
        raise SystemExit(network_main(sys.argv[1:]))
    except (NetworkError, OSError, ValueError, TypeError, KeyError):
        error = sys.exc_info()[1]
        message = str(error) if isinstance(error, NetworkError) else "网络重建状态或系统操作失败，请重新预检；未确认完成。"
        print(json.dumps({"schema": 1, "kind": "network_rebuild", "success": False,
                          "message": message}, ensure_ascii=False))
        raise SystemExit(2)
PY_NETWORK_REBUILD
fi

if [ "${1:-}" = "_nic-lock" ]; then
    shift
    exec "${CLAUDE_SWITCHER_PYTHON:-python3}" - "$@" <<'PY_NIC_LOCK'
"""Kernel PF physical-NIC hard lock with an owner-PID lifeline and passwordless unlock.

Only fixed Apple system binaries run with administrator privileges. No persistent
files or LaunchDaemons are installed; reboot or switcher termination always unlocks.
"""
import ctypes
import errno
import json
import os
from pathlib import Path
import platform
import re
import shlex
import stat
import struct
import subprocess
import sys
import time

PFCTL = "/sbin/pfctl"
IFCONFIG = "/sbin/ifconfig"
NETSETUP = "/usr/sbin/networksetup"
CHOWN = "/usr/sbin/chown"
PYTHON = "/usr/bin/python3"
ANCHOR = "com.apple/000.claude-switcher"
DEFAULT_RUN_DIR = Path("/var/run/claude-switcher-nic-lock")
KINFO_SIZE = 648
KINFO_EUID_OFFSET = 420


class NICLockError(Exception):
    pass


def _kinfo_identity(libc, pid):
    if pid <= 0:
        return None
    mib = (ctypes.c_int * 4)(1, 14, 1, int(pid))
    size = ctypes.c_size_t(KINFO_SIZE)
    buf = (ctypes.c_ubyte * KINFO_SIZE)()
    if libc.sysctl(mib, 4, buf, ctypes.byref(size), None, 0) != 0 or size.value != KINFO_SIZE:
        return None
    raw = bytes(buf)
    sec, usec = struct.unpack_from("<qi", raw, 0)
    (euid,) = struct.unpack_from("<I", raw, KINFO_EUID_OFFSET)
    return int(euid), f"{sec}:{usec}"


class Runner:
    def __init__(self):
        if platform.system() != "Darwin" or os.geteuid() == 0:
            raise NICLockError("请在 Mac 上以普通用户运行，开启硬锁时由系统请求管理员授权。")
        self._libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
        self._libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
        self._libproc.proc_listallpids.argtypes = (ctypes.c_void_p, ctypes.c_int)
        self._libproc.proc_listallpids.restype = ctypes.c_int
        self._libproc.proc_pidpath.argtypes = (ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32)
        self._libproc.proc_pidpath.restype = ctypes.c_int

    @staticmethod
    def environment():
        return {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C", "LANG": "C",
                "HOME": str(Path.home())}

    def _run_text(self, args):
        try:
            res = subprocess.run(args, env=self.environment(), stdin=subprocess.DEVNULL,
                                 capture_output=True, text=True, timeout=10)
        except (OSError, subprocess.SubprocessError):
            return ""
        return res.stdout if res.returncode == 0 else ""

    def hardware_ports(self):
        return self._run_text([NETSETUP, "-listallhardwareports"])

    def ifconfig(self):
        return self._run_text([IFCONFIG])

    def pid_identity(self, pid):
        return _kinfo_identity(self._libc, pid)

    def processes(self):
        count = self._libproc.proc_listallpids(None, 0)
        if count <= 0:
            return []
        pids = (ctypes.c_int * (count + 256))()
        count = self._libproc.proc_listallpids(pids, ctypes.sizeof(pids))
        if not 0 < count < len(pids):
            return []
        buf = ctypes.create_string_buffer(4096)
        items = []
        for pid in pids[:count]:
            if pid <= 0 or self._libproc.proc_pidpath(pid, buf, len(buf)) <= 0:
                continue
            raw_path = buf.value
            if not raw_path.startswith(b"/"):
                continue
            ident = _kinfo_identity(self._libc, pid)
            if ident is None:
                continue
            items.append({
                "pid": int(pid),
                "uid": ident[0],
                "start": ident[1],
                "path": raw_path.decode("utf-8", "replace"),
            })
        return items

    def authorize(self, shell, prompt):
        literal = shell.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")
        safe_prompt = prompt.replace("\\", "\\\\").replace('"', '\\"')
        script = f'do shell script "{literal}" with prompt "{safe_prompt}" with administrator privileges\n'
        try:
            res = subprocess.run(["/usr/bin/osascript"], input=script, env=self.environment(),
                                 capture_output=True, text=True)
        except (OSError, subprocess.SubprocessError):
            return {"ok": False, "output": "", "cancelled": False}
        return {
            "ok": res.returncode == 0,
            "output": res.stdout,
            "cancelled": res.returncode != 0 and "(-128)" in res.stderr,
        }


def match_proxy_core(path):
    name = path.rsplit("/", 1)[-1]
    if path in ("/Applications/TAG.app/Contents/Resources/bin/mihomo-universal-tag-darwin",
                "/Applications/TAGv2.app/Contents/MacOS/mihomotag-serv"):
        return "tag"
    if re.fullmatch(r"verge-mihomo(-[A-Za-z0-9_.-]+)?", name):
        return "clash-verge"
    if re.search(r"/(Clash Party|Mihomo Party)\.app/Contents/Resources/sidecar/mihomo([^/]*)?$", path):
        return "clash-party"
    if name == "FlClashCore":
        return "flclash"
    if name == "BettboxCore":
        return "bettbox"
    if name == "sing-box":
        return "sing-box"
    if re.fullmatch(r"ClashX( Pro| Meta)?", name):
        return "clashx"
    if name == "Surge" or "/Surge.app/Contents/" in path:
        return "surge"
    return ""


def parse_physical_interfaces(hw_output, ifconfig_output):
    found = []
    current_port = ""
    excluded_port = re.compile(r"(?i)(bridge|Thunderbolt Bridge|VPN|Tailscale|VLAN|Loopback)")
    for line in hw_output.splitlines():
        m_port = re.match(r"^Hardware Port:\s*(.+)$", line.strip())
        if m_port:
            current_port = m_port.group(1).strip()
            continue
        m_dev = re.match(r"^Device:\s*(en[0-9]{1,2})$", line.strip())
        if m_dev and not excluded_port.search(current_port):
            dev = m_dev.group(1)
            if dev not in found:
                found.append(dev)
    if not found:
        for m in re.finditer(r"(?m)^(en[0-9]{1,2}):\s+flags=", ifconfig_output):
            dev = m.group(1)
            if dev not in found:
                found.append(dev)
    return found


def build_pf_rules(interfaces, uid, allow_lan):
    if not interfaces:
        raise NICLockError("未识别到物理网卡接口（en*）。")
    uid_num = int(uid)
    if uid_num <= 0:
        raise NICLockError("目标用户 UID 无效，不能对 root 应用拦截规则。")
    for iface in interfaces:
        if not re.fullmatch(r"en[0-9]{1,2}", iface):
            raise NICLockError("物理网卡名称校验未通过。")
    lines = [
        "table <lan_v4> const { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 224.0.0.0/4, 255.255.255.255/32 }",
        "table <lan_v6> const { fe80::/10, fc00::/7, ff00::/8 }",
    ]
    for iface in interfaces:
        if allow_lan:
            lines.append(f"pass out quick on {iface} inet from any to <lan_v4> keep state")
            lines.append(f"pass out quick on {iface} inet6 from any to <lan_v6> keep state")
        lines.extend([
            f"block drop out quick on {iface} inet proto {{ tcp, udp }} from any to any port {{ 53, 853 }} user != 0",
            f"block drop out quick on {iface} inet6 proto {{ tcp, udp }} from any to any port {{ 53, 853 }} user != 0",
            f"block drop out quick on {iface} inet proto {{ tcp, udp }} from any to any user = {uid_num}",
            f"block drop out quick on {iface} inet6 proto {{ tcp, udp }} from any to any user = {uid_num}",
            f"block drop out quick on {iface} inet proto icmp from any to any",
            f"block drop out quick on {iface} inet6 proto ipv6-icmp from any to ! <lan_v6>",
        ])
    return "\n".join(lines) + "\n"


KEEPER_CODE = r'''
import ctypes, json, os, signal, struct, subprocess, sys, time
from pathlib import Path

cfg = json.loads(sys.argv[1])
run_dir = Path(cfg["runDir"])
state_file = run_dir / "state.json"
control_dir = run_dir / "control"
stop_file = control_dir / "stop"
pfctl = cfg["pfctl"]
anchor = cfg["anchor"]
token = cfg.get("token", "")
owner_pid = int(cfg.get("ownerPid", 0))
owner_uid = int(cfg["uid"])
owner_start = cfg.get("ownerStart", "")

os.setsid()
running = True
def _stop(_sig, _frame):
    global running
    running = False
for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
    signal.signal(sig, _stop)

libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
def owner_alive():
    if owner_pid <= 0:
        return True
    try:
        os.kill(owner_pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    mib = (ctypes.c_int * 4)(1, 14, 1, owner_pid)
    sz = ctypes.c_size_t(648)
    buf = (ctypes.c_ubyte * 648)()
    if libc.sysctl(mib, 4, buf, ctypes.byref(sz), None, 0) != 0 or sz.value != 648:
        return False
    raw = bytes(buf)
    sec, usec = struct.unpack_from("<qi", raw, 0)
    (euid,) = struct.unpack_from("<I", raw, 420)
    if euid != owner_uid:
        return False
    if owner_start and f"{sec}:{usec}" != owner_start:
        return False
    return True

env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C", "LANG": "C"}
try:
    payload = {
        "schema": 1,
        "locked": True,
        "uid": owner_uid,
        "ownerPid": owner_pid,
        "keeperPid": os.getpid(),
        "token": token,
        "interfaces": cfg["interfaces"],
        "allowLan": bool(cfg["allowLan"]),
        "anchor": anchor,
        "startedAt": int(time.time()),
    }
    tmp = run_dir / f".state.{os.getpid()}.tmp"
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(payload, handle, ensure_ascii=False)
        handle.write("\n")
    os.replace(str(tmp), str(state_file))
    while running:
        if os.path.lexists(str(stop_file)):
            break
        if not owner_alive():
            break
        time.sleep(0.15)
finally:
    subprocess.run([pfctl, "-a", anchor, "-F", "all"], env=env,
                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if token:
        subprocess.run([pfctl, "-X", token], env=env,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for p in (stop_file, state_file):
        try:
            os.unlink(str(p))
        except OSError:
            pass
    for d in (control_dir, run_dir):
        try:
            os.rmdir(str(d))
        except OSError:
            pass
'''


class NICLock:
    def __init__(self, runner, proxy_mode="auto", run_dir=DEFAULT_RUN_DIR, uid=None, expected_state_uid=0):
        self.runner = runner
        self.proxy_mode = (proxy_mode or "auto").strip() or "auto"
        self.run_dir = Path(run_dir)
        self.state_file = self.run_dir / "state.json"
        self.control_dir = self.run_dir / "control"
        self.stop_file = self.control_dir / "stop"
        self.uid = os.getuid() if uid is None else int(uid)
        self.expected_state_uid = int(expected_state_uid)

    @staticmethod
    def _pid_alive(pid):
        if pid <= 1:
            return False
        try:
            os.kill(pid, 0)
            return True
        except PermissionError:
            return True
        except ProcessLookupError:
            return False
        except OSError:
            return False

    def _environment_readiness(self):
        ifconfig_out = self.runner.ifconfig()
        hw_out = self.runner.hardware_ports()
        interfaces = parse_physical_interfaces(hw_out, ifconfig_out)
        tun_count = len(re.findall(r"inet 198\.18\.", ifconfig_out))
        tun_ready = tun_count == 1
        procs = self.runner.processes()
        root_cores = set()
        user_cores = set()
        for proc in procs:
            mode = match_proxy_core(proc.get("path", ""))
            if not mode:
                continue
            if self.proxy_mode == "auto" or mode == self.proxy_mode:
                if proc.get("uid") == 0:
                    root_cores.add(mode)
                else:
                    user_cores.add(mode)
        return {
            "interfaces": interfaces,
            "tunReady": tun_ready,
            "tunCount": tun_count,
            "proxyRootReady": bool(root_cores),
            "hasNonRootCore": bool(user_cores) and not bool(root_cores),
        }

    def _read_active_state(self):
        if self.run_dir.is_symlink() or self.state_file.is_symlink():
            raise NICLockError("物理网卡硬锁状态路径存在异常符号链接，请使用强制解锁清理。")
        if not self.state_file.exists():
            return None
        try:
            st = self.state_file.lstat()
            if not stat.S_ISREG(st.st_mode) or st.st_uid != self.expected_state_uid:
                raise NICLockError("物理网卡硬锁状态文件属主异常，已拒绝信任。")
            data = json.loads(self.state_file.read_text(encoding="utf-8"))
            keeper_pid = int(data.get("keeperPid", 0))
            if data.get("schema") != 1 or not data.get("locked") or not self._pid_alive(keeper_pid):
                return None
            return data
        except NICLockError:
            raise
        except (OSError, ValueError, TypeError):
            return None

    def _response(self, success, locked, readiness, message, allow_lan=True, owner_pid=0, keeper_pid=0):
        return {
            "schema": 1,
            "kind": "nic_lock",
            "success": bool(success),
            "locked": bool(locked),
            "allowLan": bool(allow_lan),
            "interfaces": readiness["interfaces"],
            "proxyRootReady": readiness["proxyRootReady"],
            "tunReady": readiness["tunReady"],
            "ownerPid": int(owner_pid),
            "keeperPid": int(keeper_pid),
            "anchor": ANCHOR,
            "message": message,
        }

    def status(self):
        readiness = self._environment_readiness()
        active = self._read_active_state()
        if active:
            ifaces = active.get("interfaces") or readiness["interfaces"]
            allow_lan = bool(active.get("allowLan", True))
            lan_note = "已放行局域网" if allow_lan else "已封锁局域网"
            msg = f"物理网卡硬锁运行中（锁定接口：{', '.join(ifaces)} · {lan_note}）。退出切换器或重启电脑将自动解锁。"
            res = self._response(True, True, readiness, msg, allow_lan=allow_lan,
                                 owner_pid=active.get("ownerPid", 0), keeper_pid=active.get("keeperPid", 0))
            res["interfaces"] = ifaces
            return res
        if not readiness["proxyRootReady"]:
            if self.proxy_mode == "shadowrocket":
                hint = "物理网卡硬锁已关闭（Shadowrocket 暂不支持 root 内核识别，开启前请切换为 TAG 或 Clash Verge 服务模式）。"
            elif readiness["hasNonRootCore"]:
                hint = "物理网卡硬锁已关闭（检测到当前代理内核以普通用户运行，需先开启服务模式才能启用硬锁）。"
            else:
                hint = "物理网卡硬锁已关闭（开启前需先启动 root 服务模式的代理内核与 TUN 虚拟网卡）。"
        elif not readiness["tunReady"]:
            hint = "物理网卡硬锁已关闭（当前未检测到唯一在线 TUN 虚拟网卡）。"
        else:
            hint = "物理网卡硬锁已关闭（当前环境支持开启，默认不启用）。"
        return self._response(True, False, readiness, hint)

    def _elevated_on_script(self, rules, allow_lan, interfaces, owner_pid, owner_start):
        keeper_cfg = json.dumps({
            "runDir": str(self.run_dir),
            "pfctl": PFCTL,
            "anchor": ANCHOR,
            "uid": self.uid,
            "ownerPid": int(owner_pid),
            "ownerStart": owner_start,
            "allowLan": bool(allow_lan),
            "interfaces": interfaces,
        }, ensure_ascii=False)
        q_run = shlex.quote(str(self.run_dir))
        q_ctrl = shlex.quote(str(self.control_dir))
        q_stop = shlex.quote(str(self.stop_file))
        q_state = shlex.quote(str(self.state_file))
        q_pfctl = shlex.quote(PFCTL)
        q_ifconfig = shlex.quote(IFCONFIG)
        q_chown = shlex.quote(CHOWN)
        q_python = shlex.quote(PYTHON)
        q_anchor = shlex.quote(ANCHOR)
        q_rules = shlex.quote(rules)
        q_code = shlex.quote(KEEPER_CODE)
        q_cfg = shlex.quote(keeper_cfg)
        lines = [
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH",
            "LC_ALL=C; LANG=C; export LC_ALL LANG",
            "unset BASH_ENV ENV CDPATH",
            "set -eu",
            f"tcnt=$({q_ifconfig} | /usr/bin/grep -c 'inet 198\\.18\\.' || true)",
            '[ "$tcnt" -eq 1 ] || exit 74',
            f"printf '%s' {q_rules} | {q_pfctl} -nvf - >/dev/null",
            f"if [ -d {q_ctrl} ]; then : > {q_stop} 2>/dev/null || true; /bin/sleep 0.3; fi",
            f"{q_pfctl} -a {q_anchor} -F all >/dev/null 2>&1 || true",
            f"/bin/rm -rf {q_run}",
            f"/bin/mkdir -p -m 0755 {q_run}",
            f"/bin/mkdir -p -m 0700 {q_ctrl}",
            f"{q_chown} {self.uid}:wheel {q_ctrl}",
            f"printf '%s' {q_rules} | {q_pfctl} -a {q_anchor} -f - >/dev/null 2>&1",
            f"pf_out=$({q_pfctl} -E 2>&1 || true)",
            "pf_token=$(printf '%s\\n' \"$pf_out\" | /usr/bin/awk -F':' '/Token[[:space:]]*:/ {gsub(/[^0-9]/, \"\", $2); print $2; exit}')",
            f"loaded=$({q_pfctl} -a {q_anchor} -sr 2>/dev/null || true)",
            'if [ -z "$loaded" ]; then',
            f"  {q_pfctl} -a {q_anchor} -F all >/dev/null 2>&1 || true",
            '  [ -n "$pf_token" ] && ' + f"{q_pfctl} -X \"$pf_token\" >/dev/null 2>&1 || true",
            "  exit 75",
            "fi",
            f"full_cfg=$({q_python} -I -S -B -c 'import json,sys; d=json.loads(sys.argv[1]); d[\"token\"]=sys.argv[2]; print(json.dumps(d))' {q_cfg} \"$pf_token\")",
            f"{q_python} -I -S -B -c {q_code} \"$full_cfg\" </dev/null >/dev/null 2>&1 &",
            "ok=0",
            "for _ in $(/usr/bin/seq 1 60); do",
            f"  if [ -f {q_state} ]; then ok=1; break; fi",
            "  /bin/sleep 0.05",
            "done",
            'if [ "$ok" -ne 1 ]; then',
            f"  {q_pfctl} -a {q_anchor} -F all >/dev/null 2>&1 || true",
            '  [ -n "$pf_token" ] && ' + f"{q_pfctl} -X \"$pf_token\" >/dev/null 2>&1 || true",
            f"  /bin/rm -rf {q_run}",
            "  exit 76",
            "fi",
            "printf 'NIC_LOCK_ON_OK\\n'",
        ]
        return "\n".join(lines) + "\n"

    def enable(self, allow_lan=True, owner_pid=0):
        readiness = self._environment_readiness()
        active = self._read_active_state()
        owner_pid = int(owner_pid or 0)
        if active and bool(active.get("allowLan", True)) == bool(allow_lan) and (
            owner_pid == 0 or int(active.get("ownerPid", 0)) == owner_pid
        ):
            return self.status()
        if not readiness["interfaces"]:
            return self._response(False, False, readiness, "未识别到物理网卡（en*），已拒绝开启硬锁。", allow_lan=allow_lan)
        if not readiness["tunReady"]:
            msg = ("检测到多个 TUN 虚拟网卡冲突，已拒绝开启硬锁。"
                   if readiness["tunCount"] > 1
                   else "当前 TUN 虚拟网卡未在线，开启硬锁会直接断网，已拒绝开启。")
            return self._response(False, False, readiness, msg, allow_lan=allow_lan)
        if not readiness["proxyRootReady"]:
            if self.proxy_mode == "shadowrocket":
                msg = "Shadowrocket 模式暂不支持 root 代理内核核验，为防止断网已拒绝开启硬锁。"
            elif readiness["hasNonRootCore"]:
                msg = "当前代理内核以普通用户运行（非 root 服务模式），开启硬锁会阻断代理自身联网，已拒绝开启。"
            else:
                msg = "未检测到以 root 服务模式运行的代理内核，为防止断网已拒绝开启硬锁。"
            return self._response(False, False, readiness, msg, allow_lan=allow_lan)
        owner_start = ""
        if owner_pid > 0:
            ident = self.runner.pid_identity(owner_pid)
            if ident is None or ident[0] != self.uid:
                return self._response(False, False, readiness, "绑定的切换器进程无效，已拒绝开启硬锁。", allow_lan=allow_lan)
            owner_start = ident[1]
        rules = build_pf_rules(readiness["interfaces"], self.uid, allow_lan)
        shell = self._elevated_on_script(rules, allow_lan, readiness["interfaces"], owner_pid, owner_start)
        auth = self.runner.authorize(shell, "开启物理网卡硬锁需要管理员权限（随时可免密一键关闭，退出切换器或重启电脑自动解锁）")
        if not auth["ok"] or "NIC_LOCK_ON_OK" not in auth["output"]:
            msg = ("已取消管理员授权，物理网卡硬锁保持关闭。"
                   if auth["cancelled"]
                   else "未能加载物理网卡硬锁（授权期间 TUN 状态变化或内核校验未过），物理网卡未作修改。")
            return self._response(False, False, readiness, msg, allow_lan=allow_lan)
        st = self.status()
        if not st["locked"]:
            return self._response(False, False, readiness, "看守进程未能保持运行，硬锁已自动回滚关闭。", allow_lan=allow_lan)
        return st

    def _signal_stop_and_wait(self, keeper_pid=0, timeout_sec=3.0):
        if self.control_dir.is_symlink() or self.stop_file.is_symlink():
            return False
        try:
            fd = os.open(str(self.stop_file), os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW, 0o600)
            os.close(fd)
        except OSError:
            return False
        deadline = time.monotonic() + timeout_sec
        while time.monotonic() < deadline:
            state_gone = not os.path.lexists(str(self.state_file))
            keeper_gone = keeper_pid <= 1 or not self._pid_alive(keeper_pid)
            if state_gone and keeper_gone:
                return True
            time.sleep(0.05)
        return not os.path.lexists(str(self.state_file)) and (keeper_pid <= 1 or not self._pid_alive(keeper_pid))

    def disable(self):
        readiness = self._environment_readiness()
        try:
            active = self._read_active_state()
        except NICLockError:
            return self.force_disable()
        if active is None and not os.path.lexists(str(self.run_dir)):
            return self._response(True, False, readiness, "物理网卡硬锁当前已是关闭状态。")
        keeper_pid = int(active.get("keeperPid", 0)) if active else 0
        if self._signal_stop_and_wait(keeper_pid=keeper_pid, timeout_sec=3.0):
            return self._response(True, False, readiness, "物理网卡硬锁已关闭，物理网卡恢复正常通信。")
        return self.force_disable()

    def force_disable(self):
        readiness = self._environment_readiness()
        q_run = shlex.quote(str(self.run_dir))
        q_stop = shlex.quote(str(self.stop_file))
        q_state = shlex.quote(str(self.state_file))
        q_pfctl = shlex.quote(PFCTL)
        q_python = shlex.quote(PYTHON)
        q_anchor = shlex.quote(ANCHOR)
        lines = [
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH",
            "LC_ALL=C; LANG=C; export LC_ALL LANG",
            "unset BASH_ENV ENV CDPATH",
            "set -eu",
            f"if [ -d {shlex.quote(str(self.control_dir))} ] && [ ! -L {q_stop} ]; then : > {q_stop} 2>/dev/null || true; /bin/sleep 0.25; fi",
            "saved_token=''",
            f"if [ -f {q_state} ] && [ ! -L {q_state} ]; then",
            f"  meta=$({q_python} -I -S -B -c 'import json,os,stat,sys; p=sys.argv[1]; st=os.lstat(p); d=json.load(open(p)) if stat.S_ISREG(st.st_mode) and st.st_uid==0 else {{}}; print(int(d.get(\"keeperPid\",0)), str(d.get(\"token\",\"\")))' {q_state} 2>/dev/null || echo '0 ')",
            '  kpid="${meta%% *}"',
            '  saved_token="${meta#* }"',
            '  case "$kpid" in ""|0|1|*[!0-9]*) ;; *) /bin/kill -TERM "$kpid" 2>/dev/null || true; /bin/sleep 0.2 ;; esac',
            "fi",
            f"{q_pfctl} -a {q_anchor} -F all >/dev/null 2>&1 || true",
            'case "$saved_token" in ""|*[!0-9]*) ;; *) ' + f"{q_pfctl} -X \"$saved_token\" >/dev/null 2>&1 || true ;; esac",
            f"/bin/rm -rf {q_run}",
            "printf 'NIC_LOCK_OFF_OK\\n'",
        ]
        auth = self.runner.authorize("\n".join(lines) + "\n", "强制解除物理网卡硬锁需要管理员权限")
        if not auth["ok"] or "NIC_LOCK_OFF_OK" not in auth["output"]:
            msg = ("已取消管理员授权，未能强制清空物理网卡硬锁锚点。"
                   if auth["cancelled"]
                   else "强制解除物理网卡硬锁未完成，请重试或直接重启 Mac 自动恢复。")
            return self._response(False, bool(self._safe_is_locked()), readiness, msg)
        return self._response(True, False, readiness, "已强制清空物理网卡硬锁锚点，物理网卡恢复正常通信。")

    def _safe_is_locked(self):
        try:
            return self._read_active_state() is not None
        except NICLockError:
            return True


def nic_lock_main(args):
    if len(args) < 2:
        raise NICLockError("用法：nic-lock <status|on|off|force-off> [--allow-lan 0|1] [--owner-pid PID]")
    proxy_mode, action, rest = args[0], args[1], args[2:]
    if action not in ("status", "on", "off", "force-off"):
        raise NICLockError("用法：nic-lock <status|on|off|force-off> [--allow-lan 0|1] [--owner-pid PID]")
    allow_lan = True
    owner_pid = 0
    idx = 0
    while idx < len(rest):
        flag = rest[idx]
        if action == "on" and flag == "--allow-lan" and idx + 1 < len(rest) and rest[idx + 1] in ("0", "1"):
            allow_lan = rest[idx + 1] == "1"
            idx += 2
        elif action == "on" and flag == "--owner-pid" and idx + 1 < len(rest) and re.fullmatch(r"[0-9]{1,9}", rest[idx + 1]):
            owner_pid = int(rest[idx + 1])
            idx += 2
        else:
            raise NICLockError("参数无效。用法：nic-lock on [--allow-lan 0|1] [--owner-pid PID]")
    backend = NICLock(Runner(), proxy_mode=proxy_mode)
    if action == "status":
        result = backend.status()
    elif action == "on":
        result = backend.enable(allow_lan=allow_lan, owner_pid=owner_pid)
    elif action == "off":
        result = backend.disable()
    else:
        result = backend.force_disable()
    print(json.dumps(result, ensure_ascii=False))
    return 0 if result.get("success", False) else 1


if __name__ == "__main__":
    try:
        raise SystemExit(nic_lock_main(sys.argv[1:]))
    except NICLockError as exc:
        print(json.dumps({"schema": 1, "kind": "nic_lock", "success": False,
                          "locked": False, "message": str(exc)}, ensure_ascii=False))
        raise SystemExit(2)
    except (OSError, ValueError, TypeError, KeyError):
        print(json.dumps({"schema": 1, "kind": "nic_lock", "success": False,
                          "locked": False, "message": "物理网卡硬锁状态读取或执行异常。"}, ensure_ascii=False))
        raise SystemExit(1)
PY_NIC_LOCK
fi

if [ "${1:-}" = "_support" ]; then
    shift
    exec "${CLAUDE_SWITCHER_PYTHON:-python3}" - "$@" <<'PY_SUPPORT'
import datetime
import fcntl
import ipaddress
import json
import math
import os
from pathlib import Path
import platform
import re
import stat
import sys
import tempfile
import zipfile


OPTIONAL = ("IP一致", "DNS", "WebRTC", "客户端语言", "ASN属性", "生态可达性")
ALL_CHECKS = ("代理内核", "TUN网卡", "全局规则TUN", "出口IP", "IP一致", "时区", "地区", "IPv6", "DNS",
              "WebRTC", "保镖", "规则置顶", "客户端语言", "ASN属性", "生态可达性")
DEFAULTS = {"disabled": [], "allowOptionalFailures": False, "logging": True}
LOG_LIMIT = 512 * 1024
IP_WARNING_WINDOW = 48 * 60 * 60
IP_HISTORY_RETENTION_DAYS = 7
IP_HISTORY_WINDOW = IP_HISTORY_RETENTION_DAYS * 24 * 60 * 60
IP_HISTORY_MAX_EVENTS = 30
# Preserve the existing macOS carrier recognition independently of an ASN's PeeringDB label.
KNOWN_CARRIERS = (
    "Comcast", "AT&T", "Verizon", "Spectrum", "Charter", "Cox", "T-Mobile", "Cable", "esidential",
    "NTT", "KDDI", "SoftBank", "IIJ", "OCN", "So-net",
    "HiNet", "Chunghwa", "CHT", "kbro", "Taiwan", "FarEasTone", "Data Communication",
    "Singtel", "StarHub", "M1", "HKT", "PCCW", "HKBN", "HGC",
    "BT", "Sky", "Virgin", "TalkTalk", "Vodafone", "Deutsche Telekom", "1&1", "O2",
)


def fail():
    print("配置或诊断参数无效", file=sys.stderr)
    raise SystemExit(2)


def paths():
    home = Path.home()
    return home / ".claude-switcher", home / "Library/Logs/claude-switcher/client.log"


def parse_address(value):
    try:
        return ipaddress.ip_address(value) if isinstance(value, str) and "%" not in value else None
    except ValueError:
        return None


def json_object(text):
    try:
        value = json.loads(text)
        return value if isinstance(value, dict) else {}
    except (ValueError, RecursionError):
        return {}


def profile_text(value):
    if isinstance(value, str) and value and value.isprintable() and "=" not in value:
        return value.strip()[:100]
    return ""


def country_code(value):
    return value if isinstance(value, str) and re.fullmatch(r"[A-Z]{2}", value) and value not in ("XX", "ZZ") else ""


def postal_code(value):
    if isinstance(value, int):
        value = str(value)
    if isinstance(value, str):
        text = value.strip()
        if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 -]{1,14}[A-Za-z0-9]", text):
            return text
    return ""


def parse_coords(lat, lon):
    if isinstance(lat, bool) or isinstance(lon, bool) or lat is None or lon is None:
        return None
    try:
        f_lat, f_lon = float(lat), float(lon)
    except (TypeError, ValueError):
        return None
    if not (math.isfinite(f_lat) and math.isfinite(f_lon)):
        return None
    if not (-90.0 <= f_lat <= 90.0 and -180.0 <= f_lon <= 180.0):
        return None
    if abs(f_lat) < 1e-4 and abs(f_lon) < 1e-4:
        return None
    return round(f_lat, 4), round(f_lon, 4)


def clean_ip_profile(address, raw):
    profile = {}
    country = country_code(raw.get("country"))
    if country:
        region = profile_text(raw.get("region"))
        city = profile_text(raw.get("city"))
        district = profile_text(raw.get("district"))[:60]
        if district and district.casefold() in {region.casefold(), city.casefold()}:
            district = ""
        profile.update(country=country, region=region, city=city,
                       district=district, postal=postal_code(raw.get("postal")))
        coords = parse_coords(raw.get("lat"), raw.get("lon"))
        if coords is not None:
            profile["lat"], profile["lon"] = coords
    asn = raw.get("asn")
    if isinstance(asn, str) and re.fullmatch(r"AS[1-9][0-9]{0,9}", asn) and int(asn[2:]) <= 4294967295:
        profile.update(asn=asn, org=profile_text(raw.get("org")), type=profile_text(raw.get("type")))
    for key in ("prefix", "bgp_prefix"):
        prefix = raw.get(key)
        if not isinstance(prefix, str) or not re.fullmatch(r"[0-9a-fA-F.:]+/[0-9]{1,3}", prefix):
            continue
        if key == "bgp_prefix" and "asn" not in profile:
            continue
        try:
            network = ipaddress.ip_network(prefix)
            if network.prefixlen and address in network:
                profile[key] = str(network)
        except ValueError:
            pass
    return {key: value for key, value in profile.items() if value is not None and value != ""}


def normalize_asn(value):
    if isinstance(value, bool) or value is None:
        return ""
    if isinstance(value, int):
        return f"AS{value}" if 1 <= value <= 4294967295 else ""
    if isinstance(value, str):
        m = re.fullmatch(r"(?:AS)?([1-9][0-9]{0,9})", value.strip(), re.I)
        if m and int(m.group(1)) <= 4294967295:
            return "AS" + m.group(1)
    return ""


def parse_egress_profile(source=""):
    # Public providers report the caller's address. A differently routed response
    # cannot supply metadata for the Cloudflare sample.
    with os.fdopen(3, encoding="utf-8", errors="replace") as sample:
        address = parse_address(sample.readline(80).strip())
        body = json_object(sample.read(16384))
    if address is None or not body or body.get("error"):
        return
    if source == "ipwho.is" and body.get("success", True) is False:
        return
    reported_ip = body.get("ip")
    if reported_ip is not None and reported_ip != "":
        if parse_address(reported_ip) != address:
            return
        ip_verified = True
    else:
        ip_verified = False

    asn = ""
    org = ""
    prefix = None
    country = None
    region = None
    city = None
    district = None
    postal = None
    lat = None
    lon = None

    if source == "ipwho.is":
        conn = body.get("connection")
        if isinstance(conn, dict):
            asn = normalize_asn(conn.get("asn"))
            org = profile_text(conn.get("org") or conn.get("isp"))
        if ip_verified:
            country = body.get("country_code") or body.get("country")
            region = body.get("region")
            city = body.get("city")
            postal = body.get("postal")
            lat = body.get("latitude")
            lon = body.get("longitude")
    elif source == "ip.sb":
        asn = normalize_asn(body.get("asn"))
        org = profile_text(body.get("asn_organization") or body.get("organization") or body.get("isp"))
        if ip_verified:
            country = body.get("country_code") or body.get("country")
            region = body.get("region")
            city = body.get("city")
            postal = body.get("postal_code") or body.get("postal")
            lat = body.get("latitude")
            lon = body.get("longitude")
    else:
        if not ip_verified:
            return
        org_parts = profile_text(body.get("org")).split(maxsplit=1)
        asn = normalize_asn(body.get("asn"))
        org = " ".join(org_parts)
        if org_parts and re.fullmatch(r"AS[0-9]+", org_parts[0], re.I):
            asn = asn or normalize_asn(org_parts[0])
            org = " ".join(org_parts[1:])
        prefix = body.get("network")
        country = body.get("country_code") or body.get("country")
        region = body.get("region")
        city = body.get("city")
        district = body.get("district")
        postal = body.get("postal")
        loc_text = body.get("loc")
        if isinstance(loc_text, str) and "," in loc_text:
            lat_part, lon_part = loc_text.split(",", 1)
            lat, lon = lat_part.strip(), lon_part.strip()
        else:
            lat = body.get("latitude")
            lon = body.get("longitude")

    if not ip_verified and not asn:
        return
    profile = clean_ip_profile(address, {
        "asn": asn, "org": org, "prefix": prefix,
        "country": country, "region": region, "city": city,
        "district": district, "postal": postal, "lat": lat, "lon": lon,
    })
    if profile:
        print(profile.get("asn", ""))
        print(json.dumps(profile, ensure_ascii=False))


def read_optional_fd_json(fd_num):
    try:
        with os.fdopen(fd_num, encoding="utf-8", errors="replace") as sample:
            return json_object(sample.read(16384))
    except OSError:
        return {}


def describe_egress_profile():
    with os.fdopen(3, encoding="utf-8", errors="replace") as sample:
        address = parse_address(sample.readline(80).strip())
        profile = json_object(sample.readline(4096))
        networks = json_object(sample.read(16384)).get("data")
    route = read_optional_fd_json(4)
    cf_meta = read_optional_fd_json(5)
    dbip = read_optional_fd_json(6)

    if address is not None:
        # Align coordinates and postal code with Cloudflare's own edge GeoIP when verified for the same IP.
        if parse_address(cf_meta.get("clientIp")) == address:
            cf_country = country_code(cf_meta.get("country"))
            if cf_country and (not profile.get("country") or profile["country"] == cf_country):
                cf_region = profile_text(cf_meta.get("region"))
                region_ok = (not cf_region or not profile.get("region")
                             or cf_region.casefold() == profile["region"].casefold())
                merged = dict(profile, country=cf_country)
                if not merged.get("region") and cf_region:
                    merged["region"] = cf_region
                cf_city = profile_text(cf_meta.get("city"))
                if not merged.get("city") and cf_city:
                    merged["city"] = cf_city
                if region_ok:
                    cf_postal = postal_code(cf_meta.get("postalCode"))
                    if cf_postal:
                        merged["postal"] = cf_postal
                    cf_coords = parse_coords(cf_meta.get("latitude"), cf_meta.get("longitude"))
                    if cf_coords is not None:
                        merged["lat"], merged["lon"] = cf_coords
                profile = clean_ip_profile(address, merged)

        # Enrich Tokyo-style ward/district names (e.g. Chiyoda City) when DB-IP agrees on IP & country/region.
        if parse_address(dbip.get("ipAddress")) == address:
            db_country = country_code(dbip.get("countryCode"))
            if db_country and (not profile.get("country") or profile["country"] == db_country):
                db_state = profile_text(dbip.get("stateProv"))
                db_city = profile_text(dbip.get("city"))
                state_ok = (not db_state or not profile.get("region")
                            or db_state.casefold() == profile["region"].casefold())
                if state_ok and db_city:
                    merged = dict(profile, country=db_country)
                    if not merged.get("region") and db_state:
                        merged["region"] = db_state
                    if not merged.get("city"):
                        merged["city"] = db_city
                    elif db_city.casefold() not in {merged.get("region", "").casefold(),
                                                    merged.get("city", "").casefold()}:
                        merged["district"] = db_city
                    profile = clean_ip_profile(address, merged)
    number = profile.get("asn", "")[2:]
    route_data = route.get("data")
    if (number and address is not None and route.get("status") == "ok" and isinstance(route_data, dict)
            and isinstance(route_data.get("asns"), list) and number in route_data["asns"]):
        validated = clean_ip_profile(address, dict(profile, bgp_prefix=route_data.get("prefix")))
        if "bgp_prefix" in validated:
            profile["bgp_prefix"] = validated["bgp_prefix"]
    if number and isinstance(networks, list):
        for network in networks:
            if not isinstance(network, dict) or str(network.get("asn")) != number:
                continue
            declared = network.get("info_types")
            types = {profile_text(item) for item in declared} - {""} if isinstance(declared, list) else set()
            kind = " / ".join(sorted(types)) or profile_text(network.get("info_type"))
            if kind:
                profile["type"] = kind[:100]
            break
    kind = profile.get("type", "")
    identity = " ".join(filter(None, (profile.get("asn"), profile.get("org"))))
    detail = [identity, f"ASN 登记 {kind}" if kind else "网络类型未确认"]
    if "bgp_prefix" in profile:
        detail.append("BGP 网段 " + profile["bgp_prefix"])
    elif "prefix" in profile:
        detail.append("网段 " + profile["prefix"])
    org = profile.get("org", "")
    status = "ok" if kind == "Cable/DSL/ISP" or any(name in org for name in KNOWN_CARRIERS) else "warn"
    print(status + ":" + " · ".join(filter(None, detail)))
    print(json.dumps(profile, ensure_ascii=False))


def read_ip_samples(history):
    samples = []
    try:
        with history.open(encoding="utf-8", errors="replace") as handle:
            follows_sample = False
            for line in handle:
                if follows_sample and line.startswith("# profile "):
                    address, timestamp, _ = samples[-1]
                    samples[-1] = (address, timestamp, clean_ip_profile(address, json_object(line[10:])))
                    follows_sample = False
                    continue
                follows_sample = False
                fields = line.split()
                if len(fields) == 2 and re.fullmatch(r"[0-9]{1,12}", fields[1]):
                    address = parse_address(fields[0])
                    if address is not None:
                        samples.append((address, int(fields[1]), {}))
                        follows_sample = True
    except FileNotFoundError:
        pass
    return samples


def merged_ip_profile(previous, current):
    # An unavailable lookup must not erase a useful sample for the same IP.
    # Discard dependent fields when their new parent value differs.
    prior = previous.copy()
    for key, dependent in (
        ("country", ("region", "city", "district", "postal", "lat", "lon")),
        ("region", ("city", "district", "postal", "lat", "lon")),
        ("city", ("district", "postal", "lat", "lon")),
        ("asn", ("org", "type", "bgp_prefix")),
    ):
        if current.get(key) and prior.get(key) != current[key]:
            for field in dependent:
                prior.pop(field, None)
    return dict(prior, **current)


def ip_location(profile, show_profile):
    if not show_profile:
        return profile.get("country", "")
    parts = []
    for key in ("country", "region", "city", "district"):
        val = profile.get(key, "")
        if val and all(val.casefold() != existing.casefold() for existing in parts):
            parts.append(val)
    text = " / ".join(parts)
    postal = profile.get("postal", "")
    if text and postal:
        prefix = "〒" if profile.get("country") == "JP" else ""
        text = f"{text} ({prefix}{postal})"
    return text


def ip_prefix(profile):
    if profile.get("bgp_prefix"):
        return profile["bgp_prefix"], "RIPEstat BGP"
    if profile.get("prefix"):
        return profile["prefix"], "地理库"
    return None, None


def ip_prefix_display(value, source):
    return f"{value} ({source})" if value else None


def describe_ip_sample(address, profile, show_profile):
    parts = [f"IP：{address}"]
    if show_profile:
        parts.append(f"网段 {ip_prefix_display(*ip_prefix(profile)) or '未采集'}")
    parts.append(f"归属地 {ip_location(profile, show_profile) or '未采集'}")
    if show_profile:
        identity = " ".join(filter(None, (profile.get("asn"), profile.get("org"))))
        parts.extend((f"ASN {identity or '未采集'}", f"类型 {profile.get('type', '未确认')}"))
    return " · ".join(parts)


def compare_ip_values(old, new):
    if not old or not new:
        return "unknown"
    return "same" if old.casefold() == new.casefold() else "changed"


def ip_location_comparisons(before, after, show_profile):
    country = compare_ip_values(before.get("country"), after.get("country"))
    results = [("国家", country)]
    if show_profile and country == "same":
        region = compare_ip_values(before.get("region"), after.get("region"))
        results.append(("地区", region))
        if region != "changed":
            city = compare_ip_values(before.get("city"), after.get("city"))
            results.append(("城市", city))
            if city == "same" and (before.get("district") or after.get("district")
                                   or before.get("postal") or after.get("postal")):
                district_cmp = compare_ip_values(before.get("district"), after.get("district"))
                postal_cmp = compare_ip_values(before.get("postal"), after.get("postal"))
                if "changed" in (district_cmp, postal_cmp):
                    results.append(("区县", "changed"))
                elif "same" in (district_cmp, postal_cmp):
                    results.append(("区县", "same"))
    return results


def haversine_km(lat1, lon1, lat2, lon2):
    r = 6371.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lon2 - lon1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.asin(min(1.0, math.sqrt(a)))


def format_wait_duration(minutes):
    minutes = max(0, int(minutes))
    if minutes < 60:
        return f"{max(1, minutes) if minutes else 0} 分钟" if minutes else "不足 1 分钟"
    hours, rem = divmod(minutes, 60)
    return f"{hours} 小时" if rem == 0 else f"{hours} 小时 {rem} 分钟"


def assess_travel_cooldown(before, after, show_profile, country_status, changed_location,
                           prefix_status, asn_status, elapsed_seconds):
    km = None
    if show_profile:
        c1 = parse_coords(before.get("lat"), before.get("lon"))
        c2 = parse_coords(after.get("lat"), after.get("lon"))
        if c1 is not None and c2 is not None:
            km = haversine_km(c1[0], c1[1], c2[0], c2[1])

    distance = None
    if km is not None:
        if km < 1.0:
            same_subarea = bool((before.get("postal") and before.get("postal") == after.get("postal"))
                                or (before.get("district") and before.get("district") == after.get("district")))
            distance = "< 1 km（同街区/同局端）" if same_subarea else "< 1 km（同城局端范围）"
        elif km < 10.0:
            distance = f"约 {km:.1f} km"
        else:
            distance = f"约 {round(km)} km"
    elif show_profile:
        distance = "跨国跳变（旧记录无坐标）" if country_status == "changed" else "待下次变化确认（旧记录无坐标）"

    elapsed_min = max(0, int(elapsed_seconds) // 60)

    if country_status == "changed":
        target_min = 8 * 60
        dist_tag = f"（约 {round(km)} km）" if km is not None and km >= 1 else ""
        if elapsed_min < target_min:
            remain = format_wait_duration(target_min - elapsed_min)
            passed = format_wait_duration(elapsed_min)
            advice = {
                "level": "high",
                "title": f"跨国跳变{dist_tag} · 建议切回原国或静置 8–12 小时",
                "detail": f"优先切回原国家节点；若确需换国，建议关闭 Claude 再等待约 {remain}（已过 {passed}）并重设地区。",
            }
        else:
            passed = format_wait_duration(elapsed_min)
            advice = {
                "level": "medium",
                "title": f"跨国跳变{dist_tag} · 已静置满 8 小时",
                "detail": f"距变动已过 {passed}；若确需使用新国家节点，请确认已运行「重设地区」同步时区与语言。",
            }
        return distance, advice

    if km is not None and km > 150.0:
        if km > 1000.0:
            hours = min(8, max(5, math.ceil(km / 400.0)))
            risk_level = "high"
        else:
            hours = min(5, max(2, math.ceil(km / 200.0)))
            risk_level = "medium"
        target_min = hours * 60
        if elapsed_min < target_min:
            remain = format_wait_duration(target_min - elapsed_min)
            passed = format_wait_duration(elapsed_min)
            advice = {
                "level": risk_level,
                "title": f"跨城约 {round(km)} km · 建议关闭静置 {hours} 小时",
                "detail": f"物理距离跨度较大，建议退出 Claude 再等待约 {remain}（已过 {passed}），或切回原城市节点。",
            }
        else:
            passed = format_wait_duration(elapsed_min)
            advice = {
                "level": "ok",
                "title": f"跨城约 {round(km)} km · 已满 {hours} 小时静置",
                "detail": f"距上次变动已过 {passed}，已满足建议冷却时长，可正常使用。",
            }
        return distance, advice

    needs_short_wait = (
        (km is not None and 30.0 < km <= 150.0)
        or asn_status == "changed"
        or (km is None and show_profile and (changed_location in ("地区", "城市") or prefix_status == "changed"))
    )
    if needs_short_wait:
        target_min = 60
        if km is not None and km > 30.0:
            tag = f"短途跨区（约 {round(km)} km）"
        elif asn_status == "changed":
            tag = "同城跨运营商"
        else:
            tag = f"{changed_location or '跨网段'}变动"
        if elapsed_min < target_min:
            remain = format_wait_duration(target_min - elapsed_min)
            passed = format_wait_duration(elapsed_min)
            advice = {
                "level": "low",
                "title": f"{tag} · 建议关闭静置 1 小时",
                "detail": f"建议暂时关闭 Claude 再等待约 {remain}（已过 {passed}），让会话平稳过渡。",
            }
        else:
            passed = format_wait_duration(elapsed_min)
            advice = {
                "level": "ok",
                "title": f"{tag} · 已满 1 小时静置",
                "detail": f"距上次变动已过 {passed}，已满足建议冷却时长，可正常使用。",
            }
        return distance, advice

    dist_prefix = ""
    if km is not None:
        dist_prefix = "同城重拨（< 1 km）· " if km < 1.0 else f"同城重拨（约 {round(km)} km）· "
    advice = {
        "level": "ok",
        "title": f"{dist_prefix}无需关闭等待",
        "detail": "属同城同运营商正常宽带重拨范围，无需关机静置，可直接使用 Claude。",
    }
    return distance, advice


def compare_ip_profiles(before, after, show_profile):
    verdicts = {"unknown": "未确认", "same": "相同", "changed": "变化"}
    network = []
    if show_profile:
        old, old_source = ip_prefix(before)
        new, new_source = ip_prefix(after)
        network = [("网段", compare_ip_values(old, new) if old_source == new_source else "unknown")]
        network.extend((label, compare_ip_values(before.get(key), after.get(key))) for label, key in
                       (("ASN ", "asn"), ("运营组织", "org"), ("网络类型", "type")))
    return " · ".join(label + verdicts[status] for label, status in
                      network + ip_location_comparisons(before, after, show_profile))


def ip_comparison_event(previous_ip, before, current_ip, after, changed_at, show_profile, elapsed_seconds=0):
    def field(key, old, new, status=None):
        return {"key": key, "before": old or None, "after": new or None,
                "status": status or compare_ip_values(old, new)}

    fields = [field("ip", str(previous_ip), str(current_ip))]
    summary = []
    prefix_status = "unknown"
    if show_profile:
        old, old_source = ip_prefix(before)
        new, new_source = ip_prefix(after)
        prefix_status = compare_ip_values(old, new) if old_source == new_source else "unknown"
        fields.append(field("prefix", ip_prefix_display(old, old_source), ip_prefix_display(new, new_source), prefix_status))
        if prefix_status == "changed":
            old_net = ipaddress.ip_network(old)
            new_net = ipaddress.ip_network(new)
            summary.append("网段变化" if old_net.overlaps(new_net) else "跨网段")
        elif old_source and new_source and old_source != new_source:
            summary.append("网段来源不同")
        else:
            summary.append("同网段换 IP" if prefix_status == "same" else "网段未确认")

    locations = ip_location_comparisons(before, after, show_profile)
    changed_location = next((label for label, status in locations if status == "changed"), "")
    if changed_location:
        location_status = "changed"
        summary.append(changed_location + "变化")
    else:
        location_status = "unknown" if any(status == "unknown" for _, status in locations) else "same"
        summary.append("国家相同" if locations[0][1] == "same" else "归属地未确认")
    fields.append(field("location", ip_location(before, show_profile), ip_location(after, show_profile), location_status))

    asn_status = "unknown"
    if show_profile:
        asn = field("asn", before.get("asn"), after.get("asn"))
        asn_status = asn["status"]
        fields.append(asn)
        fields.extend(field(key, before.get(key), after.get(key)) for key in ("org", "type"))
        if asn["status"] == "changed":
            summary.append("ASN 变化")

    distance, advice = assess_travel_cooldown(
        before, after, show_profile, locations[0][1], changed_location,
        prefix_status, asn_status, elapsed_seconds,
    )
    event = {"changedAt": changed_at, "summary": " · ".join(summary), "fields": fields, "advice": advice}
    if distance is not None:
        event["distance"] = distance
    return event


def compact_ip_runs(samples):
    """Keep at most the entry sample and latest sample per contiguous same-IP run.

    Preserves transition timestamps for history while keeping iphistory.log compact
    over the 7-day retention window and preserving the newest timestamp for clock checks.
    """
    if not samples:
        return []
    runs = []
    for addr, timestamp, profile in samples:
        if runs and runs[-1][0] == addr:
            runs[-1][2] = timestamp
            runs[-1][3] = merged_ip_profile(runs[-1][3], profile)
        else:
            runs.append([addr, timestamp, timestamp, profile])
    compacted = []
    for addr, first_ts, last_ts, merged in runs:
        compacted.append((addr, first_ts, merged))
        if last_ts != first_ts:
            compacted.append((addr, last_ts, merged))
    return compacted


def ip_history_payload(now, limit=IP_HISTORY_MAX_EVENTS, days=IP_HISTORY_RETENTION_DAYS):
    base, _ = paths()
    history = base / "iphistory.log"
    if base.is_symlink() or history.is_symlink():
        fail()
    samples = read_ip_samples(history)
    runs = []
    for addr, timestamp, profile in samples:
        if runs and runs[-1][0] == addr:
            runs[-1][2] = timestamp
            runs[-1][3] = merged_ip_profile(runs[-1][3], profile)
        else:
            runs.append([addr, timestamp, timestamp, profile])
    cutoff = now - days * 24 * 60 * 60
    events = []
    for prev_run, curr_run in zip(runs, runs[1:]):
        if prev_run[0] == curr_run[0] or curr_run[1] < cutoff:
            continue
        changed_at = datetime.datetime.fromtimestamp(curr_run[1]).strftime("%m-%d %H:%M:%S")
        event = ip_comparison_event(
            prev_run[0], prev_run[3],
            curr_run[0], curr_run[3],
            changed_at, True, max(0, now - curr_run[1]),
        )
        event["timestamp"] = curr_run[1]
        events.append(event)
    events.reverse()
    return {
        "schema": 1,
        "retentionDays": days,
        "totalChanges": len(events),
        "events": events[:limit],
    }


def observe_ip(now, mode):
    # stdin carries the embedded Python; the private sample arrives on fd 3.
    with os.fdopen(3, encoding="utf-8", errors="replace") as sample:
        current = parse_address(sample.readline(80).strip())
        country = country_code(sample.readline(12).strip())
        profile = clean_ip_profile(current, json_object(sample.read(4096))) if current is not None else {}
    if current is None:
        print("fail:未获取到有效出口IP")
        return
    if country == "CN":
        print("fail:当前出口位于国内(CN)，未覆盖代理IP基线")
        return
    if country:
        if profile.get("country") and profile["country"] != country:
            # Keep Cloudflare's country and discard the conflicting subregion,
            # including any earlier city/region/coords for the same address.
            for subkey in ("region", "city", "district", "postal", "lat", "lon"):
                profile.pop(subkey, None)
        profile["country"] = country
    base, _ = paths()
    history, baseline = base / "iphistory.log", base / "lastip"
    if base.is_symlink() or history.is_symlink():
        fail()
    base.mkdir(parents=True, exist_ok=True, mode=0o700)
    warning_cutoff = now - IP_WARNING_WINDOW
    retention_cutoff = now - IP_HISTORY_WINDOW
    # Keep lastip as a compatible baseline and use its existing inode to
    # serialize observations from the interface and the launch audit.
    fd = os.open(baseline, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "r+", encoding="utf-8", errors="replace") as previous:
        if not stat.S_ISREG(os.fstat(previous.fileno()).st_mode):
            fail()
        fcntl.flock(previous, fcntl.LOCK_EX)
        samples = read_ip_samples(history)
        if not samples:
            legacy = parse_address(previous.read(80).strip())
            if legacy is not None:
                # Older installations may have a baseline but no history.
                samples.append((legacy, min(now, int(os.fstat(previous.fileno()).st_mtime)), {}))
        first = not samples
        if samples:
            last_address, last_time, last_profile = samples[-1]
            if now < last_time:
                print("warn:已有更新的出口IP记录，请重新检查")
                return
            if current == last_address:
                profile = merged_ip_profile(last_profile, profile)
        samples.append((current, now, profile))
        last_change = None
        for (old, _, old_profile), (addr, timestamp, _) in zip(samples, samples[1:]):
            if addr != old:
                last_change = (old, timestamp, old_profile)
        first_recent = next(i for i, (_, timestamp, _) in enumerate(samples) if timestamp > retention_cutoff)
        # The predecessor is needed to recognize a change just inside the window.
        keep = compact_ip_runs(samples[max(0, first_recent - 1):])
        fd, temporary = tempfile.mkstemp(prefix=".iphistory-", dir=base)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                for addr, timestamp, saved in keep:
                    # Older cores still read the original two-column address lines.
                    handle.write(f"{addr} {timestamp}\n")
                    if saved:
                        handle.write("# profile " + json.dumps(saved, ensure_ascii=False) + "\n")
            os.replace(temporary, history)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
        previous.seek(0)
        previous.write(f"{current}\n")
        previous.truncate()
    if last_change is not None and last_change[1] > warning_cutoff:
        previous_ip, timestamp, old_profile = last_change
        changed_at = datetime.datetime.fromtimestamp(timestamp).strftime("%m-%d %H:%M:%S")
        warning = f"warn:48小时内出口IP有变化（最近：{changed_at}）"
        if mode != "summary":
            show_profile = mode == "detail"
            if os.environ.get("CLAUDE_SWITCHER_IP_COMPARISON") == "1":
                event = ip_comparison_event(previous_ip, old_profile, current, profile,
                                            changed_at, show_profile, max(0, now - timestamp))
                print(warning)
                print("#IP变化=" + json.dumps(event, ensure_ascii=False, separators=(",", ":")))
                return
            warning += "\t" + "\t".join((
                "变化前 " + describe_ip_sample(previous_ip, old_profile, show_profile),
                "当前 " + describe_ip_sample(current, profile, show_profile),
                compare_ip_profiles(old_profile, profile, show_profile),
            ))
        print(warning)
    else:
        print("ok:首次记录" if first else "ok:与上次一致")


def validate(value):
    if not isinstance(value, dict) or set(value) - set(DEFAULTS):
        fail()
    result = dict(DEFAULTS)
    disabled = value.get("disabled", [])
    if (not isinstance(disabled, list)
            or any(not isinstance(item, str) or item not in OPTIONAL for item in disabled)
            or len(disabled) != len(set(disabled))):
        fail()
    result["disabled"] = [name for name in OPTIONAL if name in disabled]
    for key in ("allowOptionalFailures", "logging"):
        if key in value:
            if type(value[key]) is not bool:
                fail()
            result[key] = value[key]
    return result


def load_config():
    base, _ = paths()
    path = base / "checks.json"
    if not path.exists():
        return dict(DEFAULTS)
    try:
        with path.open(encoding="utf-8") as handle:
            value = json.load(handle)
    except (OSError, ValueError):
        fail()
    return validate(value)


def app_version():
    value = os.environ.get("CLAUDE_SWITCHER_VERSION", "").strip()
    if value and re.fullmatch(r"[A-Za-z0-9._-]{1,40}", value):
        return value
    base, _ = paths()
    try:
        value = (base / "version.txt").read_text(encoding="utf-8").strip()
    except OSError:
        value = ""
    return value if re.fullmatch(r"[A-Za-z0-9._-]{1,40}", value) else "unknown"


def write_log(args):
    config = load_config()
    if not config["logging"]:
        return
    if len(args) != 4 or not re.fullmatch(r"[a-z][a-z0-9-]{0,31}", args[0]):
        fail()
    if not re.fullmatch(r"\d{1,3}", args[1]) or not 0 <= int(args[1]) <= 255:
        fail()
    if not re.fullmatch(r"\d{1,12}", args[2]):
        fail()
    tokens = args[3].split()
    checks = {}
    for token in tokens:
        match = re.fullmatch(r"([A-Za-z0-9\u4e00-\u9fff]+)=(ok|warn|fail|skip)", token)
        if not match or match.group(1) not in ALL_CHECKS or match.group(1) in checks:
            fail()
        checks[match.group(1)] = match.group(2)
    summary = " ".join(name + "=" + checks[name] for name in ALL_CHECKS if name in checks)
    line = (datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
            + " version=" + app_version() + " command=" + args[0]
            + " exit=" + str(int(args[1])) + " duration_ms=" + str(int(args[2]))
            + ((" " + summary) if summary else "") + "\n")
    _, log_path = paths()
    log_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    try:
        os.chmod(log_path.parent, 0o700)
        if log_path.exists() and log_path.stat().st_size + len(line.encode("utf-8")) > LOG_LIMIT:
            os.replace(log_path, log_path.with_name("client.log.1"))
        with log_path.open("a", encoding="utf-8") as handle:
            os.chmod(log_path, 0o600)
            handle.write(line)
    except OSError:
        fail()


def recent_status():
    base, _ = paths()
    result = {}
    try:
        lines = (base / "last-check.txt").read_text(encoding="utf-8").splitlines()
    except OSError:
        lines = []
    for line in lines:
        match = re.fullmatch(r"([^=]+)=(ok|warn|fail|skip)(?::.*)?", line)
        if match and match.group(1) in ALL_CHECKS and match.group(1) not in result:
            result[match.group(1)] = match.group(2)
    return result


def safe_log_lines():
    _, log_path = paths()
    try:
        lines = log_path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return []
    allowed = re.compile(
        r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\+00:00 version=[A-Za-z0-9._-]+ "
        r"command=[a-z][a-z0-9-]{0,31} exit=\d{1,3} duration_ms=\d{1,12}"
        r"(?: (?:[A-Za-z0-9\u4e00-\u9fff]+=(?:ok|warn|fail|skip) ?)*)?")
    return [line for line in lines[-2000:] if allowed.fullmatch(line)]


def export_diagnostics(args):
    if len(args) != 1 or not args[0] or "\x00" in args[0]:
        fail()
    destination = Path(args[0]).expanduser()
    base, _ = paths()
    environment = {"schema_version": 1, "platform": platform.system(),
                   "app_version": app_version(),
                   "generated_at": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")}
    try:
        destination.parent.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(destination, "w", zipfile.ZIP_DEFLATED) as archive:
            for name, value in (("environment.json", environment),
                                ("recent-status.json", {"checks": recent_status()}),
                                ("checks.json", load_config())):
                archive.writestr(name, json.dumps(value, ensure_ascii=False, indent=2) + "\n")
            archive.writestr("client.log", "\n".join(safe_log_lines()) + "\n")
        os.chmod(destination, 0o600)
    except OSError:
        fail()
    print("OK:诊断日志已导出（不含 IP、凭据、账号或代理配置）")


def main(args):
    if not args:
        fail()
    action = args[0]
    if (action == "observe-ip" and len(args) == 3 and re.fullmatch(r"[0-9]{1,12}", args[1])
            and args[2] in ("summary", "detail", "detail-basic")):
        try:
            observe_ip(int(args[1]), args[2])
        except (OSError, ValueError, OverflowError):
            fail()
    elif action == "ip-history" and len(args) in (1, 2):
        if len(args) == 2 and not re.fullmatch(r"[0-9]{1,12}", args[1]):
            fail()
        now = int(args[1]) if len(args) == 2 else int(datetime.datetime.now().timestamp())
        try:
            print(json.dumps(ip_history_payload(now), ensure_ascii=False, separators=(",", ":")))
        except (OSError, ValueError, OverflowError):
            fail()
    elif action == "parse-egress-profile" and len(args) in (1, 2):
        parse_egress_profile(args[1] if len(args) == 2 else "")
    elif action == "describe-egress-profile" and len(args) == 1:
        describe_egress_profile()
    elif action == "config" and len(args) == 1:
        config = load_config()
        print("disabled=" + ",".join(config["disabled"]))
        print("allowOptionalFailures=" + str(int(config["allowOptionalFailures"])))
        print("logging=" + str(int(config["logging"])))
    elif action == "config-get" and len(args) == 1:
        print(json.dumps(load_config(), ensure_ascii=False))
    elif action == "config-set" and len(args) == 2:
        raw = args[1].encode("utf-8")
        if len(raw) > 16384:
            fail()
        try:
            config = validate(json.loads(raw.decode("utf-8")))
        except (ValueError, UnicodeError):
            fail()
        base, _ = paths()
        try:
            base.mkdir(parents=True, exist_ok=True, mode=0o700)
            fd, temporary = tempfile.mkstemp(prefix=".checks-", dir=base)
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                json.dump(config, handle, ensure_ascii=False, indent=2)
                handle.write("\n")
            os.chmod(temporary, 0o600)
            os.replace(temporary, base / "checks.json")
        except OSError:
            fail()
    elif action == "tools-get" and len(args) == 5:
        base, _ = paths()
        keep, policy = base / "keep-in-workspace.txt", base / "webrtc-policy"
        if base.is_symlink() or keep.is_symlink() or policy.is_symlink():
            fail()
        try:
            text = keep.read_text(encoding="utf-8") if keep.exists() else ""
            mode = policy.read_text(encoding="utf-8").strip() if policy.exists() else "proxy"
            if len(text.encode("utf-8")) > 16384 or mode not in ("proxy", "reject"):
                fail()
            print(json.dumps(dict(keepPaths=text, policy=mode, country=args[1],
                                  timezone=args[2], locale=args[3], client=args[4]), ensure_ascii=False))
        except (OSError, UnicodeError):
            fail()
    elif action == "keep-set" and len(args) == 2:
        base, _ = paths()
        destination = base / "keep-in-workspace.txt"
        try:
            text = json.loads(args[1])
            if (not isinstance(text, str) or len(text.encode("utf-8")) > 16384
                    or "\x00" in text or base.is_symlink() or destination.is_symlink()):
                fail()
            data = Path.home() / "Library/Application Support/Claude"
            for line in text.splitlines():
                if not line or line.lstrip().startswith("#"):
                    continue
                if line.startswith("/") or ".." in line or not Path(line).parts:
                    fail()
                current = data
                if current.is_symlink():
                    fail()
                for part in Path(line).parts:
                    current = current / part
                    if current.is_symlink():
                        fail()
            base.mkdir(parents=True, exist_ok=True, mode=0o700)
            fd, temporary = tempfile.mkstemp(prefix=".keep-", dir=base)
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as handle:
                    handle.write(text.rstrip("\r\n") + "\n" if text else "")
                os.chmod(temporary, 0o600)
                os.replace(temporary, destination)
            finally:
                if os.path.exists(temporary):
                    os.unlink(temporary)
        except (OSError, ValueError, UnicodeError):
            fail()
        print("OK:跨账号保留列表已保存，下次切换时生效")
    elif action == "log":
        write_log(args[1:])
    elif action == "export-diagnostics":
        export_diagnostics(args[1:])
    else:
        fail()


if __name__ == "__main__":
    main(sys.argv[1:])
PY_SUPPORT
fi

# 随现有单脚本更新分发;在任何账号状态读写、审计/修复/启动之前分派。
if [ "${1:-}" = "diagnose-proxy" ]; then
    shift
    exec "${CLAUDE_SWITCHER_PYTHON:-python3}" - "$@" <<'PY_PROXY_DIAGNOSE'
"""Read-only transport diagnostics for an explicitly selected HTTP/SOCKS proxy."""
import argparse
import concurrent.futures
import ipaddress
import json
import math
import os
import subprocess
from urllib.parse import urlsplit


TARGETS = (
    ("anthropic_api", "https://api.anthropic.com/v1/models"),
    ("claude_web", "https://claude.ai/"),
)


def select_proxy(args, environ):
    if args.proxy is not None:
        value, source = args.proxy, "argument"
    elif args.config is not None:
        with open(args.config, encoding="utf-8") as handle:
            config = json.load(handle)
        if not isinstance(config, dict):
            raise ValueError("invalid config")
        value, source = config.get("proxy_url"), "config"
    else:
        value, source = environ.get("CLAUDE_SWITCHER_PROXY_URL"), "environment"
    if not isinstance(value, str) or not value.strip():
        raise ValueError("proxy required")
    value = value.strip()
    if any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in value):
        raise ValueError("invalid proxy")
    parsed = urlsplit(value)
    if (parsed.scheme not in ("http", "https", "socks5", "socks5h")
            or not parsed.hostname or parsed.port is None
            or not 0 < parsed.port < 65536
            or parsed.path not in ("", "/") or parsed.query or parsed.fragment):
        raise ValueError("invalid proxy")
    try:
        loopback = ipaddress.ip_address(parsed.hostname).is_loopback
    except ValueError:
        loopback = parsed.hostname.lower() == "localhost"
    # Do not include proxy addresses, credentials, or private config paths in reports.
    public = {"scheme": parsed.scheme, "port": parsed.port,
              "host_scope": "loopback" if loopback else "remote",
              "authentication_configured": parsed.username is not None,
              "source": source}
    return value, public


def probe(name, url, proxy, environ):
    # -q ignores curlrc. Pass proxy credentials over stdin, never in argv/reports.
    quoted = proxy.replace("\\", "\\\\").replace('"', '\\"')
    config = 'proxy = "' + quoted + '"\n'
    args = ["curl", "-q", "--config", "-", "-sS", "-o", os.devnull,
            "--proto", "=https", "--noproxy", "", "--connect-timeout", "6",
            "--max-time", "12", "-w",
            "%{http_code}\t%{http_connect}\t%{ssl_verify_result}\t%{time_appconnect}\t%{time_total}",
            url]
    keep = {"PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE",
            "SSL_CERT_FILE", "SSL_CERT_DIR", "CURL_CA_BUNDLE", "SYSTEMROOT"}
    clean_env = {k: v for k, v in environ.items() if k in keep}
    result = {"name": name, "url": url, "transport_reached": False,
              "access": "unknown"}
    try:
        process = subprocess.run(args, input=config, env=clean_env, capture_output=True,
                                 text=True, timeout=15)
        fields = process.stdout.strip().split()
        status, connect, verify = map(int, fields[:3])
        tls, elapsed = map(float, fields[3:5])
        if (not 0 <= status <= 599 or not 0 <= connect <= 599 or verify < 0
                or not math.isfinite(tls) or not math.isfinite(elapsed)
                or tls < 0 or elapsed < 0):
            raise ValueError("invalid probe metrics")
        reached = process.returncode == 0 and status > 0 and verify == 0 and tls > 0
        access = ("unauthenticated" if status == 401 else
                  "access_restricted" if status in (403, 407) else
                  "server_error" if status >= 500 else "http_response")
        result.update(curl_exit=process.returncode, http_status=status,
                      proxy_connect_status=connect, tls_verified=reached,
                      elapsed_seconds=elapsed, transport_reached=reached,
                      access=access if reached else "unknown")
    except subprocess.TimeoutExpired:
        result["error"] = "probe_timeout"
    except OSError:
        result["error"] = "curl_unavailable"
    except (ValueError, IndexError):
        result["error"] = "invalid_probe_output"
    return result


class DiagnosticParser(argparse.ArgumentParser):
    def error(self, message):
        # argparse's default error can echo private URLs or paths from argv.
        raise ValueError("invalid arguments")


def main(argv=None, environ=None):
    parser = DiagnosticParser(description=__doc__)
    choice = parser.add_mutually_exclusive_group()
    choice.add_argument("--proxy", help="explicit proxy URL including a port")
    choice.add_argument("--config", help="private JSON file containing proxy_url")
    environ = os.environ if environ is None else environ
    report = {"schema_version": 1, "mode": "proxy_diagnostics",
              "scope": "unauthenticated_transport_only",
              "account_status": "not_evaluated", "leak_protection": "not_evaluated",
              "launch_allowed": None, "application_started": False,
              "system_modified": False}
    try:
        args = parser.parse_args(argv)
        proxy, public = select_proxy(args, environ)
    except (OSError, ValueError, TypeError):
        report.update(state="configuration_error", error="invalid_or_missing_proxy",
                      hint="Use --proxy, --config, or CLAUDE_SWITCHER_PROXY_URL; an explicit port is required.")
        print(json.dumps(report, ensure_ascii=False))
        return 2
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        futures = [pool.submit(probe, name, url, proxy, environ) for name, url in TARGETS]
        checks = [f.result() for f in futures]
    reached = all(check["transport_reached"] for check in checks)
    report.update(proxy=public, checks=checks,
                  state="transport_reached" if reached else "transport_failed")
    print(json.dumps(report, ensure_ascii=False))
    return 0 if reached else 1


if __name__ == "__main__":
    raise SystemExit(main())
PY_PROXY_DIAGNOSE
fi

if [ "${1:-}" = "flclash-repair" ]; then
    shift
    exec "${CLAUDE_SWITCHER_PYTHON:-python3}" - "$@" <<'PY_FLCLASH_REPAIR'
import datetime
import json
import os
import re
import secrets
import shutil
import sqlite3
import sys
from pathlib import Path


DOMAINS = (
    "claude.ai", "claude.com", "anthropic.com", "claudeusercontent.com",
    "challenges.cloudflare.com", "datadoghq.com", "segment.io", "stripe.com",
    "stripe.network", "stripecdn.com", "intercom.io", "intercomcdn.com",
    "intercomassets.com",
)
PORTS = (3478, 5349, 19302)
REQUIRED_RULE_COLUMNS = {
    "id", "profile_id", "rule_action", "content", "rule_target",
    "rule_provider", "sub_rule", "no_resolve", "src", "order",
}


def fail(message):
    print(f"FAIL:{message}", file=sys.stderr)
    raise SystemExit(1)


def clean_scalar(value):
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in ('"', "'"):
        value = value[1:-1]
    if not value or re.search(r"[,\r\n\x00-\x1f]", value):
        fail("代理组名无效")
    return value


def select_group(config, configured):
    groups = []
    in_groups = False
    current = None
    for line in config.splitlines():
        if re.match(r"^proxy-groups:\s*(?:#.*)?$", line):
            in_groups = True
            continue
        if in_groups and re.match(r"^[A-Za-z_]", line):
            break
        if not in_groups:
            continue
        name = re.match(r"^\s*-\s*name:\s*(.+?)\s*$", line)
        if name:
            current = clean_scalar(name.group(1))
            continue
        if re.match(r"^\s*type:\s*select\s*$", line) and current:
            groups.append(current)
            current = None
    if configured in groups:
        return configured
    return groups[0] if groups else "GLOBAL"


def current_profile(home):
    import subprocess

    path = home / "shared_preferences.json"
    try:
        if path.is_file():
            values = json.loads(path.read_text(encoding="utf-8"))
            profile_id = values.get("flutter.currentProfileId")
        elif home.resolve() == (Path.home() / "Library/Application Support/com.follow.clash").resolve():
            # macOS Flutter preferences use CFPreferences, not shared_preferences.json.
            result = subprocess.run(
                ["/usr/bin/defaults", "read", "com.follow.clash", "flutter.config"],
                capture_output=True, text=True, timeout=5, check=True,
            )
            profile_id = json.loads(result.stdout).get("currentProfileId")
        else:
            fail("无法读取当前 Profile，已保留原配置")
        if type(profile_id) is not int or profile_id <= 0:
            fail("无法识别当前 Profile，已保留原配置")
        return profile_id
    except (OSError, ValueError, TypeError, AttributeError, subprocess.SubprocessError):
        fail("无法读取当前 Profile，已保留原配置")


def repair(home, configured):
    policy = (os.environ.get("WEBRTC_POLICY") or "proxy").strip().lower()
    if policy not in {"proxy", "reject"}:
        fail("WEBRTC_POLICY 只能是 proxy 或 reject")
    check_only = os.environ.get("FLCLASH_CHECK_ONLY") == "1"
    if not home.is_dir():
        fail("FlClash 配置目录不存在")
    database = home / "database.sqlite"
    config_path = home / "config.yaml"
    if not database.is_file() or not config_path.is_file():
        fail("缺少 FlClash 数据库或运行配置")
    profile_id = current_profile(home)
    config = config_path.read_text(encoding="utf-8")
    if not re.search(r"enhanced-mode:\s*[\"\']?fake-ip\b|fake-ip:\s*true\b", config, re.I):
        fail("请先在 FlClash 中启用 fake-IP，再执行修复")
    target = select_group(config, configured)
    port_target = "REJECT" if policy == "reject" else target
    stale_port_target = target if policy == "reject" else "REJECT"
    backup = None
    try:
        with sqlite3.connect(database, timeout=5) as db:
            db.execute("PRAGMA busy_timeout=5000")
            version = db.execute("PRAGMA user_version").fetchone()[0]
            if version < 17 or version > 21:
                fail("FlClash 数据库版本不受支持，已保留原配置")
            columns = {row[1] for row in db.execute("PRAGMA table_info(rules)")}
            if not REQUIRED_RULE_COLUMNS.issubset(columns):
                fail("FlClash 规则表结构不受支持，已保留原配置")
            if not db.execute("SELECT 1 FROM profiles WHERE id=?", (profile_id,)).fetchone():
                fail("当前 Profile 不在数据库中，已保留原配置")
            if check_only:
                print("OK:precheck")
                return
            stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
            backup = home / f".claude-switcher-backup-{stamp}-{secrets.token_hex(4)}.sqlite"
            db.execute("VACUUM INTO ?", (str(backup),))
        with sqlite3.connect(database, timeout=5) as db:
            db.execute("PRAGMA busy_timeout=5000")
            db.execute("BEGIN IMMEDIATE")
            try:
                desired_rules = (
                    [("DOMAIN_SUFFIX", value, target) for value in DOMAINS]
                    + [("DST_PORT", str(value), port_target) for value in PORTS]
                )
                for value in PORTS:
                    if stale_port_target != port_target:
                        db.execute(
                            "DELETE FROM rules WHERE profile_id=? AND rule_action='DST_PORT' AND content=? AND rule_target=?",
                            (profile_id, str(value), stale_port_target),
                        )
                for action, content, rule_target in desired_rules:
                    exists = db.execute(
                        "SELECT 1 FROM rules WHERE profile_id=? AND rule_action=? AND content=? AND rule_target=?",
                        (profile_id, action, content, rule_target),
                    ).fetchone()
                    if exists:
                        continue
                    while True:
                        rule_id = secrets.randbits(62)
                        if not db.execute("SELECT 1 FROM rules WHERE id=?", (rule_id,)).fetchone():
                            break
                    db.execute(
                        'INSERT INTO rules (id, profile_id, rule_action, content, rule_target, rule_provider, sub_rule, no_resolve, src, "order") '
                        "VALUES (?, ?, ?, ?, ?, NULL, NULL, 0, 0, NULL)",
                        (rule_id, profile_id, action, content, rule_target),
                    )
                db.commit()
            except Exception:
                db.rollback()
                raise
        print(f"BACKUP={backup}")
    except SystemExit:
        raise
    except Exception as error:
        if backup and backup.exists():
            shutil.copyfile(backup, database)
        fail(f"写入 FlClash 规则失败:{type(error).__name__}")


def rollback(home, backup_name):
    backup = Path(backup_name).resolve()
    if backup.parent != home.resolve() or not backup.name.startswith(".claude-switcher-backup-") or backup.suffix != ".sqlite" or not backup.is_file():
        fail("回滚备份无效")
    database = home / "database.sqlite"
    try:
        for suffix in ("-wal", "-shm"):
            (home / f"database.sqlite{suffix}").unlink(missing_ok=True)
        shutil.copyfile(backup, database)
        print("OK:已回滚 FlClash 配置")
    except OSError as error:
        fail(f"回滚失败:{type(error).__name__}")


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "check":
        os.environ["FLCLASH_CHECK_ONLY"] = "1"
        repair(Path(sys.argv[2]), sys.argv[3])
        return
    if len(sys.argv) == 4 and sys.argv[1] == "repair":
        repair(Path(sys.argv[2]), sys.argv[3])
        return
    if len(sys.argv) == 4 and sys.argv[1] == "rollback":
        rollback(Path(sys.argv[2]), sys.argv[3])
        return
    fail("用法: flclash-repair check|repair <配置目录> <代理组> | rollback <配置目录> <备份>")


if __name__ == "__main__":
    main()
PY_FLCLASH_REPAIR
fi

if [ "${1:-}" = "clash-rules" ]; then
    shift
    exec "${CLAUDE_SWITCHER_PYTHON:-python3}" - "$@" <<'PY_CLASH_RULES'
"""Install and verify the Clash Verge global script without trusting Merge.yaml text."""
import http.client
import ipaddress
import json
import os
import re
import shutil
import socket
import sys
import tempfile
import time
from pathlib import Path
from urllib.parse import urlsplit


DOMAINS = (
    "claude.ai", "claude.com", "anthropic.com", "claudeusercontent.com",
    "challenges.cloudflare.com", "datadoghq.com", "segment.io", "stripe.com",
    "stripe.network", "stripecdn.com", "intercom.io", "intercomcdn.com",
    "intercomassets.com",
)
PORTS = (3478, 5349, 19302)
SCRIPT_BEGIN = "// >>> claude-switcher managed rules >>>"
SCRIPT_END = "// <<< claude-switcher managed rules <<<"
MERGE_BEGIN = "# >>> claude-switcher pinned rules >>>"
MERGE_END = "# <<< claude-switcher pinned rules <<<"


def fail(message):
    print("FAIL:" + message, file=sys.stderr)
    raise SystemExit(1)


def read_yaml_scalar(path, key):
    if not path.exists():
        return ""
    match = re.search(r"^" + re.escape(key) + r":[ \t]*(.*)$", read_text(path), re.M)
    if not match:
        return ""
    value = match.group(1).strip()
    if value.startswith('"'):
        return json.JSONDecoder().raw_decode(value)[0]
    if value.startswith("'"):
        match = re.fullmatch(r"'((?:[^']|'')*)'\s*(?:#.*)?", value)
        if not match:
            fail("无法读取 Clash 控制接口配置")
        return match.group(1).replace("''", "'")
    value = re.split(r"\s+#", value, maxsplit=1)[0].strip()
    if value in {"", "null", "~"}:
        return ""
    if value.startswith(("|", ">", "*", "&", "[", "{")):
        fail("Clash 控制接口需要普通标量配置")
    return value


def read_text(path):
    return path.read_bytes().decode("utf-8-sig")


def controller_config(clash_dir):
    for name in ("clash-verge.yaml", "verge.yaml"):
        path = clash_dir / name
        unix_path = read_yaml_scalar(path, "external-controller-unix")
        secret = read_yaml_scalar(path, "secret")
        if "\r" in secret or "\n" in secret:
            fail("Clash 控制接口密钥格式无效")
        if unix_path and hasattr(socket, "AF_UNIX"):
            if not os.path.isabs(unix_path):
                fail("Clash Unix socket 路径必须为绝对路径")
            # 生成的配置可能记着已失效的临时 socket(Clash Verge 重启后路径会变);
            # 依次探测配置路径与服务实际使用的用户级 socket,跳过已失效的残留文件
            candidates = [unix_path]
            if hasattr(os, "getuid"):
                candidates.append(
                    "/var/run/clash-verge-service/users/%d/verge-mihomo.sock" % os.getuid())
            for candidate in candidates:
                if not os.path.isabs(candidate) or not Path(candidate).exists():
                    continue
                probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                try:
                    probe.settimeout(0.2)
                    probe.connect(candidate)
                except OSError:
                    continue
                finally:
                    probe.close()
                return ("unix", candidate, None), secret
        endpoint = read_yaml_scalar(path, "external-controller")
        if endpoint:
            if not endpoint.startswith(("http://", "https://")):
                endpoint = "http://" + endpoint
            parsed = urlsplit(endpoint)
            host = parsed.hostname
            if host in {"0.0.0.0", "::"}:
                host = "127.0.0.1" if host == "0.0.0.0" else "::1"
            if host != "localhost":
                try:
                    local = ipaddress.ip_address(host).is_loopback
                except ValueError:
                    local = False
                if not local:
                    fail("只允许验证本机 Clash 控制接口")
            if (parsed.scheme not in {"http", "https"} or not parsed.port
                    or parsed.username or parsed.password or parsed.path not in {"", "/"}
                    or parsed.query or parsed.fragment):
                fail("Clash 控制接口地址格式无效")
            return (parsed.scheme, host, parsed.port), secret
    fail("未找到本机 Clash 控制接口，无法验证内核规则")


def api_get(endpoint, secret, path):
    headers = {"Accept": "application/json"}
    if secret:
        headers["Authorization"] = "Bearer " + secret
    scheme, host, port = endpoint
    connection = None
    try:
        if scheme == "unix":
            connection = http.client.HTTPConnection("localhost", timeout=2)
            connection.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            connection.sock.settimeout(2)
            connection.sock.connect(host)
        else:
            cls = http.client.HTTPSConnection if scheme == "https" else http.client.HTTPConnection
            connection = cls(host, port, timeout=2)
        # http.client connects directly; inherited proxy variables are never used.
        connection.request("GET", path, headers=headers)
        response = connection.getresponse()
        if response.status != 200:
            fail("Clash 内核接口未返回成功状态")
        data = response.read(2 * 1024 * 1024 + 1)
        if len(data) > 2 * 1024 * 1024:
            fail("Clash 内核接口响应过大")
        value = json.loads(data.decode("utf-8"))
        if not isinstance(value, dict):
            fail("Clash 内核接口返回格式异常")
        return value
    except (http.client.HTTPException, OSError, ValueError) as exc:
        fail("Clash 内核接口不可用(" + exc.__class__.__name__ + ")")
    finally:
        if connection:
            connection.close()


def selected_proxy(proxies, name, seen=None):
    seen = set() if seen is None else seen
    if name in seen:
        fail("代理组存在循环引用")
    seen.add(name)
    item = proxies.get(name)
    if not isinstance(item, dict):
        fail("代理组不存在:" + name)
    if "all" in item or "now" in item:
        current = item.get("now")
        if not current or current == name:
            fail("代理组没有可用的当前节点:" + name)
        return selected_proxy(proxies, current, seen)
    return item


def validate_group(state, group, policy):
    proxies = state.get("proxies", {}).get("proxies", {})
    if not isinstance(proxies, dict) or group in {"DIRECT", "REJECT", "GLOBAL", "PASS"}:
        fail("请选择实际的代理组")
    if not isinstance(proxies.get(group), dict) or "all" not in proxies[group]:
        fail("配置的代理组不存在")
    selected = selected_proxy(proxies, group)
    selected_type = str(selected.get("type", "")).lower()
    if selected_type in {"direct", "reject", "block"}:
        fail("代理组当前节点为直连或拒绝，请选择代理节点")
    if policy == "proxy" and selected.get("udp") is not True:
        fail("当前节点未确认支持 UDP，请更换节点或选择 reject 策略")


def norm(value):
    return re.sub(r"[\s()_-]+", "", str(value).upper()).replace("&&", ",")


def expected_rules():
    rules = [("port", p) for p in PORTS]
    rules.extend(("domain", d) for d in DOMAINS)
    return rules


def verify_runtime(clash_dir, group, policy, allow_global=False):
    base, secret = controller_config(clash_dir)
    mode = str(api_get(base, secret, "/configs").get("mode", "")).lower()
    if allow_global and mode == "global":
        proxies = api_get(base, secret, "/proxies").get("proxies", {})
        selected = selected_proxy(proxies, "GLOBAL")
        if str(selected.get("type", "")).lower() in {"", "direct", "pass", "reject", "rejectdrop", "block"}:
            fail("全局模式：GLOBAL 未选择代理节点")
        return "全局模式：流量走全局代理（不使用置顶规则）"
    if mode != "rule":
        fail("直连模式：置顶规则不生效" if mode == "direct" else "Clash 当前不是 rule 模式")
    state = {"rules": api_get(base, secret, "/rules"), "proxies": api_get(base, secret, "/proxies")}
    validate_group(state, group, policy)
    rules = state["rules"].get("rules")
    if not isinstance(rules, list):
        fail("Clash /rules 返回格式异常")
    expected = expected_rules()
    if len(rules) < len(expected):
        fail("运行中的规则数量不足")
    for index, (kind, value) in enumerate(expected):
        if kind == "port":
            rule = rules[index]
            target = "REJECT" if policy == "reject" else group
            payload = norm(rule.get("payload", "")) if isinstance(rule, dict) else ""
            if (not isinstance(rule, dict) or str(rule.get("type", "")).upper() != "AND"
                    or payload != "NETWORK,UDP,DSTPORT," + str(value)
                    or rule.get("proxy") != target
                    or (rule.get("extra") or {}).get("disabled") is True):
                fail("运行规则未按策略置顶:UDP/" + str(value))
        else:
            rule = rules[index]
            if (not isinstance(rule, dict)
                    or str(rule.get("type", "")).upper().replace("_", "-") not in {"DOMAIN-SUFFIX", "DOMAINSUFFIX"}
                    or str(rule.get("payload", "")).strip().lower() != value
                    or rule.get("proxy") != group
                    or (rule.get("extra") or {}).get("disabled") is True):
                fail("运行规则未按策略置顶:" + value)
    return f"规则模式：{len(DOMAINS)} 个域名、{len(PORTS)} 条 UDP 规则已置顶"


def rule_strings(group, policy):
    target = "REJECT" if policy == "reject" else group
    return ([f"AND,((NETWORK,UDP),(DST-PORT,{port})),{target}" for port in PORTS] +
            [f"DOMAIN-SUFFIX,{domain},{group}" for domain in DOMAINS])


def managed_block(group, policy):
    encoded = json.dumps(rule_strings(group, policy), ensure_ascii=False)
    group_json = json.dumps(group, ensure_ascii=False)
    return f"""{SCRIPT_BEGIN}
;(function () {{
  const originalMain = main;
  const pinnedRules = {encoded};
  const group = {group_json};
  main = function (config, ...args) {{
    const result = originalMain(config, ...args);
    if (!result || typeof result !== \"object\" || Array.isArray(result)) throw new Error(\"claude-switcher: original main must return a config object\");
    if (!Array.isArray(result[\"proxy-groups\"]) || !result[\"proxy-groups\"].some((item) => item && item.name === group)) throw new Error(\"claude-switcher: configured proxy group missing\");
    if (result.rules !== undefined && !Array.isArray(result.rules)) throw new Error(\"claude-switcher: rules must be an array\");
    result.rules = pinnedRules.concat((result.rules || []).filter((rule) => !pinnedRules.includes(rule)));
    return result;
  }};
}})();
{SCRIPT_END}"""


def script_text(path, group, policy):
    old = read_text(path) if path.exists() else ""
    block = managed_block(group, policy)
    if SCRIPT_BEGIN in old:
        if old.count(SCRIPT_BEGIN) != 1 or old.count(SCRIPT_END) != 1:
            fail("Script.js 中存在未闭合的 claude-switcher 管理块")
        pattern = re.compile(re.escape(SCRIPT_BEGIN) + r".*?" + re.escape(SCRIPT_END), re.S)
        if old.index(SCRIPT_END) < old.index(SCRIPT_BEGIN):
            fail("Script.js 中的管理块顺序无效")
        return pattern.sub(lambda _: block, old, count=1)
    if SCRIPT_END in old:
        fail("Script.js 中存在孤立的 claude-switcher 管理块")
    if not old.strip():
        old = "function main(config) { return config; }\n"
    match = re.search(r"function\s+main\s*\(", old)
    if not match:
        fail("现有 Script.js 没有可组合的 main(config)，已停止以免覆盖用户脚本")
    return old + ("" if old.endswith("\n") else "\n") + block + "\n"


def migrate_merge(path):
    if not path.exists():
        return None
    old = read_text(path)
    if MERGE_BEGIN not in old:
        if MERGE_END in old:
            fail("Merge.yaml 中存在孤立的 claude-switcher 管理块")
        return old
    if old.count(MERGE_BEGIN) != 1 or old.count(MERGE_END) != 1 or old.index(MERGE_END) < old.index(MERGE_BEGIN):
        fail("Merge.yaml 中存在未闭合的 claude-switcher 管理块")
    pattern = re.compile(r"(?ms)^[ \t]*" + re.escape(MERGE_BEGIN) + r"[ \t]*\r?\n.*?^[ \t]*" + re.escape(MERGE_END) + r"[ \t]*\r?\n?")
    new = pattern.sub("", old, count=1)
    return new


def write_changes(changes):
    changes = {path: data.encode("utf-8") for path, data in changes.items()
               if not path.exists() or path.read_bytes() != data.encode("utf-8")}
    originals, staged, replaced = {}, {}, []
    try:
        for path, data in changes.items():
            path.parent.mkdir(parents=True, exist_ok=True)
            originals[path] = path.read_bytes() if path.exists() else None
            if path.exists():
                shutil.copy2(path, path.with_name(path.name + ".bak." + str(time.time_ns())))
            with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".claude-switcher-", delete=False) as handle:
                staged[path] = Path(handle.name)
                handle.write(data)
            if path.exists():
                staged[path].chmod(path.stat().st_mode & 0o777)
        for path, temp in staged.items():
            os.replace(temp, path)
            replaced.append(path)
    except OSError:
        for path in reversed(replaced):
            if originals[path] is None:
                path.unlink()
            else:
                path.write_bytes(originals[path])
        raise
    finally:
        for temp in staged.values():
            if temp.exists():
                temp.unlink()


def assess_probe(policy, expected_ip, output, exit_code):
    if exit_code != "0":
        return "fail:STUN 探测执行失败，未确认 UDP 出口"
    try:
        expected = ipaddress.IPv4Address(expected_ip)
    except ValueError:
        return "fail:未获取有效的 IPv4 出口，无法比对 STUN 结果"
    if output == "RESULT:NONE":
        if policy == "reject":
            return "ok:常见 STUN UDP 拒绝规则已验证，探测无响应"
        return "fail:STUN 无响应，无法确认 UDP 是否经过代理"
    if not output.startswith("RESULT:"):
        return "fail:STUN 探测结果格式异常"
    try:
        addresses = [ipaddress.IPv4Address(value) for value in output[7:].split(",")]
    except ValueError:
        return "fail:STUN 探测结果格式异常"
    if policy == "reject":
        return "fail:拒绝策略下仍收到 STUN 响应，请检查运行规则"
    if any(address != expected for address in addresses):
        return "fail:STUN 暴露了非代理出口地址"
    return "ok:STUN 仅返回代理出口地址"


def main():
    if len(sys.argv) < 5:
        fail("内部参数不足")
    action, clash_dir, base_dir, group = sys.argv[1:5]
    clash_dir = Path(clash_dir)
    base_dir = Path(base_dir)
    policy_path = base_dir / "webrtc-policy"
    policy = sys.argv[5] if len(sys.argv) > 5 else ""
    policy = policy or (read_text(policy_path).strip() if policy_path.exists() else "proxy")
    if policy not in {"proxy", "reject"}:
        fail("WEBRTC_POLICY 只能是 proxy 或 reject")
    if action == "policy":
        print(policy)
        return 0
    if action == "assess" and len(sys.argv) == 9:
        print(assess_probe(policy, *sys.argv[6:9]))
        return 0
    if action == "mode":
        base, secret = controller_config(clash_dir)
        print(str(api_get(base, secret, "/configs").get("mode", "")).lower())
        return 0
    if action == "status":
        print(verify_runtime(clash_dir, group, policy, allow_global=True))
        return 0
    if not group or any(char in group for char in ",\r\n"):
        fail("代理组名为空或包含规则分隔符")
    if action == "verify":
        verify_runtime(clash_dir, group, policy)
        print("OK:运行时规则已验证(" + policy + ")")
        return 0
    if action != "write":
        fail("未知内部动作")

    base, secret = controller_config(clash_dir)
    state = {"configs": api_get(base, secret, "/configs"),
             "proxies": api_get(base, secret, "/proxies")}
    if str(state["configs"].get("mode", "")).lower() != "rule":
        fail("Clash 当前不是 rule 模式")
    validate_group(state, group, policy)
    profiles = clash_dir / "profiles"
    script_path = profiles / "Script.js"
    merge_path = profiles / "Merge.yaml"
    new_script = script_text(script_path, group, policy)
    new_merge = migrate_merge(merge_path)
    changes = {script_path: new_script, policy_path: policy + "\n"}
    if new_merge is not None:
        changes[merge_path] = new_merge
    write_changes(changes)
    print("OK:全局脚本已写入(" + policy + ")")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError, TypeError, AttributeError):
        fail("规则配置处理失败，未确认修复；请检查配置格式与权限")
PY_CLASH_RULES
fi

if [ "${1:-}" = "tag-ctl" ]; then
    shift
    exec "${CLAUDE_SWITCHER_PYTHON:-python3}" - "$@" <<'PY_TAG_CTL'
"""Control TAG (Mihomo) via local unix socket."""
import http.client
import json
import os
import socket
import sys
from pathlib import Path


def get_socket_path():
    env_path = os.environ.get("TAG_SOCKET_PATH")
    if env_path:
        return env_path
    candidates = []
    if hasattr(os, "getuid"):
        uid = os.getuid()
        candidates.append(f"/var/run/tag-service/users/{uid}/tag-mihomo.sock")
        candidates.append(f"/private/var/run/tag-service/users/{uid}/tag-mihomo.sock")
    run_dir = Path("/var/run/tag-service/users")
    if run_dir.exists():
        try:
            for sub in run_dir.iterdir():
                sock = sub / "tag-mihomo.sock"
                candidates.append(str(sock))
        except OSError:
            pass
    for c in candidates:
        if os.path.exists(c):
            probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            probe.settimeout(0.5)
            try:
                probe.connect(c)
                probe.close()
                return c
            except OSError:
                probe.close()
                continue
    return None


def request(method, path, body=None):
    sock_path = get_socket_path()
    if not sock_path:
        raise RuntimeError("未找到可用的 TAG 控制 Socket")
    conn = http.client.HTTPConnection("localhost", timeout=2)
    conn.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    conn.sock.settimeout(2)
    conn.sock.connect(sock_path)
    headers = {"Accept": "application/json"}
    if body:
        headers["Content-Type"] = "application/json"
    conn.request(method, path, body=body, headers=headers)
    resp = conn.getresponse()
    data = resp.read()
    if resp.status not in (200, 204):
        raise RuntimeError(f"TAG 接口返回异常状态码 {resp.status}")
    if data:
        try:
            return json.loads(data.decode("utf-8"))
        except Exception:
            return {}
    return {}


def main():
    if len(sys.argv) < 2:
        sys.exit(1)
    action = sys.argv[1]
    if action == "socket":
        s = get_socket_path()
        if s:
            print(s)
            sys.exit(0)
        sys.exit(1)
    elif action == "mode":
        try:
            data = request("GET", "/configs")
            mode = str(data.get("mode", "")).lower()
            if mode:
                print(mode)
                sys.exit(0)
            sys.exit(1)
        except Exception:
            sys.exit(1)
    elif action == "set-global":
        try:
            payload = json.dumps({"mode": "Global"}).encode("utf-8")
            request("PATCH", "/configs", body=payload)
            print("OK")
            sys.exit(0)
        except Exception as e:
            print(f"FAIL:{e}", file=sys.stderr)
            sys.exit(1)
    else:
        sys.exit(1)


if __name__ == "__main__":
    main()
PY_TAG_CTL
fi

if [ "${1:-}" = "clash-party-ctl" ]; then
    shift
    exec "${CLAUDE_SWITCHER_PYTHON:-python3}" - "$@" <<'PY_CLASH_PARTY'
"""Inspect Clash Party (Mihomo Party) runtime controller and manage optional controller override."""
import http.client
import ipaddress
import json
import os
import re
import socket
import stat
import sys
import tempfile
from pathlib import Path
from urllib.parse import urlsplit


DOMAINS = (
    "claude.ai", "claude.com", "anthropic.com", "claudeusercontent.com",
    "challenges.cloudflare.com", "datadoghq.com", "segment.io", "stripe.com",
    "stripe.network", "stripecdn.com", "intercom.io", "intercomcdn.com",
    "intercomassets.com",
)


def fail(message):
    print("FAIL:" + message, file=sys.stderr)
    raise SystemExit(1)


def read_text(path):
    return path.read_bytes().decode("utf-8-sig", errors="replace")


def read_yaml_scalar(path, key):
    if not path.is_file():
        return ""
    match = re.search(r"^[ \t]*" + re.escape(key) + r":[ \t]*(.*)$", read_text(path), re.M)
    if not match:
        return ""
    value = match.group(1).strip()
    if value.startswith('"'):
        try:
            return str(json.JSONDecoder().raw_decode(value)[0])
        except ValueError:
            return ""
    if value.startswith("'"):
        m = re.fullmatch(r"'((?:[^']|'')*)'\s*(?:#.*)?", value)
        return m.group(1).replace("''", "'") if m else ""
    value = re.split(r"\s+#", value, maxsplit=1)[0].strip()
    return "" if value in {"", "null", "~"} else value


def parse_controller_spec(raw):
    text = raw.strip()
    if not text or any(ord(ch) < 32 or ord(ch) == 127 for ch in text):
        return None
    if text.startswith("unix://"):
        text = text[7:]
    if text.startswith("/"):
        if not os.path.isabs(text):
            return None
        return ("unix", text, None), text
    if re.fullmatch(r"\d{1,5}", text):
        text = "127.0.0.1:" + text
    elif text.startswith("0.0.0.0:"):
        text = "127.0.0.1:" + text[8:]
    elif text.startswith("[::]:"):
        text = "[::1]:" + text[5:]
    elif text.startswith(":"):
        text = "127.0.0.1" + text
    url = text if text.startswith(("http://", "https://")) else ("http://" + text)
    try:
        parsed = urlsplit(url)
    except ValueError:
        return None
    if (parsed.scheme not in {"http", "https"} or not parsed.hostname or not parsed.port
            or not (1 <= parsed.port <= 65535) or parsed.username or parsed.password
            or parsed.path not in {"", "/"} or parsed.query or parsed.fragment):
        return None
    host = parsed.hostname
    if host != "localhost":
        try:
            if not ipaddress.ip_address(host).is_loopback:
                return None
        except ValueError:
            return None
    host_fmt = f"[{host}]" if ":" in host else host
    stored = f"{host_fmt}:{parsed.port}" if parsed.scheme == "http" else f"{parsed.scheme}://{host_fmt}:{parsed.port}"
    return (parsed.scheme, host, parsed.port), stored


def override_file(base_dir):
    return Path(base_dir) / "clash-party-controller.txt"


def read_override(base_dir):
    path = override_file(base_dir)
    if not path.is_file():
        return ""
    try:
        return path.read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def probe_unix_socket(candidate):
    if not hasattr(socket, "AF_UNIX") or not os.path.isabs(candidate):
        return False
    try:
        st = os.stat(candidate)
    except OSError:
        return False
    if not stat.S_ISSOCK(st.st_mode):
        return False
    if hasattr(os, "getuid") and st.st_uid not in {os.getuid(), 0}:
        return False
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        sock.settimeout(0.3)
        sock.connect(candidate)
        return True
    except OSError:
        return False
    finally:
        sock.close()


def read_party_secret(party_dir):
    for rel in ("mihomo.yaml", "work/config.yaml"):
        secret = read_yaml_scalar(party_dir / rel, "secret")
        if secret and "\r" not in secret and "\n" not in secret:
            return secret
    return ""


def resolve_controller(party_dir, base_dir):
    secret = read_party_secret(party_dir)
    override = read_override(base_dir)
    if override and override != "auto":
        parsed = parse_controller_spec(override)
        if not parsed:
            return None, secret, "指定控制接口格式无效"
        endpoint, _ = parsed
        if endpoint[0] == "unix" and not probe_unix_socket(endpoint[1]):
            return None, secret, "指定 Unix socket 不可连接"
        return endpoint, secret, "override"

    sock_dir = Path(os.environ.get("CLAUDE_SWITCHER_PARTY_SOCK_DIR", "/tmp"))
    uid = os.getuid() if hasattr(os, "getuid") else None
    patterns = ([f"mihomo-party-{uid}-*.sock"] if uid is not None else []) + ["mihomo-party-*.sock"]
    seen = set()
    candidates = []
    for pat in patterns:
        for item in sock_dir.glob(pat):
            full = str(item)
            if full in seen:
                continue
            seen.add(full)
            try:
                mtime = item.stat().st_mtime
            except OSError:
                continue
            candidates.append((mtime, full))
    for _, candidate in sorted(candidates, reverse=True):
        if probe_unix_socket(candidate):
            return ("unix", candidate, None), secret, "ipc-socket"

    for rel in ("mihomo.yaml", "work/config.yaml"):
        cfg = party_dir / rel
        unix_cfg = read_yaml_scalar(cfg, "external-controller-unix")
        if unix_cfg and probe_unix_socket(unix_cfg):
            return ("unix", unix_cfg, None), secret, rel
        tcp_cfg = read_yaml_scalar(cfg, "external-controller")
        if tcp_cfg:
            parsed = parse_controller_spec(tcp_cfg)
            if parsed:
                return parsed[0], secret, rel

    return None, secret, "未发现可用控制接口"


def api_get(endpoint, secret, path):
    headers = {"Accept": "application/json"}
    if secret:
        headers["Authorization"] = "Bearer " + secret
    scheme, host, port = endpoint
    conn = None
    try:
        if scheme == "unix":
            conn = http.client.HTTPConnection("localhost", timeout=2)
            conn.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            conn.sock.settimeout(2)
            conn.sock.connect(host)
        else:
            cls = http.client.HTTPSConnection if scheme == "https" else http.client.HTTPConnection
            conn = cls(host, port, timeout=2)
        conn.request("GET", path, headers=headers)
        resp = conn.getresponse()
        if resp.status != 200:
            raise OSError(f"HTTP {resp.status}")
        raw = resp.read(4 * 1024 * 1024 + 1)
        if len(raw) > 4 * 1024 * 1024:
            raise ValueError("response too large")
        data = json.loads(raw.decode("utf-8"))
        if not isinstance(data, dict):
            raise ValueError("invalid payload")
        return data
    finally:
        if conn:
            conn.close()


def selected_leaf(proxies, name, seen=None):
    seen = set() if seen is None else seen
    if name in seen:
        return None
    seen.add(name)
    item = proxies.get(name)
    if not isinstance(item, dict):
        return None
    if "all" in item or "now" in item:
        nxt = item.get("now")
        if not nxt or nxt == name:
            return None
        return selected_leaf(proxies, nxt, seen)
    return item


def domain_rules_pinned(rules):
    if not isinstance(rules, list):
        return False
    remaining = set(DOMAINS)
    for item in rules:
        if not isinstance(item, dict):
            continue
        if (item.get("extra") or {}).get("disabled") is True:
            continue
        rtype = str(item.get("type", "")).upper().replace("_", "-")
        payload = str(item.get("payload", "")).strip().lower()
        target = str(item.get("proxy", "")).strip()
        if rtype in {"DOMAIN-SUFFIX", "DOMAINSUFFIX"} and payload in remaining:
            if target.upper() in {"", "DIRECT", "REJECT", "REJECT-DROP", "PASS"}:
                return False
            remaining.discard(payload)
            if not remaining:
                return True
            continue
        if rtype == "MATCH" or target.upper() == "DIRECT":
            if rtype in {"MATCH", "GEOIP", "GEOSITE", "RULE-SET"}:
                break
    return not remaining


def main(args):
    if not args:
        fail("缺少参数")
    action = args[0]
    if action == "get" and len(args) == 2:
        raw = read_override(args[1])
        if raw and raw != "auto":
            parsed = parse_controller_spec(raw)
            if parsed:
                print("controller=" + parsed[1])
                return 0
        print("controller=auto")
        return 0
    if action == "set" and len(args) == 3:
        base = Path(args[1])
        raw = args[2].strip()
        path = override_file(base)
        if not raw or raw == "auto":
            try:
                path.unlink()
            except FileNotFoundError:
                pass
            print("OK:Clash Party 控制接口改为自动发现")
            return 0
        parsed = parse_controller_spec(raw)
        if not parsed:
            fail("只接受本机端口或绝对路径 Unix socket，例如 9090、127.0.0.1:9090 或 /tmp/mihomo-party-501-1234.sock")
        _, stored = parsed
        base.mkdir(parents=True, exist_ok=True, mode=0o700)
        fd, tmp = tempfile.mkstemp(prefix=".party-ctl-", dir=base)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(stored + "\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
        print("OK:Clash Party 控制接口已设为 " + stored)
        return 0
    if action in {"mode", "rules-status"} and len(args) == 3:
        party_dir, base_dir = Path(args[1]), Path(args[2])
        endpoint, secret, source = resolve_controller(party_dir, base_dir)
        override_set = bool(read_override(base_dir) and read_override(base_dir) != "auto")
        if endpoint is None:
            if action == "mode":
                return 1
            prefix = "override-unreachable" if override_set else "unverified"
            print(f"{prefix}:{source}")
            return 0
        try:
            configs = api_get(endpoint, secret, "/configs")
            mode = str(configs.get("mode", "")).strip().lower()
            if action == "mode":
                if mode:
                    print(mode)
                    return 0
                return 1
            if mode == "global":
                proxies = api_get(endpoint, secret, "/proxies").get("proxies", {})
                leaf = selected_leaf(proxies, "GLOBAL") if isinstance(proxies, dict) else None
                ltype = str((leaf or {}).get("type", "")).lower()
                if not leaf or ltype in {"", "direct", "pass", "reject", "rejectdrop", "block"}:
                    print("fail:全局模式但 GLOBAL 未选择有效代理节点")
                else:
                    print("ok:全局模式(全部流量走代理)")
                return 0
            if mode == "direct":
                print("fail:Clash Party 当前处于直连(direct)模式")
                return 0
            if mode == "rule":
                rules = api_get(endpoint, secret, "/rules").get("rules", [])
                if domain_rules_pinned(rules):
                    print(f"ok:内核规则已验证({len(DOMAINS)} 个生态域名已置顶)")
                else:
                    print("fallback:内核未见完整置顶规则")
                return 0
            print("unverified:未知运行模式")
            return 0
        except (http.client.HTTPException, OSError, ValueError) as exc:
            if action == "mode":
                return 1
            prefix = "override-unreachable" if override_set else "unverified"
            print(f"{prefix}:控制接口不可用({exc.__class__.__name__})")
            return 0
    fail("未知的 Clash Party 控制操作")


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
PY_CLASH_PARTY
fi

# ============ 安装时可配置项(默认兜底值;实际运行优先读取 ~/.claude-switcher/config.env) ============
PROXY_MODE="clash-verge"       # 代理客户端: tag|clash-verge|clash-party|flclash|bettbox|shadowrocket|sing-box|clashx|surge|auto
PROXY_GROUP="IpEqual"          # Clash 代理组名(安装时自动探测)
COUNTRY_TARGET="US"            # 目标出口国家(安装时按出口自动识别)
TZ_TARGET="America/New_York"   # 锁定时区,应与出口IP所在城市一致
LOCALE_TARGET="en_US"          # 锁定地区格式
# ============================================================

# 发行来源与代理客户端独立；自有 main 保留上游更新和 TAG 适配。
UPDATE_REPOSITORY="anyun-hy/claude-switcher"
UPDATE_BRANCH="main"

DATA="$HOME/Library/Application Support/Claude"
BASE="$HOME/.claude-switcher"
CONFIG_ENV="$BASE/config.env"
LOG="$HOME/Library/Logs/claude-switch.log"
CLASH_DIR="$HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev"
CLASH_PARTY_DIR="$HOME/Library/Application Support/mihomo-party"
ROUTE_MISSED=""
KEEP_STAGED=0
# Maintenance is a persistent launch interlock, not a substitute for the safety audit.
# Check it before account initialization, and never stop the installed bodyguard.
NETWORK_PENDING="$BASE/network-rebuild-pending.json"
case "${1:-}" in
    switch|cli|open-safe)
        if [ -e "$NETWORK_PENDING" ] || [ -L "$NETWORK_PENDING" ] || [ -e /var/run/local.claude-switcher.network-rebuild.lock ]; then
            echo "FAIL:网络重建尚未验收，请恢复代理并在工具中检查保护环境；暂不允许启动 Claude"
            exit 1
        fi
        ;;
    fix|set-client|set-region|update|check|checkdetail)
        if [ -e "$NETWORK_PENDING" ] || [ -L "$NETWORK_PENDING" ] || [ -e /var/run/local.claude-switcher.network-rebuild.lock ]; then
            "$0" _network-rebuild busy >/dev/null 2>&1
            busy_rc=$?
            if [ "$busy_rc" -ne 1 ]; then
                echo "FAIL:网络重建正在执行或状态无效，请等待完成后再操作"
                exit 1
            fi
        fi
        ;;
    network-rebuild)
        if [ "${2:-}" != "state" ] && [ -e /var/run/claude-switcher-nic-lock/state.json ]; then
            echo '{"schema":1,"kind":"network_rebuild","success":false,"message":"物理网卡硬锁当前处于开启状态；请先关闭物理网卡硬锁，再执行 Mac 网络重建。"}'
            exit 1
        fi
        ;;
esac
case "${1:-}" in
    detect-client|guard-exit-ip|quit-desktop-helpers|get-tool-config|set-keep-paths|network-rebuild|nic-lock|get-clash-party-controller|set-clash-party-controller|get-ip-history) ;;  # 不初始化账号目录。
    *) mkdir -p "$BASE/accounts" ;;
esac

load_runtime_config() {
    local cfg="${1:-$CONFIG_ENV}" line key val
    [ -f "$cfg" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        case "$line" in
            ''|'#'*) continue ;;
            *=*)
                key="${line%%=*}"
                val="${line#*=}"
                val="${val#\"}"
                val="${val%\"}"
                case "$key" in
                    PROXY_MODE)     PROXY_MODE="$val" ;;
                    PROXY_GROUP)    PROXY_GROUP="$val" ;;
                    COUNTRY_TARGET) COUNTRY_TARGET="$val" ;;
                    TZ_TARGET)      TZ_TARGET="$val" ;;
                    LOCALE_TARGET)  LOCALE_TARGET="$val" ;;
                esac
                ;;
        esac
    done < "$cfg"
}

save_runtime_config() {
    local cfg="${1:-$CONFIG_ENV}" tmp
    mkdir -p "$(dirname "$cfg")" || return 1
    tmp="${cfg}.tmp.$$"
    {
        printf 'PROXY_MODE="%s"\n' "$PROXY_MODE"
        printf 'PROXY_GROUP="%s"\n' "$PROXY_GROUP"
        printf 'COUNTRY_TARGET="%s"\n' "$COUNTRY_TARGET"
        printf 'TZ_TARGET="%s"\n' "$TZ_TARGET"
        printf 'LOCALE_TARGET="%s"\n' "$LOCALE_TARGET"
    } > "$tmp" || { rm -f "$tmp"; return 1; }
    chmod 600 "$tmp" 2>/dev/null || true
    mv "$tmp" "$cfg"
}

load_runtime_config

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >>"$LOG"; }

CHECKS_DISABLED=""
ALLOW_OPTIONAL_FAILURES=0
load_check_config() {
    local config key value
    config=$("$0" _support config 2>/dev/null) || return 1
    while IFS='=' read -r key value; do
        case "$key" in
            disabled) CHECKS_DISABLED="$value" ;;
            allowOptionalFailures) ALLOW_OPTIONAL_FAILURES="$value" ;;
        esac
    done <<< "$config"
}
check_disabled() { case ",$CHECKS_DISABLED," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }
optional_failure() {
    [ "$ALLOW_OPTIONAL_FAILURES" = "1" ] || fails="$fails;$1"
}
optional_result() {
    local name="$1" state="$2" detail="${3:-}"
    if check_disabled "$name"; then
        echo "$name=skip:用户已禁用"
    elif [ "$state" = "fail" ] && [ "$ALLOW_OPTIONAL_FAILURES" = "1" ]; then
        echo "$name=warn:非关键失败已忽略${detail:+($detail)}"
    else
        echo "$name=$state${detail:+:$detail}"
    fi
}
log_result() {
    local started="$1" command="$2" rc="$3" summary="${4:-}"
    "$0" _support log "$command" "$rc" "$(( ($(date +%s) - started) * 1000 ))" "$summary" >/dev/null 2>&1 || true
}

# TUN 在线判定:统计 fake-ip 网段地址数量,仅 1 个时视为正常接管,>1 视为多 TUN 冲突
tun_count() {
    local c
    c=$(ifconfig 2>/dev/null | grep -c 'inet 198\.18\.') || c=0
    echo "${c:-0}"
}
tun_up() { [ "$(tun_count)" -eq 1 ]; }

# 代理客户端显示名(供检查细节输出)
proxy_name() {
    case "${1:-$PROXY_MODE}" in
        tag)          echo "TAG" ;;
        clash-verge)  echo "Clash Verge" ;;
        clash-party)  echo "Clash Party" ;;
        flclash)      echo "FlClash" ;;
        bettbox)      echo "Bettbox" ;;
        shadowrocket) echo "Shadowrocket" ;;
        sing-box)     echo "sing-box" ;;
        clashx)       echo "ClashX" ;;
        surge)        echo "Surge" ;;
        auto)         echo "代理客户端" ;;
        *)            echo "${1:-$PROXY_MODE}" ;;
    esac
}

# 可 open -a 启动的客户端 App 名(sing-box/auto 无标准 App,返回空)
proxy_app_name() {
    case "$PROXY_MODE" in
        tag)
            if [ -d "/Applications/TAGv2.app" ]; then
                echo "TAGv2"
            else
                echo "TAG"
            fi
            ;;
        clash-verge)  echo "Clash Verge" ;;
        clash-party)
            if [ -d "/Applications/Mihomo Party.app" ] && [ ! -d "/Applications/Clash Party.app" ]; then
                echo "Mihomo Party"
            else
                echo "Clash Party"
            fi ;;
        flclash)      echo "FlClash" ;;
        bettbox)      echo "Bettbox" ;;
        shadowrocket) echo "Shadowrocket" ;;
        clashx)       echo "ClashX" ;;
        surge)        echo "Surge" ;;
        *)            echo "" ;;
    esac
}

# Shadowrocket 在 Mac 上表现为 VPN 配置;launchd/非图形环境下 scutil 可能查不到该行,此时以 TUN 判定为准(避免误杀)
shadowrocket_up() {
    nc=$(scutil --nc list 2>/dev/null)
    if echo "$nc" | grep -q 'com.liguangming.Shadowrocket'; then
        echo "$nc" | grep 'com.liguangming.Shadowrocket' | grep -q '(Connected)'
    else
        tun_up
    fi
}

# Keep the process probe and classifier in sync with daemons/claude-bodyguard.sh.
# macOS ps comm can report argv[0]. Use the kernel's executable path instead.
macos_process_paths() {
    /usr/bin/python3 -I -S -B - "$@" <<'PY'
import ctypes
import sys

lib = ctypes.CDLL("/usr/lib/libproc.dylib")
lib.proc_listallpids.argtypes = (ctypes.c_void_p, ctypes.c_int)
lib.proc_listallpids.restype = ctypes.c_int
lib.proc_pidpath.argtypes = (ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32)
lib.proc_pidpath.restype = ctypes.c_int
if len(sys.argv) == 2:
    pids = (int(sys.argv[1]),)
else:
    count = lib.proc_listallpids(None, 0)
    if count <= 0:
        sys.exit(1)
    capacity = (ctypes.c_int * (count + 256))()
    count = lib.proc_listallpids(capacity, ctypes.sizeof(capacity))
    if not 0 < count < len(capacity):
        sys.exit(1)
    pids = capacity[:count]
buf = ctypes.create_string_buffer(4096)
readable = False
for pid in pids:
    if pid <= 0 or lib.proc_pidpath(pid, buf, len(buf)) <= 0:
        continue
    path = buf.value
    if path.startswith(b"/") and not any(c in path for c in (b"\t", b"\r", b"\n")):
        sys.stdout.buffer.write(str(pid).encode() + b"\t" + path + b"\n")
        readable = True
sys.exit(0 if readable else 1)
PY
}

proxy_processes() {
    local paths
    if [ "$#" -gt 0 ]; then
        paths="$1"
    else
        paths=$(macos_process_paths 2>/dev/null) || return 1
    fi
    printf '%s\n' "$paths" | awk -F '\t' '
        NF == 2 && $1 ~ /^[1-9][0-9]*$/ && $2 ~ /^\// {
            name = $2; sub(/^.*\//, "", name)
            if ($2 == "/Applications/TAG.app/Contents/Resources/bin/mihomo-universal-tag-darwin" || \
                $2 == "/Applications/TAGv2.app/Contents/MacOS/mihomotag-serv" || \
                $2 == "/Applications/TAGv2.app/Contents/MacOS/tagv2") mode = "tag"
            else if (name ~ /^verge-mihomo(-[[:alnum:]_.-]+)?$/) mode = "clash-verge"
            else if ($2 ~ /\/(Clash Party|Mihomo Party)[.]app\/Contents\/Resources\/sidecar\/mihomo([^\/]*)?$/) mode = "clash-party"
            else if (name == "FlClashCore" || name == "FlClash") mode = "flclash"
            else if (name == "BettboxCore" || name == "Bettbox") mode = "bettbox"
            else if (name == "sing-box") mode = "sing-box"
            else if (name ~ /^ClashX( Pro| Meta)?$/) mode = "clashx"
            else if (name == "Surge" || $2 ~ /\/Surge[.]app\/Contents\//) mode = "surge"
            else next
            printf "%s\t%s\n", mode, $1
        }'
}

proxy_seen() {
    [[ $'\n'$1 == *$'\n'"$2"$'\t'* ]]
}

# 代理内核在线判定:按安装时识别的客户端分派;auto 时任一命中即活
proxy_alive() {
    [ "$PROXY_MODE" != "shadowrocket" ] || { shadowrocket_up; return; }
    local processes="${1-}"
    [ "$#" -gt 0 ] || processes=$(proxy_processes) || return 1
    case "$PROXY_MODE" in
        tag|clash-verge|clash-party|flclash|bettbox|sing-box|clashx|surge) proxy_seen "$processes" "$PROXY_MODE" ;;
        auto) [ -n "$processes" ] || shadowrocket_up ;;
        *) proxy_seen "$processes" clash-verge ;;
    esac
}

# 只读探测除当前配置客户端外,系统中是否还有其他代理客户端在运行(绝不自动修改 PROXY_MODE)
detect_other_clients() {
    [ "$PROXY_MODE" = "auto" ] && return 0
    local processes="${1-}" list="" mode
    [ "$#" -gt 0 ] || processes=$(proxy_processes) || return 1
    for mode in tag clash-verge clash-party flclash bettbox sing-box clashx surge; do
        if [ "$mode" != "$PROXY_MODE" ] && proxy_seen "$processes" "$mode"; then
            list="${list:+$list/}$(proxy_name "$mode")"
        fi
    done
    printf '%s\n' "$list"
}

claude_desktop_processes() {
    # A single path classifier supplies both counts and eligible helper targets.
    printf '%s\n' "$1" | awk -F '\t' -v output="${2:-counts}" '
        NF == 2 && $1 ~ /^[1-9][0-9]*$/ && $2 ~ /^\// {
            if ($2 ~ /\/Claude[.]app\/Contents\/MacOS\/Claude$/) kind = "main"
            else if ($2 ~ /\/Claude[.]app\/Contents\//) {
                # Leave standalone CLI launchers and the app updater alone, even inside the bundle.
                name = tolower($2); sub(/^.*\//, "", name)
                if (name ~ /^(claude(-code)?([.]exe)?|node(js)?|bun|shipit)$/ || $2 ~ /\/@anthropic-ai\/claude-code\//) next
                kind = "helper"
            } else next
            if (output == "targets") printf "%s\t%s\t%s\n", kind, $1, $2
            else counts[kind]++
        }
        END { if (output == "counts") printf "claude_desktop=%d,%d\n", counts["main"], counts["helper"] }'
}

detect_client_state() {
    local alive=0 tcnt others="" paths processes probe_error=0
    if paths=$(macos_process_paths 2>/dev/null) && processes=$(proxy_processes "$paths"); then
        proxy_alive "$processes" && alive=1
        others=$(detect_other_clients "$processes")
    else
        probe_error=1
    fi
    tcnt=$(tun_count)
    echo "configured=$PROXY_MODE"
    echo "alive=$alive"
    echo "tun_count=$tcnt"
    echo "others=${others:-none}"
    if [ "$probe_error" -eq 0 ]; then
        claude_desktop_processes "$paths"
    else
        echo "process_probe=error"
    fi
}

quit_desktop_helpers() {
    local uid paths targets kind pid path owner live failed=0
    uid=$(id -u) || return 1
    case "$uid" in
        ''|0|*[!0-9]*) echo "FAIL:请以当前桌面用户结束后台进程"; return 1 ;;
    esac
    cli_lock_acquire || return 1
    if ! paths=$(macos_process_paths 2>/dev/null) || ! targets=$(claude_desktop_processes "$paths" targets); then
        echo "FAIL:无法核验 Claude 后台进程"
        return 1
    fi
    if [[ $'\n'$targets == *$'\nmain\t'* ]]; then
        echo "FAIL:Claude 主程序仍在运行，请先退出 Claude"
        return 1
    fi
    while IFS=$'\t' read -r kind pid path; do
        [ "$kind" = helper ] || continue
        owner=$(ps -p "$pid" -o uid= 2>/dev/null) || continue
        if [ "${owner//[[:space:]]/}" != "$uid" ]; then failed=1; continue; fi
        # Recheck the executable for this PID just before sending TERM.
        live=$(macos_process_paths "$pid" 2>/dev/null) || continue
        [ "$live" = "$pid"$'\t'"$path" ] || continue
        kill -TERM "$pid" 2>/dev/null || failed=1
    done <<< "$targets"
    if [ "$failed" -ne 0 ]; then
        echo "FAIL:部分 Claude 后台进程无法结束"
        return 1
    fi
}

# Clash Party 控制接口与置顶规则探测:优先 IPC socket/配置端口核验模式与规则,不可达时回退 Fake-IP 行为检测
clash_party_ctl() {
    "${BASH:-/bin/bash}" "$0" clash-party-ctl "$@"
}
clash_party_mode() {
    clash_party_ctl mode "$CLASH_PARTY_DIR" "$BASE" 2>/dev/null
}
clash_party_rules_status() {
    local status detail
    status=$(clash_party_ctl rules-status "$CLASH_PARTY_DIR" "$BASE" 2>/dev/null || true)
    case "$status" in
        ok:*|fail:*)
            echo "$status"
            return 0 ;;
        fallback:*)
            if route_ok; then
                echo "ok:行为检测通过(${status#fallback:},建议在覆写中置顶全部生态域名)"
            else
                echo "fail:未命中(${ROUTE_MISSED# }),请在 Clash Party 覆写中添加 DOMAIN-SUFFIX 置顶规则"
            fi
            return 0 ;;
        override-unreachable:*)
            detail="${status#override-unreachable:}"
            echo "fail:指定的 Clash Party 控制接口不可达(${detail})"
            return 0 ;;
        *)
            detail="${status#unverified:}"
            if route_ok; then
                echo "ok:行为检测通过(控制接口未验证${detail:+:$detail})"
            else
                echo "fail:未命中(${ROUTE_MISSED# }),请在 Clash Party 中启用 Fake-IP 并添加置顶规则"
            fi
            return 0 ;;
    esac
}

# 单文件内嵌 Python 的隔离入口;策略从 WEBRTC_POLICY 或持久化文件读取。
clash_rules() {
    local action="$1"
    shift
    "${BASH:-/bin/bash}" "$0" clash-rules "$action" "$CLASH_DIR" "$BASE" "$PROXY_GROUP" "${WEBRTC_POLICY:-}" "$@"
}

# 只接受运行中内核加载的规则，不再用配置文本或 fake-ip 代替。
merge_ok() { clash_rules verify >/dev/null 2>&1; }
stun_ok() { merge_ok; }
# 当前 Clash 模式(rule/global/direct);读取失败返回空
clash_mode() { clash_rules mode 2>/dev/null; }

# TAG (Mihomo) 控制接口与模式
tag_ctl() {
    "${BASH:-/bin/bash}" "$0" tag-ctl "$@" 2>/dev/null
}
tag_mode() { tag_ctl mode; }
tag_set_global() { "${BASH:-/bin/bash}" "$0" tag-ctl set-global >/dev/null 2>&1; }

# FlClash 只读运行模式探测(global/rule/direct):优先 FlClash 自身控制接口,其次其 config.yaml 与 macOS plist/CFPreferences,绝不读取 Clash Verge 配置
flclash_mode() {
    local fc_dir="$HOME/Library/Application Support/com.follow.clash"
    local fc_plist="$HOME/Library/Preferences/com.follow.clash.plist"
    "${CLAUDE_SWITCHER_PYTHON:-python3}" - "$fc_dir" "$fc_plist" <<'PY_FLCLASH_MODE' 2>/dev/null
import http.client
import ipaddress
import json
import plistlib
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import urlsplit

fc_dir = Path(sys.argv[1])
fc_plist = Path(sys.argv[2])
cfg_path = fc_dir / "config.yaml"
text = ""
if cfg_path.is_file():
    try:
        text = cfg_path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        text = ""


def yaml_scalar(key):
    m = re.search(r"^[ \t]*" + re.escape(key) + r":[ \t]*(.*)$", text, re.M)
    if not m:
        return ""
    v = re.split(r"\s+#", m.group(1).strip(), maxsplit=1)[0].strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
        v = v[1:-1]
    return "" if v in {"", "null", "~"} else v


def extract_mode_from_obj(obj):
    if isinstance(obj, str):
        try:
            obj = json.loads(obj)
        except ValueError:
            return ""
    if isinstance(obj, dict):
        patch = obj.get("patchClashConfig")
        if isinstance(patch, str):
            try:
                patch = json.loads(patch)
            except ValueError:
                patch = None
        candidates = []
        if isinstance(patch, dict):
            candidates.append(patch.get("mode"))
        candidates.append(obj.get("mode"))
        for c in candidates:
            m = str(c or "").strip().lower()
            if m in {"global", "rule", "direct"}:
                return m
    return ""


ctrl = yaml_scalar("external-controller")
secret = yaml_scalar("secret")
if ctrl:
    raw = ctrl
    if raw.startswith("0.0.0.0:"):
        raw = "127.0.0.1:" + raw[8:]
    elif raw.startswith("[::]:"):
        raw = "[::1]:" + raw[5:]
    elif raw.startswith(":"):
        raw = "127.0.0.1" + raw
    url = raw if raw.startswith(("http://", "https://")) else ("http://" + raw)
    try:
        p = urlsplit(url)
        host = p.hostname or ""
        is_local = host == "localhost" or ipaddress.ip_address(host).is_loopback
        if is_local and p.port and 1 <= p.port <= 65535:
            cls = http.client.HTTPSConnection if p.scheme == "https" else http.client.HTTPConnection
            conn = cls(host, p.port, timeout=1.2)
            try:
                headers = {"Accept": "application/json"}
                if secret and "\r" not in secret and "\n" not in secret:
                    headers["Authorization"] = "Bearer " + secret
                conn.request("GET", "/configs", headers=headers)
                resp = conn.getresponse()
                if resp.status == 200:
                    data = json.loads(resp.read(262144).decode("utf-8"))
                    m = str(data.get("mode", "")).strip().lower()
                    if m in {"global", "rule", "direct"}:
                        print(m)
                        raise SystemExit(0)
            finally:
                conn.close()
    except (OSError, ValueError, http.client.HTTPException):
        pass

# Check user preferences (plist on macOS or shared_preferences.json) BEFORE static config.yaml fallback,
# because UI mode toggles update patchClashConfig in preferences immediately.
if fc_plist.is_file():
    try:
        pl = plistlib.loads(fc_plist.read_bytes())
        if isinstance(pl, dict):
            m = extract_mode_from_obj(pl.get("flutter.config"))
            if m:
                print(m)
                raise SystemExit(0)
    except Exception:
        pass

if text:
    m = re.search(r"^mode:[ \t]*['\"]?(global|rule|direct)\b", text, re.I | re.M)
    if m:
        print(m.group(1).lower())
        raise SystemExit(0)

sp = fc_dir / "shared_preferences.json"
if sp.is_file():
    try:
        vals = json.loads(sp.read_text(encoding="utf-8"))
        m = extract_mode_from_obj(vals.get("flutter.config"))
        if m:
            print(m)
            raise SystemExit(0)
    except (OSError, ValueError, TypeError):
        pass
else:
    try:
        res = subprocess.run(
            ["defaults", "read", "com.follow.clash", "flutter.config"],
            capture_output=True, text=True, timeout=2, check=True,
        )
        m = extract_mode_from_obj(res.stdout.strip())
        if m:
            print(m)
            raise SystemExit(0)
    except (OSError, ValueError, TypeError, subprocess.SubprocessError):
        pass

raise SystemExit(1)
PY_FLCLASH_MODE
}

# 置顶规则行为检测:三个生态域名全部解析到 fake-ip 段(198.18.x.x)即视为已置顶;未命中域名记入 ROUTE_MISSED
route_ok() {
    ROUTE_MISSED=""
    local d a
    for d in claude.ai api.anthropic.com claudeusercontent.com; do
        a=$(dig +short +time=3 +tries=1 "$d" 2>/dev/null | head -1)
        case "$a" in
            198.18.*) ;;
            *) ROUTE_MISSED="$ROUTE_MISSED $d" ;;
        esac
    done
    [ -z "$ROUTE_MISSED" ]
}

# 国家代码 → 默认 IANA 时区(cloudflare trace 等来源不带时区时使用)
default_tz_for() {
    case "$1" in
        US) echo America/New_York ;; JP) echo Asia/Tokyo ;; TW) echo Asia/Taipei ;;
        HK) echo Asia/Hong_Kong ;; SG) echo Asia/Singapore ;; GB) echo Europe/London ;;
        DE) echo Europe/Berlin ;; FR) echo Europe/Paris ;; KR) echo Asia/Seoul ;;
        AU) echo Australia/Sydney ;; CA) echo America/Toronto ;;
        *) echo America/New_York ;;
    esac
}

# 出口探测辅助:严格校验两位大写国家码与 IANA 时区格式
_geo_valid_country() {
    case "$1" in [A-Z][A-Z]) return 0 ;; *) return 1 ;; esac
}
_geo_valid_tz() {
    [[ "$1" =~ ^[A-Za-z_]+/[A-Za-z_]+(/[A-Za-z_]+)?$ ]]
}
_geo_json_field() {
    printf '%s\n' "$1" | sed -n 's/.*"'"$2"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1
}
_geo_diag_add() {
    GEO_DIAG="${GEO_DIAG:+$GEO_DIAG; }$1"
    if [ -n "${GEO_DIAG_FILE:-}" ]; then
        printf '%s\n' "$1" >>"$GEO_DIAG_FILE"
    fi
}
# 取一个源;失败把简短原因(HTTP 码/超时)记进诊断,不打印
_geo_fetch() {
    local out rc code
    _GEO_BODY=""
    out=$(curl -s --max-time 8 -w '\n%{http_code}' "$1" 2>/dev/null); rc=$?
    if [ "$rc" -ne 0 ]; then
        _geo_diag_add "$2 超时/连接失败"
        return 1
    fi
    if [ -z "$out" ]; then
        _geo_diag_add "$2 无响应"
        return 1
    fi
    code=$(printf '%s\n' "$out" | tail -n 1)
    case "$code" in
        200)
            _GEO_BODY=$(printf '%s\n' "$out" | sed '$d')
            return 0 ;;
        [0-9][0-9][0-9])
            _geo_diag_add "$2 HTTP $code"
            return 1 ;;
        *)
            # 没有 -w 状态行时按成功处理(兼容 curl 替身/中间层)
            _GEO_BODY="$out"
            return 0 ;;
    esac
}
# 记录一个成功源;首个成功源优先,后续来源国家不一致只告警
_geo_consider() {
    [ -z "$1" ] && return 0
    if [ -z "$_GEO_CC" ]; then
        _GEO_CC="$1"; _GEO_TZ="$2"; _GEO_SRC="$3"
    elif [ "$1" != "$_GEO_CC" ]; then
        printf 'WARN:出口国家不一致(%s=%s %s=%s),采用优先级更高的 %s\n' \
            "$_GEO_SRC" "$_GEO_CC" "$3" "$1" "$_GEO_SRC" >&2
    fi
}

# 多源出口探测:ipinfo → ipapi → ifconfig → cloudflare trace,成功源按此优先级取首个;
# 全部失败输出 "||",各源失败原因写入 GEO_DIAG_FILE(命令替换会丢子 shell 变量)。
geo_lookup() {
    local cc tz loc
    local _GEO_BODY="" _GEO_CC="" _GEO_TZ="" _GEO_SRC=""
    GEO_DIAG=""

    if _geo_fetch "https://ipinfo.io/json" ipinfo; then
        cc=$(_geo_json_field "$_GEO_BODY" country)
        tz=$(_geo_json_field "$_GEO_BODY" timezone)
        if _geo_valid_country "$cc"; then
            _geo_valid_tz "$tz" || tz=$(default_tz_for "$cc")
            _geo_consider "$cc" "$tz" ipinfo
        else
            _geo_diag_add "ipinfo 国家字段无效"
        fi
    fi

    if _geo_fetch "https://ipapi.co/json/" ipapi; then
        cc=$(_geo_json_field "$_GEO_BODY" country_code)
        tz=$(_geo_json_field "$_GEO_BODY" timezone)
        if _geo_valid_country "$cc"; then
            _geo_valid_tz "$tz" || tz=$(default_tz_for "$cc")
            _geo_consider "$cc" "$tz" ipapi
        else
            _geo_diag_add "ipapi 国家字段无效"
        fi
    fi

    if _geo_fetch "https://ifconfig.co/json" ifconfig; then
        cc=$(_geo_json_field "$_GEO_BODY" country_iso)
        tz=$(_geo_json_field "$_GEO_BODY" timezone)
        if _geo_valid_country "$cc"; then
            _geo_valid_tz "$tz" || tz=$(default_tz_for "$cc")
            _geo_consider "$cc" "$tz" ifconfig
        else
            _geo_diag_add "ifconfig 国家字段无效"
        fi
    fi

    if _geo_fetch "https://www.cloudflare.com/cdn-cgi/trace" cloudflare; then
        loc=$(printf '%s\n' "$_GEO_BODY" | tr -d '\r' | sed -n 's/^loc=\([A-Za-z][A-Za-z]\)$/\1/p' | head -n 1 | tr 'a-z' 'A-Z')
        if _geo_valid_country "$loc"; then
            _geo_consider "$loc" "$(default_tz_for "$loc")" cloudflare
        else
            _geo_diag_add "cloudflare loc 无效"
        fi
    fi

    if [ -z "$_GEO_CC" ]; then
        printf '||\n'
        return 1
    fi
    printf '%s|%s|%s\n' "$_GEO_CC" "$_GEO_TZ" "$_GEO_SRC"
    return 0
}

# 国家代码 → 地区格式映射(未收录的国家回退 en_US)
locale_for() {
    case "$1" in
        US) echo en_US ;; JP) echo ja_JP ;; TW) echo zh_TW ;; HK) echo zh_HK ;;
        SG) echo en_SG ;; GB) echo en_GB ;; DE) echo de_DE ;; FR) echo fr_FR ;;
        KR) echo ko_KR ;; AU) echo en_AU ;; CA) echo en_CA ;; *) echo en_US ;;
    esac
}

# Interface and launch audits share the same 48-hour transition history.
ip_consistency() {
    local address="$1" country="$2" sampled_at="$3" mode="${4:-summary}" profile="${5:-}"
    if [ -z "$address" ]; then
        echo 'fail:未获取到出口IP'
        return
    fi
    "$0" _support observe-ip "$sampled_at" "$mode" 3<<<"$address"$'\n'"$country"$'\n'"$profile" ||
        echo 'fail:无法核验出口IP历史'
}

egress_profile_fetch() {
    local processes
    processes=$(proxy_processes) && proxy_alive "$processes" && tun_up &&
        [ -z "$(detect_other_clients "$processes")" ] || return 1
    curl -q -fs -A 'claude-switcher/1.0' --connect-timeout 3 --max-time 5 --max-filesize 16384 "$@" 2>/dev/null
}

# 多源出口画像与 ASN 查询:ipapi → ipinfo → ip.sb → ipwho.is,首个成功即停;
# 代理路径未就绪时不发外部探测;全失败时返回脱敏原因(不含 IP/正文)。
egress_profile() {
    local address="$1" processes spec src url out rc code body record="" asn registered="" route="" reasons=""
    # Public lookups only. Never send an old exit address to a provider.
    [[ "$address" =~ ^[0-9A-Fa-f.:]+$ ]] && [ "${#address}" -le 45 ] || return 0
    if ! processes=$(proxy_processes) || ! proxy_alive "$processes" || ! tun_up || [ -n "$(detect_other_clients "$processes")" ]; then
        printf 'warn:未获取(代理路径未就绪)\n'
        return 0
    fi
    for spec in \
        "ipapi|https://ipapi.co/json/" \
        "ipinfo|https://ipinfo.io/json" \
        "ip.sb|https://api.ip.sb/geoip" \
        "ipwho.is|https://ipwho.is/"; do
        src="${spec%%|*}"
        url="${spec#*|}"
        out=$(curl -q -s -A 'claude-switcher/1.0' --connect-timeout 3 --max-time 5 --max-filesize 16384 -w '\n%{http_code}' "$url" 2>/dev/null); rc=$?
        if [ "$rc" -ne 0 ]; then
            case "$rc" in
                28) reasons="${reasons:+$reasons; }${src}:超时/不可达" ;;
                35|60) reasons="${reasons:+$reasons; }${src}:TLS失败" ;;
                *) reasons="${reasons:+$reasons; }${src}:连接失败" ;;
            esac
            continue
        fi
        if [ -z "$out" ]; then
            reasons="${reasons:+$reasons; }${src}:空响应"
            continue
        fi
        code=$(printf '%s\n' "$out" | tail -n 1)
        case "$code" in
            200)
                body=$(printf '%s\n' "$out" | sed '$d') ;;
            000)
                reasons="${reasons:+$reasons; }${src}:超时/不可达"
                continue ;;
            [0-9][0-9][0-9])
                reasons="${reasons:+$reasons; }${src}:HTTP ${code}"
                continue ;;
            *)
                body="$out" ;;
        esac
        if [ -z "$body" ]; then
            reasons="${reasons:+$reasons; }${src}:空响应"
            continue
        fi
        record=$("$0" _support parse-egress-profile "$src" 3<<<"$address"$'\n'"$body")
        if [ -n "$record" ]; then
            break
        fi
        reasons="${reasons:+$reasons; }${src}:无ASN字段"
    done
    if [ -z "$record" ]; then
        printf 'warn:未获取%s\n' "${reasons:+($reasons)}"
        return 0
    fi
    asn=${record%%$'\n'*}
    local enrich_dir="" cf_meta="" dbip="" pid_pdb="" pid_ripe="" pid_cf="" pid_dbip=""
    enrich_dir=$(mktemp -d "${TMPDIR:-/tmp}/claude-egress.XXXXXXXX" 2>/dev/null) || enrich_dir=""
    if [ -n "$enrich_dir" ]; then
        if [[ "$asn" =~ ^AS([0-9]+)$ ]]; then
            (egress_profile_fetch "https://www.peeringdb.com/api/net?asn=${BASH_REMATCH[1]}&fields=asn,info_type,info_types" >"$enrich_dir/pdb" 2>/dev/null || true) &
            pid_pdb=$!
            (printf '%s' "$address" | egress_profile_fetch --get --data-urlencode 'resource@-' 'https://stat.ripe.net/data/network-info/data.json' >"$enrich_dir/ripe" 2>/dev/null || true) &
            pid_ripe=$!
        fi
        (egress_profile_fetch -A 'Mozilla/5.0' -H 'Referer: https://speed.cloudflare.com/' 'https://speed.cloudflare.com/meta' >"$enrich_dir/cf" 2>/dev/null || true) &
        pid_cf=$!
        (egress_profile_fetch 'https://api.db-ip.com/v2/free/self' >"$enrich_dir/dbip" 2>/dev/null || true) &
        pid_dbip=$!
        for p in $pid_pdb $pid_ripe $pid_cf $pid_dbip; do
            [ -n "$p" ] && wait "$p" 2>/dev/null
        done
        [ -f "$enrich_dir/pdb" ] && registered=$(cat "$enrich_dir/pdb")
        [ -f "$enrich_dir/ripe" ] && route=$(cat "$enrich_dir/ripe")
        [ -f "$enrich_dir/cf" ] && cf_meta=$(cat "$enrich_dir/cf")
        [ -f "$enrich_dir/dbip" ] && dbip=$(cat "$enrich_dir/dbip")
        rm -rf "$enrich_dir"
    elif [[ "$asn" =~ ^AS([0-9]+)$ ]]; then
        registered=$(egress_profile_fetch "https://www.peeringdb.com/api/net?asn=${BASH_REMATCH[1]}&fields=asn,info_type,info_types") || registered=""
        route=$(printf '%s' "$address" | egress_profile_fetch --get --data-urlencode 'resource@-' \
            'https://stat.ripe.net/data/network-info/data.json') || route=""
    fi
    "$0" _support describe-egress-profile \
        3<<<"$address"$'\n'"${record#*$'\n'}"$'\n'"$registered" \
        4<<<"$route" 5<<<"$cf_meta" 6<<<"$dbip"
}

# 识别常见有线/无线主网络服务(排除默认启用但未插线的桥接/蓝牙/移动热点等伪服务)
_ipv6_is_lan_wlan_service() {
    case "$1" in
        *"Thunderbolt Bridge"*|*"Bluetooth"*|*"FireWire"*|*"iPhone"*|*"iPad"*) return 1 ;;
        *Wi-Fi*|*AirPort*|*Ethernet*|*LAN*|*"以太网"*|*"局域网"*|*"无线局域网"*) return 0 ;;
        *) return 1 ;;
    esac
}

# 扫描 macOS 网络服务的 IPv6 状态(检查、修复与安装器保持一致):
# 优先取当前实际活跃(已分配 IPv4/Router/非 none 的 IPv6)的服务,兼容仅以太网 Mac 与双连接场景;
# 无活跃连接时回退已启用的以太网/Wi-Fi 服务;完全查不到服务时返回非零以保持 Fail-Closed。
_ipv6_scan() {
    _IPV6_SCAN_STATE=""
    _IPV6_OPEN_SERVICES=()
    local raw_list line info v6_line ip4 router4 ip6 is_active is_off joined s
    local active_all=() active_on=() active_off=()
    local fallback_all=() fallback_on=() fallback_off=()
    local chosen_on=() chosen_off=()
    raw_list=$(networksetup -listallnetworkservices 2>/dev/null || true)
    if printf '%s\n' "$raw_list" | grep -qi '^IPv6:'; then
        if printf '%s\n' "$raw_list" | grep -qi '^IPv6:[[:space:]]*off'; then
            _IPV6_SCAN_STATE="ok:已关闭"
            return 0
        fi
        _IPV6_SCAN_STATE="fail:未关闭"
        _IPV6_OPEN_SERVICES=("Wi-Fi")
        return 0
    fi
    while IFS= read -r line; do
        line="${line%$'\r'}"
        case "$line" in
            ''|'An asterisk ('*|'*'*|'** Error:'*) continue ;;
        esac
        info=$(networksetup -getinfo "$line" 2>/dev/null || true)
        v6_line=$(printf '%s\n' "$info" | grep -i '^IPv6:' | head -n 1)
        [ -n "$v6_line" ] || continue
        ip4=$(printf '%s\n' "$info" | sed -n 's/^IP address:[[:space:]]*//p' | head -n 1)
        router4=$(printf '%s\n' "$info" | sed -n 's/^Router:[[:space:]]*//p' | head -n 1)
        ip6=$(printf '%s\n' "$info" | sed -n 's/^IPv6 IP address:[[:space:]]*//p' | head -n 1)
        is_active=0; is_off=0
        if { [ -n "$ip4" ] && [ "$ip4" != "none" ] && [ "$ip4" != "(null)" ]; } \
            || { [ -n "$router4" ] && [ "$router4" != "none" ] && [ "$router4" != "(null)" ]; } \
            || { [ -n "$ip6" ] && [ "$ip6" != "none" ] && [ "$ip6" != "(null)" ]; }; then
            is_active=1
        fi
        if printf '%s\n' "$v6_line" | grep -qi '^IPv6:[[:space:]]*off'; then
            is_off=1
        fi
        if [ "$is_active" -eq 1 ]; then
            active_all+=("$line")
            if [ "$is_off" -eq 1 ]; then active_off+=("$line"); else active_on+=("$line"); fi
        fi
        if _ipv6_is_lan_wlan_service "$line"; then
            fallback_all+=("$line")
            if [ "$is_off" -eq 1 ]; then fallback_off+=("$line"); else fallback_on+=("$line"); fi
        fi
    done <<< "$raw_list"

    if [ "${#active_all[@]}" -gt 0 ]; then
        [ "${#active_on[@]}" -gt 0 ] && chosen_on=("${active_on[@]}")
        [ "${#active_off[@]}" -gt 0 ] && chosen_off=("${active_off[@]}")
    elif [ "${#fallback_all[@]}" -gt 0 ]; then
        [ "${#fallback_on[@]}" -gt 0 ] && chosen_on=("${fallback_on[@]}")
        [ "${#fallback_off[@]}" -gt 0 ] && chosen_off=("${fallback_off[@]}")
    else
        _IPV6_SCAN_STATE="fail:无法判断(未识别到网络服务)"
        return 1
    fi

    joined=""
    if [ "${#chosen_on[@]}" -gt 0 ]; then
        _IPV6_OPEN_SERVICES=("${chosen_on[@]}")
        for s in "${chosen_on[@]}"; do joined="${joined:+$joined, }$s"; done
        _IPV6_SCAN_STATE="fail:未关闭($joined)"
        return 0
    fi
    for s in "${chosen_off[@]}"; do joined="${joined:+$joined, }$s"; done
    _IPV6_SCAN_STATE="ok:已关闭($joined)"
    return 0
}

ipv6_status() {
    _ipv6_scan >/dev/null 2>&1 || true
    echo "${_IPV6_SCAN_STATE:-fail:无法判断(未识别到网络服务)}"
}

# 严格全局模式 + TUN 硬性门禁(方案 A):
# 必须同时满足单 TUN 在线、配置客户端内核在线且无多代理冲突、运行模式确认为 global，
# 且在可探测节点的客户端(clash-verge/clash-party)中 GLOBAL 未指向直连/拒绝节点。
# 参数: $1=tcnt $2=processes $3=others $4=proc_ok
global_rule_tun_status() {
    local tcnt="$1" processes="$2" others="$3" proc_ok="${4:-1}" mode="" cv_status="" cp_status=""
    if [ "$tcnt" -gt 1 ]; then
        echo "fail:检测到多个TUN网卡冲突(${tcnt}个)"
        return 0
    fi
    if [ "$tcnt" -ne 1 ]; then
        echo "fail:TUN未在线(流量未接管)"
        return 0
    fi
    if [ "$proc_ok" -ne 1 ]; then
        echo "fail:无法核验代理进程"
        return 0
    fi
    if ! proxy_alive "$processes"; then
        echo "fail:$(proxy_name) 未运行(无法确认全局模式)"
        return 0
    fi
    if [ -n "$others" ]; then
        echo "fail:多代理冲突($(proxy_name) 与 $others)"
        return 0
    fi
    case "$PROXY_MODE" in
        clash-verge)
            mode=$(clash_mode || true)
            if [ "$mode" != "global" ]; then
                echo "fail:当前为 ${mode:-未知} 模式，要求 global 全局模式"
                return 0
            fi
            cv_status=$(clash_rules status 2>&1) || {
                echo "fail:${cv_status#FAIL:}"
                return 0
            }
            case "$cv_status" in
                全局模式*) echo "ok:全局模式+TUN已接管" ;;
                规则模式*) echo "fail:当前为 rule 模式，要求 global 全局模式" ;;
                *) echo "fail:无法确认 Clash Verge 全局模式" ;;
            esac
            ;;
        clash-party)
            cp_status=$(clash_party_ctl rules-status "$CLASH_PARTY_DIR" "$BASE" 2>/dev/null || true)
            case "$cp_status" in
                ok:全局模式*) echo "ok:全局模式+TUN已接管" ;;
                fail:全局模式*) echo "fail:${cp_status#fail:}" ;;
                fail:*直连*) echo "fail:当前为 direct 模式，要求 global 全局模式" ;;
                ok:内核规则已验证*|fallback:*) echo "fail:当前为 rule 模式，要求 global 全局模式" ;;
                override-unreachable:*) echo "fail:指定的 Clash Party 控制接口不可达(${cp_status#override-unreachable:})" ;;
                unverified:*) echo "fail:无法确认 Clash Party 运行模式(${cp_status#unverified:})" ;;
                *) echo "fail:无法确认 Clash Party 运行模式，要求 global 全局模式" ;;
            esac
            ;;
        tag)
            mode=$(tag_mode || true)
            if [ "$mode" = "global" ]; then
                echo "ok:全局模式+TUN已接管"
            elif [ -n "$mode" ]; then
                echo "fail:当前为 $mode 模式，要求 global 全局模式"
            else
                echo "fail:无法确认 TAG 运行模式，要求 global 全局模式"
            fi
            ;;
        flclash)
            mode=$(flclash_mode || true)
            if [ "$mode" = "global" ]; then
                echo "ok:全局模式+TUN已接管"
            elif [ -n "$mode" ]; then
                echo "fail:当前为 $mode 模式，要求 global 全局模式"
            else
                echo "fail:无法确认 FlClash 运行模式，要求 global 全局模式"
            fi
            ;;
        *)
            echo "fail:$(proxy_name) 暂不支持核验全局模式，请切换支持核验的客户端"
            ;;
    esac
}

# ---------- 安全检查 ----------
check() {
    load_check_config || { echo "FAIL:检查配置无效，请恢复默认设置"; return 1; }
    fails=""

    local others="" tcnt processes="" proc_ok=1 ip_state sampled_at grt_state
    if ! processes=$(proxy_processes); then
        proc_ok=0
        processes=""
        fails="$fails;无法核验代理进程"
    else
        others=$(detect_other_clients "$processes")
        if ! proxy_alive "$processes"; then
            fails="$fails;代理内核未运行${others:+(检测到 $others 运行中)}"
        elif [ -n "$others" ]; then
            fails="$fails;检测到多个代理客户端同时运行($(proxy_name) 与 $others)"
        fi
    fi
    tcnt=$(tun_count)
    if [ "$tcnt" -gt 1 ]; then
        fails="$fails;检测到多个TUN网卡冲突(${tcnt}个)"
    elif [ "$tcnt" -ne 1 ]; then
        fails="$fails;TUN网卡不在线"
    fi
    grt_state=$(global_rule_tun_status "$tcnt" "$processes" "${others:-}" "$proc_ok")
    case "$grt_state" in
        ok:*) ;;
        fail:*) fails="$fails;全局规则TUN:${grt_state#fail:}" ;;
        *) fails="$fails;全局规则TUN:状态无法验证" ;;
    esac

    trace=$(curl -s --max-time 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)
    sampled_at=$(date +%s)
    ip=$(echo "$trace" | grep '^ip=' | cut -d= -f2)
    loc=$(echo "$trace" | grep '^loc=' | cut -d= -f2)
    [ "$loc" = "$COUNTRY_TARGET" ] || fails="$fails;出口IP异常(${ip:-无}/${loc:-未知},期望$COUNTRY_TARGET)"
    ipwarn=""
    if ! check_disabled "IP一致"; then
        ip_state=$(ip_consistency "$ip" "$loc" "$sampled_at")
        case "$ip_state" in
            warn:*) ipwarn="注意:${ip_state#warn:}" ;;
            fail:*) optional_failure "IP一致:${ip_state#fail:}" ;;
        esac
    fi

    tz=$(readlink /etc/localtime 2>/dev/null)
    [ "$tz" = "/var/db/timezone/zoneinfo/$TZ_TARGET" ] || fails="$fails;时区异常($tz)"

    locale=$(defaults read -g AppleLocale 2>/dev/null)
    [ "$locale" = "$LOCALE_TARGET" ] || fails="$fails;地区异常($locale)"

    if declare -F ipv6_status >/dev/null 2>&1; then
        v6_state=$(ipv6_status)
        case "$v6_state" in
            ok:*) ;;
            fail:*) fails="$fails;IPv6:${v6_state#fail:}" ;;
            *) fails="$fails;IPv6:无法判断" ;;
        esac
    else
        v6=$(networksetup -getinfo Wi-Fi 2>/dev/null | grep -i '^IPv6:')
        echo "$v6" | grep -qi 'off' || fails="$fails;IPv6未关闭"
    fi

    if ! check_disabled "DNS"; then
        dnsip=$(dig +short +time=3 +tries=1 claude.ai 2>/dev/null | head -1)
        case "$dnsip" in
            198.18.*) ;;
            *) optional_failure "DNS未走隧道" ;;
        esac
    fi

    if ! check_disabled "WebRTC"; then
        if [ "$tcnt" -ne 1 ]; then
            optional_failure "WebRTC:TUN未在线(未验证代理UDP)"
        elif [ -z "$ip" ] || [ "$loc" != "$COUNTRY_TARGET" ]; then
            optional_failure "WebRTC:出口异常(${loc:-未知},未验证代理UDP)"
        else
            wr=$(webrtc_status "$ip")
            case "$wr" in fail:*) optional_failure "WebRTC:${wr#fail:}" ;; esac
        fi
    fi

    guard_state=$(bodyguard_status)
    case "$guard_state" in
        ok:*) ;;
        fail:*) fails="$fails;保镖:${guard_state#fail:}" ;;
        *) fails="$fails;保镖:状态无法验证" ;;
    esac

    # 置顶规则:Clash Verge 验证运行内核;Clash Party 优先查内核模式/规则并回退行为检测;全局模式下须同时满足代理与 TUN 就绪才算全部流量走代理;其他客户端看行为检测
    if [ "$PROXY_MODE" = "clash-verge" ]; then
        if [ "$(clash_mode)" = "global" ]; then
            { [ "$tcnt" -eq 1 ] && proxy_alive "$processes" && [ -z "${others:-}" ]; } || fails="$fails;全局模式但隧道未就绪(流量未接管)"
        else
            merge_ok || fails="$fails;运行中置顶规则未验证"
        fi
    elif [ "$PROXY_MODE" = "clash-party" ]; then
        cp_rule=$(clash_party_rules_status)
        case "$cp_rule" in
            ok:全局模式*)
                { [ "$tcnt" -eq 1 ] && proxy_alive "$processes" && [ -z "${others:-}" ]; } || fails="$fails;全局模式但隧道未就绪(流量未接管)" ;;
            ok:*) ;;
            fail:*) fails="$fails;置顶规则:${cp_rule#fail:}" ;;
            *) fails="$fails;置顶规则:状态无法验证" ;;
        esac
    elif [ "$PROXY_MODE" = "tag" ]; then
        if [ "$(tag_mode 2>/dev/null)" = "global" ]; then
            { [ "$tcnt" -eq 1 ] && proxy_alive "$processes" && [ -z "${others:-}" ]; } || fails="$fails;全局模式但隧道未就绪(流量未接管)"
        else
            route_ok || fails="$fails;置顶规则缺失(未命中:${ROUTE_MISSED# })"
        fi
    elif [ "$PROXY_MODE" = "flclash" ]; then
        local fc_m
        fc_m=$(flclash_mode || true)
        if [ "$fc_m" = "global" ]; then
            { [ "$tcnt" -eq 1 ] && proxy_alive "$processes" && [ -z "${others:-}" ]; } || fails="$fails;全局模式但隧道未就绪(流量未接管)"
        elif [ "$fc_m" = "direct" ]; then
            fails="$fails;置顶规则:FlClash 当前处于直连(direct)模式"
        else
            route_ok || fails="$fails;置顶规则缺失(未命中:${ROUTE_MISSED# })"
        fi
    else
        route_ok || fails="$fails;置顶规则缺失(未命中:${ROUTE_MISSED# })"
    fi

    if ! check_disabled "客户端语言"; then
        defaults read com.anthropic.claudefordesktop AppleLanguages 2>/dev/null | grep -q 'en-US' || {
            syslang=$(defaults read -g AppleLanguages 2>/dev/null | sed -n '2p' | tr -d ' ,"')
            [[ "$syslang" == en* ]] || optional_failure "客户端语言为中文"
        }
    fi

    if ! check_disabled "生态可达性"; then
        r1=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' https://claude.ai/ 2>/dev/null)
        r2=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' https://api.anthropic.com/v1/models 2>/dev/null)
        { [ "$r1" = "000" ] || [ "$r2" = "000" ]; } && optional_failure "Anthropic生态不可达($r1/$r2)"
    fi

    if [ -n "$fails" ]; then
        echo "FAIL:${fails#;}"
        return 1
    fi
    echo "OK:$ip${ipwarn:+|$ipwarn}"
    return 0
}

# WebRTC/STUN 探测:返回 RESULT:ip,ip 或 RESULT:NONE 或空
webrtc_test() {
    python3 "$BASE/stun-probe.py" 2>/dev/null
}

# 日常检查与修复共用此判断。先确认规则，再允许探测，避免向已知直连路径发包。
webrtc_status() {
    local verified result probe_rc assessment mode leak wips w
    if [ "$PROXY_MODE" = "clash-verge" ] || [ "$PROXY_MODE" = "clash-party" ]; then
        if [ "$PROXY_MODE" = "clash-verge" ]; then
            mode=$(clash_mode)
        else
            mode=$(clash_party_mode || true)
        fi
        # 全局模式不经过规则匹配,直接按"STUN 结果是否等于当前出口"判断
        if [ "$mode" = "global" ]; then
            result=$(webrtc_test)
            probe_rc=$?
            [ "$probe_rc" -ne 0 ] && { echo "fail:STUN 探测执行失败，未确认 UDP 出口"; return; }
            case "$result" in
                RESULT:NONE) echo "warn:UDP 无响应,全局模式下无法验证(可能已被节点拦截)" ;;
                RESULT:*)
                    leak=""
                    wips=${result#RESULT:}
                    OLDIFS=$IFS; IFS=','
                    for w in $wips; do [ -n "$1" ] && [ "$w" != "$1" ] && leak="$leak $w"; done
                    IFS=$OLDIFS
                    if [ -n "$leak" ]; then
                        if [ "$PROXY_MODE" = "flclash" ]; then
                            echo "fail:暴露非当前出口IP:${leak# }(请在 FlClash 的 GLOBAL 全局组锁定单一固定节点，勿选自动选择/负载均衡，并关闭系统代理只留 TUN)"
                        else
                            echo "fail:暴露非代理IP:${leak# }"
                        fi
                    else
                        echo "ok:仅暴露代理出口IP(全局模式)"
                    fi ;;
                *) echo "fail:STUN 探测结果格式异常" ;;
            esac
            return
        fi
        if [ "$mode" = "direct" ]; then
            echo "fail:Clash Party 当前处于直连(direct)模式，未发送 STUN 探测"
            return
        fi
        if [ "$PROXY_MODE" = "clash-verge" ]; then
            if ! verified=$(clash_rules verify 2>&1); then
                echo "fail:运行规则未验证:${verified#FAIL:}"
                return
            fi
        fi
    elif [ "$PROXY_MODE" = "tag" ] || [ "$PROXY_MODE" = "flclash" ]; then
        if [ "$PROXY_MODE" = "tag" ]; then
            mode=$(tag_mode 2>/dev/null)
        else
            mode=$(flclash_mode || true)
        fi
        if [ "$mode" = "global" ]; then
            result=$(webrtc_test)
            probe_rc=$?
            [ "$probe_rc" -ne 0 ] && { echo "fail:STUN 探测执行失败，未确认 UDP 出口"; return; }
            case "$result" in
                RESULT:NONE) echo "warn:UDP 无响应,全局模式下无法验证(可能已被节点拦截)" ;;
                RESULT:*)
                    leak=""
                    wips=${result#RESULT:}
                    OLDIFS=$IFS; IFS=','
                    for w in $wips; do [ -n "$1" ] && [ "$w" != "$1" ] && leak="$leak $w"; done
                    IFS=$OLDIFS
                    if [ -n "$leak" ]; then
                        if [ "$PROXY_MODE" = "flclash" ]; then
                            echo "fail:暴露非当前出口IP:${leak# }(请在 FlClash 的 GLOBAL 全局组锁定单一固定节点，勿选自动选择/负载均衡，并关闭系统代理只留 TUN)"
                        else
                            echo "fail:暴露非代理IP:${leak# }"
                        fi
                    else
                        echo "ok:仅暴露代理出口IP(全局模式)"
                    fi ;;
                *) echo "fail:STUN 探测结果格式异常" ;;
            esac
            return
        elif [ "$PROXY_MODE" = "flclash" ] && [ "$mode" = "direct" ]; then
            echo "fail:FlClash 当前处于直连(direct)模式，未发送 STUN 探测"
            return
        fi
    fi
    result=$(webrtc_test)
    probe_rc=$?
    if [ "$PROXY_MODE" = "clash-verge" ]; then
        assessment=$(clash_rules assess "$1" "$result" "$probe_rc" 2>/dev/null)
    elif [ "$PROXY_MODE" = "flclash" ]; then
        # FlClash 规则由本工具写入，因此允许用户显式选择 reject；默认仍按 proxy 评估。
        local flclash_policy="${WEBRTC_POLICY:-}"
        if [ -z "$flclash_policy" ] && [ -r "$BASE/webrtc-policy" ]; then
            flclash_policy=$(cat "$BASE/webrtc-policy" 2>/dev/null)
        fi
        case "$flclash_policy" in
            reject) assessment=$(WEBRTC_POLICY=reject clash_rules assess "$1" "$result" "$probe_rc" 2>/dev/null) ;;
            *) assessment=$(WEBRTC_POLICY=proxy clash_rules assess "$1" "$result" "$probe_rc" 2>/dev/null) ;;
        esac
    else
        # 其他客户端的规则由用户管理，不能把 reject 的无响应视为已验证。
        assessment=$(WEBRTC_POLICY=proxy clash_rules assess "$1" "$result" "$probe_rc" 2>/dev/null)
    fi
    case "$assessment" in
        ok:*|warn:*|fail:*) echo "$assessment" ;;
        *) echo 'fail:无法评估 STUN 结果' ;;
    esac
}

# 保镖脚本由 root 安装，MODE 在安装时写死。核心切客户端后必须检测模式一致性，
# 否则旧保镖可能按错误的代理进程状态关闭 Claude，单看 launchctl 在线会误报成功。
bodyguard_status() {
    local snapshot
    if ! snapshot=$(launchctl print system/local.claude-bodyguard 2>/dev/null); then
        echo 'fail:保镖离线（系统服务未注册或不可访问）'
        return
    fi
    local guard="/Library/Application Support/claude-switcher/claude-bodyguard.sh"
    if [ ! -r "$guard" ]; then
        echo 'fail:守护脚本不可读或缺失(请重新运行安装器)'
        return
    fi
    local guard_mode
    guard_mode=$(sed -n 's/^MODE="\([^"]*\)".*/\1/p' "$guard" | head -1)
    if [ -z "$guard_mode" ]; then
        echo 'fail:守护模式无法识别(请重新运行安装器)'
        return
    fi
    if [ "$guard_mode" != "$PROXY_MODE" ]; then
        echo "fail:客户端不一致(核心=$PROXY_MODE,保镖=$guard_mode;请点一键修复或重新运行安装器同步)"
        return
    fi
    local heartbeat="${guard%/*}/claude-bodyguard-health" modern=0
    local attempt last_exit runs baseline="" state reason="未收到有效巡检记录"
    local record fields schema stamp mode result now age attributes
    grep -q '^HEALTH_SCHEMA=1$' "$guard" && modern=1
    # New daemons publish a root-owned completion heartbeat. Legacy installations
    # remain compatible only when an actual successful run is observed, never
    # merely because launchd knows the service. All observation is read-only.
    for attempt in $(seq 0 15); do
        last_exit=$(printf '%s\n' "$snapshot" | awk '$1=="last" && $2=="exit" && $3=="code" && $4=="=" && $5 ~ /^-?[0-9]+$/ {print $5; exit}')
        if [ -n "$last_exit" ] && [ "$last_exit" -ne 0 ]; then
            echo "fail:保镖巡检异常（最近退出码 ${last_exit}）"
            return
        fi
        if [ "$modern" -eq 1 ]; then
            if [ -L "$heartbeat" ] || { [ -e "$heartbeat" ] && [ ! -f "$heartbeat" ]; }; then
                echo 'fail:保镖巡检记录类型异常'
                return
            fi
            if [ -r "$heartbeat" ]; then
                attributes=$(stat -f '%u:%Lp' "$heartbeat" 2>/dev/null)
                if [ "$attributes" != "0:644" ]; then
                    echo 'fail:保镖巡检记录权限异常（应为 root 所有、644）'
                    return
                fi
                record=$(cat "$heartbeat")
                fields=$(printf '%s\n' "$record" | awk -F= '
                    NF!=2 {bad=1}
                    $1=="schema" {s=$2; a++}
                    $1=="time" {t=$2; b++}
                    $1=="mode" {m=$2; c++}
                    $1=="result" {r=$2; d++}
                    END {if(!bad && NR==4 && a==1 && b==1 && c==1 && d==1) print s "|" t "|" m "|" r}')
                IFS='|' read -r schema stamp mode result <<< "$fields"
                case "$stamp" in
                    ''|*[!0-9]*) echo 'fail:保镖巡检记录无效'; return ;;
                esac
                if [ "$schema" != "1" ] || [ "${#stamp}" -gt 12 ] ||
                   { [ "$result" != "ok" ] && [ "$result" != "error" ]; }; then
                    echo 'fail:保镖巡检记录无效'
                    return
                fi
                now=$(date +%s)
                age=$((now - 10#$stamp))
                if [ "$mode" = "$PROXY_MODE" ] && [ "$age" -ge 0 ] && [ "$age" -le 30 ]; then
                    if [ "$result" = "error" ]; then
                        echo 'fail:保镖最近巡检或保护操作失败'
                    else
                        echo "ok:巡检在线（${age}秒前完成）"
                    fi
                    return
                fi
                reason="保镖离线或巡检超时（30秒内无当前客户端的成功记录）"
            fi
        else
            runs=$(printf '%s\n' "$snapshot" | awk '/^[[:space:]]*runs = [0-9]+[[:space:]]*$/ {print $3; exit}')
            state=$(printf '%s\n' "$snapshot" | sed -n 's/^[[:space:]]*state = //p' | head -1)
            case "$runs" in
                ''|*[!0-9]*) echo 'fail:旧保镖运行状态无法验证，请更新系统守护'; return ;;
            esac
            if [ -z "$baseline" ]; then
                baseline="$runs"
            elif [ "$runs" -lt "$baseline" ]; then
                echo 'fail:保镖服务在检查期间重新载入，请重查'
                return
            elif [ "$runs" -gt "$baseline" ] && [ "$last_exit" = "0" ]; then
                case "$state" in
                    "not running"|waiting|exited)
                        echo 'ok:巡检在线（本轮执行成功；兼容旧保镖）'
                        return ;;
                esac
            fi
            reason="保镖离线或巡检停滞（15秒内未观察到成功完成）"
        fi
        [ "$attempt" -eq 15 ] && break
        sleep 1
        if ! snapshot=$(launchctl print system/local.claude-bodyguard 2>/dev/null); then
            echo 'fail:保镖离线（检查期间服务不可访问）'
            return
        fi
    done
    echo "fail:$reason"
}

# Historical enforcement is separate from live health, and only known,
# credential-free event formats are exposed as an optional UI comment.
bodyguard_last_event() {
    local line timestamp
    line=$(tail -1 "$HOME/Library/Logs/claude-bodyguard.log" 2>/dev/null)
    timestamp=$(printf '%s\n' "$line" | sed -n 's/^\([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]\) .*/\1/p')
    [ -n "$timestamp" ] || return 0
    case "$line" in
        *" 保镖处置("*",结果=已发送终止信号")
            printf '#保镖事件=%s 检测到保护异常，已发送终止信号\n' "$timestamp" ;;
        *" 保镖处置("*",结果=发送失败")
            printf '#保镖事件=%s 检测到保护异常，终止信号发送失败\n' "$timestamp" ;;
        *"代理离线(内核或TUN丢失),已自动关闭 Claude"*|*"检测到代理/TUN状态变化("*"已自动关闭 Claude"*)
            printf '#保镖事件=%s 检测到代理或TUN异常，执行关闭保护\n' "$timestamp" ;;
    esac
}

# 同步 root 保镖脚本中的 MODE(需管理员权限;仅允许白名单客户端名称)
sync_bodyguard_mode() {
    local mode="${1:-$PROXY_MODE}"
    local guard="/Library/Application Support/claude-switcher/claude-bodyguard.sh"
    case "$mode" in
        tag|clash-verge|clash-party|flclash|bettbox|shadowrocket|sing-box|clashx|surge|auto) ;;
        *) return 1 ;;
    esac
    [ -r "$guard" ] || return 1
    osascript <<ASEOF >/dev/null 2>&1
do shell script "/usr/bin/sed -i '' 's/^MODE=\"[^\"]*\"/MODE=\"$mode\"/' '$guard' && /usr/sbin/chown root:wheel '$guard' && /bin/chmod 755 '$guard'" with prompt "切换代理客户端需要同步系统保镖守护进程" with administrator privileges
ASEOF
    local new_mode
    new_mode=$(sed -n 's/^MODE="\([^"]*\)".*/\1/p' "$guard" 2>/dev/null | head -1)
    [ "$new_mode" = "$mode" ]
}

# 逐项输出检查结果(供UI使用): 名称=ok|fail:细节
checkdetail() {
    load_check_config || { echo "检查配置无效，请恢复默认设置"; return 1; }
    local others="" tcnt processes="" proc_ok=1 ip_state ip_status sampled_at profile_report profile="" asn_state="warn:未获取" ip_mode="detail-basic"
    if ! processes=$(proxy_processes); then
        proc_ok=0
        processes=""
        echo '代理内核=fail:无法核验代理进程'
    else
        others=$(detect_other_clients "$processes")
        if proxy_alive "$processes"; then
            if [ -n "$others" ]; then
                echo "代理内核=fail:检测到多个代理软件同时运行($(proxy_name) 与 $others,请彻底退出多余软件)"
            else
                case "$PROXY_MODE" in
                    shadowrocket) echo '代理内核=ok:Shadowrocket 已连接' ;;
                    *) echo "代理内核=ok:$(proxy_name) 运行中" ;;
                esac
            fi
        elif [ -n "$others" ]; then
            echo "代理内核=fail:$(proxy_name) 未运行(检测到 $others 运行中,请手动切换客户端或启动 $(proxy_name))"
        else
            echo "代理内核=fail:$(proxy_name) 未运行"
        fi
    fi
    tcnt=$(tun_count)
    if [ "$tcnt" -eq 1 ]; then
        echo 'TUN网卡=ok:检测通过'
    elif [ "$tcnt" -gt 1 ]; then
        echo "TUN网卡=fail:检测到多个TUN网卡(${tcnt}个,请关闭多余VPN软件)"
    else
        echo 'TUN网卡=fail:不在线'
    fi
    echo "全局规则TUN=$(global_rule_tun_status "$tcnt" "$processes" "${others:-}" "$proc_ok")"
    trace=$(curl -s --max-time 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)
    sampled_at=$(date +%s)
    ip=$(echo "$trace" | grep '^ip=' | cut -d= -f2)
    loc=$(echo "$trace" | grep '^loc=' | cut -d= -f2)
    if [ "$loc" = "$COUNTRY_TARGET" ]; then echo "出口IP=ok:$ip/$loc"; else echo "出口IP=fail:${ip:-无}/${loc:-未知}(期望$COUNTRY_TARGET)"; fi
    if ! check_disabled "ASN属性"; then
        ip_mode="detail"
        if [ "$tcnt" -eq 1 ] && proxy_alive "$processes" && [ -z "${others:-}" ]; then
            if profile_report=$(egress_profile "$ip") && [ -n "$profile_report" ]; then
                asn_state=${profile_report%%$'\n'*}
                if [[ "$profile_report" == *$'\n'* ]]; then
                    profile=${profile_report#*$'\n'}
                fi
            fi
        else
            asn_state="warn:未获取(代理路径未就绪)"
        fi
    fi
    if check_disabled "IP一致"; then
        optional_result "IP一致" ok
    else
        ip_state=$(ip_consistency "$ip" "$loc" "$sampled_at" "$ip_mode" "$profile")
        ip_status=${ip_state%%$'\n'*}
        optional_result "IP一致" "${ip_status%%:*}" "${ip_status#*:}"
        if [ "$ip_status" != "$ip_state" ]; then
            printf '%s\n' "${ip_state#*$'\n'}"
        fi
    fi
    tz=$(readlink /etc/localtime 2>/dev/null)
    if [ "$tz" = "/var/db/timezone/zoneinfo/$TZ_TARGET" ]; then echo "时区=ok:${tz#/var/db/timezone/zoneinfo/}"; else echo "时区=fail:$tz"; fi
    locale=$(defaults read -g AppleLocale 2>/dev/null)
    if [ "$locale" = "$LOCALE_TARGET" ]; then echo "地区=ok:$locale"; else echo "地区=fail:$locale"; fi
    echo "IPv6=$(ipv6_status)"
    if check_disabled "DNS"; then
        optional_result "DNS" ok
    else
        dnsip=$(dig +short +time=3 +tries=1 claude.ai 2>/dev/null | head -1)
        case "$dnsip" in
            198.18.*) optional_result "DNS" ok "走隧道" ;;
            *) optional_result "DNS" fail "未走隧道(${dnsip:-空})" ;;
        esac
    fi
    if check_disabled "WebRTC"; then
        optional_result "WebRTC" ok
    elif [ "$tcnt" -ne 1 ]; then
        optional_result "WebRTC" fail "TUN未在线(已跳过探测防暴露真实IP)"
    elif [ -z "$ip" ] || [ "$loc" != "$COUNTRY_TARGET" ]; then
        optional_result "WebRTC" fail "出口异常(${loc:-未知},未确认代理UDP)"
    else
        wr=$(webrtc_status "$ip")
        wrst=${wr%%:*}; wrdt=""
        case "$wr" in *:*) wrdt=${wr#*:} ;; esac
        optional_result "WebRTC" "$wrst" "$wrdt"
    fi
    echo "保镖=$(bodyguard_status)"
    if declare -F bodyguard_last_event >/dev/null; then bodyguard_last_event; fi
    # 置顶规则:Clash Verge 验证运行内核;Clash Party 查控制接口并回退行为检测;全局模式下须同时满足代理与 TUN 就绪才算全部流量走代理;其他客户端看行为检测
    if [ "$PROXY_MODE" = "clash-verge" ]; then
        if [ "$(clash_mode)" = "global" ]; then
            if [ "$tcnt" -eq 1 ] && proxy_alive "$processes" && [ -z "${others:-}" ]; then
                echo '规则置顶=ok:全局模式(全部流量走代理)'
            else
                echo '规则置顶=fail:全局模式但隧道未就绪(流量未接管)'
            fi
        elif merge_ok; then
            echo '规则置顶=ok'
        else
            echo '规则置顶=fail:未生效'
        fi
    elif [ "$PROXY_MODE" = "clash-party" ]; then
        cp_rule=$(clash_party_rules_status)
        case "$cp_rule" in
            ok:全局模式*)
                if [ "$tcnt" -eq 1 ] && proxy_alive "$processes" && [ -z "${others:-}" ]; then
                    echo "规则置顶=$cp_rule"
                else
                    echo '规则置顶=fail:全局模式但隧道未就绪(流量未接管)'
                fi ;;
            *) echo "规则置顶=$cp_rule" ;;
        esac
    elif [ "$PROXY_MODE" = "tag" ]; then
        if [ "$(tag_mode 2>/dev/null)" = "global" ]; then
            if [ "$tcnt" -eq 1 ] && proxy_alive "$processes" && [ -z "${others:-}" ]; then
                echo '规则置顶=ok:全局模式(全部流量走代理)'
            else
                echo '规则置顶=fail:全局模式但隧道未就绪(流量未接管)'
            fi
        elif route_ok; then
            echo '规则置顶=ok:行为检测通过'
        else
            echo "规则置顶=fail:未命中(${ROUTE_MISSED# }),请在 $(proxy_name) 中自行加置顶规则"
        fi
    elif [ "$PROXY_MODE" = "flclash" ]; then
        local fc_detail_m
        fc_detail_m=$(flclash_mode || true)
        if [ "$fc_detail_m" = "global" ]; then
            if [ "$tcnt" -eq 1 ] && proxy_alive "$processes" && [ -z "${others:-}" ]; then
                echo '规则置顶=ok:全局模式(全部流量走代理)'
            else
                echo '规则置顶=fail:全局模式但隧道未就绪(流量未接管)'
            fi
        elif [ "$fc_detail_m" = "direct" ]; then
            echo '规则置顶=fail:FlClash 当前处于直连(direct)模式'
        elif route_ok; then
            echo '规则置顶=ok:行为检测通过'
        else
            echo "规则置顶=fail:未命中(${ROUTE_MISSED# }),请在 $(proxy_name) 中自行加置顶规则"
        fi
    else
        if route_ok; then
            echo '规则置顶=ok:行为检测通过'
        else
            echo "规则置顶=fail:未命中(${ROUTE_MISSED# }),请在 $(proxy_name) 中自行加置顶规则"
        fi
    fi
    # 12. Claude 客户端语言(单独设为英文,或系统首选语言为英文均可;防止 JS 层读出中文)
    if check_disabled "客户端语言"; then
        optional_result "客户端语言" ok
    else
        clang=$(defaults read com.anthropic.claudefordesktop AppleLanguages 2>/dev/null | head -2)
        syslang=$(defaults read -g AppleLanguages 2>/dev/null | sed -n '2p' | tr -d ' ,"')
        if echo "$clang" | grep -q 'en-US'; then
            optional_result "客户端语言" ok "en-US"
        elif [[ "$syslang" == en* ]]; then
            optional_result "客户端语言" ok "跟随系统(英文)"
        else
            optional_result "客户端语言" fail "跟随系统(中文)"
        fi
    fi
    # 13. Carrier recognition with the ASN's registered network type as detail.
    optional_result "ASN属性" "${asn_state%%:*}" "${asn_state#*:}"
    # 14. Anthropic 生态可达性
    if check_disabled "生态可达性"; then
        optional_result "生态可达性" ok
    else
        r1=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' https://claude.ai/ 2>/dev/null)
        r2=$(curl -s --max-time 8 -o /dev/null -w '%{http_code}' https://api.anthropic.com/v1/models 2>/dev/null)
        if [ "$r1" != "000" ] && [ "$r2" != "000" ]; then
            optional_result "生态可达性" ok "claude.ai:$r1 api:$r2"
        else
            optional_result "生态可达性" fail "claude.ai:$r1 api:$r2"
        fi
    fi
}

# 保留隐藏入口供安装器调用;现在生成全局 Script.js 并迁移旧管理块。
write_merge_rules() { clash_rules write; }

flclash_repair() {
    "${BASH:-/bin/bash}" "$0" flclash-repair "$@"
}

save_webrtc_policy_file() {
    local pol="${1:-proxy}" tmp
    case "$pol" in proxy|reject) ;; *) return 1 ;; esac
    mkdir -p "$BASE" && chmod 700 "$BASE" 2>/dev/null || true
    [ -L "$BASE/webrtc-policy" ] && return 1
    tmp=$(mktemp "$BASE/.webrtc-policy.XXXXXXXX") || return 1
    if ! printf '%s\n' "$pol" > "$tmp" || ! chmod 600 "$tmp" || ! mv -f "$tmp" "$BASE/webrtc-policy"; then
        rm -f "$tmp" 2>/dev/null || true
        return 1
    fi
    return 0
}

fix_flclash() {
    local dir="$HOME/Library/Application Support/com.follow.clash"
    local result backup trace ip wr i fc_m precheck flclash_policy was_running=0
    [ -d "$dir" ] || { echo "FIX:FlClash 配置目录不存在，无法自动修复"; return 1; }

    flclash_policy="${WEBRTC_POLICY:-}"
    if [ -z "$flclash_policy" ] && [ -r "$BASE/webrtc-policy" ] && [ ! -L "$BASE/webrtc-policy" ]; then
        flclash_policy=$(cat "$BASE/webrtc-policy" 2>/dev/null | tr -d ' \t\r\n')
    fi
    [ -z "$flclash_policy" ] && flclash_policy="proxy"
    case "$flclash_policy" in
        proxy|reject) ;;
        *) echo "FIX:WebRTC 策略无效 ✗ WEBRTC_POLICY 只能是 proxy 或 reject"; return 1 ;;
    esac

    fc_m=$(flclash_mode || true)
    if [ "$fc_m" = "global" ] && tun_up; then
        save_webrtc_policy_file "$flclash_policy" || true
        echo "FIX:FlClash 已处于全局模式(全部流量已走代理)，无需改写规则库 ✓"
        return 0
    fi

    # 退出 FlClash 之前先执行只读预检，预检不通过时绝不杀掉运行中的 FlClash 以防用户断网
    if ! precheck=$(WEBRTC_POLICY="$flclash_policy" flclash_repair check "$dir" "$PROXY_GROUP" 2>&1); then
        echo "$precheck"
        echo "FIX:FlClash 未修改配置(保持当前连接不断网；可在 FlClash 切换为全局模式，或手动添加置顶与 STUN 端口规则)"
        return 1
    fi

    if proxy_alive; then
        was_running=1
        osascript -e 'tell application "FlClash" to quit' >/dev/null 2>&1
        for i in $(seq 1 15); do
            proxy_alive || break
            sleep 1
        done
    fi
    if proxy_alive; then
        echo "FIX:FlClash 未能退出，请手动退出后重试"
        return 1
    fi
    if ! result=$(WEBRTC_POLICY="$flclash_policy" flclash_repair repair "$dir" "$PROXY_GROUP" 2>&1); then
        echo "$result"
        echo "FIX:FlClash 未修改配置"
        if [ "$was_running" -eq 1 ]; then
            open -a "FlClash" >/dev/null 2>&1 || true
            for i in $(seq 1 15); do
                if proxy_alive && tun_up; then break; fi
                sleep 1
            done
        fi
        return 1
    fi
    backup=$(printf '%s\n' "$result" | sed -n 's/^BACKUP=//p' | head -1)
    if [ -z "$backup" ]; then
        echo "FIX:FlClash 未生成有效备份，已中止"
        if [ "$was_running" -eq 1 ]; then
            open -a "FlClash" >/dev/null 2>&1 || true
            for i in $(seq 1 15); do
                if proxy_alive && tun_up; then break; fi
                sleep 1
            done
        fi
        return 1
    fi
    open -a "FlClash"
    for i in $(seq 1 30); do
        if proxy_alive && tun_up; then break; fi
        sleep 1
    done
    sleep 2
    if route_ok; then
        trace=$(curl -s --max-time 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)
        ip=$(echo "$trace" | grep '^ip=' | cut -d= -f2)
        wr=$(WEBRTC_POLICY="$flclash_policy" webrtc_status "$ip")
        case "$wr" in
            ok:*)
                save_webrtc_policy_file "$flclash_policy" || true
                echo "FIX:FlClash 域名与 STUN 规则已生效 ✓"
                return 0 ;;
            warn:*)
                save_webrtc_policy_file "$flclash_policy" || true
                echo "FIX:FlClash 规则已写入，但 STUN 状态未确认($wr)"
                return 0 ;;
        esac
    fi
    osascript -e 'tell application "FlClash" to quit' >/dev/null 2>&1
    for i in $(seq 1 15); do
        proxy_alive || break
        sleep 1
    done
    local rollback_result
    if ! rollback_result=$(flclash_repair rollback "$dir" "$backup" 2>&1); then
        echo "$rollback_result"
        open -a "FlClash" >/dev/null 2>&1 || true
        for i in $(seq 1 15); do
            if proxy_alive && tun_up; then break; fi
            sleep 1
        done
        echo "FIX:FlClash 回滚失败，请手动恢复备份 $backup"
        return 1
    fi
    open -a "FlClash"
    for i in $(seq 1 15); do
        if proxy_alive && tun_up; then break; fi
        sleep 1
    done
    echo "FIX:FlClash 验证失败，已回滚；请检查 fake-IP、代理组及节点 UDP 支持"
    return 1
}

# 一键修复:按项自动修复,每步输出结果
fix() {
    if [ "$PROXY_MODE" = "clash-verge" ]; then
        local policy_result
        if ! policy_result=$(clash_rules policy 2>&1); then
            echo "FIX:WebRTC 策略无效 ✗ $policy_result"
            return 1
        fi
        WEBRTC_POLICY="$policy_result"
    elif [ "$PROXY_MODE" = "flclash" ] && [ -n "${WEBRTC_POLICY:-}" ]; then
        case "$WEBRTC_POLICY" in
            proxy|reject) ;;
            *) echo "FIX:WebRTC 策略无效 ✗ WEBRTC_POLICY 只能是 proxy 或 reject"; return 1 ;;
        esac
    fi
    echo "FIX:开始一键修复"

    # A. 代理内核 + TUN
    if [ "$PROXY_MODE" = "clash-verge" ]; then
        if ! proxy_alive; then
            echo "FIX:正在启动 Clash Verge..."
            open -a "Clash Verge"
        fi
        for i in $(seq 1 40); do
            proxy_alive && tun_up && break
            sleep 1
        done
        if proxy_alive && tun_up; then
            echo "FIX:代理内核+TUN ✓"
        else
            V="$CLASH_DIR/verge.yaml"
            if [ -f "$V" ] && grep -q '^enable_tun_mode: false' "$V"; then
                echo "FIX:检测到 TUN 开关被关闭,正在恢复..."
                osascript -e 'tell application "Clash Verge" to quit' >/dev/null 2>&1
                sleep 3
                sed -i '' 's/^enable_tun_mode: false/enable_tun_mode: true/' "$V"
                open -a "Clash Verge"
                for i in $(seq 1 40); do
                    tun_up && break
                    sleep 1
                done
            fi
            if proxy_alive && tun_up; then
                echo "FIX:代理内核+TUN ✓(已恢复TUN开关)"
            else
                echo "FIX:代理内核/TUN ✗(请打开 Clash Verge 检查节点/线路)"
            fi
        fi
    elif [ "$PROXY_MODE" = "tag" ]; then
        app=$(proxy_app_name)
        TAG_VERGE_YAML="$HOME/Library/Application Support/com.tag.lab.v2/verge.yaml"
        if ! proxy_alive && [ -n "$app" ]; then
            echo "FIX:正在启动 $app..."
            open -a "$app" >/dev/null 2>&1
        fi
        # 若 TAGv2 配置中虚拟网卡已被重置关闭,无需空等 40 秒,先等最多 8 秒即进入恢复流程
        tag_wait=40
        [ -f "$TAG_VERGE_YAML" ] && grep -q '^enable_tun_mode: false' "$TAG_VERGE_YAML" && tag_wait=8
        for i in $(seq 1 "$tag_wait"); do
            proxy_alive && tun_up && break
            sleep 1
        done
        if proxy_alive && tun_up; then
            echo "FIX:代理内核+TUN ✓"
        else
            if [ -f "$TAG_VERGE_YAML" ] && grep -q '^enable_tun_mode: false' "$TAG_VERGE_YAML"; then
                echo "FIX:检测到 TAG 虚拟网卡开关被关闭,正在恢复..."
                [ -n "$app" ] && osascript -e "tell application \"$app\" to quit" >/dev/null 2>&1
                sleep 3
                sed -i '' 's/^enable_tun_mode: false/enable_tun_mode: true/' "$TAG_VERGE_YAML"
                [ -n "$app" ] && open -a "$app" >/dev/null 2>&1
                for i in $(seq 1 40); do
                    proxy_alive && tun_up && break
                    sleep 1
                done
            fi
            if proxy_alive && tun_up; then
                echo "FIX:代理内核+TUN ✓(已恢复虚拟网卡开关)"
            else
                echo "FIX:代理内核/TUN ✗(请打开 ${app:-TAG} 开启虚拟网卡模式并检查节点)"
            fi
        fi
    else
        app=$(proxy_app_name)
        if ! proxy_alive && [ -n "$app" ]; then
            echo "FIX:正在启动 $app..."
            open -a "$app" >/dev/null 2>&1
        fi
        for i in $(seq 1 40); do
            proxy_alive && tun_up && break
            sleep 1
        done
        if proxy_alive && tun_up; then
            echo "FIX:代理内核+TUN ✓"
        else
            echo "FIX:代理内核/TUN ✗(请打开 $(proxy_name) 手动检查节点/线路及TUN模式)"
        fi
    fi

    # B. 时区/IPv6/DNS缓存/保镖(需管理员权限,会弹一次密码框)
    local fix_failed=0 v6_scan_ok=1 v6_svc v6_sq v6_as
    tz=$(readlink /etc/localtime 2>/dev/null)
    guard_state=$(bodyguard_status)
    adminCmds=""
    [ "$tz" != "/var/db/timezone/zoneinfo/$TZ_TARGET" ] && adminCmds="${adminCmds}/usr/sbin/systemsetup -settimezone $TZ_TARGET; "
    if declare -F _ipv6_scan >/dev/null 2>&1; then
        _ipv6_scan || v6_scan_ok=0
        if [ "$v6_scan_ok" -eq 1 ] && [ "${#_IPV6_OPEN_SERVICES[@]}" -gt 0 ]; then
            for v6_svc in "${_IPV6_OPEN_SERVICES[@]}"; do
                case "$v6_svc" in *[$'\r\n']*) continue ;; esac
                v6_sq="'${v6_svc//\'/\'\\\'\'}'"
                v6_as="${v6_sq//\\/\\\\}"
                v6_as="${v6_as//\"/\\\"}"
                adminCmds="${adminCmds}networksetup -setv6off $v6_as; "
            done
        fi
    else
        v6=$(networksetup -getinfo Wi-Fi 2>/dev/null | grep -i '^IPv6:')
        echo "$v6" | grep -qi 'off' || adminCmds="${adminCmds}networksetup -setv6off Wi-Fi; "
    fi
    if ! launchctl print system/local.claude-bodyguard >/dev/null 2>&1; then
        adminCmds="${adminCmds}if [ ! -f /Library/LaunchDaemons/local.claude-bodyguard.plist ]; then cp -X $HOME/.local/bin/local.claude-bodyguard.plist /Library/LaunchDaemons/ || exit 1; fi; /usr/bin/xattr -d com.apple.quarantine /Library/LaunchDaemons/local.claude-bodyguard.plist 2>/dev/null || true; chown root:wheel /Library/LaunchDaemons/local.claude-bodyguard.plist || exit 1; chmod 644 /Library/LaunchDaemons/local.claude-bodyguard.plist || exit 1; launchctl bootstrap system /Library/LaunchDaemons/local.claude-bodyguard.plist || exit 1; launchctl print system/local.claude-bodyguard >/dev/null 2>&1 || exit 1; "
    fi
    case "$guard_state" in
        fail:客户端不一致*)
            case "$PROXY_MODE" in
                tag|clash-verge|clash-party|flclash|bettbox|shadowrocket|sing-box|clashx|surge|auto)
                    adminCmds="${adminCmds}/usr/bin/sed -i '' 's/^MODE=\"[^\"]*\"/MODE=\"$PROXY_MODE\"/' '/Library/Application Support/claude-switcher/claude-bodyguard.sh' || exit 1; chown root:wheel '/Library/Application Support/claude-switcher/claude-bodyguard.sh' || exit 1; chmod 755 '/Library/Application Support/claude-switcher/claude-bodyguard.sh' || exit 1; "
                    ;;
            esac
            ;;
    esac
    if [ -n "$adminCmds" ]; then
        adminCmds="${adminCmds}dscacheutil -flushcache; killall -HUP mDNSResponder"
        echo "FIX:修复时区/IPv6/DNS/保镖(需要密码)..."
        if osascript <<ASEOF >/dev/null 2>&1
do shell script "$adminCmds" with prompt "一键修复需要管理员权限" with administrator privileges
ASEOF
        then
            echo "FIX:时区/IPv6/DNS/保镖 ✓"
        else
            echo "FIX:时区/IPv6/保镖 ✗(取消或失败)"
        fi
    else
        echo "FIX:时区/IPv6/保镖 无需修复 ✓"
    fi
    if [ "$v6_scan_ok" -eq 0 ]; then
        echo "FIX:IPv6 ✗ 未识别到以太网或 Wi-Fi 网络服务,无法自动关闭 IPv6"
        fix_failed=1
    fi

    # B3. Claude 客户端单独设英文(用户级,无需密码;系统首选语言已是英文则跳过)
    syslang=$(defaults read -g AppleLanguages 2>/dev/null | sed -n '2p' | tr -d ' ,"')
    if ! defaults read com.anthropic.claudefordesktop AppleLanguages 2>/dev/null | grep -q 'en-US' && [[ "$syslang" != en* ]]; then
        defaults write com.anthropic.claudefordesktop AppleLanguages -array en-US
        echo "FIX:Claude 客户端语言 → en-US ✓(重启 Claude 后生效)"
    fi

    # B4. 地区格式(用户级,无需密码)
    locale=$(defaults read -g AppleLocale 2>/dev/null)
    if [ "$locale" != "$LOCALE_TARGET" ]; then
        defaults write -g AppleLocale "$LOCALE_TARGET"
        echo "FIX:地区格式 → $LOCALE_TARGET ✓"
    fi

    # B2. 更新全局脚本并检查运行规则;写入失败或未加载均不能报成功。全局模式下须同时满足 TUN 在线才算全部流量走代理。
    if [ "$PROXY_MODE" = "clash-verge" ] && [ "$(clash_mode)" = "global" ]; then
        if tun_up; then
            echo "FIX:全局模式,置顶规则不适用(全部流量已走代理) ✓"
        else
            echo "FIX:置顶规则 ✗ 全局模式但 TUN 未在线(流量未接管)"
        fi
    elif [ "$PROXY_MODE" = "clash-verge" ]; then
        echo "FIX:写入全局扩展脚本(保留已有 main 与无关配置)..."
        local rules_result
        if ! rules_result=$(write_merge_rules 2>&1); then
            echo "FIX:置顶规则 ✗ $rules_result"
            return 1
        fi
        osascript -e 'tell application "Clash Verge" to quit' >/dev/null 2>&1
        sleep 3
        open -a "Clash Verge"
        for i in $(seq 1 40); do tun_up && break; sleep 1; done
        local loaded=0
        for i in $(seq 1 5); do
            if rules_result=$(clash_rules verify 2>&1); then loaded=1; break; fi
            sleep 1
        done
        if [ "$loaded" -ne 1 ]; then
            echo "FIX:置顶规则 ✗ 未验证内核加载:$rules_result"
            echo "FIX:请检查全局扩展脚本是否启用、代理组是否存在，以及节点 UDP 支持"
            return 1
        fi
        echo "FIX:置顶规则 ✓ 已验证内核实际加载"
    elif [ "$PROXY_MODE" = "tag" ]; then
        local tmode
        tmode=$(tag_mode 2>/dev/null)
        if [ "$tmode" = "global" ]; then
            if tun_up; then
                echo "FIX:TAG 内核已处于全局模式(全部流量已走代理) ✓"
            else
                echo "FIX:置顶规则 ✗ TAG 全局模式但 TUN 未在线(流量未接管)"
            fi
        else
            echo "FIX:TAG 内核处于 ${tmode:-未知} 模式，正在同步为全局模式防 WebRTC 泄漏..."
            if tag_set_global; then
                sleep 1
                echo "FIX:TAG 内核已成功同步为全局模式 ✓"
            else
                echo "FIX:TAG 内核控制接口未响应 ✗"
                if ! route_ok; then
                    echo "FIX:置顶规则 ✗ 请在 $(proxy_name) 中自行添加 DOMAIN-SUFFIX 置顶规则"
                fi
            fi
        fi
    elif [ "$PROXY_MODE" = "clash-party" ]; then
        local cp_fix_rule
        cp_fix_rule=$(clash_party_rules_status)
        case "$cp_fix_rule" in
            ok:*) echo "FIX:置顶规则 ✓ (${cp_fix_rule#ok:})" ;;
            *) echo "FIX:置顶规则 ✗ ${cp_fix_rule#fail:}" ;;
        esac
    elif [ "$PROXY_MODE" = "flclash" ]; then
        fix_flclash || fix_failed=1
    elif ! route_ok; then
        echo "FIX:置顶规则 ✗ 请在 $(proxy_name) 中自行添加 DOMAIN-SUFFIX 置顶规则"
    fi

    # C. 复测与日常审计共用判断，空结果、非零退出、TUN 未在线及国家异常不会冒充代理成功。
    local wrtrace wrip wrloc
    if ! tun_up; then
        echo "FIX:WebRTC ✗ TUN未在线(未验证代理UDP)"
        fix_failed=1
    else
        wrtrace=$(curl -s --max-time 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)
        wrip=$(printf '%s\n' "$wrtrace" | grep '^ip=' | cut -d= -f2)
        wrloc=$(printf '%s\n' "$wrtrace" | grep '^loc=' | cut -d= -f2)
        if [ -z "$wrip" ] || [ "$wrloc" != "$COUNTRY_TARGET" ]; then
            echo "FIX:WebRTC ✗ 出口异常(${wrloc:-未知},期望$COUNTRY_TARGET)"
            fix_failed=1
        else
            wr=$(webrtc_status "$wrip")
            case "$wr" in
                ok:*) echo "FIX:WebRTC ✓ ${wr#ok:}" ;;
                warn:*) echo "FIX:WebRTC ! ${wr#warn:}" ;;
                *) echo "FIX:WebRTC ✗ ${wr#fail:}"; fix_failed=1 ;;
            esac
        fi
    fi

    # D. 出口IP最终验证
    sleep 2
    trace=$(curl -s --max-time 8 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)
    ip=$(echo "$trace" | grep '^ip=' | cut -d= -f2)
    loc=$(echo "$trace" | grep '^loc=' | cut -d= -f2)
    if [ "$loc" = "$COUNTRY_TARGET" ]; then
        echo "FIX:出口IP ✓ ($ip/$loc)"
    else
        echo "FIX:出口IP ✗ (${ip:-无}/${loc:-未知},期望$COUNTRY_TARGET) — 可能是节点故障,请到 $(proxy_name) 里换条线路"
    fi
    echo "FIX:修复流程结束"
    return "$fix_failed"
}

# 更换代理客户端:写入 ~/.claude-switcher/config.env(兼容显式指定 CLAUDE_SWITCHER_CORE 的旧测试)
set_client() {
    mode="${1:-}"
    local gui_mode=0
    [ "${2:-}" = "--gui" ] && gui_mode=1
    case "$mode" in
        tag|clash-verge|clash-party|flclash|bettbox|shadowrocket|sing-box|clashx|surge|auto) ;;
        *) echo "FAIL:用法: claude-switch.sh set-client <tag|clash-verge|clash-party|flclash|bettbox|shadowrocket|sing-box|clashx|surge|auto>"; return 1 ;;
    esac
    if [ -e /var/run/claude-switcher-nic-lock/state.json ] && [ "$mode" != "$PROXY_MODE" ]; then
        echo "FAIL:物理网卡硬锁当前处于开启状态；切换代理客户端前请先关闭物理网卡硬锁，以免新客户端被阻断联网"
        return 1
    fi
    PROXY_MODE="$mode"
    save_runtime_config || { echo "FAIL:写入配置失败"; return 1; }
    if [ -n "${CLAUDE_SWITCHER_CORE:-}" ] && [ -f "$CLAUDE_SWITCHER_CORE" ] && [ -w "$CLAUDE_SWITCHER_CORE" ]; then
        sed -i '' "s|^PROXY_MODE=\"[^\"]*\"|PROXY_MODE=\"$mode\"|" "$CLAUDE_SWITCHER_CORE" || { echo "FAIL:写入失败"; return 1; }
        grep -q "^PROXY_MODE=\"$mode\"" "$CLAUDE_SWITCHER_CORE" || { echo "FAIL:校验失败"; return 1; }
    fi
    echo "OK:代理客户端已设为 $mode"
    guard_state=$(bodyguard_status)
    if [ "$gui_mode" -eq 1 ]; then
        case "$guard_state" in
            fail:客户端不一致*)
                if sync_bodyguard_mode "$mode"; then
                    echo "OK:系统保镖守护已同步为 $mode"
                    guard_state=$(bodyguard_status)
                fi
                ;;
        esac
    fi
    case "$guard_state" in
        fail:未安装) echo "INFO:保镖尚未安装,checkdetail 会提示未安装" ;;
        fail:*) echo "WARN:保镖校验未通过(${guard_state#fail:});请点击「一键修复」或重新运行安装器同步 root 守护脚本(需管理员权限),完成前不要启动 Claude" ;;
    esac
    echo "INFO:重新运行 checkdetail 生效;非 Clash 客户端请在应用内自行添加 Claude 域名置顶规则"
    return 0
}

# 只读输出当前代理客户端(供 UI 下拉高亮),同时列出全部支持项
get_client() {
    echo "client=$PROXY_MODE"
    echo "clients=tag,clash-verge,clash-party,flclash,bettbox,shadowrocket,sing-box,clashx,surge"
}

# 地区自适应:按当前出口国家一键重设 国家/时区/地区格式(换了国家节点后运行)
set_region() {
    local geo gfile ctry ntz src nlocale rc
    gfile=$(mktemp "${TMPDIR:-/tmp}/claude-geo.XXXXXX" 2>/dev/null) || gfile=""
    GEO_DIAG_FILE="$gfile"
    geo=$(geo_lookup); rc=$?
    if [ -n "$gfile" ]; then
        GEO_DIAG=$(tr '\n' ';' < "$gfile" 2>/dev/null | sed 's/;$//')
        rm -f "$gfile"
    else
        GEO_DIAG=""
    fi
    unset GEO_DIAG_FILE
    if [ "$rc" -ne 0 ] || [ -z "$geo" ] || [ "${geo%%|*}" = "" ]; then
        echo "FAIL:所有出口探测源均失败(${GEO_DIAG:-无诊断信息})"
        echo "INFO:请确认代理已开启;若代理规则把 ipinfo/ipapi 判直连,可改为手动设置或稍后重试"
        return 1
    fi
    ctry=${geo%%|*}; geo=${geo#*|}
    ntz=${geo%%|*}; src=${geo#*|}
    if [ "$ctry" = "CN" ]; then
        echo "FAIL:出口国家为 CN(来源 $src),已中止;请先切换节点再重试"
        return 1
    fi
    [ -n "$ntz" ] || ntz=$(default_tz_for "$ctry")
    [ "$src" = "cloudflare" ] && echo "INFO:时区使用国家默认(可手动改)"
    nlocale=$(locale_for "$ctry")

    # 写入运行配置到 ~/.claude-switcher/config.env(保持核心脚本自身不被改写)
    COUNTRY_TARGET="$ctry"; TZ_TARGET="$ntz"; LOCALE_TARGET="$nlocale"
    save_runtime_config || { echo "FAIL:写入配置失败"; return 1; }

    # 地区格式(用户级,无需密码)
    defaults write -g AppleLocale "$nlocale"

    # 时区(需管理员权限,会弹一次授权框);看门狗脚本在 root 目录下,顺道用同一次授权同步目标值
    WD="/Library/Application Support/claude-switcher/tz-watchdog.sh"
    adminCmds="/usr/sbin/systemsetup -settimezone $ntz"
    wdsync=0
    if [ -f "$WD" ] && [ ! -w "$WD" ]; then
        adminCmds="$adminCmds; /usr/bin/sed -i '' 's|^TARGET=.*|TARGET=$ntz|' '$WD'"
        wdsync=1
    fi
    if ! osascript <<ASEOF >/dev/null 2>&1
do shell script "$adminCmds" with prompt "set-region 需要管理员权限以锁定时区" with administrator privileges
ASEOF
    then
        echo "FAIL:时区设置被取消或失败(国家/地区格式已更新为 $ctry/$nlocale)"
        return 1
    fi
    # 看门狗目标同步兜底(可写的老版本安装直接 sed;失败则提示运行安装器刷新)
    if [ -f "$WD" ] && [ "$wdsync" -eq 0 ]; then
        sed -i '' "s|^TARGET=.*|TARGET=$ntz|" "$WD" 2>/dev/null || echo "WARN:看门狗目标未同步,请运行安装器刷新"
    fi

    echo "OK:region=$ctry tz=$ntz locale=$nlocale source=$src"
}

# 应用内/命令行更新:拉取自有 main,SHA256 校验+config.env 持久化+自检+按需重编 App/同步守护+trap 失败回滚
# --check 只检查不写入;--auto 供 LaunchAgent 每12小时调用(静默写 update.log);--gui 供界面「立即更新」调用
replace_app_bundle() {
    local source="$1" target="$2" parent="${2%/*}" stage old=0
    mkdir -p "$parent" 2>/dev/null || true
    stage=$(mktemp -d "$parent/.claude-switcher.XXXXXXXX") || return 1
    if ! ditto "$source" "$stage/new.app" || ! codesign --verify --deep --strict "$stage/new.app" >/dev/null 2>&1; then
        rm -rf "$stage"
        return 1
    fi
    if [ -e "$target" ]; then
        if ! mv "$target" "$stage/previous.app"; then
            rm -rf "$stage"
            return 1
        fi
        old=1
    fi
    if ! mv "$stage/new.app" "$target"; then
        [ "$old" -eq 1 ] && mv "$stage/previous.app" "$target" 2>/dev/null
        rm -rf "$stage"
        return 1
    fi
    chmod -R u+rwX,go+rX "$target" 2>/dev/null || true
    /usr/bin/xattr -dr com.apple.quarantine "$target" 2>/dev/null || true
    touch "$target" 2>/dev/null || true
    if [ "$target" = "/Applications/Claude Switcher.app" ]; then
        /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$target" >/dev/null 2>&1 || true
    fi
    rm -rf "$stage" 2>/dev/null || true
    return 0
}

update_lock_acquire() {
    [ "${UPDATE_LOCK_HELD:-0}" -eq 1 ] && return 0
    local lockdir="$BASE/update.lock" lockpid
    mkdir -p "$BASE" 2>/dev/null || true
    if mkdir "$lockdir" 2>/dev/null; then
        echo "$$" > "$lockdir/pid"
        UPDATE_LOCK_HELD=1
        return 0
    fi
    if [ -f "$lockdir/pid" ]; then
        lockpid=$(cat "$lockdir/pid" 2>/dev/null)
        if [ -n "$lockpid" ] && ! kill -0 "$lockpid" 2>/dev/null; then
            rm -rf "$lockdir" 2>/dev/null
            if mkdir "$lockdir" 2>/dev/null; then
                echo "$$" > "$lockdir/pid"
                UPDATE_LOCK_HELD=1
                return 0
            fi
        fi
    fi
    echo "FAIL:另一个更新进程正在运行，请稍后重试"
    return 1
}

update_lock_release() {
    if [ "${UPDATE_LOCK_HELD:-0}" -eq 1 ]; then
        rm -rf "$BASE/update.lock" 2>/dev/null || true
        UPDATE_LOCK_HELD=0
    fi
}

# 原子安装脚本文件:先写同目录临时文件,再 rename 覆盖目标。
# 绝不能直接 cp 覆盖目标:更新时正在运行的 bash 持有旧脚本的 fd,并按字节偏移继续读后续语句,
# 若用 cp 原地覆盖同一 inode(截断后重写),bash 会从新内容中间开始解析。
install_staged() {  # $1=源文件 $2=目标文件
    _src="$1"; _dst="$2"
    _stage="$(dirname "$_dst")/.$(basename "$_dst").new.$$"
    if ! cp "$_src" "$_stage"; then rm -f "$_stage"; return 1; fi
    chmod +x "$_stage" 2>/dev/null
    if ! mv -f "$_stage" "$_dst"; then rm -f "$_stage"; return 1; fi
    return 0
}

# Serialized into the authorized root update script. Keep the previous schedule
# in a protected same-directory staging area until the new service is verified.
replace_bodyguard_schedule() {
    local source="$1" expected="$2" target="$3" stage had_old=0
    [ ! -L "$target" ] && { [ ! -e "$target" ] || [ -f "$target" ]; } || return 1
    stage=$(mktemp -d "${target%/*}/.claude-bodyguard.XXXXXXXX") || return 1
    if [ -f "$target" ]; then
        cp -X "$target" "$stage/previous.plist" || { rm -rf "$stage"; return 1; }
        had_old=1
    fi
    if ! cp -X "$source" "$stage/new.plist" ||
       ! verify_sha256 "$stage/new.plist" "$expected" ||
       ! chown root:wheel "$stage/new.plist" || ! chmod 644 "$stage/new.plist" ||
       ! mv -f "$stage/new.plist" "$target"; then
        rm -rf "$stage"; return 1
    fi
    launchctl bootout system/local.claude-bodyguard 2>/dev/null || true
    if launchctl bootstrap system "$target" && launchctl print system/local.claude-bodyguard >/dev/null 2>&1; then
        rm -rf "$stage"; return 0
    fi
    launchctl bootout system/local.claude-bodyguard 2>/dev/null || true
    if [ "$had_old" -eq 1 ]; then
        if ! mv -f "$stage/previous.plist" "$target"; then
            echo "保镖调度恢复失败，原配置保留在 $stage/previous.plist" >&2
            return 1
        fi
        if ! launchctl bootstrap system "$target" || ! launchctl print system/local.claude-bodyguard >/dev/null 2>&1; then
            echo '原保镖调度配置已恢复，但服务未能重新注册，请运行安装器恢复' >&2
        fi
    else
        rm -f "$target"
    fi
    rm -rf "$stage"
    return 1
}

self_update() {
    auto=0; check=0; gui=0
    case "${1:-}" in
        '') ;;
        --auto) auto=1 ;;
        --check) check=1 ;;
        --gui) gui=1 ;;
        *) echo "FAIL:用法: claude-switch.sh update [--check|--auto|--gui]"; return 1 ;;
    esac
    # 路径全部从脚本自身位置推导,兼容旧版 LaunchDaemon(root) 混跑时 $HOME 不可靠的场景
    BIN=$(cd "$(dirname "$0")" && pwd)
    UHOME="${BIN%/.local/bin}"
    [ "$UHOME" = "$BIN" ] && UHOME="$HOME"
    if [ "$auto" -eq 1 ]; then
        mkdir -p "$BASE"
        exec >>"$BASE/update.log" 2>&1
        echo "# $(date '+%F %T') update --auto 开始"
    fi

    # 写入类更新必须先拿互斥锁,防止后台 --auto 与手动/界面 --gui 并发踩踏
    if [ "$check" -eq 0 ]; then
        update_lock_acquire || return 1
    fi

    UPDATE_COMMITTED=0
    core_replaced=0; had_core=0
    stun_replaced=0; had_stun=0
    wrapper_replaced=0; had_wrapper=0
    cfg_replaced=0; had_cfg=0
    tmpd=""

    rollback_update() {
        local rc=0
        if [ "${core_replaced:-0}" -eq 1 ]; then
            if [ "${had_core:-0}" -eq 1 ] && [ -f "$BIN/claude-switch.sh.bak" ]; then
                install_staged "$BIN/claude-switch.sh.bak" "$BIN/claude-switch.sh" || rc=1
            else
                rm -f "$BIN/claude-switch.sh" 2>/dev/null || true
            fi
            core_replaced=0
        fi
        if [ "${stun_replaced:-0}" -eq 1 ]; then
            if [ "${had_stun:-0}" -eq 1 ] && [ -f "$BASE/stun-probe.py.bak" ]; then
                install_staged "$BASE/stun-probe.py.bak" "$BASE/stun-probe.py" || rc=1
            else
                rm -f "$BASE/stun-probe.py" 2>/dev/null || true
            fi
            rm -f "$BASE/stun-probe.py.bak" 2>/dev/null || true
            stun_replaced=0
        fi
        if [ "${wrapper_replaced:-0}" -eq 1 ]; then
            if [ "${had_wrapper:-0}" -eq 1 ] && [ -f "$BIN/claude.bak" ]; then
                install_staged "$BIN/claude.bak" "$BIN/claude" || rc=1
            else
                rm -f "$BIN/claude" 2>/dev/null || true
            fi
            rm -f "$BIN/claude.bak" 2>/dev/null || true
            wrapper_replaced=0
        fi
        if [ "${cfg_replaced:-0}" -eq 1 ]; then
            if [ "${had_cfg:-0}" -eq 1 ] && [ -f "$CONFIG_ENV.bak" ]; then
                cp "$CONFIG_ENV.bak" "$CONFIG_ENV" 2>/dev/null || true
            else
                rm -f "$CONFIG_ENV" 2>/dev/null || true
            fi
            rm -f "$CONFIG_ENV.bak" 2>/dev/null || true
            cfg_replaced=0
        fi
        return $rc
    }

    cleanup_update() {
        if [ "${UPDATE_COMMITTED:-0}" -ne 1 ]; then
            rollback_update || true
        else
            rm -f "$BASE/stun-probe.py.bak" "$BIN/claude.bak" "$CONFIG_ENV.bak" 2>/dev/null || true
        fi
        [ -n "${tmpd:-}" ] && rm -rf "$tmpd" 2>/dev/null || true
        tmpd=""
        update_lock_release
    }

    if [ "$check" -eq 0 ]; then
        trap 'cleanup_update' EXIT
        trap 'cleanup_update; exit 130' INT
        trap 'cleanup_update; exit 143' TERM
    fi

    tmpd=$(mktemp -d) || { echo "FAIL:无法创建临时目录"; cleanup_update; return 1; }
    if ! curl -fsSL --max-time 30 "https://codeload.github.com/$UPDATE_REPOSITORY/zip/refs/heads/$UPDATE_BRANCH" -o "$tmpd/main.zip" \
        || ! unzip -q "$tmpd/main.zip" -d "$tmpd" 2>/dev/null; then
        echo "FAIL:下载或解压失败(网络问题,稍后再试)"; cleanup_update; return 1
    fi
    NEW="$tmpd/${UPDATE_REPOSITORY##*/}-$UPDATE_BRANCH"
    if [ ! -f "$NEW/core/claude-switch.sh" ]; then
        echo "FAIL:远程包结构异常,已中止"; cleanup_update; return 1
    fi

    # 清单与工件来自同一归档，避免 main 在两次下载间更新；信任根为自有 GitHub 仓库 HTTPS。
    if [ ! -s "$NEW/SHA256SUMS" ]; then
        echo "FAIL:无法获取校验清单(SHA256SUMS),已中止"; cleanup_update; return 1
    fi
    bad=0; saw_core=0; saw_stun=0; saw_wrapper=0; saw_app=0; saw_build=0; saw_guard_plist=0; bg_plist_sha=""
    while read -r sum rel; do
        [ -z "$sum" ] && continue
        [ "$rel" = "core/claude-switch.sh" ] && saw_core=1
        [ "$rel" = "core/stun-probe.py" ] && saw_stun=1
        [ "$rel" = "core/claude-wrapper.sh" ] && saw_wrapper=1
        [ "$rel" = "app/main.swift" ] && saw_app=1
        [ "$rel" = "scripts/build-app.sh" ] && saw_build=1
        if [ "$rel" = "daemons/local.claude-bodyguard.plist" ]; then
            saw_guard_plist=1; bg_plist_sha="$sum"
        fi
        if [ ! -f "$NEW/$rel" ] || [ "$(shasum -a 256 "$NEW/$rel" | awk '{print $1}')" != "$sum" ]; then
            bad=1; break
        fi
    done < "$NEW/SHA256SUMS"
    if [ "$bad" -eq 1 ] || [ "$saw_core" -ne 1 ] \
        || { [ -f "$NEW/core/stun-probe.py" ] && [ "$saw_stun" -ne 1 ]; } \
        || { [ -f "$NEW/core/claude-wrapper.sh" ] && [ "$saw_wrapper" -ne 1 ]; } \
        || { [ -f "$NEW/app/main.swift" ] && [ "$saw_app" -ne 1 ]; } \
        || { [ -f "$NEW/scripts/build-app.sh" ] && [ "$saw_build" -ne 1 ]; } \
        || { [ -f "$NEW/daemons/local.claude-bodyguard.plist" ] && [ "$saw_guard_plist" -ne 1 ]; }; then
        echo "FAIL:工件校验失败,已中止(不排除网络篡改,可稍后重试或手动 update)"; cleanup_update; return 1
    fi

    # 读取现有运行配置:优先继承当前核心变量与 config.env,老版本从已安装脚本头部与守护脚本兜底读取
    candidate="$NEW/core/claude-switch.sh"
    APPDIR="/Library/Application Support/claude-switcher"
    PM="${PROXY_MODE:-}"; PG="${PROXY_GROUP:-}"; CT="${COUNTRY_TARGET:-}"
    TZV="${TZ_TARGET:-}"; LCT="${LOCALE_TARGET:-}"
    if [ -f "$CONFIG_ENV" ]; then
        get_env_cfg() { grep "^$1=\"" "$CONFIG_ENV" | head -1 | cut -d'"' -f2; }
        [ -n "$(get_env_cfg PROXY_MODE)" ] && PM=$(get_env_cfg PROXY_MODE)
        [ -n "$(get_env_cfg PROXY_GROUP)" ] && PG=$(get_env_cfg PROXY_GROUP)
        [ -n "$(get_env_cfg COUNTRY_TARGET)" ] && CT=$(get_env_cfg COUNTRY_TARGET)
        [ -n "$(get_env_cfg TZ_TARGET)" ] && TZV=$(get_env_cfg TZ_TARGET)
        [ -n "$(get_env_cfg LOCALE_TARGET)" ] && LCT=$(get_env_cfg LOCALE_TARGET)
    fi
    if [ -f "$BIN/claude-switch.sh" ]; then
        get_cfg() { grep "^$1=\"" "$BIN/claude-switch.sh" | head -1 | cut -d'"' -f2; }
        [ -z "$PM" ] && PM=$(get_cfg PROXY_MODE)
        [ -z "$PG" ] && PG=$(get_cfg PROXY_GROUP)
        [ -z "$CT" ] && CT=$(get_cfg COUNTRY_TARGET)
        [ -z "$TZV" ] && TZV=$(get_cfg TZ_TARGET)
        [ -z "$LCT" ] && LCT=$(get_cfg LOCALE_TARGET)
    fi
    if [ -z "$TZV" ] && [ -f "$APPDIR/tz-watchdog.sh" ]; then
        TZV=$(sed -n 's/^TARGET="\([^"]*\)".*/\1/p' "$APPDIR/tz-watchdog.sh" | head -1)
    fi
    if [ -z "$TZV" ]; then
        [ -n "$CT" ] && TZV=$(default_tz_for "$CT")
        [ -z "$TZV" ] && TZV="America/New_York"
    fi

    # 跳过判断:已迁移 config.env 时直接比对字节,老版本剔除头部5个配置行后比对;并检查 stun-probe/App/守护
    strip_cfg() { grep -vE '^(PROXY_MODE|PROXY_GROUP|COUNTRY_TARGET|TZ_TARGET|LOCALE_TARGET)="' "$1"; }
    core_changed=0
    if [ ! -f "$BIN/claude-switch.sh" ]; then
        core_changed=1
    elif [ -f "$CONFIG_ENV" ]; then
        cmp -s "$BIN/claude-switch.sh" "$NEW/core/claude-switch.sh" || core_changed=1
    elif ! diff <(strip_cfg "$BIN/claude-switch.sh") <(strip_cfg "$NEW/core/claude-switch.sh") >/dev/null 2>&1; then
        core_changed=1
    fi

    stun_changed=0
    if [ -f "$NEW/core/stun-probe.py" ]; then
        if [ ! -f "$BASE/stun-probe.py" ] || ! cmp -s "$BASE/stun-probe.py" "$NEW/core/stun-probe.py"; then
            stun_changed=1
        fi
    fi

    wrapper_changed=0
    if [ -f "$NEW/core/claude-wrapper.sh" ]; then
        if [ ! -e "$BIN/claude" ] && [ ! -L "$BIN/claude" ]; then
            wrapper_changed=1
        elif [ -f "$BIN/claude" ] && [ ! -L "$BIN/claude" ] && is_switcher_claude_wrapper "$BIN/claude"; then
            cmp -s "$BIN/claude" "$NEW/core/claude-wrapper.sh" || wrapper_changed=1
        fi
    fi

    APPDIR="/Library/Application Support/claude-switcher"
    DAEMON_DIR="${CLAUDE_SWITCHER_DAEMONS:-/Library/LaunchDaemons}"
    daemon_changed=0
    daemon_scripts_changed=0
    guard_plist_changed=0
    if [ -f "$APPDIR/claude-bodyguard.sh" ] || [ -f "$APPDIR/tz-watchdog.sh" ]; then
        [ -z "$PM" ] && PM="clash-verge"
        [ -z "$TZV" ] && TZV="America/New_York"
        sed -e "s|__HOME__|$UHOME|g" -e "s|__PROXY_MODE__|$PM|g" "$NEW/daemons/claude-bodyguard.sh" > "$tmpd/bg.new"
        sed -e "s|__HOME__|$UHOME|g" -e "s|__TZ_TARGET__|$TZV|g" "$NEW/daemons/tz-watchdog.sh" > "$tmpd/tz.new"
        if ! diff -q "$tmpd/bg.new" "$APPDIR/claude-bodyguard.sh" >/dev/null 2>&1 || \
           ! diff -q "$tmpd/tz.new" "$APPDIR/tz-watchdog.sh" >/dev/null 2>&1; then
            daemon_changed=1
            daemon_scripts_changed=1
        fi
        if [ -f "$NEW/daemons/local.claude-bodyguard.plist" ] &&
           ! cmp -s "$NEW/daemons/local.claude-bodyguard.plist" "$DAEMON_DIR/local.claude-bodyguard.plist"; then
            cp -X "$NEW/daemons/local.claude-bodyguard.plist" "$tmpd/bg.plist" || {
                echo "FAIL:无法暂存保镖调度配置"; cleanup_update; return 1;
            }
            guard_plist_changed=1
            daemon_changed=1
        fi
    fi

    APP_TARGET="${CLAUDE_SWITCHER_APP:-/Applications/Claude Switcher.app}"
    app_changed=0; remote_app_sha=""
    if [ -f "$NEW/app/main.swift" ] && [ "$auto" -eq 0 ]; then
        remote_app_sha=$(shasum -a 256 "$NEW/app/main.swift" | awk '{print $1}')
        if [ -e "$APP_TARGET" ] || [ -L "$APP_TARGET" ]; then
            installed_app_sha=$(/usr/libexec/PlistBuddy -c 'Print :ClaudeSwitcherSourceSHA256' "$APP_TARGET/Contents/Info.plist" 2>/dev/null)
            [ "$installed_app_sha" = "$remote_app_sha" ] || app_changed=1
        elif [ "$gui" -eq 1 ]; then
            app_changed=1
        fi
    fi

    if [ "$auto" -eq 1 ]; then
        if [ "$core_changed" -eq 0 ] && [ "$stun_changed" -eq 0 ] && [ "$wrapper_changed" -eq 0 ]; then
            UPDATE_COMMITTED=1; echo "OK:已是最新版本"; cleanup_update; return 0
        fi
    elif [ "$core_changed" -eq 0 ] && [ "$stun_changed" -eq 0 ] && [ "$wrapper_changed" -eq 0 ] && [ "$app_changed" -eq 0 ] && { [ "$daemon_changed" -eq 0 ] || { [ "$check" -eq 0 ] && [ "$gui" -eq 0 ]; }; }; then
        UPDATE_COMMITTED=1; echo "OK:已是最新版本"; cleanup_update; return 0
    fi

    # 只读检查:不备份、不写文件、不物化守护脚本、不触发自检/回滚
    if [ "$check" -eq 1 ]; then
        stamp=$(stat -f '%Sm' -t '%Y-%m-%d' "$NEW/core/claude-switch.sh" 2>/dev/null)
        [ -z "$stamp" ] && stamp=$(date '+%F')
        echo "INFO:发现新版本 $stamp"
        cleanup_update; return 0
    fi

    # 1. 若需更新 App,先在临时目录通过统一脚本编译并签名校验,确保失败时不改动任何已安装文件
    app_built=""
    need_admin_app=0
    if [ "$app_changed" -eq 1 ] && [ "$auto" -eq 0 ]; then
        if [ -L "$APP_TARGET" ]; then
            echo "FAIL:应用目标是符号链接,拒绝覆盖: $APP_TARGET"; cleanup_update; return 1
        fi
        if [ -e "$APP_TARGET" ]; then
            bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_TARGET/Contents/Info.plist" 2>/dev/null)
            if [ "$bundle_id" != "local.claude-switcher" ]; then
                echo "FAIL:目标不是 Claude 切换器,拒绝覆盖: $APP_TARGET"; cleanup_update; return 1
            fi
        fi
        if ! command -v swiftc >/dev/null 2>&1; then
            echo "FAIL:未检测到 swiftc,无法编译新版界面 App"; cleanup_update; return 1
        fi
        app_built="$tmpd/Claude Switcher.app"
        build_script="$NEW/scripts/build-app.sh"
        [ -f "$build_script" ] || build_script="$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)/scripts/build-app.sh"
        if ! /bin/bash "$build_script" "$NEW" "$app_built" "1.0" "$APP_TARGET/Contents/Resources/AppIcon.icns" >/dev/null 2>&1; then
            echo "FAIL:新版 App 编译或签名校验失败,已中止更新"; cleanup_update; return 1
        fi
        app_parent="${APP_TARGET%/*}"
        if [ ! -w "$app_parent" ] || { [ -e "$APP_TARGET" ] && [ ! -w "$APP_TARGET" ]; }; then
            need_admin_app=1
        fi
    fi

    # 2. 备份并更新核心脚本、用户态配置文件与 STUN 探针(核心脚本原样复制,保持与 SHA256SUMS 字节一致)
    if [ "$core_changed" -eq 1 ]; then
        if [ -f "$BIN/claude-switch.sh" ]; then
            if ! cp "$BIN/claude-switch.sh" "$BIN/claude-switch.sh.bak"; then
                echo "FAIL:备份现有核心脚本失败,已中止"; cleanup_update; return 1
            fi
            had_core=1
        fi
        # 必须原子替换:当前进程正在执行的就是该文件
        if ! install_staged "$candidate" "$BIN/claude-switch.sh"; then
            echo "FAIL:无法写入核心脚本,已自动回滚"; cleanup_update; return 1
        fi
        core_replaced=1
    fi

    if [ -n "$PM" ]; then
        if [ -f "$CONFIG_ENV" ]; then
            if ! cp "$CONFIG_ENV" "$CONFIG_ENV.bak"; then
                echo "FAIL:备份配置文件失败,已中止"; cleanup_update; return 1
            fi
            had_cfg=1
        fi
        PROXY_MODE="$PM"; PROXY_GROUP="$PG"; COUNTRY_TARGET="$CT"; TZ_TARGET="$TZV"; LOCALE_TARGET="$LCT"
        if ! save_runtime_config "$CONFIG_ENV"; then
            echo "FAIL:无法写入配置文件 $CONFIG_ENV"; cleanup_update; return 1
        fi
        cfg_replaced=1
    fi

    if [ "$stun_changed" -eq 1 ]; then
        if [ -f "$BASE/stun-probe.py" ]; then
            if ! cp "$BASE/stun-probe.py" "$BASE/stun-probe.py.bak"; then
                echo "FAIL:备份 STUN 探针失败,已中止"; cleanup_update; return 1
            fi
            had_stun=1
        fi
        if ! install_staged "$NEW/core/stun-probe.py" "$BASE/stun-probe.py"; then
            echo "FAIL:无法写入 STUN 探针,已自动回滚"; cleanup_update; return 1
        fi
        stun_replaced=1
    fi

    if [ "$wrapper_changed" -eq 1 ]; then
        if [ -f "$BIN/claude" ]; then
            if ! cp "$BIN/claude" "$BIN/claude.bak"; then
                echo "FAIL:备份 CLI 包装脚本失败,已中止"; cleanup_update; return 1
            fi
            had_wrapper=1
        fi
        if ! install_staged "$NEW/core/claude-wrapper.sh" "$BIN/claude"; then
            echo "FAIL:无法写入 CLI 包装脚本,已自动回滚"; cleanup_update; return 1
        fi
        wrapper_replaced=1
    fi

    # 3. 先跑更新后自检(在替换 App 或提权同步守护之前执行,保证自检失败时无需回滚系统目录与 App)
    # root(旧版 LaunchDaemon)下切回真实用户执行,避免 defaults 读到 root 的配置
    check_rc=0
    if [ "$(id -u)" -eq 0 ]; then
        owner=$(stat -f '%Su' "$UHOME" 2>/dev/null)
        if [ -n "$owner" ]; then out=$(sudo -H -u "$owner" "$BIN/claude-switch.sh" checkdetail 2>&1) || check_rc=$?; else out=""; check_rc=1; fi
    else
        out=$("$BIN/claude-switch.sh" checkdetail 2>&1) || check_rc=$?
    fi
    check_out="$out"
    if [ "$gui" -eq 1 ] && [ "$daemon_changed" -eq 1 ]; then
        check_out=$(printf '%s\n' "$out" | grep -v '^保镖=fail:客户端不一致')
    fi
    if [ "$check_rc" -ne 0 ] || [ -z "$out" ] || printf '%s\n' "$check_out" | grep -q '=fail'; then
        failed_items=$(printf '%s\n' "$check_out" | sed -n 's/=fail.*//p' | tr '\n' ',' | sed 's/,$//')
        fail_reason=""
        if [ -n "$failed_items" ]; then
            fail_reason="($failed_items)"
        elif [ "$check_rc" -ne 0 ]; then
            fail_reason="(退出码 $check_rc)"
        fi
        rollback_failed=0
        rollback_update || rollback_failed=1
        if [ "$rollback_failed" -ne 0 ]; then
            echo "FAIL:新版自检未通过${fail_reason},回滚失败;请从 $BIN/claude-switch.sh.bak 手动恢复"
        else
            echo "FAIL:新版自检未通过${fail_reason},已自动回滚"
        fi
        cleanup_update
        return 1
    fi

    # 4. 自检通过后,统一执行 App 替换与 root 守护进程同步(root 执行前二次校验临时文件 SHA256)
    daemon_updated=0
    app_updated=0
    if [ "$gui" -eq 1 ] && { [ "$daemon_changed" -eq 1 ] || [ "$need_admin_app" -eq 1 ]; }; then
        admin_script="$tmpd/admin-update.sh"
        {
            echo '#!/bin/bash'
            echo 'set -e'
            echo 'verify_sha256() { [ -f "$1" ] && [ "$(/usr/bin/shasum -a 256 "$1" | /usr/bin/awk '\''{print $1}'\'')" = "$2" ]; }'
            declare -f replace_app_bundle
            [ "$guard_plist_changed" -eq 1 ] && declare -f replace_bodyguard_schedule
            if [ "$need_admin_app" -eq 1 ]; then
                bin_sha=$(shasum -a 256 "$app_built/Contents/MacOS/ClaudeSwitcher" | awk '{print $1}')
                printf 'verify_sha256 %q %q\n' "$app_built/Contents/MacOS/ClaudeSwitcher" "$bin_sha"
                printf 'replace_app_bundle %q %q\n' "$app_built" "$APP_TARGET"
            fi
            if [ "$daemon_changed" -eq 1 ]; then
                bg_sha=$(shasum -a 256 "$tmpd/bg.new" | awk '{print $1}')
                tz_sha=$(shasum -a 256 "$tmpd/tz.new" | awk '{print $1}')
                printf 'verify_sha256 %q %q\n' "$tmpd/bg.new" "$bg_sha"
                printf 'verify_sha256 %q %q\n' "$tmpd/tz.new" "$tz_sha"
                if [ "$guard_plist_changed" -eq 1 ]; then
                    printf 'verify_sha256 %q %q\n' "$tmpd/bg.plist" "$bg_plist_sha"
                fi
                printf 'mkdir -p %q\n' "$APPDIR"
                if [ "$daemon_scripts_changed" -eq 1 ]; then
                    printf 'cp %q %q\n' "$tmpd/bg.new" "$APPDIR/claude-bodyguard.sh"
                    printf 'cp %q %q\n' "$tmpd/tz.new" "$APPDIR/tz-watchdog.sh"
                    printf 'chown root:wheel %q %q\n' "$APPDIR/claude-bodyguard.sh" "$APPDIR/tz-watchdog.sh"
                    printf 'chmod 755 %q %q\n' "$APPDIR/claude-bodyguard.sh" "$APPDIR/tz-watchdog.sh"
                    printf '/usr/bin/xattr -d com.apple.quarantine %q %q 2>/dev/null || true\n' "$APPDIR/claude-bodyguard.sh" "$APPDIR/tz-watchdog.sh"
                fi
                if [ "$guard_plist_changed" -eq 1 ]; then
                    printf 'mkdir -p %q\n' "$DAEMON_DIR"
                    printf 'replace_bodyguard_schedule %q %q %q\n' "$tmpd/bg.plist" "$bg_plist_sha" "$DAEMON_DIR/local.claude-bodyguard.plist"
                else
                    printf 'if [ -f %q ]; then launchctl bootout system/local.claude-bodyguard 2>/dev/null || true; launchctl bootstrap system %q; launchctl print system/local.claude-bodyguard >/dev/null 2>&1; fi\n' "$DAEMON_DIR/local.claude-bodyguard.plist" "$DAEMON_DIR/local.claude-bodyguard.plist"
                fi
                if [ "$daemon_scripts_changed" -eq 1 ]; then
                    printf 'if [ -f %q ]; then launchctl bootout system/local.tz-watchdog 2>/dev/null || true; launchctl bootstrap system %q; launchctl print system/local.tz-watchdog >/dev/null 2>&1; fi\n' "$DAEMON_DIR/local.tz-watchdog.plist" "$DAEMON_DIR/local.tz-watchdog.plist"
                fi
            fi
        } > "$admin_script"
        chmod 700 "$admin_script"
        if ! osascript - "$admin_script" <<'ASEOF' >/dev/null 2>&1
on run argv
    do shell script "/bin/bash " & quoted form of item 1 of argv with prompt "Claude 切换器更新需要管理员权限" with administrator privileges
end run
ASEOF
        then
            echo "FAIL:管理员授权取消或系统组件更新失败,已自动回滚用户态文件;请重新检查系统守护,必要时运行安装器恢复"
            cleanup_update
            return 1
        fi
        [ "$need_admin_app" -eq 1 ] && app_updated=1
        [ "$daemon_changed" -eq 1 ] && daemon_updated=1
    elif [ "$daemon_changed" -eq 1 ]; then
        echo "INFO:守护脚本或调度配置有更新,请运行 installer/安装.command 刷新(需要密码)"
    fi

    if [ -n "$app_built" ] && [ "$need_admin_app" -eq 0 ]; then
        if ! replace_app_bundle "$app_built" "$APP_TARGET"; then
            echo "FAIL:新版 App 替换失败,已自动回滚"
            cleanup_update
            return 1
        fi
        app_updated=1
    fi

    UPDATE_COMMITTED=1
    cleanup_update

    extras=""
    [ "$stun_changed" -eq 1 ] && extras="${extras}、STUN探针"
    [ "$wrapper_replaced" -eq 1 ] && extras="${extras}、CLI包装器"
    [ "$app_updated" -eq 1 ] && extras="${extras}、界面App"
    [ "$daemon_updated" -eq 1 ] && extras="${extras}、守护进程"
    if [ -n "$extras" ]; then
        echo "OK:核心脚本更新完成 $(date '+%Y-%m-%d')（已同步更新：${extras#、}）"
    else
        echo "OK:核心脚本更新完成 $(date '+%Y-%m-%d')；App 与系统守护由安装器更新"
    fi
    return 0
}

# 设备指纹体检:字体地区特征 + GPU/虚拟机特征(Canvas/WebGL 由 Web 检测页覆盖)
fingerprint() {
    echo "# 设备指纹体检 $(date '+%F %T')"
    hits=""
    for d in /Library/Fonts "$HOME/Library/Fonts"; do
        [ -d "$d" ] || continue
        while IFS= read -r f; do
            b=$(basename "$f" | tr '[:upper:]' '[:lower:]')
            case "$b" in
                *simsun*|*simhei*|*simkai*|*simfang*|*msyh*|*msjh*|*dengxian*|*wqy*|*fzshu*|*fzkai*|*fzhei*|*fangsong*) hits="$hits $b" ;;
            esac
        done < <(find "$d" -type f \( -iname '*.ttf' -o -iname '*.ttc' -o -iname '*.otf' \) 2>/dev/null)
    done
    if [ -n "$hits" ]; then
        echo "字体=warn:检测到地区特征字体:${hits# }"
        echo "建议=上述字体通常随中文办公软件安装,美区环境很少出现;不用的可在字体册停用"
    else
        echo "字体=ok:未发现中文办公字体(仅系统自带字体)"
    fi

    gpu=$(system_profiler SPDisplaysDataType 2>/dev/null)
    chip=$(echo "$gpu" | grep -m1 'Chipset Model' | sed 's/.*: //')
    res=$(echo "$gpu" | grep -m1 'Resolution' | sed 's/.*: //')
    [ -z "$chip" ] && chip="未知"
    echo "GPU=ok:${chip}"
    echo "显示=ok:${res:-未知}"
    virt=$(sysctl -n kern.hv_vmm_present 2>/dev/null)
    case "$chip" in
        *Virtual*|*VMware*|*Parallels*|*VirtualBox*|*SwiftShader*|*llvmpipe*)
            echo "虚拟机=warn:检测到虚拟 GPU($chip),这是强指纹" ;;
        *)
            [ "$virt" = "1" ] && echo "虚拟机=warn:运行在虚拟机中" || echo "虚拟机=ok:物理机" ;;
    esac
    echo "CanvasWebGL=info:原生检查读不到 Claude Electron 的渲染特征,请打开 Web 检测页 https://yoursjeyo.github.io/claude-switcher/ 查看 Canvas/WebGL 指纹"
}

# 账号快照加密导出/导入(macOS):AES-256 加密 DMG,密码只经 stdin 传递
# 一次性隔离浏览器:独立临时 profile,禁用非代理 UDP,关闭后销毁;URL 仅允许 http/https
# Claude Code CLI 体检:只读检测安装方式/版本/多份安装冲突,不执行卸载或重装
cli_info() {
    ensure_claude_wrapper
    echo "# Claude Code CLI 体检 $(date '+%F %T')"
    if is_switcher_claude_wrapper "$HOME/.local/bin/claude"; then
        echo "CLI包装器=ok:$HOME/.local/bin/claude"
    else
        echo "CLI包装器=info:未安装(可选安装 ~/.local/bin/claude 以便 IDE 与子进程自动按槽位隔离)"
    fi
    path=$(resolve_real_claude_bin 2>/dev/null)
    if [ -n "$path" ]; then
        real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$path" 2>/dev/null || echo "$path")
        ver=$(perl -e 'alarm 4; exec @ARGV' "$real" --version 2>/dev/null | head -1)
        [ -z "$ver" ] && ver=$(perl -e 'alarm 4; exec @ARGV' "$path" --version 2>/dev/null | head -1)
        echo "CLI=ok:$path"
        [ "$real" != "$path" ] && echo "CLI真实路径=info:$real"
        echo "版本=ok:${ver:-未获取}"
        case "$real" in
            *".claude/local"*|*".local/share/claude"*) method="native(官方安装脚本)" ;;
            *"/opt/homebrew/"*|*"/usr/local/Cellar/"*|*"/home/linuxbrew/"*) method="homebrew" ;;
            *"node_modules"*|*".npm-global"*|*"/.bun/"*) method="npm/bun" ;;
            *) method="未知(建议核对 PATH)" ;;
        esac
        echo "安装方式=info:$method"
    else
        echo "CLI=warn:PATH 中没有 claude 命令"
        echo "安装方式=info:未安装(桌面版可能自带内置 CLI,见下)"
    fi

    bundled=$(find "$HOME/Library/Application Support/Claude/claude-code" -maxdepth 1 -mindepth 1 -type d 2>/dev/null \
        | while IFS= read -r d; do basename "$d"; done \
        | grep -E '^[0-9]+(\.[0-9]+)*$' | sort -t . -k 1,1n -k 2,2n -k 3,3n -k 4,4n | uniq)
    if [ -n "$bundled" ]; then
        bundled_count=$(printf '%s\n' "$bundled" | grep -c .)
        bundled_latest=$(printf '%s\n' "$bundled" | tail -1)
        if [ "$bundled_count" -gt 1 ]; then
            echo "桌面版内置=warn:多版本 $(printf '%s' "$bundled" | tr '\n' '/' | sed 's:/$::')($bundled_count 份,切换账号时会自动只留最新 $bundled_latest)"
        else
            echo "桌面版内置=ok:$bundled_latest"
        fi
    else
        echo "桌面版内置=info:未发现(Claude 桌面版未安装或版本较旧)"
    fi

    if command -v npm >/dev/null 2>&1 && npm ls -g --depth=0 @anthropic-ai/claude-code >/dev/null 2>&1; then
        echo "npm全局包=warn:检测到 @anthropic-ai/claude-code"
    else
        echo "npm全局包=ok:未检测到"
    fi
    if command -v brew >/dev/null 2>&1 && brew list --versions claude-code >/dev/null 2>&1; then
        echo "Homebrew包=warn:$(brew list --versions claude-code 2>/dev/null | head -1)"
    else
        echo "Homebrew包=ok:未检测到"
    fi

    cfg="$HOME/.claude"
    if [ -d "$cfg" ]; then
        echo "配置目录=ok:$cfg ($(du -sh "$cfg" 2>/dev/null | cut -f1))"
    else
        echo "配置目录=info:未创建(尚未运行过 CLI)"
    fi

    [ -n "$path" ] && echo "建议=info:升级用对应包管理器(brew upgrade claude-code / npm i -g @anthropic-ai/claude-code@latest);卸载前先确认桌面版是否依赖它"
    return 0
}

open_safe() {
    url="${1:-}"
    case "$url" in
        http://*|https://*) ;;
        '') echo "FAIL:用法: claude-switch.sh open-safe <http(s)://链接>"; return 1 ;;
        *) echo "FAIL:只允许 http/https 链接"; return 1 ;;
    esac
    cli_lock_acquire || return 1
    if [ "${CLAUDE_SWITCHER_SKIP_NET_CHECK:-0}" != "1" ] && ! tun_up && ! proxy_alive; then
        echo "FAIL:代理未就绪(TUN 未接管且客户端未运行),拒绝打开以免直连"
        return 1
    fi
    chrome="${CLAUDE_SWITCHER_CHROME:-}"
    if [ -z "$chrome" ]; then
        for c in "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
                 "/Applications/Chromium.app/Contents/MacOS/Chromium" \
                 "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge" \
                 "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser"; do
            [ -x "$c" ] && chrome="$c" && break
        done
    fi
    [ -n "$chrome" ] && [ -x "$chrome" ] || { echo "FAIL:未找到 Chrome/Chromium/Edge/Brave"; return 1; }

    profile=$(mktemp -d "${TMPDIR:-/tmp}/claude-switcher-safe.XXXXXX") || { echo "FAIL:无法创建临时 profile"; return 1; }
    chmod 700 "$profile"
    lang="${LOCALE_TARGET:-en_US}"; lang="${lang/_/-}"
    nohup "$chrome" \
        --user-data-dir="$profile" \
        --no-first-run --no-default-browser-check \
        --disable-sync --disable-extensions \
        --force-webrtc-ip-handling-policy=disable_non_proxied_udp \
        --lang="$lang" \
        "$url" >/dev/null 2>&1 &
    pid=$!
    nohup bash -c 'while kill -0 "$1" 2>/dev/null; do sleep 5; done; rm -rf "$2"' _ "$pid" "$profile" >/dev/null 2>&1 &
    disown 2>/dev/null || true
    echo "OK:已在一次性隔离浏览器打开(profile 将在窗口关闭后销毁)"
    echo "INFO:该窗口不继承你日常浏览器的 cookies/插件;在其中登录产生的会话会随窗口关闭一并丢弃"
}

snapshot_export() {
    target="${1:-}"; out="${2:-}"; mode="${3:-}"
    case "$target" in A|B|C|D) ;; *) echo "FAIL:账号必须是 A、B、C 或 D"; return 1 ;; esac
    [ -d "$BASE/accounts/$target" ] || { echo "FAIL:账号$target 没有已归档快照(先切换一次让它归档)"; return 1; }
    [ -n "$out" ] || { echo "FAIL:请指定导出文件路径"; return 1; }
    case "$out" in /*) ;; *) out="$PWD/$out" ;; esac
    [ -e "$out" ] && { echo "FAIL:目标文件已存在,请换一个路径"; return 1; }
    if [ "$(cat "$BASE/current" 2>/dev/null)" = "$target" ]; then
        echo "FAIL:账号$target 正在使用中,当前数据在运行目录;请先切换到另一账号(会自动归档)再导出"
        return 1
    fi

    if [ "$mode" = "--password-stdin" ]; then
        IFS= read -r pass || true
    else
        printf '设置导出密码(至少 8 位): '; stty -echo 2>/dev/null; IFS= read -r pass; stty echo 2>/dev/null; echo
        printf '再次输入: '; stty -echo 2>/dev/null; IFS= read -r pass2; stty echo 2>/dev/null; echo
        [ "$pass" = "$pass2" ] || { echo "FAIL:两次密码不一致"; return 1; }
    fi
    if [ ${#pass} -lt 8 ]; then
        unset pass pass2
        echo "FAIL:密码至少 8 位"; return 1
    fi

    stage=$(mktemp -d)
    if ! ditto "$BASE/accounts/$target/" "$stage/"; then
        rm -rf "$stage"; unset pass pass2
        echo "FAIL:复制快照失败"; return 1
    fi
    cat > "$stage/.claude-switcher-snapshot.json" <<EOF
{"format":"claude-switcher-snapshot","version":1,"account":"$target","created":"$(date '+%F %T')"}
EOF
    if ! printf '%s\n' "$pass" | hdiutil create -srcfolder "$stage" -volname "ClaudeSnapshot-$target" \
        -encryption AES-256 -stdinpass "$out" >/dev/null 2>&1; then
        rm -rf "$stage"; rm -f "$out"; unset pass pass2
        echo "FAIL:创建加密镜像失败"; return 1
    fi
    rm -rf "$stage"
    # 加密镜像校验必须带密码,否则 macOS 会弹出图形密码框
    if ! printf '%s\n' "$pass" | hdiutil verify -stdinpass "$out" >/dev/null 2>&1; then
        rm -f "$out"; unset pass pass2
        echo "FAIL:镜像校验失败"; return 1
    fi
    unset pass pass2
    chmod 600 "$out"
    echo "OK:账号$target 已加密导出到 $out"
}

snapshot_import() {
    file="${1:-}"; target="${2:-}"; mode="${3:-}"
    case "$target" in A|B|C|D) ;; *) echo "FAIL:账号必须是 A、B、C 或 D"; return 1 ;; esac
    [ -f "$file" ] || { echo "FAIL:找不到镜像文件: $file"; return 1; }
    [ -e "$BASE/accounts/$target" ] && { echo "FAIL:账号$target 已有快照,请先导出或删除后再导入"; return 1; }

    if [ "$mode" = "--password-stdin" ]; then
        IFS= read -r pass || true
    else
        printf '输入镜像密码: '; stty -echo 2>/dev/null; IFS= read -r pass; stty echo 2>/dev/null; echo
    fi
    [ -n "$pass" ] || { echo "FAIL:密码为空"; return 1; }

    mnt=$(mktemp -d)
    attached=0
    if ! printf '%s\n' "$pass" | hdiutil attach -stdinpass -nobrowse -readonly -mountpoint "$mnt" "$file" >/dev/null 2>&1; then
        unset pass; rm -rf "$mnt"
        echo "FAIL:密码错误或镜像损坏"; return 1
    fi
    attached=1
    unset pass

    cleanup_import() {
        [ "$attached" = "1" ] && hdiutil detach "$mnt" >/dev/null 2>&1
        rm -rf "$mnt" "$BASE/accounts/$target.new"
    }

    marker="$mnt/.claude-switcher-snapshot.json"
    if [ ! -f "$marker" ]; then
        cleanup_import
        echo "FAIL:不是本项目导出的快照镜像"; return 1
    fi
    if ! python3 - "$marker" "$target" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f: meta = json.load(f)
assert meta.get("format") == "claude-switcher-snapshot"
assert meta.get("version") == 1
assert meta.get("account") in ("A", "B", "C", "D")
sys.exit(0 if meta.get("account") == sys.argv[2] else 1)
PY
    then
        cleanup_import
        echo "FAIL:镜像元数据校验失败(账号不匹配或格式不支持)"; return 1
    fi

    rm -rf "$BASE/accounts/$target.new"
    if ! ditto "$mnt" "$BASE/accounts/$target.new"; then
        cleanup_import
        echo "FAIL:复制到账号目录失败"; return 1
    fi
    rm -f "$BASE/accounts/$target.new/.claude-switcher-snapshot.json"
    chmod 700 "$BASE/accounts/$target.new"
    if ! mv "$BASE/accounts/$target.new" "$BASE/accounts/$target"; then
        cleanup_import
        echo "FAIL:写入账号目录失败"; return 1
    fi
    cleanup_import
    echo "OK:已导入为账号$target(切换时生效)"
}

status() {
    local cur="none" hasA=0 hasB=0 hasC=0 hasD=0 a dir size stamp accounts="" extras=""
    [ -f "$BASE/current" ] && cur=$(cat "$BASE/current")
    [ -d "$BASE/accounts/A" ] && hasA=1
    [ -d "$BASE/accounts/B" ] && hasB=1
    [ -d "$BASE/accounts/C" ] && hasC=1
    [ -d "$BASE/accounts/D" ] && hasD=1
    for a in A B C D; do
        dir="$BASE/accounts/$a"
        [ -d "$dir" ] || continue
        accounts="${accounts:+$accounts,}$a"
        size=$(du -sh "$dir" 2>/dev/null | awk '{print $1}')
        stamp=$(date -r "$dir" '+%Y-%m-%d' 2>/dev/null)
        extras="$extras acc$a=${size:-?}@${stamp:-?}"
    done
    if [ -e "$BASE/network-rebuild-pending.json" ] || [ -L "$BASE/network-rebuild-pending.json" ]; then extras="$extras network_rebuild=1"; fi
    echo "current=$cur hasA=$hasA hasB=$hasB hasC=$hasC hasD=$hasD accounts=${accounts:-none}$extras"
}

quit_claude() {
    local main_wait="${CLAUDE_SWITCHER_QUIT_TIMEOUT:-15}"
    local helper_grace="${CLAUDE_SWITCHER_HELPER_GRACE:-3}"
    local helper_wait="${CLAUDE_SWITCHER_HELPER_TIMEOUT:-5}"
    local uid paths targets kind pid path owner live i has_main has_helper

    _claude_desktop_scan() {
        has_main=0; has_helper=0; targets=""
        if paths=$(macos_process_paths 2>/dev/null) && targets=$(claude_desktop_processes "$paths" targets 2>/dev/null); then
            [[ $'\n'$targets == *$'\nmain\t'* ]] && has_main=1
            [[ $'\n'$targets == *$'\nhelper\t'* ]] && has_helper=1
            return 0
        fi
        # Fallback when libproc enumeration is unavailable (e.g., restricted test env)
        if pgrep -f "/Applications/Claude.app/Contents/MacOS/Claude" >/dev/null 2>&1; then
            has_main=1
        fi
        return 0
    }

    _claude_desktop_scan
    if [ "$has_main" -eq 0 ] && [ "$has_helper" -eq 0 ]; then
        return 0
    fi

    if [ "$has_main" -eq 1 ]; then
        osascript -e 'tell application "Claude" to quit' >/dev/null 2>&1 || true
        for i in $(seq 1 "$main_wait"); do
            _claude_desktop_scan
            [ "$has_main" -eq 0 ] && break
            sleep 1
        done
        _claude_desktop_scan
        [ "$has_main" -eq 0 ] || return 1
    fi

    if [ "$has_helper" -eq 1 ]; then
        for i in $(seq 1 "$helper_grace"); do
            _claude_desktop_scan
            [ "$has_helper" -eq 0 ] && return 0
            sleep 1
        done
        uid=$(id -u) || return 1
        while IFS=$'\t' read -r kind pid path; do
            [ "$kind" = "helper" ] || continue
            [ -n "$pid" ] || continue
            owner=$(ps -p "$pid" -o uid= 2>/dev/null) || continue
            [ "${owner//[[:space:]]/}" = "$uid" ] || continue
            live=$(macos_process_paths "$pid" 2>/dev/null) || continue
            [ "$live" = "$pid"$'\t'"$path" ] || continue
            kill -TERM "$pid" 2>/dev/null || true
        done <<< "$targets"
        for i in $(seq 1 "$helper_wait"); do
            _claude_desktop_scan
            [ "$has_main" -eq 0 ] && [ "$has_helper" -eq 0 ] && return 0
            sleep 1
        done
        _claude_desktop_scan
        [ "$has_main" -eq 0 ] && [ "$has_helper" -eq 0 ] || return 1
    fi
    return 0
}

cli_config_dir() {
    case "${1:-}" in
        A) printf '%s\n' "$HOME/.claude" ;;
        B) printf '%s\n' "$HOME/.local/share/dev-spaces/ws-2" ;;
        C) printf '%s\n' "$HOME/.local/share/dev-spaces/ws-3" ;;
        D) printf '%s\n' "$HOME/.local/share/dev-spaces/ws-4" ;;
        *) return 1 ;;
    esac
}

is_switcher_claude_wrapper() {
    local f="${1:-}"
    [ -f "$f" ] || return 1
    head -n 5 "$f" 2>/dev/null | grep -q 'claude-switcher-cli-wrapper'
}

# 从旧版升级上来时旧 self_update 不认识 claude-wrapper.sh;当核心已安装在 ~/.local/bin 且 ~/.local/bin/claude 缺失未占用时自动补齐(与 core/claude-wrapper.sh 字节一致)
ensure_claude_wrapper() {
    local bin_dir="$HOME/.local/bin" target="$HOME/.local/bin/claude" tmp
    [ -f "$bin_dir/claude-switch.sh" ] && [ ! -L "$bin_dir" ] || return 0
    [ ! -e "$target" ] && [ ! -L "$target" ] || return 0
    tmp=$(mktemp "$bin_dir/.claude-wrapper.XXXXXXXX" 2>/dev/null) || return 0
    cat > "$tmp" <<'WRAPPER_EOF'
#!/bin/bash
# claude-switcher-cli-wrapper
# Executable wrapper for ~/.local/bin/claude so terminal sessions, IDE plugins,
# and GUI subprocesses launch Claude Code through the active slot's neutral
# CLAUDE_CONFIG_DIR after rejecting external auth env overrides and auditing.
set -euo pipefail

for _var in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN \
    CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY ANTHROPIC_PROFILE; do
    if [ -n "${!_var-}" ]; then
        echo "FAIL:检测到认证环境变量 ${_var}，无法保证账号隔离，已拒绝启动" >&2
        exit 1
    fi
done

_core="${CLAUDE_SWITCHER_CORE:-$HOME/.local/bin/claude-switch.sh}"
if [ ! -x "$_core" ]; then
    echo "FAIL:未找到核心脚本 $_core，请先运行安装程序" >&2
    exit 1
fi

exec "$_core" cli "$@"
WRAPPER_EOF
    if chmod 755 "$tmp" 2>/dev/null && mv -f "$tmp" "$target" 2>/dev/null; then
        log "已自动补齐 CLI 隔离包装脚本: $target"
    else
        rm -f "$tmp" 2>/dev/null || true
    fi
    return 0
}

resolve_real_claude_bin() {
    local wrapper_path="$HOME/.local/bin/claude"
    local wrapper_real="" dir cand cand_real
    if [ -e "$wrapper_path" ]; then
        wrapper_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$wrapper_path" 2>/dev/null || printf '%s' "$wrapper_path")
    fi
    local old_ifs="$IFS"
    IFS=':'
    for dir in $PATH; do
        [ -n "$dir" ] || continue
        cand="${dir%/}/claude"
        [ -f "$cand" ] && [ -x "$cand" ] || continue
        if is_switcher_claude_wrapper "$cand"; then
            continue
        fi
        if [ -n "$wrapper_real" ]; then
            cand_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$cand" 2>/dev/null || printf '%s' "$cand")
            [ "$cand_real" = "$wrapper_real" ] && continue
        fi
        IFS="$old_ifs"
        printf '%s\n' "$cand"
        return 0
    done
    IFS="$old_ifs"
    local native_root="$HOME/.local/share/claude/versions"
    if [ -d "$native_root" ]; then
        local latest
        latest=$(find "$native_root" -maxdepth 1 -mindepth 1 -type f -perm -u+x 2>/dev/null \
            | awk -F/ '{print $NF "\t" $0}' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1 | cut -f2-)
        if [ -n "$latest" ] && [ -x "$latest" ] && ! is_switcher_claude_wrapper "$latest"; then
            printf '%s\n' "$latest"
            return 0
        fi
    fi
    return 1
}

prepare_cli_config_dir() {
    local slot="${1:-}" dir root legacy active_pids rc=0 msg=""
    dir=$(cli_config_dir "$slot") || return 1
    [ "$slot" = "A" ] && return 0
    root="$HOME/.local/share/dev-spaces"
    for p in "$HOME/.local" "$HOME/.local/share" "$root" "$dir"; do
        if [ -L "$p" ]; then
            echo "FAIL:CLI 账号目录或其父目录不能是符号链接"
            return 1
        fi
    done
    mkdir -p "$HOME/.local/share" "$root" || { echo "FAIL:无法创建 CLI 工作区目录"; return 1; }
    chmod 700 "$root" || { echo "FAIL:无法保护 CLI 工作区目录"; return 1; }

    legacy="$BASE/cli-accounts/$slot"
    if [ ! -e "$dir" ] && [ -d "$legacy" ]; then
        if [ -L "$legacy" ] || [ -L "$BASE/cli-accounts" ]; then
            echo "FAIL:旧 CLI 账号目录不能是符号链接，拒绝自动迁移"
            return 1
        fi
        active_pids=$(cli_pids 2>/dev/null || true)
        if [ -n "${active_pids//[[:space:]]/}" ]; then
            echo "FAIL:检测到正在运行的 Claude Code CLI 进程，为防止会话损坏已暂停旧目录迁移；请先退出所有 CLI 后重试"
            return 1
        fi
        msg=$(python3 - "$slot" "$legacy" "$dir" "$BASE" <<'PY' 2>&1
import os
import shutil
import stat
import sys
import tempfile
import time
from pathlib import Path

slot, legacy_arg, target_arg, base_arg = sys.argv[1:5]
legacy = Path(legacy_arg)
target = Path(target_arg)
base = Path(base_arg)

SKIP_TOP_NAMES = {"statsig", "cache", "ide", ".claude.json", ".claude.json.backup"}
TEXT_SUFFIXES = {".json", ".jsonl", ".md", ".txt", ".toml", ".yaml", ".yml", ".sh"}
MAX_REWRITE_BYTES = 64 * 1024 * 1024

legacy_str = str(legacy)
try:
    legacy_real = str(legacy.resolve())
except OSError:
    legacy_real = legacy_str
target_str = str(target)
base_marker = "/.claude-switcher/"


def fail(text):
    print(f"FAIL:{text}")
    raise SystemExit(1)


if target.exists() or target.is_symlink():
    fail("目标目录已存在，取消迁移")

stage = Path(tempfile.mkdtemp(prefix=f".stage-{target.name}-", dir=str(target.parent)))
os.chmod(stage, 0o700)

try:
    for root_dir, dirs, files in os.walk(legacy, topdown=True, followlinks=False):
        root_path = Path(root_dir)
        rel_root = root_path.relative_to(legacy)
        dst_root = stage / rel_root if str(rel_root) != "." else stage
        dst_root.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(dst_root, 0o700)

        kept_dirs = []
        for d in dirs:
            if str(rel_root) == "." and (d in SKIP_TOP_NAMES or d.startswith(".claude.json.")):
                continue
            src_d = root_path / d
            dst_d = dst_root / d
            if src_d.is_symlink():
                link_to = os.readlink(src_d)
                rewritten = link_to.replace(legacy_real, target_str).replace(legacy_str, target_str)
                if base_marker in rewritten or rewritten.endswith("/.claude-switcher"):
                    print(f"WARN:跳过指向切换器内部目录的符号链接: {rel_root / d}")
                    continue
                os.symlink(rewritten, dst_d)
                continue
            kept_dirs.append(d)
        dirs[:] = kept_dirs

        for f in files:
            if str(rel_root) == "." and (f in SKIP_TOP_NAMES or f.startswith(".claude.json.")):
                continue
            src_f = root_path / f
            dst_f = dst_root / f
            if src_f.is_symlink():
                link_to = os.readlink(src_f)
                rewritten = link_to.replace(legacy_real, target_str).replace(legacy_str, target_str)
                if base_marker in rewritten or rewritten.endswith("/.claude-switcher"):
                    print(f"WARN:跳过指向切换器内部目录的符号链接: {rel_root / f}")
                    continue
                os.symlink(rewritten, dst_f)
                continue

            st = src_f.lstat()
            if not stat.S_ISREG(st.st_mode):
                continue

            rewritten_done = False
            if src_f.suffix.lower() in TEXT_SUFFIXES and st.st_size <= MAX_REWRITE_BYTES:
                try:
                    raw_text = src_f.read_text(encoding="utf-8")
                    new_text = raw_text.replace(legacy_real, target_str).replace(legacy_str, target_str)
                    dst_f.write_text(new_text, encoding="utf-8")
                    rewritten_done = True
                except UnicodeDecodeError:
                    rewritten_done = False

            if not rewritten_done:
                shutil.copy2(src_f, dst_f, follow_symlinks=False)

            exec_bit = 0o700 if (st.st_mode & 0o100) else 0o600
            os.chmod(dst_f, exec_bit)

    # Zero-leak verification on config & plugin manifests (must not reference /.claude-switcher/)
    critical_files = [stage / "settings.json", stage / "settings.local.json"]
    plugins_dir = stage / "plugins"
    if plugins_dir.is_dir():
        critical_files.extend(plugins_dir.rglob("*.json"))
    for cf in critical_files:
        if cf.is_file() and not cf.is_symlink():
            content = cf.read_text(encoding="utf-8", errors="ignore")
            if base_marker in content:
                fail(f"配置文件 {cf.name} 仍包含 /.claude-switcher/ 路径引用，为防关联已中止自动迁移，请手动检查")

    os.chmod(stage, 0o700)
    os.replace(stage, target)

    backup = legacy.parent / f"{slot}.migrated.bak"
    if backup.exists() or backup.is_symlink():
        backup = legacy.parent / f"{slot}.migrated.{int(time.time())}.bak"
    os.replace(legacy, backup)
    print(f"OK:migrated:{backup}")
except SystemExit:
    shutil.rmtree(stage, ignore_errors=True)
    raise
except Exception as exc:
    shutil.rmtree(stage, ignore_errors=True)
    fail(f"旧 CLI 配置目录净化迁移异常({exc.__class__.__name__})")
PY
) || rc=$?
        if [ "$rc" -ne 0 ]; then
            log "FAIL:槽位 $slot 旧 CLI 目录迁移被拦截或失败"
            [ -n "$msg" ] && printf '%s\n' "$msg"
            return 1
        fi
        while IFS= read -r line; do
            case "$line" in
                WARN:*) log "$line" ;;
                OK:migrated:*) log "已将槽位 $slot 的旧 CLI 配置净化迁移至中性目录，原目录备份保留于 ${line#OK:migrated:}" ;;
            esac
        done <<< "$msg"
    elif [ -e "$dir" ] && [ -d "$legacy" ] && [ ! -L "$legacy" ]; then
        log "WARN:槽位 $slot 同时存在新旧 CLI 配置目录，当前使用中性目录；旧目录保留未动: $legacy"
    fi

    mkdir -p "$dir" || { echo "FAIL:无法创建 CLI 工作区目录"; return 1; }
    chmod 700 "$dir" || { echo "FAIL:无法保护 CLI 工作区目录"; return 1; }
    return 0
}

write_current_slot() {
    local slot="${1:-}" tmp
    mkdir -p "$BASE" || return 1
    tmp=$(mktemp "$BASE/.current.XXXXXXXX") || return 1
    if ! printf '%s\n' "$slot" > "$tmp" || ! mv -f "$tmp" "$BASE/current"; then
        rm -f "$tmp" 2>/dev/null || true
        return 1
    fi
    return 0
}

cli_pids() {
    local uid="${1:-$(id -u)}"
    ps -axo pid=,uid=,comm=,args= | LC_ALL=C awk -v uid="$uid" '
        $2 == uid && ($3 ~ /(^|\/)(claude|claude\.exe)$/ ||
        ($3 ~ /(^|\/)(node|bun)$/ && $5 ~ /(^|\/)@anthropic-ai\/claude-code\/(bin\/claude(\.exe)?|cli\.js)$/)) { print $1 }'
}

quit_cli() {
    local uid="${1:-$(id -u)}" pids i
    pids=$(cli_pids "$uid")
    [ -z "$pids" ] && return 0
    kill -TERM $pids 2>/dev/null || true
    for i in $(seq 1 10); do
        pids=$(cli_pids "$uid")
        [ -z "$pids" ] && return 0
        sleep 1
    done
    return 1
}

quit_all_claude() {
    cli_lock_acquire || return 1
    quit_claude || { echo "FAIL:Claude 桌面版未能退出，请手动退出后重试"; return 1; }
    quit_cli || { echo "FAIL:Claude Code CLI 未能退出，请手动退出后重试"; return 1; }
    log "已温和退出 Claude 桌面版与 Claude Code CLI"
    echo "OK:已退出 Claude 桌面版与 Claude Code CLI"
    return 0
}

# 识别全部 Claude 桌面版（主程序与全部内部子进程/助手）及原生/内置 claude 可执行文件（按 \t 分隔，免疫路径空格）。
guard_claude_targets() {
    printf '%s\n' "$1" | LC_ALL=C awk -F '\t' '
        NF == 2 && $1 ~ /^[1-9][0-9]*$/ && $2 ~ /^\// {
            path = $2
            name = path; sub(/^.*\//, "", name)
            if (path ~ /\/Claude[.]app\/Contents\/MacOS\/Claude$/) {
                printf "main\t%s\t%s\n", $1, path
            } else if (path ~ /\/Claude[.]app\/Contents\//) {
                printf "helper\t%s\t%s\n", $1, path
            } else if (name == "claude" || name == "claude.exe") {
                printf "cli\t%s\t%s\n", $1, path
            }
        }'
}

# 零等待立即强杀（SIGKILL）当前用户下的 Claude 桌面版（主程序与全部后台助手）及 Claude Code CLI。
# IP/国家变化时绝不等优雅退出，避免 Claude 在新 IP 下继续发包或 Electron 拦截 SIGTERM 残留后台；
# 返回 0=已全部彻底结束 1=原本未运行 2=发现进程但仍有残留。
terminate_claude_for_guard() {
    local uid paths targets kind pid path owner live found=0 round pass pids signaled="" still_alive=0
    uid=$(id -u) || return 2
    case "$uid" in
        ''|*[!0-9]*) return 2 ;;
    esac
    # 两轮快速强杀：第 1 轮立刻 SIGKILL 全部主程序/助手/CLI；200ms 后重扫清掉并发瞬间拉起的子进程。
    for round in 1 2; do
        local round_hits=0
        if paths=$(macos_process_paths 2>/dev/null); then
            targets=$(guard_claude_targets "$paths")
            for pass in main helper cli; do
                while IFS=$'\t' read -r kind pid path; do
                    [ "$kind" = "$pass" ] || continue
                    [ -n "$pid" ] || continue
                    local pinfo puid pstat
                    pinfo=$(ps -p "$pid" -o uid=,stat= 2>/dev/null) || continue
                    read -r puid pstat <<< "$pinfo"
                    [ "$puid" = "$uid" ] || continue
                    case "$pstat" in ''|Z*) continue ;; esac
                    live=$(macos_process_paths "$pid" 2>/dev/null) || continue
                    [ "$live" = "$pid"$'\t'"$path" ] || continue
                    found=1
                    round_hits=1
                    kill -KILL "$pid" 2>/dev/null || true
                    signaled="${signaled:+$signaled }$pid"
                done <<< "$targets"
            done
        fi
        pids=$(cli_pids "$uid")
        for pid in $pids; do
            [ -n "$pid" ] || continue
            local pinfo puid pstat
            pinfo=$(ps -p "$pid" -o uid=,stat= 2>/dev/null) || continue
            read -r puid pstat <<< "$pinfo"
            [ "$puid" = "$uid" ] || continue
            case "$pstat" in ''|Z*) continue ;; esac
            found=1
            round_hits=1
            kill -KILL "$pid" 2>/dev/null || true
            signaled="${signaled:+$signaled }$pid"
        done
        [ "$found" -eq 1 ] || return 1
        [ "$round" -eq 1 ] && sleep 0.2
        [ "$round" -eq 2 ] && [ "$round_hits" -eq 1 ] && sleep 0.2
    done
    for pid in $signaled; do
        local pstate
        pstate=$(ps -p "$pid" -o stat= 2>/dev/null | tr -d ' \t\r\n')
        case "$pstate" in
            ''|Z*) ;;
            *) still_alive=1; break ;;
        esac
    done
    [ "$still_alive" -eq 0 ] && return 0 || return 2
}

# 运行期轻量出口 IP 巡检:先校验代理与 TUN 在线，再对比当前出口 IP/国家与基线。
# 若发生变动则零等待立即 SIGKILL 断开 Claude 并通知界面重查；日志中不记录明文 IP。
guard_exit_ip() {
    if [ -e "$NETWORK_PENDING" ] || [ -L "$NETWORK_PENDING" ] \
        || [ -e /var/run/local.claude-switcher.network-rebuild.lock ] \
        || [ -d "$BASE/cli-operation.lock" ]; then
        echo "status=busy"
        return 0
    fi
    local tcnt processes others
    tcnt=$(tun_count)
    if [ "$tcnt" -ne 1 ]; then
        echo "status=proxy_down"
        return 0
    fi
    if ! processes=$(proxy_processes 2>/dev/null) || ! proxy_alive "$processes"; then
        echo "status=proxy_down"
        return 0
    fi
    others=$(detect_other_clients "$processes")
    if [ -n "$others" ]; then
        echo "status=proxy_down"
        return 0
    fi
    local ip_check_disabled=0
    if load_check_config && check_disabled "IP一致"; then
        ip_check_disabled=1
    fi
    local baseline_ip="" trace current_ip current_loc country_mismatch=0 ip_changed=0 reason="" disconnected_val="0" term_rc=1
    if [ -f "$BASE/lastip" ] && [ ! -L "$BASE/lastip" ]; then
        baseline_ip=$(head -n 1 "$BASE/lastip" 2>/dev/null | tr -d ' \t\r\n')
    fi
    [ -n "$baseline_ip" ] || { echo "status=no_baseline"; return 0; }
    trace=$(curl -s --max-time 5 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)
    current_ip=$(printf '%s\n' "$trace" | sed -n 's/^ip=//p' | head -n 1 | tr -d ' \t\r\n')
    current_loc=$(printf '%s\n' "$trace" | sed -n 's/^loc=//p' | head -n 1 | tr -d ' \t\r\n')
    if [ -z "$current_ip" ]; then
        current_ip=$(curl -s --max-time 5 https://api.ipify.org 2>/dev/null | tr -d ' \t\r\n')
    fi
    case "$current_ip" in
        *[!0-9a-fA-F.:]*|'') echo "status=unreachable"; return 0 ;;
        *.*.*.*|*:*) ;;
        *) echo "status=unreachable"; return 0 ;;
    esac
    [ -n "$current_loc" ] && [ "$current_loc" != "$COUNTRY_TARGET" ] && country_mismatch=1
    [ "$ip_check_disabled" -eq 0 ] && [ "$current_ip" != "$baseline_ip" ] && ip_changed=1
    if [ "$country_mismatch" -eq 0 ] && [ "$ip_changed" -eq 0 ]; then
        echo "status=same"
        echo "ip=$current_ip"
        [ -n "$current_loc" ] && echo "loc=$current_loc"
        return 0
    fi
    if [ "$country_mismatch" -eq 1 ] && [ "$ip_changed" -eq 1 ]; then
        reason="ip_and_country_changed"
    elif [ "$country_mismatch" -eq 1 ]; then
        reason="country_mismatch"
    else
        reason="ip_changed"
    fi
    terminate_claude_for_guard
    term_rc=$?
    if [ "$term_rc" -eq 0 ]; then
        disconnected_val="1"
        log "WARN:运行期检测到出口异常($reason,地区:${current_loc:-?}),已立即强制断开 Claude"
    elif [ "$term_rc" -eq 2 ]; then
        disconnected_val="partial"
        log "WARN:运行期检测到出口异常($reason,地区:${current_loc:-?}),强制断开后仍有 Claude 残留进程"
    elif [ "$ip_changed" -eq 1 ]; then
        log "WARN:后台检测到出口异常($reason,地区:${current_loc:-?})"
    fi
    echo "status=changed"
    echo "reason=$reason"
    echo "before=$baseline_ip"
    echo "after=$current_ip"
    echo "loc=${current_loc:-?}"
    echo "target_loc=$COUNTRY_TARGET"
    echo "disconnected=$disconnected_val"
    return 0
}

cli_lock_acquire() {
    [ "${CLI_LOCK_HELD:-0}" -eq 1 ] && return 0
    if mkdir "$BASE/cli-operation.lock" 2>/dev/null; then
        CLI_LOCK_HELD=1
        trap cli_lock_release EXIT
        return 0
    fi
    echo "FAIL:另一个 CLI 启动或账号切换正在进行，请稍后重试"
    return 1
}

cli_lock_release() {
    if [ "${CLI_LOCK_HELD:-0}" -eq 1 ]; then
        rmdir "$BASE/cli-operation.lock" 2>/dev/null || true
        CLI_LOCK_HELD=0
    fi
}

run_cli() {
    local cur dir cli_path audit var pid
    cli_lock_acquire || return 1
    ensure_claude_wrapper
    [ -f "$BASE/current" ] || { echo "FAIL:请先在桌面切换器中初始化账号"; return 1; }
    cur=$(cat "$BASE/current")
    dir=$(cli_config_dir "$cur") || { echo "FAIL:当前账号无效，请先重新切换账号"; return 1; }
    for var in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN \
        CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY ANTHROPIC_PROFILE; do
        if [ -n "${!var-}" ]; then
            echo "FAIL:检测到认证环境变量 $var，无法保证账号隔离，已拒绝启动"
            return 1
        fi
    done
    if [ -n "${CLAUDE_CONFIG_DIR:-}" ] && [ "$CLAUDE_CONFIG_DIR" != "$dir" ]; then
        echo "FAIL:CLAUDE_CONFIG_DIR 与当前账号不一致，请修正后重试"
        return 1
    fi
    cli_path=$(resolve_real_claude_bin) || { echo "FAIL:未找到 Claude Code CLI"; return 1; }
    case "$cli_path" in
        /*) ;;
        *) echo "FAIL:无法解析 Claude Code CLI 的真实路径"; return 1 ;;
    esac
    audit=$(check) || { printf '%s\n' "$audit" >&2; echo "FAIL:环境审计未通过，已阻止启动 Claude Code"; return 1; }
    [ "$(cat "$BASE/current")" = "$cur" ] || { echo "FAIL:审计期间账号已变化，请重新启动 Claude Code"; return 1; }
    if [ "$cur" != "A" ]; then
        prepare_cli_config_dir "$cur" || return 1
    fi
    CLAUDE_CONFIG_DIR="$dir" "$cli_path" "$@" &
    pid=$!
    cli_lock_release
    wait "$pid"
}

cli_current() {
    local cur dir
    [ -f "$BASE/current" ] || { echo "FAIL:请先在桌面切换器中初始化账号"; return 1; }
    cur=$(cat "$BASE/current")
    dir=$(cli_config_dir "$cur") || { echo "FAIL:当前账号无效"; return 1; }
    echo "current=$cur config=$dir"
}

# 桌面版内置 CLI 旧版本清理:claude-code/ 下只保留版本号最大的目录,其余删除。
# 桌面版更新后常留下旧版本目录(数百 MB);快照整目录搬运会把旧版本随切换来回还原、越积越多。
# 只处理纯数字版本号目录(x.y.z),符号链接与非版本目录一律不动;失败只记 WARN,绝不阻断切换。
# 清理结果写入全局变量 PRUNED_VERSIONS(删除列表)/PRUNED_LATEST(保留版本),供启动检查与界面报告。
prune_cli_versions() {
    local where="$1" root versions latest v pruned=""
    PRUNED_VERSIONS=""; PRUNED_LATEST=""
    [ "${CLAUDE_SWITCHER_NO_PRUNE_CLI:-0}" != "1" ] || return 0
    root="$where/claude-code"
    [ -d "$root" ] || return 0
    versions=$(find "$root" -maxdepth 1 -mindepth 1 -type d -print0 2>/dev/null \
        | xargs -0 -n1 basename 2>/dev/null \
        | grep -E '^[0-9]+(\.[0-9]+)*$' | sort -t . -k 1,1n -k 2,2n -k 3,3n -k 4,4n | uniq)
    latest=$(printf '%s\n' "$versions" | tail -1)
    PRUNED_LATEST="$latest"
    [ "$(printf '%s\n' "$versions" | grep -c .)" -le 1 ] && return 0
    while IFS= read -r v; do
        [ -n "$v" ] || continue
        [ "$v" = "$latest" ] && continue
        if [ -L "$root/$v" ] || [ ! -d "$root/$v" ]; then continue; fi
        if rm -rf -- "$root/$v" 2>/dev/null; then
            pruned="${pruned:+$pruned,}$v"
            log "WARN:已清理内置 CLI 旧版本 $v(保留 $latest),位置 $root"
        else
            log "WARN:内置 CLI 旧版本 $v 清理失败,保留现场:$root/$v"
        fi
    done <<EOF
$versions
EOF
    PRUNED_VERSIONS="$pruned"
}

# ---------- ~/.claude.json 按槽位身份轮换与关联缓存清洗 ----------
rotate_claude_json() {
    local action="${1:-}" slot="${2:-}"
    local rc=0 msg=""
    msg=$(python3 - "$action" "$slot" "$HOME/.claude.json" "$BASE/identities" <<'PY' 2>&1
import json
import os
import re
import secrets
import sys
import tempfile
import uuid
from pathlib import Path

action, slot, root_arg, id_dir_arg = sys.argv[1:5]
root_path = Path(root_arg)
id_dir = Path(id_dir_arg)
slot_path = id_dir / f"{slot}.json"

# Per-slot keys: archived with the outgoing slot and restored for the incoming slot.
IDENTITY_KEYS = (
    "oauthAccount",
    "userID",
    "machineID",
    "remoteControlMachineId",
    "firstStartTime",
    "accountUuid",
    "organizationUuid",
    "claudeAiOauth",
    # Account-scoped state: project list, remote links, prompts and notifications
    "projects",
    "remoteControlChosenLinks",
    "remoteControlSurfacesSeen",
    "replBridgePlaceholders",
    "grantLinksNoted",
    "seenNotifications",
    "groveChoiceSeenAt",
    "additionalModelOptionsAnsweredAt",
    "lowerAutoWindowAskedOf",
    "lowerAutoWindowToldTo",
    "opusProMigrationComplete",
    "opusProMigrationTimestamp",
    "sonnet1m45MigrationComplete",
    "hasResetAutoModeOptInForDefaultOffer",
    "pluginUsage",
)
PURGE_EXACT = {"cachedStatsigGates", "orgModelDefaultCache"}
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
UUID_RE = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")


def is_purge_key(key):
    # Cross-account caches: any cached*, *Cache, *CacheSlots key (covers future cache keys too).
    if key in IDENTITY_KEYS:
        return False
    return (key in PURGE_EXACT or key.startswith("cached")
            or key.endswith("Cache") or key.endswith("CacheSlots"))


def fail(text):
    print(f"FAIL:{text}")
    raise SystemExit(1)


def reject_symlink(path, label):
    if path.is_symlink():
        fail(f"{label} 不能是符号链接")


def atomic_write_json(path, payload):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    reject_symlink(path.parent, str(path.parent))
    reject_symlink(path, str(path))
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, ensure_ascii=False, indent=2)
            handle.write("\n")
        os.chmod(tmp_name, 0o600)
        os.replace(tmp_name, str(path))
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def load_json_obj(path, label, allow_missing=False):
    reject_symlink(path, label)
    if not path.exists():
        if allow_missing:
            return None
        fail(f"{label} 不存在")
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        fail(f"{label} JSON 解析失败，已保留现场")
    if not isinstance(data, dict):
        fail(f"{label} 根节点不是 JSON 对象，已保留现场")
    return data


def unique_hex64(used):
    while True:
        cand = secrets.token_hex(32)
        if cand not in used:
            used.add(cand)
            return cand


def unique_uuid(used):
    while True:
        cand = str(uuid.uuid4())
        if cand not in used:
            used.add(cand)
            return cand


reject_symlink(id_dir, "身份快照目录")

if action == "archive":
    root_data = load_json_obj(root_path, "~/.claude.json", allow_missing=True)
    if root_data is None:
        raise SystemExit(0)
    ident = {k: root_data[k] for k in IDENTITY_KEYS if k in root_data}
    id_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(id_dir, 0o700)
    atomic_write_json(slot_path, ident)
    print(f"OK:archived:{slot}")
elif action == "load":
    root_data = load_json_obj(root_path, "~/.claude.json", allow_missing=True)
    if root_data is None:
        root_data = {}
    for k in list(root_data.keys()):
        if k in IDENTITY_KEYS or is_purge_key(k):
            root_data.pop(k, None)

    used_user_ids = set()
    used_machine_ids = set()
    used_remote_ids = set()
    if id_dir.is_dir():
        for other in id_dir.glob("*.json"):
            if other.stem == slot or other.is_symlink():
                continue
            try:
                odata = json.loads(other.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                continue
            if isinstance(odata, dict):
                uid = odata.get("userID")
                mid = odata.get("machineID")
                rid = odata.get("remoteControlMachineId")
                if isinstance(uid, str) and uid:
                    used_user_ids.add(uid)
                if isinstance(mid, str) and mid:
                    used_machine_ids.add(mid)
                if isinstance(rid, str) and rid:
                    used_remote_ids.add(rid)

    ident = load_json_obj(slot_path, f"槽位 {slot} 身份快照", allow_missing=True)
    if ident is None:
        ident = {}

    cur_uid = ident.get("userID")
    if not (isinstance(cur_uid, str) and HEX64_RE.match(cur_uid) and cur_uid not in used_user_ids):
        ident["userID"] = unique_hex64(used_user_ids)
    cur_mid = ident.get("machineID")
    if not (isinstance(cur_mid, str) and HEX64_RE.match(cur_mid) and cur_mid not in used_machine_ids):
        ident["machineID"] = unique_hex64(used_machine_ids)
    cur_rid = ident.get("remoteControlMachineId")
    if not (isinstance(cur_rid, str) and UUID_RE.match(cur_rid) and cur_rid not in used_remote_ids):
        ident["remoteControlMachineId"] = unique_uuid(used_remote_ids)

    for k in IDENTITY_KEYS:
        if k in ident:
            root_data[k] = ident[k]

    id_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(id_dir, 0o700)
    atomic_write_json(slot_path, ident)
    atomic_write_json(root_path, root_data)
    print(f"OK:loaded:{slot}")
else:
    fail("未知的身份轮换操作")
PY
) || rc=$?
    if [ "$rc" -ne 0 ]; then
        log "FAIL:~/.claude.json 身份轮换($action/$slot)失败"
        [ -n "$msg" ] && printf '%s\n' "$msg"
        return 1
    fi
    log "已轮换 ~/.claude.json 身份状态($action/$slot)"
    return 0
}

# ---------- 清理 macOS 外围 HTTP 缓存与 Electron 瞬态缓存 ----------
cleanup_peripheral_caches() {
    local target
    for target in \
        "$HOME/Library/HTTPStorages/com.anthropic.claudefordesktop" \
        "$HOME/Library/HTTPStorages/com.anthropic.claudefordesktop.binarycookies" \
        "$HOME/Library/Cookies/com.anthropic.claudefordesktop.binarycookies" \
        "$HOME/Library/Caches/com.anthropic.claudefordesktop"; do
        [ -e "$target" ] || continue
        if [ -L "$target" ]; then
            log "WARN:跳过符号链接外围缓存: $target"
            continue
        fi
        rm -rf -- "$target" 2>/dev/null || log "WARN:清理外围 HTTP 缓存失败: $target"
    done
    return 0
}

cleanup_transient_data_caches() {
    local where="$1" rel target
    [ -d "$where" ] || return 0
    for rel in \
        "Cache" \
        "Code Cache" \
        "GPUCache" \
        "DawnCache" \
        "DawnGraphiteCache" \
        "DawnWebGPUCache" \
        "Service Worker" \
        "Network Persistent State"; do
        target="$where/$rel"
        [ -e "$target" ] || continue
        if [ -L "$target" ]; then
            log "WARN:跳过符号链接瞬态缓存: $rel"
            continue
        fi
        rm -rf -- "$target" 2>/dev/null || log "WARN:清理瞬态缓存失败: $rel"
    done
    return 0
}

# ---------- 原地换号防覆写门禁 ----------
guard_in_place_relogin() {
    local cur="$1" rc=0 msg=""
    msg=$(python3 - "$cur" "$DATA/config.json" "$BASE/accounts/$cur/config.json" <<'PY' 2>&1
import json
import sys
from pathlib import Path

slot, live_arg, archived_arg = sys.argv[1:4]


def read_uuid(path_str):
    p = Path(path_str)
    if not p.is_file() or p.is_symlink():
        return ""
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return ""
    if not isinstance(data, dict):
        return ""
    val = data.get("lastKnownAccountUuid")
    return val.strip() if isinstance(val, str) else ""


live_uuid = read_uuid(live_arg)
archived_uuid = read_uuid(archived_arg)
if live_uuid and archived_uuid and live_uuid != archived_uuid:
    print(f"FAIL:检测到当前登录账号与槽位 {slot} 已存档账号不一致（疑似应用内原地换号），已拒绝覆写原槽位存档以防丢号")
    raise SystemExit(1)
raise SystemExit(0)
PY
) || rc=$?
    if [ "$rc" -ne 0 ]; then
        log "FAIL:原地换号防覆写门禁拦截槽位 $cur"
        [ -n "$msg" ] && printf '%s\n' "$msg"
        return 1
    fi
    return 0
}

# ---------- 设备指纹去重与 ant-device-registry.json 单槽修剪 ----------
dedupe_and_prune_device_identity() {
    local outgoing="$1" incoming="$2" out="" line
    [ -d "$incoming" ] || return 0
    out=$(python3 - "$outgoing" "$incoming" <<'PY' 2>&1
import json
import os
import re
import sys
import tempfile
from pathlib import Path

out_dir = Path(sys.argv[1]) if sys.argv[1] else None
in_dir = Path(sys.argv[2])
UUID_RE = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")


def read_stripped(path):
    if not path or not path.is_file() or path.is_symlink():
        return ""
    try:
        return path.read_text(encoding="utf-8", errors="ignore").strip()
    except OSError:
        return ""


def read_ccd_salt(path):
    raw = read_stripped(path)
    if not raw:
        return ("", "")
    try:
        data = json.loads(raw)
        if isinstance(data, dict) and isinstance(data.get("salt"), str) and data["salt"].strip():
            return ("salt", data["salt"].strip())
    except ValueError:
        pass
    return ("raw", raw)


def atomic_write_json(path, payload):
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, ensure_ascii=False, indent=2)
            handle.write("\n")
        os.replace(tmp_name, str(path))
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


if out_dir and out_dir.is_dir():
    out_did = read_stripped(out_dir / "ant-did")
    in_did_path = in_dir / "ant-did"
    in_did = read_stripped(in_did_path)
    if out_did and in_did and out_did == in_did:
        try:
            in_did_path.unlink()
            print("WARN:检测到进出两槽 ant-did 碰撞，已删除目标副本 ant-did 以便重生成")
        except OSError:
            print("WARN:删除碰撞的 ant-did 失败")

    out_ccd_kind, out_ccd_val = read_ccd_salt(out_dir / "ccd-ids.json")
    in_ccd_path = in_dir / "ccd-ids.json"
    in_ccd_kind, in_ccd_val = read_ccd_salt(in_ccd_path)
    if out_ccd_val and in_ccd_val and out_ccd_kind == in_ccd_kind and out_ccd_val == in_ccd_val:
        try:
            in_ccd_path.unlink()
            print("WARN:检测到进出两槽 ccd-ids.json 碰撞，已删除目标副本 ccd-ids.json 以便重生成")
        except OSError:
            print("WARN:删除碰撞的 ccd-ids.json 失败")

# Prune ant-device-registry.json to only keep target slot's single lastKnownAccountUuid
target_uuid = ""
cfg_path = in_dir / "config.json"
if cfg_path.is_file() and not cfg_path.is_symlink():
    try:
        cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
        if isinstance(cfg, dict) and isinstance(cfg.get("lastKnownAccountUuid"), str):
            target_uuid = cfg["lastKnownAccountUuid"].strip()
    except (OSError, ValueError):
        pass

reg_path = in_dir / "ant-device-registry.json"
if reg_path.is_file() and not reg_path.is_symlink():
    try:
        reg = json.loads(reg_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        print("WARN:ant-device-registry.json 解析失败，已保守跳过修剪")
        raise SystemExit(0)

    def prune_uuid_dict(d):
        uuid_keys = [k for k in d.keys() if isinstance(k, str) and UUID_RE.match(k)]
        if not uuid_keys:
            return False, d
        changed = False
        new_d = {}
        for k, v in d.items():
            if isinstance(k, str) and UUID_RE.match(k):
                if target_uuid and k == target_uuid:
                    new_d[k] = v
                else:
                    changed = True
            else:
                new_d[k] = v
        return changed, new_d

    def prune_uuid_list(lst):
        uuid_fields = ("lastKnownAccountUuid", "accountUuid", "account_uuid", "uuid")
        has_account_items = any(
            isinstance(item, dict) and any(isinstance(item.get(f), str) and UUID_RE.match(item[f]) for f in uuid_fields)
            for item in lst
        )
        if not has_account_items:
            return False, lst
        new_lst = []
        changed = False
        for item in lst:
            if isinstance(item, dict):
                item_uuid = ""
                for f in uuid_fields:
                    val = item.get(f)
                    if isinstance(val, str) and UUID_RE.match(val):
                        item_uuid = val
                        break
                if item_uuid:
                    if target_uuid and item_uuid == target_uuid:
                        new_lst.append(item)
                    else:
                        changed = True
                    continue
            new_lst.append(item)
        return changed, new_lst

    changed_any = False
    recognized = False
    if isinstance(reg, dict):
        c, reg = prune_uuid_dict(reg)
        if c or any(isinstance(k, str) and UUID_RE.match(k) for k in reg.keys()):
            recognized = True
            changed_any = changed_any or c
        for container_key in ("accounts", "devices", "entries", "registry", "byAccount"):
            sub = reg.get(container_key)
            if isinstance(sub, dict):
                sc, new_sub = prune_uuid_dict(sub)
                if sc or any(isinstance(k, str) and UUID_RE.match(k) for k in sub.keys()):
                    recognized = True
                    if sc:
                        reg[container_key] = new_sub
                        changed_any = True
            elif isinstance(sub, list):
                sc, new_sub = prune_uuid_list(sub)
                if sc or any(isinstance(x, dict) for x in sub):
                    recognized = True
                    if sc:
                        reg[container_key] = new_sub
                        changed_any = True
    elif isinstance(reg, list):
        c, reg = prune_uuid_list(reg)
        if c or any(isinstance(x, dict) for x in reg):
            recognized = True
            changed_any = c

    if changed_any:
        atomic_write_json(reg_path, reg)
        print("INFO:已修剪 ant-device-registry.json，仅保留当前槽位账号记录")
    elif not recognized and reg:
        print("WARN:ant-device-registry.json 结构未识别，已保守跳过修剪")
PY
) || true
    while IFS= read -r line; do
        [ -n "$line" ] && log "$line"
    done <<< "$out"
    return 0
}

# ---------- ~/.claude 目录按槽位原子归档/还原与瞬态缓存清理 ----------
cleanup_dot_claude_caches() {
    local where="$1" rel target
    [ -d "$where" ] && [ ! -L "$where" ] || return 0
    for rel in "cache" "ide"; do
        target="$where/$rel"
        [ -e "$target" ] || continue
        if [ -L "$target" ]; then
            log "WARN:跳过符号链接 ~/.claude 瞬态项: $rel"
            continue
        fi
        rm -rf -- "$target" 2>/dev/null || log "WARN:清理 ~/.claude/$rel 失败"
    done
    return 0
}

preflight_dot_claude_archive() {
    local cur="$1" dot_src="$HOME/.claude" store_root="$BASE/claude-home"
    if [ -L "$dot_src" ] || [ -L "$store_root" ] || [ -L "$store_root/$cur" ]; then
        echo "FAIL:~/.claude 或其归档目录不能是符号链接"
        log "FAIL:账号$cur 的 ~/.claude 或归档目录存在符号链接，已拒绝归档"
        return 1
    fi
    if [ -e "$store_root/$cur.new" ] || [ -L "$store_root/$cur.new" ] \
        || [ -e "$store_root/$cur.previous" ] || [ -L "$store_root/$cur.previous" ]; then
        echo "FAIL:账号$cur 的 ~/.claude 存在待恢复快照，拒绝覆盖"
        log "FAIL:账号$cur 的 ~/.claude 存在待恢复快照，拒绝覆盖"
        return 1
    fi
    return 0
}

archive_dot_claude() {
    local cur="$1" dot_src="$HOME/.claude" store_root="$BASE/claude-home"
    local staged current previous moved=0 had_old=0
    preflight_dot_claude_archive "$cur" || return 1
    [ -d "$dot_src" ] || return 0

    cleanup_dot_claude_caches "$dot_src"
    mkdir -p "$store_root" && chmod 700 "$store_root" || {
        log "FAIL:无法创建 ~/.claude 归档目录"
        return 1
    }
    staged="$store_root/$cur.new"
    current="$store_root/$cur"
    previous="$store_root/$cur.previous"

    if mv "$dot_src" "$staged" 2>/dev/null; then
        moved=1
    else
        if [ -e "$staged" ] || [ -L "$staged" ]; then
            log "FAIL:账号$cur 的 ~/.claude 归档移动不完整，保留现场"
            return 1
        fi
        if ! copy_tree "$dot_src" "$staged"; then
            log "FAIL:账号$cur 的 ~/.claude 归档复制失败，保留现场"
            return 1
        fi
    fi
    chmod 700 "$staged" 2>/dev/null || true

    if [ -e "$current" ] || [ -L "$current" ]; then
        if ! mv "$current" "$previous"; then
            if [ "$moved" -eq 1 ]; then
                mv "$staged" "$dot_src" || log "WARN:账号$cur 的 ~/.claude 保留在暂存位置"
            else
                rm -rf "$staged" 2>/dev/null || true
            fi
            log "FAIL:账号$cur 的旧 ~/.claude 快照无法安全转存"
            return 1
        fi
        had_old=1
    fi
    if ! mv "$staged" "$current"; then
        if [ "$had_old" -eq 1 ]; then
            mv "$previous" "$current" || log "WARN:账号$cur 的旧 ~/.claude 快照保留在恢复位置"
        fi
        if [ "$moved" -eq 1 ]; then
            mv "$staged" "$dot_src" || log "WARN:账号$cur 的 ~/.claude 保留在暂存位置"
        fi
        log "FAIL:账号$cur 的 ~/.claude 归档提交失败"
        return 1
    fi
    if [ "$moved" -eq 0 ]; then
        rm -rf "$dot_src" 2>/dev/null || true
    fi
    if [ "$had_old" -eq 1 ]; then
        rm -rf "$previous" || log "WARN:账号$cur 的旧 ~/.claude 副本需手动清理"
    fi
    log "已同步存档账号$cur 的 ~/.claude 目录"
    return 0
}

load_dot_claude() {
    local target="$1" dot_dst="$HOME/.claude" dot_new="$HOME/.claude.new"
    local store_dir="$BASE/claude-home/$target"
    if [ -L "$dot_dst" ] || [ -L "$dot_new" ] || [ -L "$BASE/claude-home" ] || [ -L "$store_dir" ]; then
        echo "FAIL:~/.claude 或归档目录不能是符号链接"
        log "FAIL:载入账号$target 的 ~/.claude 时检测到符号链接，已拒绝覆盖"
        return 1
    fi
    rm -rf "$dot_new"
    if [ -d "$store_dir" ]; then
        if ! copy_tree "$store_dir" "$dot_new"; then
            log "FAIL:账号$target 的 ~/.claude 存档载入失败"
            echo "FAIL:账号$target 的 ~/.claude 存档载入失败"
            return 1
        fi
    else
        if ! mkdir -p "$dot_new"; then
            log "FAIL:无法初始化账号$target 的 ~/.claude 目录"
            echo "FAIL:无法初始化账号$target 的 ~/.claude 目录"
            return 1
        fi
    fi
    chmod 700 "$dot_new" 2>/dev/null || true
    cleanup_dot_claude_caches "$dot_new"
    if ! { rm -rf "$dot_dst" && mv "$dot_new" "$dot_dst"; }; then
        log "FAIL:切换账号$target 的 ~/.claude 目录失败"
        echo "FAIL:切换账号$target 的 ~/.claude 目录失败"
        return 1
    fi
    return 0
}

archive_current() {
    local cur="$1"
    local t0 staged current previous moved=0 had_old=0
    t0=$(date +%s)
    guard_in_place_relogin "$cur" || return 1
    preflight_dot_claude_archive "$cur" || return 1
    cleanup_transient_data_caches "$DATA"
    prune_cli_versions "$DATA"
    staged="$BASE/accounts/$cur.new"
    current="$BASE/accounts/$cur"
    previous="$BASE/accounts/$cur.previous"

    # An interrupted archive may be the only remaining copy. Never clear it
    # automatically, or delete the previous snapshot before the new one commits.
    if [ -e "$staged" ] || [ -L "$staged" ] || [ -e "$previous" ] || [ -L "$previous" ]; then
        log "FAIL:账号$cur 存在待恢复快照，拒绝覆盖"
        return 1
    fi
    if mv "$DATA" "$staged" 2>/dev/null; then
        moved=1
    else
        # A cross-volume move may leave a partial destination on failure.
        if [ -e "$staged" ] || [ -L "$staged" ]; then
            log "FAIL:账号$cur 归档移动不完整，保留现场"
            return 1
        fi
        if ! copy_tree "$DATA" "$staged"; then
            log "FAIL:账号$cur 归档复制失败，保留现场"
            return 1
        fi
    fi

    if [ -e "$current" ] || [ -L "$current" ]; then
        if ! mv "$current" "$previous"; then
            if [ "$moved" -eq 1 ]; then
                mv "$staged" "$DATA" || log "WARN:账号$cur 数据保留在暂存位置"
            fi
            log "FAIL:账号$cur 旧快照无法安全转存"
            return 1
        fi
        had_old=1
    fi
    if ! mv "$staged" "$current"; then
        if [ "$had_old" -eq 1 ]; then
            mv "$previous" "$current" || log "WARN:账号$cur 旧快照保留在恢复位置"
        fi
        if [ "$moved" -eq 1 ]; then
            mv "$staged" "$DATA" || log "WARN:账号$cur 当前数据保留在暂存位置"
        fi
        log "FAIL:账号$cur 归档提交失败"
        return 1
    fi
    if [ "$had_old" -eq 1 ]; then
        rm -rf "$previous" || log "WARN:账号$cur 旧快照副本需手动清理"
    fi
    if ! archive_dot_claude "$cur"; then
        log "FAIL:账号$cur ~/.claude 目录归档失败"
        return 1
    fi
    if ! rotate_claude_json archive "$cur"; then
        log "FAIL:账号$cur ~/.claude.json 身份归档失败"
        return 1
    fi
    log "已存档账号$cur ($(( $(date +%s) - t0 ))s)"
}

# 快照复制:APFS 上用 clonefile(COW) 近乎瞬时,不改写已有快照;不支持时回退 ditto 全量复制
copy_tree() {
    src="$1"; dst="$2"
    if [ "${CLAUDE_SWITCHER_NO_CLONE:-0}" != "1" ] && cp -cRp "$src" "$dst" 2>/dev/null; then
        return 0
    fi
    rm -rf "$dst"
    ditto "$src" "$dst"
}

# 只接受 A-D 四个账号槽位
valid_account() {
    case "${1:-}" in
        A|B|C|D) return 0 ;;
        *) echo "FAIL:账号必须是 A、B、C 或 D"; return 1 ;;
    esac
}

# ---------- 跨身份保留(可选) ----------
# 校验相对路径的每个分量都不是符号链接,避免把 DATA 外的内容带进快照
keep_path_safe() {
    local rel="$1" prefix="$DATA" part
    while [ -n "$rel" ]; do
        part="${rel%%/*}"
        if [ "$part" = "$rel" ]; then rel=""; else rel="${rel#*/}"; fi
        [ -z "$part" ] && continue
        prefix="$prefix/$part"
        [ -L "$prefix" ] && return 1
    done
    return 0
}

# 归档当前账号之前,把 keep 列表里存在的路径收进暂存目录
stage_keep_paths() {
    local keepf="$BASE/keep-in-workspace.txt"
    local stage="$BASE/keep-stage"
    local rel src dst count=0
    KEEP_STAGED=0
    [ -f "$keepf" ] || return 0
    # 上次还原失败时 stage 可能是唯一完整副本,不自动覆盖
    if [ -e "$stage" ] || [ -L "$stage" ]; then
        log "FAIL:跨身份保留暂存目录已存在，请检查或重试上次切换: $stage"
        return 1
    fi
    while IFS= read -r rel || [ -n "$rel" ]; do
        rel="${rel%$'\r'}"
        case "$rel" in
            ''|'#'*|[[:space:]]*'#'*) continue ;;
            /*) log "WARN:keep 路径必须是相对路径，已跳过: $rel"; continue ;;
            *..*) log "WARN:keep 路径不能包含 ..，已跳过: $rel"; continue ;;
        esac
        while [ "${rel%/}" != "$rel" ]; do rel="${rel%/}"; done
        while [ "${rel#./}" != "$rel" ]; do rel="${rel#./}"; done
        if [ -z "$rel" ] || [ "$rel" = "." ]; then
            log "WARN:keep 路径为空或指向数据目录本身，已跳过: $rel"
            continue
        fi
        if ! keep_path_safe "$rel"; then
            log "WARN:keep 路径含符号链接，已跳过: $rel"
            continue
        fi
        src="$DATA/$rel"
        [ -e "$src" ] || continue
        dst="$stage/$rel"
        if ! mkdir -p "$(dirname "$dst")" || ! ditto "$src" "$dst"; then
            rm -rf "$stage"
            log "FAIL:跨身份保留暂存失败"
            return 1
        fi
        count=$((count + 1))
    done < "$keepf"
    if [ "$count" -eq 0 ]; then
        rm -rf "$stage"
        log "跨身份保留:没有需要保留的路径"
        return 0
    fi
    KEEP_STAGED=$count
    log "跨身份保留:已收起 $count 条路径"
    return 0
}

# 还原目标账号后,把暂存内容合并回 DATA;失败时保留 stage 供排查
restore_keep_paths() {
    local stage="$BASE/keep-stage"
    [ -d "$stage" ] || return 0
    if ! ditto "$stage/" "$DATA/"; then
        log "FAIL:跨身份保留还原失败，暂存保留在 $stage"
        return 1
    fi
    rm -rf "$stage"
    log "跨身份保留:已还原 ${KEEP_STAGED:-0} 条路径到新账号"
    return 0
}

switch_to() {
    target="${1:-}"
    valid_account "$target" || return 1
    cli_lock_acquire || return 1
    ensure_claude_wrapper
    cur="none"; [ -f "$BASE/current" ] && cur=$(cat "$BASE/current")
    just_archived=0

    # 首次运行:把当前登录中的状态收编为账号A
    if [ "$cur" = "none" ] && [ -d "$DATA" ] && [ -n "$(ls -A "$DATA" 2>/dev/null)" ]; then
        cli_lock_acquire || return 1
        quit_claude || { echo "FAIL:Claude 未能退出，请手动退出后重试"; return 1; }
        quit_cli || { echo "FAIL:Claude Code 未能退出，请手动退出后重试"; return 1; }
        if [ -s "$BASE/keep-in-workspace.txt" ]; then
            stage_keep_paths || { echo "FAIL:跨身份保留暂存失败，已停止切换"; return 1; }
        fi
        archive_current A || {
            rm -rf "$BASE/keep-stage"
            echo "FAIL:首次账号归档失败，已停止切换"; return 1
        }
        just_archived=1
        cur="A"; write_current_slot "$cur" || { echo "FAIL:无法更新当前槽位状态"; return 1; }
        log "首次运行:当前登录状态已收编为账号A"
        echo "NOTE:已将当前登录收编为账号A"
    fi

    if [ "$cur" = "$target" ]; then
        # 归档是移动语义;首次收编或上次切换中断后,先用存档恢复 DATA 与 ~/.claude
        if [ ! -d "$DATA" ]; then
            if [ ! -d "$BASE/accounts/$target" ]; then
                echo "FAIL:账号$target 数据目录缺失，已停止切换"; return 1
            fi
            if ! copy_tree "$BASE/accounts/$target" "$DATA"; then
                echo "FAIL:账号$target 还原失败，已停止切换"; return 1
            fi
        fi
        if [ ! -d "$HOME/.claude" ] && [ -d "$BASE/claude-home/$target" ]; then
            load_dot_claude "$target" || return 1
        elif [ -d "$HOME/.claude" ]; then
            cleanup_dot_claude_caches "$HOME/.claude"
        fi
        prune_cli_versions "$DATA"
        # 上次还原失败留下的 stage,在当前账号上重试合并
        if [ -d "$BASE/keep-stage" ]; then
            restore_keep_paths || { echo "FAIL:跨身份保留还原失败，暂存保留在 $BASE/keep-stage"; return 1; }
        fi
        open -a "Claude"
        echo "INFO:当前已是账号$target"
        return 0
    fi

    cli_lock_acquire || return 1
    quit_claude || { echo "FAIL:Claude 未能退出，请手动退出后重试"; return 1; }
    quit_cli || { echo "FAIL:Claude Code 未能退出，请手动退出后重试"; return 1; }

    local outgoing_archive=""
    if [ "$just_archived" = "0" ] && [ "$cur" != "none" ] && [ -d "$DATA" ]; then
        if [ -s "$BASE/keep-in-workspace.txt" ]; then
            stage_keep_paths || { echo "FAIL:跨身份保留暂存失败，已停止切换"; return 1; }
        fi
        archive_current "$cur" || {
            rm -rf "$BASE/keep-stage"
            echo "FAIL:账号$cur 归档失败，已停止切换"; return 1
        }
    fi
    if [ "$cur" != "none" ] && [ -d "$BASE/accounts/$cur" ]; then
        outgoing_archive="$BASE/accounts/$cur"
    fi

    cleanup_peripheral_caches

    rm -rf "$DATA.new"
    t0=$(date +%s)
    if [ -d "$BASE/accounts/$target" ]; then
        if ! copy_tree "$BASE/accounts/$target" "$DATA.new"; then
            log "FAIL:账号$target 存档载入失败"
            echo "FAIL:账号$target 存档载入失败，暂存保留在 $BASE/keep-stage"
            return 1
        fi
        log "已载入账号$target 存档 ($(( $(date +%s) - t0 ))s)"
    else
        if ! mkdir -p "$DATA.new"; then
            log "FAIL:无法创建账号$target 数据目录"
            echo "FAIL:无法创建账号$target 数据目录"
            return 1
        fi
        log "账号$target 无存档，将以全新状态初始化"
    fi
    cleanup_transient_data_caches "$DATA.new"
    dedupe_and_prune_device_identity "$outgoing_archive" "$DATA.new"

    if ! { rm -rf "$DATA" && mv "$DATA.new" "$DATA"; }; then
        log "FAIL:载入账号$target 失败"
        echo "FAIL:载入账号$target 失败，暂存保留在 $BASE/keep-stage"
        return 1
    fi
    prune_cli_versions "$DATA"
    if ! load_dot_claude "$target"; then
        echo "FAIL:账号$target ~/.claude 目录载入失败，已中止切换"
        return 1
    fi
    if ! rotate_claude_json load "$target"; then
        echo "FAIL:账号$target ~/.claude.json 身份载入失败，已中止切换"
        return 1
    fi
    if [ "$target" != "A" ]; then
        prepare_cli_config_dir "$target" || return 1
    fi
    write_current_slot "$target" || { echo "FAIL:无法更新当前槽位状态"; return 1; }

    if [ -d "$BASE/keep-stage" ]; then
        if ! restore_keep_paths; then
            echo "FAIL:跨身份保留还原失败，暂存保留在 $BASE/keep-stage"
            return 1
        fi
    fi

    open -a "Claude"
    log "已切换到账号$target 并启动 ($(( $(date +%s) - t0 ))s)"
    echo "OK:已切换到账号$target ($(( $(date +%s) - t0 ))s)"
    return 0
}

operation="${1:-}"
started_at=$(date +%s)
summary=""
case "$operation" in
    network-rebuild)
        case "${2:-}" in
            preview|apply|state|rollback) "$0" _network-rebuild "${@:2}" ;;
            validate)
                if [ "$#" -ne 2 ] || ! "$0" _network-rebuild has-pending >/dev/null 2>&1; then
                    echo '{"schema":1,"kind":"network_rebuild","success":false,"message":"当前没有有效的待验收记录。"}'
                    exit 1
                fi
                "$0" _network-rebuild busy >/dev/null 2>&1
                busy_rc=$?
                if [ "$busy_rc" -ne 1 ] || ! check >/dev/null 2>&1; then
                    echo '{"schema":1,"kind":"network_rebuild","success":false,"pending":true,"message":"保护环境尚未恢复或操作仍在执行。请先启用代理、TUN 和原有安全设置，再检查；启动锁定保留。"}'
                    exit 1
                fi
                "$0" _network-rebuild finish
                ;;
            *) echo '{"schema":1,"kind":"network_rebuild","success":false,"message":"请使用 preview <1|2|3>、apply <层级> <预检令牌>、state、validate 或 rollback。"}'; exit 2 ;;
        esac
        ;;
    check)  check ;;
    checkdetail)
        OUT_FILE="$BASE/last-check.txt"
        # The full report contains addresses and belongs in private local state.
        # Render this invocation's report even if another audit runs concurrently.
        check_temp=$(mktemp "$BASE/.last-check.XXXXXXXX") || exit 1
        trap 'rm -f "$check_temp"' EXIT
        {
            echo "# $(date '+%F %T') pid=$$ 开始"
            checkdetail
            rc=$?
            echo "# 结束"
        } > "$check_temp" 2>&1
        cat "$check_temp"
        summary=$(awk -F= '{ split($2, s, ":"); if ($1 != "" && s[1] ~ /^(ok|warn|fail|skip)$/) print $1 "=" s[1] }' "$check_temp" | tr '\n' ' ')
        if [ -d "$OUT_FILE" ] || ! mv -f "$check_temp" "$OUT_FILE"; then
            echo '无法保存检查结果' >&2
            rc=1
        fi
        ;;
    fix) fix ;;
    status) status ;;
    switch) switch_to "${2:-}" ;;
    set-region) set_region ;;
    set-client) set_client "${2:-}" "${3:-}" ;;
    get-client) get_client ;;
    detect-client) detect_client_state ;;
    guard-exit-ip) guard_exit_ip ;;
    quit-desktop-helpers) quit_desktop_helpers ;;
    get-clash-party-controller) clash_party_ctl get "$BASE" ;;
    set-clash-party-controller) clash_party_ctl set "$BASE" "${2:-}" ;;
    update) self_update "${2:-}" ;;
    update-check) self_update --check ;;  # 只读检查;独立入口,避免旧版核心把 --check 当成真实更新
    open-safe) open_safe "${2:-}" ;;
    cli-info) cli_info ;;
    cli) run_cli "${@:2}" ;;
    cli-current) cli_current ;;
    quit-claude) quit_all_claude ;;
    snapshot-export) snapshot_export "${2:-}" "${3:-}" "${4:-}" ;;
    snapshot-import) snapshot_import "${2:-}" "${3:-}" "${4:-}" ;;
    export-diagnostics) "$0" _support export-diagnostics "${2:-}" ;;
    get-check-config) "$0" _support config-get ;;
    set-check-config) "$0" _support config-set "${2:-}" ;;
    get-tool-config) "$0" _support tools-get "$COUNTRY_TARGET" "$TZ_TARGET" "$LOCALE_TARGET" "$PROXY_MODE" ;;
    get-ip-history) "$0" _support ip-history ;;
    nic-lock) "$0" _nic-lock "$PROXY_MODE" "${@:2}" ;;
    set-keep-paths) "$0" _support keep-set "${2:-}" ;;
    write-merge-rules) write_merge_rules ;;  # 隐藏入口:供安装器调用,保证两处合并逻辑一致
    fingerprint) fingerprint ;;
    *) echo "用法: claude-switch.sh check|checkdetail|fix|status|switch A|B|C|D|set-region|set-client <mode>|get-clash-party-controller|set-clash-party-controller <port|addr|sock|auto>|update [--check|--auto|--gui]|update-check|fingerprint|snapshot-export <A|B|C|D> <file>|snapshot-import <file> <A|B|C|D>|open-safe <url>|cli-info|cli [args...]|cli-current|quit-claude|export-diagnostics <file>|get-check-config|set-check-config <json>|diagnose-proxy [--proxy URL|--config FILE]|network-rebuild <preview|apply|state|validate|rollback> [args...]"; exit 2 ;;
esac
# checkdetail 分支内部已保存返回码;其他分支取 case 的最终状态。
# 判断本身会改变 $?，所以必须先捕获 dispatch_rc，再按操作类型落 rc。
dispatch_rc=$?
if [ "$operation" != "checkdetail" ]; then
    rc=$dispatch_rc
fi
case "$operation" in
    get-check-config|set-check-config|get-tool-config|get-ip-history|nic-lock|set-keep-paths|export-diagnostics|detect-client|guard-exit-ip|quit-desktop-helpers|network-rebuild|get-clash-party-controller|set-clash-party-controller) ;;
    *) log_result "$started_at" "$operation" "$rc" "$summary" ;;
esac
exit "$rc"

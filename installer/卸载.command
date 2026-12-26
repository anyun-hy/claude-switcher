#!/bin/bash
clear
echo "=============================="
echo "  Claude 账号切换器 - 卸载"
echo "=============================="
echo ""
sudo launchctl bootout system/local.claude-bodyguard 2>/dev/null
sudo launchctl bootout system/local.tz-watchdog 2>/dev/null
sudo launchctl bootout system/local.claude-update 2>/dev/null
if [ -d /var/run/claude-switcher-nic-lock ]; then
    [ ! -L /var/run/claude-switcher-nic-lock/control/stop ] && : > /var/run/claude-switcher-nic-lock/control/stop 2>/dev/null || true
    sleep 0.3
fi
sudo /sbin/pfctl -a com.apple/000.claude-switcher -F all >/dev/null 2>&1 || true
sudo rm -rf /var/run/claude-switcher-nic-lock
sudo rm -f /Library/LaunchDaemons/local.claude-bodyguard.plist /Library/LaunchDaemons/local.tz-watchdog.plist /Library/LaunchDaemons/local.claude-update.plist
sudo rm -rf "/Library/Application Support/claude-switcher"
launchctl bootout "gui/$(id -u)/local.claude-update" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/local.claude-update.plist"
# 仅删除可确认属于本项目的 App，兼容旧版桌面位置。
remove_app_bundle() {
    local target="$1" bundle_id
    [ -e "$target" ] || [ -L "$target" ] || return 0
    if [ -L "$target" ]; then
        echo "⚠️ App 路径是符号链接，未删除: $target"; return 1
    fi
    bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$target/Contents/Info.plist" 2>/dev/null)
    [ "$bundle_id" = "local.claude-switcher" ] || { echo "⚠️ 无法确认 App 身份，未删除: $target"; return 1; }
    if [ -w "${target%/*}" ] && [ -w "$target" ]; then
        rm -rf "$target"
    else
        sudo rm -rf "$target"
    fi
}
app_removal_failed=0
remove_app_bundle "/Applications/Claude Switcher.app" || app_removal_failed=1
remove_app_bundle "/Applications/Claude切换器.app" || app_removal_failed=1
remove_app_bundle "$HOME/Desktop/Claude切换器.app" || app_removal_failed=1
rm -f "$HOME/.local/bin/claude-switch.sh" "$HOME/.local/bin/claude-bodyguard.sh" "$HOME/.local/bin/tz-watchdog.sh" "$HOME/.local/bin/local.claude-bodyguard.plist" "$HOME/.local/bin/local.tz-watchdog.plist" "$HOME/.local/bin/local.claude-update.plist" "$HOME/.local/bin/claude-switch.sh.bak" "$HOME/.local/bin/claude-bodyguard.sh.bak" "$HOME/.local/bin/tz-watchdog.sh.bak"
if [ -f "$HOME/.local/bin/claude" ] && [ ! -L "$HOME/.local/bin/claude" ] && head -n 5 "$HOME/.local/bin/claude" 2>/dev/null | grep -q 'claude-switcher-cli-wrapper'; then
    rm -f "$HOME/.local/bin/claude" "$HOME/.local/bin/claude.bak"
fi
rm -f "$HOME/.claude-switcher/stun-probe.py" "$HOME/.claude-switcher/config.env" "$HOME/.claude-switcher/checks.json" "$HOME/.claude-switcher/last-check.txt" "$HOME/.claude-switcher/lastip" "$HOME/.claude-switcher/iphistory.log" "$HOME/.claude-switcher/update.log"
rm -rf "$HOME/Library/Logs/claude-switch.log" "$HOME/Library/Logs/claude-bodyguard.log" "$HOME/Library/Logs/tz-watchdog.log" "$HOME/Library/Logs/claude-switcher"
echo ""
if [ "$app_removal_failed" -eq 0 ]; then
    echo "✅ 已卸载。"
else
    echo "⚠️ 部分 App 未能卸载，请检查上面的提示。"
fi
echo "注意: 账号存档保留在 ~/.claude-switcher/(含你的登录态),要删干净可手动: rm -rf ~/.claude-switcher"
echo "置顶规则提示: 如曾在 Clash Verge 配置过置顶规则,可手动清空 全局扩展配置(Merge.yaml);其他客户端的规则请自行检查。"
echo ""
read -n 1 -s -r -p "按任意键关闭窗口..."

[ "$app_removal_failed" -eq 0 ] || exit 1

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

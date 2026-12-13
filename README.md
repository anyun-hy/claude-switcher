<div align="center">

# Claude 切换器

[English](README.en.md) · [上游 Releases](https://github.com/YOURSJEYO/claude-switcher/releases/latest)

**Fail-Closed 账号环境管理器 —— 把真实 IP 泄漏拦截在启动之前**

> 🛠️ **本项目持续活跃更新中**——防护项随目标平台风控演进不断增加，见下方[路线图](#路线图)。

[![License: AGPL-3.0-only](https://img.shields.io/badge/License-AGPL--3.0--only-blue.svg)](LICENSE)
[![Upstream release](https://img.shields.io/github/v/release/YOURSJEYO/claude-switcher?label=upstream%20release&color=blue)](https://github.com/YOURSJEYO/claude-switcher/releases/latest)
[![Platform](https://img.shields.io/badge/Platform-macOS-blue.svg)]()
[![Windows](https://img.shields.io/badge/Windows-Beta-lightgrey.svg)](windows/)
[![Linux](https://img.shields.io/badge/Linux-Beta-lightgrey.svg)](linux/)
[![UI](https://img.shields.io/badge/UI-SwiftUI-orange.svg)]()
[![Dependencies](https://img.shields.io/badge/Dependencies-Zero-brightgreen.svg)]()

<img src="assets/icon-2048.png" width="128">

</div>

> **本 fork**：[anyun-hy/claude-switcher](https://github.com/anyun-hy/claude-switcher) 基于 [YOURSJEYO/claude-switcher](https://github.com/YOURSJEYO/claude-switcher) 维护，保留原作者署名及 AGPL-3.0-only 许可证，并加入 macOS TAG 基础兼容。自己的 `main` 合入上游更新并保留适配；macOS 核心的检查更新与安装更新均使用自己的仓库 `main`。TAG 用户请按下方源码方式安装，适配边界和维护流程见 [TAG 适配说明](docs/TAG_ADAPTATION.md)。

---

## 用途声明

本项目用于在合规地区管理多个 Claude 账号的本地环境与登录态，面向因出差、旅居等原因身处支持地区的用户。请遵守 Anthropic 服务条款；禁止用于账号转售、共享、代注册或规避地区限制。本地环境检查只影响本机配置，不改变服务端记录，也不构成账号不被限制的保证。

### 官方版本免费与举报

本项目官方版本免费提供，维护者不会以收费方式出售官方安装包或账号服务。任何人不得冒充官方、维护者或授权渠道销售“官方 Claude 切换器”，也不得删除版权和许可证声明、隐瞒修改内容，或用额外条款限制 AGPL-3.0-only 已授予的权利。

AGPL-3.0-only 允许在履行许可证义务的前提下再分发和收费，因此仅仅“收费”本身不等于违规。若发现有人冒充官方销售，或销售版本未提供对应源代码、删除许可证声明、隐瞒修改内容，请通过 [Issue](https://github.com/YOURSJEYO/claude-switcher/issues) 举报，并附上商品链接、页面截图和版本信息。请勿公开买家个人信息、订单信息或账号凭据。

macOS App 会在首次启动时显示此提醒（老用户升级后也会看到一次）。点击「知道了」后不再自动弹出；仅关闭提醒不会标记已读，下次启动仍会提醒。之后可从主窗口底部「关于」菜单或菜单栏的「官方版本免费与举报」再次查看，原有「安全防护体系公告」也保留在「关于」菜单中。

## 为什么做这个

AI 服务平台的风控已经从"看 IP"进化到**全维度环境画像**：时区、Locale、DNS 出口、WebRTC 候选地址、设备指纹、行为时序。绝大多数封号不是因为你做错了什么，而是某个你没意识到的场景里，真实出口 IP 悄悄溜出去了一次——哪怕只是一个 TCP SYN 握手包。

本项目的立场：**防御不建立在"用户记得"上，而建立在系统级的硬性约束上**。

> 代理暴毙、软件静默升级、随手乱点——这些场景下受保护进程会被保镖在秒级终止，裸连窗口被压缩到最小。这是**进程级急停**，不是防火墙级保证：巡检周期内存在固有的 TOCTOU 窗口，边界说明见 [SECURITY.md](SECURITY.md)。

## 核心创新

### 1. Block-on-Fail 环境审计引擎

每次启动前执行 14 项环境指纹审计。**硬性安全项失败时，应用不会被拉起**；只有显式配置的非关键项可以跳过或降级为警告，跳过不代表检查通过。

| # | 检查项 | 防什么 |
|---|---|---|
| 01 | 代理内核 | 代理根本没在跑就启动 |
| 02 | TUN 网卡 | 系统代理开着但流量没被接管 |
| 03 | 出口 IP | 出口国家/地区异常 |
| 04 | IP 一致性 | 出口 IP 突变（跳节点是风控信号） |
| 05 | 时区 | 系统时区与 IP Geo-location 冲突 |
| 06 | 地区 Locale | 系统区域设置不符 |
| 07 | IPv6 | 双栈旁路直连（最隐蔽的泄漏通道之一） |
| 08 | DNS 隧道 | Fake-IP 校验，杜绝明文 DNS 泄漏 |
| 09 | WebRTC | 多节点 STUN 交叉探测（详见第 2 节） |
| 10 | 保镖守护进程 | Kill-Switch 是否在线（详见第 3 节） |
| 11 | 置顶路由规则 | 生态域名是否被强制走代理（详见第 6 节） |
| 12 | 客户端语言 | 核对语言与目标地区；Windows 读取 Claude 配置，不代表已验证运行中的 JS 语言值 |
| 13 | ASN 属性 | macOS 识别已知运营商并显示 ASN 登记类型，具体 IP 的住宅属性仍需单独验证。Windows 检测边界见 [说明](windows/README.md#客户端语言与-asn-检查) |
| 14 | 生态可达性 | claude.ai / api.anthropic.com 连通性验证 |

> **Windows 版另有 4 项可选的 IP 信誉检查**（`IP纯净度`/`IP代理标记`/`IP机房属性`/`IP黑名单`），用于分辨机房地址与代理池——同一个国家、同一个地区，地址信誉天差地别。这 4 项需自备信誉数据源，不配置就显示「未配置」，详见 [Windows 说明](windows/README.md#ip-信誉四联检)。

> macOS「IP 与上次一致」在最近一次出口地址变化后保留黄色警告 48 小时。左侧检查列表显示是否跨网段、归属地是否变化。点「查看对比」后，右栏逐项显示前后的 IP、CIDR 网段、归属地、ASN、运营组织和网络类型。换回之前的地址也会重新计时。
>
> 每次完整检查取当前出口的 IP 数据（ipapi.co，失败时依次回退 ipinfo.io、api.ip.sb、ipwho.is），确认响应中的 IP 与出口检测一致后才采信。RIPEstat 只查询当前出口，返回的 BGP 前缀须包含该 IP，发布者须包含本轮识别的 ASN。资料缺失时使用地理库提供的 CIDR，对比中会标注每侧来源。前后来源不同时，网段结论显示未确认。PeeringDB 提供 ASN 登记的网络类型。关闭「ASN 属性」时，IP 变化详情只显示地址和出口国家。关闭「IP 与上次一致」时暂停比较与记录。前后详情只保存在本机检查状态中，客户端日志和诊断包只记录检查状态。

### 2. 纯标准库手写 STUN 协议栈的 WebRTC 泄漏探针

不依赖浏览器内核（headless Chrome 的 ICE 子系统在无人值守场景下根本不工作——我们踩过这个坑），直接用 `socket` + `struct` 手工构造 RFC 5389 Binding Request，解析 XOR-MAPPED-ADDRESS。

真正的创新在**交叉验证拓扑**：探测列表同时包含全球节点（Google/Cloudflare）与国内骨干节点——走隧道时应回传代理出口 IP，裸连时国内节点必然秒回并当场抓获真实 IP。两种状态可区分、零误报、不依赖"恰好不通"。

### 3. Fail-Closed Kill-Switch

macOS 保镖按 **1 秒间隔**调度巡检（内核进程 × 虚拟网卡双因子），发现异常后向受保护进程发送终止信号。`StartInterval` 与 `ThrottleInterval` 均设为 1 秒，避免默认启动限流；这是调度目标，实际响应还受脚本执行耗时和系统调度影响，不能保证异常发生后恰好 1 秒内完成关闭。每轮只查本机进程、网卡并写健康记录，不执行整套网络安检。Windows / Linux 保镖保持原有 10 秒间隔。

已有 macOS 安装需要通过安装器或界面「立即更新」同步系统调度 plist 并重新注册服务，才会采用新频率；仅替换核心脚本或后台自动更新不会修改系统调度。命令行 `update-check` 会报告调度配置差异。

从尚不支持调度同步的旧核心升级时，第一轮可能只更新核心与界面，需在核心更新完成后再次点击「立即更新」同步调度，或直接使用新版安装器。健康记录的 30 秒有效期继续保留以兼容旧版守护，不能将它误认为巡检间隔。

macOS 的「保镖在线」必须有实际巡检成功的依据：新版保镖每次完成后，在系统脚本同目录原子写入 root 所有、权限 644 的 `claude-bodyguard-health`（仅含格式版本、完成时间、客户端模式和成功/失败）。服务未注册、最近执行失败、记录异常或超过 30 秒未完成巡检，均显示红色并阻止启动。旧保镖没有这份记录时，检查会只读等待最多 15 秒，必须观察到新一轮执行成功才能通过；仅注册服务不算在线。新核心可据此兼容尚未同步的旧守护，无需为了升级放宽检查。

当前巡检状态与上次保护事件分开显示；历史事件可悬停在「保镖在线」详情上查看。日志中的“代理离线、已关闭 Claude”描述过去一次保护动作，不代表保镖当前离线。代理、TUN 是否在线仍分别检查；保镖本身不能跳过或降级为警告。新界面遇到只凭服务注册或历史日志报绿的旧核心，会提示更新核心后重查。

macOS 核心与保镖用系统返回的可执行文件路径识别代理，搜索或调试命令参数里的代理名称不算冲突。真实多客户端冲突仍按原有规则阻止启动并触发保护。界面轮询只返回状态；自动急停由系统保镖执行，按安装用户核对目标，日志分别记录触发原因、PID 和信号发送结果。

### 4. Session Snapshot 快照隔离

多账号不是"登出再登入"（那会产生大量认证事件与指纹抖动），而是**物理交换数据卷**：每个账号持有独立的 Device Fingerprint、OAuth Credential 与本地状态，切换时原子化封存/载入。对服务端而言，每个账号看到的都是一台恒定不变的设备。

切换开销被压到"零拷贝"级别：归档是**同卷移动**（rename，瞬时完成），载入走 **APFS clonefile / reflink 的写时复制（COW）**——只有日后被修改的数据块才会真正复制。macOS 不支持 clonefile 时自动回退 `ditto` 全量复制，Linux 回退普通 `cp -a`（可用 `CLAUDE_SWITCHER_NO_CLONE=1` 强制走回退路径）。

### 5. 配置漂移自愈（Watchdog）

软件更新会静默重置你的安全配置（我们的生产环境里，TUN 开关被代理客户端更新重置了 4 次，系统时区被改回 8 次）。Watchdog 周期巡检 + 基线回滚 + 全程留痕，配置漂移从"事故"降级为"日志里的一行记录"。

### 6. Pinned Routing 置顶路由

目标服务全家族域名及其生态依赖（Turnstile 人机验证 / Telemetry / Payment / Support）置顶锁定代理路由，优先级高于任何第三方分流规则集——不信任、不验证、直接免疫规则库误判。

## 实战战绩

这不是玩具项目，每个机制都有生产环境实战记录：

```
2026-10-07 00:31:12  代理离线(内核或TUN丢失),已自动关闭 Claude   ← Kill-Switch 真实拦截
2026-10-04 12:55:26  时区异常: [Asia/Shanghai] 已自动恢复        ← Watchdog 第 8 次拦截漂移
```

## 界面

![Screenshot](docs/screenshot.png)

原生 SwiftUI 单文件应用（无 Xcode 工程、无第三方依赖，`swiftc` 一条命令出可执行文件），图标由 Swift 代码程序生成——整个仓库不含一张设计素材。

右侧账号下方显示 Claude 桌面版的进程状态。点一次「退出 Claude」，先正常退出主程序，再结束残留的桌面助手；确认两者都已退出后才显示「已退出」。单独运行的 Claude Code CLI 不受影响。

## 安装

**系统要求**：macOS · Clash Verge / Clash Party / FlClash / Bettbox / TAG / Shadowrocket / sing-box / ClashX / Surge 任一（TUN 可用）· Claude 桌面版 · python3

> **Windows 用户**：[`windows/`](windows/) 目录提供 Windows 版（PowerShell + WPF，Beta），安装与注意事项见 [windows/README.md](windows/README.md)。
> **Linux 用户**：[`linux/`](linux/) 目录提供 Linux 版（bash + systemd，Beta），支持从应用菜单打开 GTK 监测窗口、点击托盘查看 14 项安检摘要、显示发行版，并通过已安装的 claude-desktop 启动 Claude Code 桌面会话。使用说明见 [linux/README.md](linux/README.md)。

### 上游发行包

原作者的 [Releases](https://github.com/YOURSJEYO/claude-switcher/releases/latest) 提供以下发行包；这些包不包含本 fork 的 TAG 适配。安装本 fork 请使用下一节的源码方式。上游包可按用途选择：

- `ClaudeSwitcher-<版本>-installer-kit.zip`：**首次安装推荐**（Apple Silicon 与 Intel x86_64 通用，现场按本机架构编译）。解压后双击 `installer/安装.command`，安装核心脚本、守护进程，并将 App 放入「应用程序」文件夹。
- `ClaudeSwitcher-<版本>-macos-<arm64|x86_64>-app-only.dmg` / `.zip`：**仅包含界面 App**（不含核心脚本；`x86_64` 包在 Apple Silicon CI 交叉编译，尚未在 Intel 真机验收）；已安装核心脚本时可用于替换旧版界面。首次安装请用上面的 installer-kit。
- `ClaudeSwitcher-<版本>-windows.zip` / `ClaudeSwitcher-<版本>-linux.tar.gz`：Windows / Linux 脚本包（Beta），说明见各自目录的 README。

> macOS 产物为 ad-hoc 签名、未公证。首次打开若被 Gatekeeper 拦截，请右键打开，或在「系统设置 → 隐私与安全性」中放行。每个 Release 附带 `SHA256SUMS-release.txt`，可用 `shasum -a 256 -c` 校验下载文件。

安装器先编译并验证签名，成功后才替换应用程序中的旧版；权限不足时请求管理员密码，替换失败会自动恢复原 App。旧版桌面副本和账号存档不会自动删除。

### 从源码安装本 fork（TAG 用户）

```bash
# 克隆后双击 installer/安装.command 即可,自动识别代理客户端、代理组名与地区目标
git clone --branch main https://github.com/anyun-hy/claude-switcher.git
```

## 地区自适应

不再锁死美国：安装程序按当前出口 IP 的国家自动锁定**目标国家 + 时区 + 地区格式**三件套（出口是 CN 会直接拒装，逼你先挂好代理）。地区识别按 ipinfo → ipapi → ifconfig → Cloudflare trace 多源依次探测，单个域名被规则判直连、被墙或限流时会自动换下一个源；全部失败时交互式安装器会列出诊断并让你手动选地区（`FORCE=1` 则强制 US / America/New_York）。之后换了其他国家的节点，不用重装，一条命令重新适配：

```bash
~/.local/bin/claude-switch.sh set-region
# 自动探测出口国家 → 改写自身配置 → 设地区格式 → 弹一次授权锁时区 → 同步看门狗
# 输出: OK:region=JP tz=Asia/Tokyo locale=ja_JP source=ipinfo
```

14 项检查里的「出口 IP / 时区 / 地区」全部按新目标判定，界面无需任何改动。

## 不会配置？交给你的 AI

仓库根目录的 [`AGENTS.md`](AGENTS.md) 是一份完整的 **Agent 交接提示词**：把它直接粘贴给你的本地模型（Kimi Code / Cursor / Claude Code 等），它会按文档自动完成环境检查、安装、配置与验收。里面还附了我们实战踩过的全部坑的排障手册。

## 使用

1. 从「应用程序」、启动台或 Spotlight 打开「Claude Switcher」→ 等待 14 项检查
2. 硬性安全项全部通过 → 选账号启动；有红项 → 「一键修复」自动处理。灰色跳过项仅代表用户明确关闭了对应非关键检查
3. B/C/D 账号首次使用登录一次，以后 A–D 随切随用、互不干扰
4. 换了其他国家的节点 → 跑一次 `~/.local/bin/claude-switch.sh set-region`，国家/时区/地区格式一键重新锁定
5. 换了代理客户端 → 在界面「代理客户端」下拉菜单选中即可切换（或 `set-client` 命令），切换后自动重新审计

### 检查设置与诊断日志

点击主窗口右上角齿轮，或菜单栏盾牌里的「检查设置」，可分别关闭 `IP一致`、`DNS`、`WebRTC`、`客户端语言`、`ASN属性`、`生态可达性` 这 6 项非关键检查。关闭后不会执行对应探测，界面显示灰色 `skip`，**不表示检查通过**。「将上述非关键项的失败降为警告」只影响这 6 项；出口国家与目标一致性、代理/TUN、Kill-Switch、保镖、账号归档安全、root 权限边界和更新 SHA256 等硬性安全项不能关闭或降级。

设置保存在 `~/.claude-switcher/checks.json`。也可使用命令行：

```bash
~/.local/bin/claude-switch.sh get-check-config
~/.local/bin/claude-switch.sh set-check-config '{"disabled":["DNS"],"allowOptionalFailures":false,"logging":true}'
```

脱敏客户端日志默认开启，位于 `~/Library/Logs/claude-switcher/client.log`，达到 512 KiB 后轮转为 `client.log.1`。日志只记录命令、退出码、耗时和检查状态，不记录公网/住宅/代理 IP、Bearer/token/session/cookie、账号内容或 Clash 配置。点击设置里的「导出诊断日志」，或运行 `~/.local/bin/claude-switch.sh export-diagnostics <文件路径>`，可生成只含日志、检查设置和脱敏环境/状态摘要的 zip；不包含账号快照、`lastip`、`iphistory` 或原始 `last-check.txt`。

### macOS 菜单栏常驻

启动后，顶部菜单栏会显示盾牌图标，Dock 不显示应用图标。首次启动自动打开主窗口；关闭窗口或切换账号成功后只隐藏窗口，仍可从盾牌菜单重新打开。

- 菜单显示当前账号和「最近检查」结果（通过 / 通过（含跳过）/ 有警告 / 失败 / 检查中），提供「打开主窗口」「重新检查」「官方版本免费与举报」「检查更新」「检查设置」「工具…」「空闲自动退出」「导出诊断日志」「退出并关闭 Claude…」「退出 Claude 切换器」。A–D 切换仍在主窗口完成。
- **空闲自动退出（仅 Claude 桌面版，默认关闭）**：可在盾牌菜单的「空闲自动退出」子菜单或「检查设置」窗口中选择 `关闭 / 5 分钟 / 10 分钟 / 30 分钟`（立即生效，独立保存于应用偏好，不影响 `checks.json` 与终端 Claude Code CLI）。仅在切换器常驻菜单栏运行期间生效：通过窗口激活、点击/滚轮命中 Claude 窗口及前台键鼠空闲时长（无需辅助功能或输入监控权限）监测界面操作，并结合 Claude 进程树 CPU 增量、磁盘写入增量与新增外部工作子进程保守识别进行中的会话；连续无交互且无会话活跃达到设定时长后温和退出 Claude 桌面版（绝不强杀，且在切换账号/一键修复期间自动暂缓、系统休眠唤醒后预留宽限期）。外部进程无法读取 Electron 内部回复状态，若经常执行超过 5 分钟且本地无输出的纯服务端等待任务，建议选择 `10 分钟` 或 `30 分钟`。
- 启动时检查一次；展开菜单只读取本地账号状态。每次切换账号前会重新完成全部环境检查，检查失败、超时或输出不完整时不会执行切换；警告沿用现有放行规则（主窗口顶部总览同步区分「通过 / 有警告 / 含跳过 / 未通过」）。
- 检查、修复、切换和指纹体检期间不会重复执行操作；修复、账号切换或联动关闭期间暂时不能退出。操作结束后可从菜单明确退出。
- 默认 `Cmd + Q` /「退出 Claude 切换器」不会关闭正在运行的 Claude，也不会卸载或停止独立的保镖、时区看门狗和自动更新服务。如需收工或断代理前一键温和退出 Claude 桌面版、当前用户的 Claude Code CLI 与切换器，请显式选择菜单中的「退出并关闭 Claude…」（或运行 `claude-switch.sh quit-claude`）。应用本身不会新增登录自启动。

已安装的旧版 GUI 需要更新界面 App。本 fork 可通过「检查更新 → 立即更新」同步界面；修改源码本身不会替换本机已安装版本。

### macOS 工具面板

点击主窗口右上角的 **「工具箱」**（或菜单栏盾牌里的「工具」），可以直接使用下列 README 功能，无需手动输入命令。工具箱采用侧栏导航，各功能都有独立页面，最近一次操作的结果固定显示在右侧下方。

macOS 界面沿用陶土色与暖灰基底，并跟随系统浅色 / 深色模式。主窗口默认约 1060 × 760，可缩放至 860 × 620；左侧集中展示 14 项检查，右侧提供代理客户端、账号与工具入口。总览会分别显示通过、警告、未通过和跳过数量；跳过或警告不会被概括为全部通过。检查详情较长时可悬停查看全文，小窗口可滚动查看完整内容。

| 面板 | 界面操作 | 对应核心功能 |
|---|---|---|
| Claude Code | 检查安装与版本、查看当前 CLI 槽位 | `cli-info`、`cli-current` |
| Claude Code | 选择项目文件夹后启动，或选择历史会话 | 在终端调用 `cli` / `cli --resume`，启动前继续执行核心审计 |
| 账号快照 | 选择 A–D、输入密码，通过系统文件选择器导出或导入 | `snapshot-export` / `snapshot-import`，密码经标准输入传递 |
| 地区设置 | 按当前出口重设地区目标 | `set-region`，确认影响后执行，可能请求管理员授权 |
| 隔离浏览器 | 隔离打开链接、打开 Web 指纹检测页 | `open-safe`，保留临时浏览器的会话销毁规则 |
| 代理诊断 | 输入代理地址或选择私有 JSON，查看传输诊断 | `diagnose-proxy`，代理地址不会进入命令行参数 |
| Mac 网络重建 | 全机连接刷新、参数复位、网络服务深度重建；先预检、确认后授权执行 | `network-rebuild`；保留 Wi-Fi 连接信息和密码，重建后须验收才能启动 Claude |
| WebRTC 策略 | 选择代理 / 拒绝策略并修复 | `WEBRTC_POLICY` + `fix`；仅 Clash Verge / FlClash 开放，TAG 等客户端显示禁用原因 |
| 跨账号保留 | 编辑并保存跨账号保留路径 | `keep-in-workspace.txt`；留空关闭，下次切换生效 |

打开面板只读取工具配置或网络重建恢复状态，不自动运行网络诊断、修复、账号切换或更新。操作结果在面板下方显示；地区或 WebRTC 修复结束后（包括失败时）会重新审计，快照导入成功后会刷新槽位状态。耗时操作期间避免重复执行；加密镜像与网络重建操作会等待核心完成，不在中途主动终止。

“Mac 网络重建”覆盖当前网络位置中的全部已识别 Wi-Fi／以太网服务，包括 USB／雷雳以太网和停用服务。第 1 层按原配置刷新连接，第 2 层复位手动 DNS 与系统代理，第 3 层建立干净网络位置、重新生成使用 DHCP／自动 IPv6 的网络服务，并保留旧位置供回退。Wi-Fi 已保存网络、密码、自动加入偏好、代理订阅和账号数据始终保留；虚拟网络等手动事项按实际检测列出。恢复代理和原有安全设置后，需要点击“检查保护环境”解除启动锁定。操作、回退方式及真机验证边界见 [Mac 网络重建说明](docs/MAC_NETWORK_REBUILD.md)。

Claude Code 的登录和交互仍在终端完成，首次可能需要允许切换器控制终端。CLI 槽位信息只说明配置目录映射，不代表已登录。快照仅允许操作当前未使用的槽位：导出须已有归档，导入须无存档且镜像账号标记匹配；不会覆盖已有快照，也不包含独立 CLI 数据。跨账号保留列表在保存时拒绝绝对路径、越界路径和符号链接，切换时还会按现有核心规则再次检查。

界面入口和参数传递使用假核心与临时 HOME 验证，并对主窗口、工具页面及辅助弹窗进行隔离渲染检查，覆盖浅色、深色、小窗口、警告、失败与加载状态。真实终端授权、代理修复、加密镜像与系统网络重建的完整流程仍需单独进行 macOS 验收，隔离验证不等于已部署验收。

### macOS 应用内与核心更新

安装本 fork 后，可在软件底栏或菜单栏打开「检查更新」，点击 **「立即更新」** 直接在软件内完成全量更新并自动重启：

- `claude-switch.sh update-check`（或 `update --check`）检查 [自己仓库的 `main`](https://github.com/anyun-hy/claude-switcher/tree/main)。它下载一次归档，以归档内同一快照的 `SHA256SUMS` 校验工件，忽略五个本机运行配置项比较核心、界面与守护脚本；检查过程不替换文件、不修改配置、不创建更新备份。
- 在软件内点击「立即更新」（调用 `claude-switch.sh update --gui`，超时放宽至 600 秒）会先获取更新锁（`~/.claude-switcher/update.lock`）并注册 `trap` 异常回滚，随后完成归档内 `SHA256SUMS` 校验、将 5 个运行配置持久化至 `~/.claude-switcher/config.env`（保持核心脚本与 `SHA256SUMS` 字节一致）、更新核心脚本与 `stun-probe.py`，**先执行 `checkdetail` 自检通过后**，再统一通过 `scripts/build-app.sh` 编译替换 `/Applications/Claude Switcher.app` 及按需弹窗提权同步 root 守护进程（root 执行前二次校验临时文件 SHA256），最后**自动重启应用**（任何步骤失败或中断均自动回滚）。
- 后台 LaunchAgent 每 12 小时调用 `update --auto` 仅静默更新核心脚本与 `stun-probe.py`，不弹窗、不打断运行中的界面。归档内的 `SHA256SUMS` 用于防传输损坏与缺文件校验，信任根为 GitHub HTTPS 与自有仓库写权限；上游新代码由维护者验证后合入自己的 `main`，详细流程见 [TAG 适配说明](docs/TAG_ADAPTATION.md)。

开发者可在 macOS 上运行 `python3 -m unittest discover -s tests -v`，其中菜单栏模型测试使用假核心脚本，不访问真实账号或网络。隔离 UI 验证方法见 [tests/MENU-BAR-TESTING.md](tests/MENU-BAR-TESTING.md)。

## 多账号（A–D）

除 A/B 外，还支持 C、D 两个账号槽位，最多同时保留四份互不干扰的登录态。

- **创建**：在账号卡片里点击「账号 C」或「账号 D」的空槽位即可。首次使用会在 Claude 里看到登录页，登录一次后该槽位自动成为该账号的独立身份。
- **卡片含义**：
  - `当前`：切换器正在使用的账号
  - `已建档 · 1.2G · 10-20`：该槽位已有独立快照，附带快照体积与最后归档日期
  - `未初始化`：空槽位，点击后创建新身份
- **快照位置**：`~/.claude-switcher/accounts/<A|B|C|D>/`。切换时当前账号会先归档到对应目录，再把目标账号还原到 `~/Library/Application Support/Claude`；四个目录彼此独立，互不覆盖。
- **CLI**：`~/.local/bin/claude-switch.sh switch A|B|C|D`。账号参数只接受 A–D，其他值会输出 `FAIL:` 并拒绝切换。终端 Claude Code 与桌面账号联动用 `cli` / `cli-current`，见下文「Claude Code 多账号联动」。
- **状态**：`claude-switch.sh status` 在原有 `current/hasA/hasB` 字段外新增 `hasC/hasD`、`accounts=A,B,C`（无归档时为 `none`）与 `accA=<大小>@<日期>`；旧版界面仍可读取前两组字段。
- 加密导出/导入同样支持 C/D：`snapshot-export <A|B|C|D> <file>` / `snapshot-import <file> <A|B|C|D>`。

## 跨身份保留（可选）

默认关闭。切换账号时，每个账号的数据目录整体替换，因此 `settings.json`、`skills/` 这类想沿用的小文件不会自动带过去。需要共享时，创建：

```text
~/.claude-switcher/keep-in-workspace.txt
```

每行写一个**相对于 Claude 数据目录**的路径，`#` 开头为注释、空行忽略：

```text
# 只保留通用设置与自定义技能
settings.json
skills/
```

行为：

- 切换时先把这些路径收进 `~/.claude-switcher/keep-stage/`，归档当前账号、还原目标账号后再合并回去；首次运行收编为账号 A 时同样生效。
- 路径必须是相对路径，不能包含 `..`，也不能是符号链接；绝对路径、越界路径和符号链接会跳过并在 `~/Library/Logs/claude-switch.log` 记 `WARN`。
- 文件不存在或为空时，切换行为与未启用该功能完全一致。
- 暂存或还原失败会中止切换（不会打开 Claude），还原失败时暂存目录会保留供排查；下次重试同一账号会再次尝试合并。若暂存目录已存在，切换到其他账号会拒绝覆盖，避免丢掉唯一副本。

**风险提示**：跨身份保留意味着这些文件会成为多个账号之间的共同特征。不要放登录凭证、Cookie、设备标识、缓存或任何账号专属数据；只共享自己确认无关联风险的内容。默认关闭是有意为之。

## Windows 功能对齐（Beta）

Windows PowerShell/WPF 版已提供 A–D 四账号、48 小时出口审查、跨身份保留、应用内代理客户端切换（含 FlClash）、设备指纹与 Claude Code CLI 体检、一次性隔离浏览器、独立代理诊断及加密快照迁移。主窗口会重新检查后才允许切换，检查/修复/切换等长任务在后台执行，设置、诊断导出与 Release 一键更新保留 Windows 自有实现。

Windows 加密快照使用 `.csnap`（PBKDF2-HMAC-SHA256 + AES-256-CBC + HMAC-SHA256），与 macOS 加密 DMG **不兼容**。命令为 `claude-switch.ps1 snapshot-export A <文件.csnap>` / `snapshot-import <文件.csnap> A`。独立代理诊断使用 `diagnose-proxy --proxy <URL>` 或 `--config <文件>`，不读取账号状态、不修改系统、不记录客户端日志。

完整命令、平台差异、隔离测试与未验证范围见 [windows/README.md](windows/README.md)。**Windows 新界面和上述新增流程尚未完成真机验收，静态测试不代表 Windows 真机通过。**

## Web 版环境检测（零安装）

手机 / 平板浏览器打开即测，无需安装：[https://yoursjeyo.github.io/claude-switcher/](https://yoursjeyo.github.io/claude-switcher/)

页面逐项评估 6 类浏览器侧信号，并给出总评与失败项：

- **出口 IP / 归属**：ipinfo.io 优先，Cloudflare trace 兜底
- **地区一致性**：浏览器时区、UTC 偏移与语言是否和出口国家矛盾
- **WebRTC 泄漏**：STUN 候选地址与出口 IP 比对，识别 mDNS 混淆与 fake-IP
- **IPv6 暴露**：IPv6 是否可直连、归属国家是否与 IPv4 出口一致
- **DNS 泄漏（近似）**：1.1.1.1 / Google DoH 公共加密解析可达性
- **浏览器指纹展示**：Canvas 哈希、WebGL vendor/renderer、屏幕与设备参数（只展示，不阻断）

纯前端、无追踪、无 localStorage；检测请求只发往公共 API，结果不上传。它只评估浏览器侧信号，**不替代桌面版 14 项审计**，也不检测 TUN / 保镖 / 进程级泄漏。部署方式与完整隐私说明见 [docs/WEB-README.md](docs/WEB-README.md)。

## 设备指纹体检（macOS CLI / App 内置）

14 项审计之外，提供一层按需的深挖体检，点 App 右上角心电图标或运行：

```bash
~/.local/bin/claude-switch.sh fingerprint
```

输出四类信息：

- **字体地区特征**：扫描 `/Library/Fonts` 与 `~/Library/Fonts`，标记 SimSun / 微软雅黑 / 文泉驿 / 方正等随中文办公软件安装的字体——美区机器上很少出现，容易成为地区指纹
- **GPU / 显示**：芯片型号与分辨率（虚拟 GPU、SwiftShader 会明确告警）
- **虚拟机检测**：`kern.hv_vmm_present` 与虚拟化厂商字符串
- **Canvas/WebGL 指引**：原生进程读不到 Claude Electron 渲染器的指纹，这部分用 [Web 检测页](https://yoursjeyo.github.io/claude-switcher/) 查看

该体检不阻断启动，也不修改系统；如需彻底隐藏字体特征，可在「字体册」里停用可疑字体。

## Claude Code CLI 体检（macOS）

桌面版内置的 CLI 和自己用 npm/Homebrew 装的 CLI 经常版本不一致，或 PATH 里指向了旧版。只读检查：

```bash
~/.local/bin/claude-switch.sh cli-info
```

输出包含：

- PATH 中的 `claude` 路径、解析后的真实路径、`--version`
- 安装方式推断（native / Homebrew / npm·bun / 未知）
- 桌面版内置 CLI 的**全部**版本目录（`~/Library/Application Support/Claude/claude-code/` 下的纯数字版本，多版本时会给出提示）
- 是否同时存在 npm 全局包与 Homebrew 包（多份安装容易互相覆盖）
- `~/.claude` 配置目录是否存在及体积

该命令**只检测不修改**：不会卸载、升级或删除任何东西；需要重装时按输出里的建议自行执行对应包管理器命令。

### 启动检查时自动清理旧版本

桌面版更新后，`claude-code/` 下常会留下数百 MB 的旧版本目录；而账号快照是整目录搬运动，旧版本会随着切换账号来回还原、越积越多。因此**每次切换账号都会自动执行一次旧版本清理**：

- 归档当前账号前、还原目标账号后各清理一次，活动目录与账号存档同步瘦身
- 只保留版本号最大的纯数字目录（如 `2.1.328`），其余旧版本（`2.1.317`、`2.1.321` 等）删除并记录到切换日志
- 安装哈希目录（如 `c141a31688d6`）、非版本名目录与符号链接一律不动
- 清理失败只记 WARN，绝不阻断切换；设置环境变量 `CLAUDE_SWITCHER_NO_PRUNE_CLI=1` 可关闭该行为

## Claude Code 多账号联动（macOS CLI）

终端里的 Claude Code 可以和桌面版使用同一账号：切换器按桌面当前账号映射独立的 `CLAUDE_CONFIG_DIR`（官方支持的多账号登录机制），再用映射后的目录启动真实 CLI。

```bash
# 以当前桌面账号启动 Claude Code，参数原样透传
~/.local/bin/claude-switch.sh cli --resume

# 只查看当前映射：输出 current=<槽位> config=<目录>
~/.local/bin/claude-switch.sh cli-current
```

**账号映射与历史**：

- 账号 A 使用既有 `~/.claude` 目录——已有登录态、设置和对话历史原样保留，不发生迁移
- 账号 B/C/D 各使用 `~/.claude-switcher/cli-accounts/<槽位>/`（权限 0700）；首次使用会在各自目录下要求登录一次，之后直接复用
- 各槽位的设置、登录态、对话历史互相独立，切换桌面账号后 CLI 侧按槽位独立恢复
- 钥匙串条目由 CLI 按配置目录自动隔离，**无需也不应**导出、复制钥匙串或交换凭据文件

**启动前防线**（`cli` 每次启动都执行）：

- 要求桌面切换器已有有效 A–D 当前账号，未初始化时拒绝猜测
- 检测到 `ANTHROPIC_API_KEY`、`ANTHROPIC_AUTH_TOKEN`、`CLAUDE_CODE_OAUTH_TOKEN`、`CLAUDE_CODE_USE_BEDROCK/VERTEX/FOUNDRY`、`ANTHROPIC_PROFILE` 等认证环境变量覆盖时拒绝启动；已设置的 `CLAUDE_CONFIG_DIR` 与目标槽位不一致也拒绝
- 通过 CLI 启动与桌面切换共用原子锁串行化账号操作，再运行完整 `check` 环境审计；任何硬性失败都阻止启动，审计通过到启动前会重读当前账号，期间账号变化立即拒绝，避免启动与切换竞态串号。既有 B–D 账号目录或父目录为符号链接时同样拒绝

**切换与急停**：

- 切换桌面账号前，切换器通过 `ps` 识别并 TERM 安装用户的 CLI 进程（native `claude`/`claude.exe` 及 npm/bun 的 `@anthropic-ai/claude-code`），最多等待 10 秒；**CLI 未退出则停止切换**，桌面数据与当前指针保持不变。同一账号重复启动桌面版不要求退出 CLI
- 保镖发现代理离线时，同时终止桌面版与上述 CLI 进程；只处理安装用户的进程，不按名字扫全系统

**边界与限制**：

- 直接绕过 `claude-switch.sh cli` 运行原始 `claude`，以上防线一律不参与，**无法保证与桌面账号一致**；保镖的代理离线急停仍然兜底
- 加密桌面快照（`snapshot-export`）只含桌面数据，**不包含**独立 CLI 配置目录；迁移到新机器后 CLI 侧可能需要重新登录
- 想在终端少打字可以自己在 shell 配置里加显式 alias（如 `alias ccc="$HOME/.local/bin/claude-switch.sh cli"`），安装器不会静默修改 shell 配置
- 本功能当前验证范围为隔离回归（临时 HOME + 假 CLI + 假进程），**尚未做真机验收**；B–D 首次真实登录与保镖急停行为以真机为准

## 安全打开链接（open-safe，macOS）

邮件里的验证链接、Magic Link、来路不明的登录链接，可以用一次性隔离浏览器打开：

```bash
~/.local/bin/claude-switch.sh open-safe "https://example.com/magic-link?token=..."
```

- 使用独立临时 Chrome/Chromium/Edge/Brave profile：**不继承日常浏览器的 cookies、历史、插件和登录态**
- 强制 `disable_non_proxied_udp`（WebRTC 不走非代理 UDP），语言跟随当前锁定地区
- 打开前检查代理/TUN 是否就绪，未就绪直接拒绝，避免裸连
- 只接受 `http/https`；窗口关闭后临时 profile 自动销毁
- **注意**：该窗口里的登录会话会随窗口关闭一起丢弃；如果链接需要保留登录，请在确认可信后改用日常浏览器

## 更换代理客户端（macOS）

安装时选错了客户端、或后来换成 Bettbox / FlClash / Shadowrocket 等，可以直接在 App 的「代理客户端」菜单中切换，并重新审计。已安装 root 保镖的模式不一致时，界面会请求管理员权限同步；命令行 `set-client` 不会自动提权，需再用「一键修复」或安装器同步：

```bash
~/.local/bin/claude-switch.sh set-client flclash
```

支持 `tag|clash-verge|clash-party|flclash|bettbox|shadowrocket|sing-box|clashx|surge|auto`。改完重新跑一次 `checkdetail` 即可：

- TAG 按指定内核的完整路径识别，TUN 与规则仍需在 TAG 中配置；Fake-IP 检测不证明实际路由，切换器不会自动重写 TAG 规则，详见 [TAG 适配说明](docs/TAG_ADAPTATION.md)。

- 换成 Clash Party（原 Mihomo Party）后，「代理内核」与保镖识别其内置 `Contents/Resources/sidecar/mihomo*` 内核进程（配置目录 `~/Library/Application Support/mihomo-party`，不会把常驻 root helper 误判为在线），并优先通过运行中的 Unix socket（`/tmp/mihomo-party-<uid>-<pid>.sock`）或 `external-controller` 读取运行模式与 `/rules`；直连（`direct`）模式会直接拦截，规则模式下若未读取到控制接口则回退 fake-ip 行为检测。也可通过 `get-clash-party-controller` / `set-clash-party-controller <端口|本机地址|socket路径|auto>` 指定控制接口。请在 Clash Party 中开启 TUN（Fake-IP）并在覆写/规则置顶里加入 Claude 生态域名与 STUN UDP 端口规则（本功能尚未在 Clash Party 真机上做完整联调验收）
- 换成 FlClash 后，「代理内核」与保镖识别 `FlClashCore`/`FlClash` 进程；WebRTC 与其他非 Clash Verge 客户端一致，STUN 无响应显示「未确认」，不会把未验证当作已安全拒绝
- 换成 Bettbox 后，「代理内核」与保镖识别 `BettboxCore`/`Bettbox` 进程；其规则写入尚未自动化，仍需在客户端内自行添加 Claude 域名与 STUN 端口置顶规则
- 换成 Shadowrocket 后，「代理内核」检查 `scutil --nc` 的连接状态，不再去找 Clash Verge
- FlClash 可通过「一键修复」自动补齐当前 Profile 的 Claude 生态域名与 STUN UDP 端口规则；其他非 Clash Verge 客户端仍需自行配置，「规则置顶」使用内核审查或 fake-ip 行为检测
- macOS 的「IPv6」检查、安装器与「一键修复」会自动扫描当前活跃网络服务（兼容仅以太网连接的 Mac mini / Studio / 扩展坞场景及 Wi-Fi，自动排除未插线的 Thunderbolt Bridge / 蓝牙等默认伪服务），不再写死 `Wi-Fi`
- 「保镖」同时核对客户端模式与最近成功巡检；模式不一致时，界面切换和「一键修复」可请求管理员权限同步 `MODE`。同步模式不等于升级守护代码，完整升级仍通过安装器或界面更新完成；重新检查通过前不能启动 Claude。

### FlClash 一键修复

当 FlClash 出现 DNS 未走隧道、Claude 域名未置顶或 STUN 暴露非代理出口时，「一键修复」会关闭 FlClash，备份 `database.sqlite`，在当前 Profile 中事务写入 Claude 生态域名及 UDP `3478 / 5349 / 19302` 规则，再重启并验证 fake-IP 路由和 STUN 结果。重复执行不会插入重复规则。

- 只修改当前 Profile，使用当前配置中有效的代理组；不读取或输出订阅、节点和凭据内容
- 要求已启用 fake-IP；无法识别当前 Profile、数据库结构不支持或代理组无效时不会写入
- 验证失败会回滚数据库并保留备份，STUN 无响应仍标为未确认，不伪装成通过
- 默认保留 WebRTC 能力，节点必须支持 UDP；不要为通过检查而关闭 DNS 或 WebRTC 检查

## 账号快照加密导出（macOS）

换机、重装系统或防灾难时，可以把已保存的账号快照导出为 **AES-256 加密镜像**，在另一台 Mac 上导入：

```bash
# 导出账号 A(先切换到 B,让 A 完成归档)
~/.local/bin/claude-switch.sh snapshot-export A ~/Desktop/account-a.dmg

# 在另一台 Mac 导入(目标槽位必须为空)
~/.local/bin/claude-switch.sh snapshot-import ~/Desktop/account-a.dmg A
```

- 密码至少 8 位，交互输入两次；脚本内通过 stdin 传给 `hdiutil`，不进入命令行参数或日志
- 镜像根目录带格式标记，导入时会校验格式与账号槽位；账号不匹配、密码错误、槽位已存在都会拒绝，不会覆盖现有快照
- **密码无法找回**：忘记密码等于镜像作废，请自行保存在密码管理器里
- 导入的是本地登录态快照；若服务端会话已过期或被撤销，仍需重新登录
- 仅 macOS（依赖系统 `hdiutil`）；导出/导入不会修改当前账号，也不会启动或关闭 Claude

## 已有代理的独立诊断（macOS CLI）

已有 HTTP/SOCKS 入口、由其他工具管理账号时，可以先单独检查 Claude 的网络传输，无需运行安装器或启动 Claude：

```bash
bash core/claude-switch.sh diagnose-proxy --proxy http://127.0.0.1:18080
# 已安装版本:
~/.local/bin/claude-switch.sh diagnose-proxy --config /path/to/private-proxy.json
```

私有配置文件只需包含 `{"proxy_url":"http://127.0.0.1:18080"}`。也可明确设置 `CLAUDE_SWITCHER_PROXY_URL`；命令行/配置文件优先于该变量。需要代理认证时优先使用私有配置或变量，避免凭据出现在本命令的参数中。支持 `http`、`https`、`socks5`、`socks5h`，地址必须包含端口；不会自动扫描代理或回退直连。

命令只向固定的 Claude 网页/API 地址发送无账号认证的请求，输出 JSON，不读取账号存档、不创建状态目录、不更改系统设置、不启动/关闭应用。代理地址和凭据不进入报告；代理凭据通过 curl 标准输入传递。它随现有核心脚本分发和更新，无需额外服务。

- 退出码 `0`：两个目标均收到经过 TLS 验证的 HTTP 响应。API 的 `401` 单独标为 `unauthenticated`，网页的 `403` 标为 `access_restricted`，均不等于账号或业务可用。
- 退出码 `1`：至少一项传输失败、超时或输出异常；未完成的检查保持未知。
- 退出码 `2`：代理或参数配置无效。普通 `HTTP_PROXY` / `NO_PROXY` 等继承值不会代替明确选择的入口。

该命令仅诊断上述官方域名的传输，不验证自定义 API Base URL/第三方供应商、DNS/WebRTC/IPv6 泄漏，不产生启动许可，也不绕过或修改原有的 TUN 启动审计。可用 `CLAUDE_SWITCHER_PYTHON` 选择已有 Python 解释器；默认 `python3`。

隔离回归测试（不连接真实代理或账号）：`python3 -m unittest discover -s tests -v`。

## 使用卫生与被封急救

### WebRTC 泄漏与国内直连规则

常见现象：TUN 正常、出口 IP 正确，但 WebRTC 检测失败，提示暴露了国内 IP。根因通常不是隧道坏了，而是规则集把 `stun.miwifi.com` / `stun.chat.bilibili.com` 这类国内 STUN 域名判为 **DIRECT 直连**——STUN 走的是 UDP，直连规则让它绕过了隧道。

Clash Verge 模式下，运行「一键修复」会把本项目规则写入**全局扩展脚本** `profiles/Script.js`，直接前置到 `config.rules`。已有的 `main(config, profileName)` 会先执行；随后加入 Claude 生态域名规则和 UDP `3478 / 5349 / 19302` 三个常见 STUN/TURN 端口规则。仅迁移旧 `Merge.yaml` 中本项目标记块，其他内容保留，改动前生成 `.bak.*` 备份。

两种策略：

| 策略 | 行为 | 使用场景 |
|---|---|---|
| `proxy`（默认） | 这些 UDP 请求走安装时选定的实际代理组；当前节点必须支持 UDP | 希望保留 WebRTC 通话能力 |
| `reject` | 拒绝这三个端口的 UDP，Claude 生态域名仍走代理组 | 接受部分语音、视频会议和 P2P 受影响 |

在 macOS 终端中切换策略并执行修复：

```bash
WEBRTC_POLICY=reject ~/.local/bin/claude-switch.sh fix
# 恢复默认代理策略
WEBRTC_POLICY=proxy ~/.local/bin/claude-switch.sh fix
```

策略在成功写入后保存到 `~/.claude-switcher/webrtc-policy`，后续 GUI、检查和修复会沿用。**一键修复会重启 Clash Verge**。代理组不存在、当前节点是 DIRECT、节点不支持 UDP、全局脚本未启用、控制接口不可用或内核未加载置顶规则时，都不会显示规则修复成功。节点不支持 UDP 时请换节点或主动选择 `reject`；Mihomo 可能继续向下匹配规则，`proxy` 策略不能保证阻止这种回落。FlClash 的显式 `reject` 策略也会被修复和检查沿用；未设置时仍按 `proxy` 评估，不会强制改为拒绝。

检查读取本机 Mihomo 的 `/configs`、`/proxies`、`/rules`，核对 rule 模式、代理组及实际规则的顺序、目标和启用状态；不再把文件中的文字或 fake-IP 解析当成规则生效。**全局模式（Global）视为合规**：该模式不经过规则匹配、全部流量已走代理，检查会标注「全局模式(全部流量走代理)」，无需写入 Script.js；规则置顶与 WebRTC 端口策略仅在 rule 模式下生效。控制接口连接优先使用配置中的 Unix socket，失效时回退到服务实际使用的 `/var/run/clash-verge-service/users/<uid>/verge-mihomo.sock`。**STUN 无响应不等于没有泄漏**：默认策略会报告未验证；仅在已验证拒绝规则的 `reject` 策略下，才把探测无响应解释为该端口策略的预期结果。

首次从旧版迁移：请退出 Claude 后，使用最新版仓库的安装器重新安装，再检查结果。旧版 `update` 保留“新版自检失败即回滚”的行为，旧规则未迁移时可能回滚；不要为更新成功而跳过检查。安装器若提示缺少可组合的 `main`，请先备份并在 Clash Verge 的全局扩展脚本中整理现有代码，再重试。其他代理客户端的配置仍由用户自行管理。

这些规则仅覆盖三个常见 UDP 端口，无法覆盖自定义端口、所有 TURN 传输或所有应用的泄漏路径。浏览器插件的作用也限于该浏览器。修复后仍需查看检查结果；不要把一次检测通过视为全系统防泄漏保证。

工具能兜底技术泄漏，兜不住主动作死。以下每条都是社区里用账号堆出来的教训：

- **先退出 Claude，再断/换代理**。断线重连的那几秒是全年最高危时刻——保镖会兜底杀进程，但正确姿势永远是先退客户端再动网络，不要反过来挑战物理
- **不要把订阅账号接入任何第三方工具/中转站/拼车服务**（2026 年头号封号诱因，没有之一）。你的会话凭证经过谁的机器，谁就拥有你的账号
- **支付卡段、账单地址尽量与出口国家一致**。美国出口配国内双币卡 + 北京账单地址，等于在风控表格里自己填了"我是跨区用户"
- **新账号前几天不要拉满高档位用量**。注册即跑满额度的行为序列，是批量养号工作室的指纹，正常用户不长这样
- **真被封了**：先用被封账号登录 [claude.ai/restricted](https://claude.ai/restricted) 提交申诉（社区历史成功率约十分之一，值得一试）；申诉前先在封号提示页导出你的数据；**不要立刻用同一台机器、同一张卡、同一个邮箱再注册新号**——绕过封禁本身违反条款，而且关联指纹会让新号活得比旧号还短

## 项目结构

```
├── app/main.swift          # SwiftUI 界面(单文件)
├── core/
│   ├── claude-switch.sh    # 核心逻辑:审计/切换/修复
│   └── stun-probe.py       # STUN 探针(手工协议实现)
├── windows/                # Windows 版(PowerShell 核心 + WPF 界面, Beta)
├── linux/                  # Linux 版(bash 核心 + systemd 保镖 + 终端菜单, Beta)
├── docs/                   # Web 版环境检测页(index.html 等, GitHub Pages 从这里发布) + 项目文档
├── daemons/                # Kill-Switch / Watchdog / 自动更新 launchd 模板
├── installer/              # 双击安装/卸载
├── scripts/gen-sums.sh     # 重新生成 SHA256SUMS(改动 core/daemons/installer 后必跑)
├── SHA256SUMS              # 发布工件完整性校验清单(自动更新逐项比对)
└── assets/                 # 程序生成图标
```

## 二改指南

- **改界面**：编辑 `app/main.swift`，`swiftc -O -parse-as-library` 重编译即可
- **加检查项**：`core/claude-switch.sh` 的 `checkdetail()` + UI 的 `keyMap` 各加一行
- **改防护策略**：`daemons/` 里的模板即全部守护逻辑

欢迎 Fork / PR。Issue 区接受场景补充——你遇到的每一个真实泄漏场景，都可能成为下一个检查项。

## 微信交流群

由于微信交流群人数已超过 200 人，目前只能通过邀请加入。请扫描下方二维码添加维护者 **JEYO** 的个人微信，并备注 `claude-switcher`，我会邀请你进群。

![JEYO 微信二维码](assets/wechat-personal.jpg)

> 若二维码失效，请通过 [Issue](https://github.com/YOURSJEYO/claude-switcher/issues) 提醒维护者更新。

Bug 反馈和功能建议仍建议提交 Issue，便于跟踪与处理。

## 问题反馈

- 提交 [Issue](https://github.com/YOURSJEYO/claude-switcher/issues)
- 在 [Linux.do](https://linux.do) 论坛发帖讨论
- **安全问题请走非公开渠道**：见 [SECURITY.md](SECURITY.md)（GitHub Private Vulnerability Reporting 优先）

反馈掉登录、弹盾类问题时，请附上「应用设置 → 日志」导出的日志，里面不含密码和 Cookie 原文；如果可以，也请附上可复现步骤。

## 路线图

本项目按"实战驱动"迭代——风控怎么进化，防护就怎么跟上：

- [x] macOS 版：14 项环境审计 + Kill-Switch + 快照切换 + 漂移自愈（已稳定）
- [x] Windows 版（Beta）：核心逻辑全移植
- [x] Linux 版（Beta）：bash 核心 + systemd 保镖 + 终端菜单
- [ ] Windows 版稳定化：A–D、诊断工具、加密快照与 WPF 功能对齐已落地（静态验证通过），真机回归持续进行
- [ ] Linux 版稳定化：多客户端/地区自适应/COW 快照已落地（桩测试通过），多发行版真机回归持续进行
- [x] Web 版环境检测页：手机/平板浏览器打开即测，零安装
- [x] 更多指纹维度：桌面端 `fingerprint` 命令覆盖字体地区特征 + GPU/虚拟机特征，Canvas/WebGL 由 Web 检测页覆盖
- [x] 更多代理客户端适配：已支持 Clash Verge / FlClash / Shadowrocket / sing-box / ClashX / Surge（含 auto 自动识别），并可在 App 内下拉一键切换
- [x] 快照切换提速：归档改为同卷移动 + 载入走 COW 克隆（APFS clonefile / Linux reflink），不再产生全量复制
- [x] macOS 核心自动更新：launchd 每 12 小时检查自己仓库 `main`，自检失败自动回滚，也可手动 `claude-switch.sh update`；App 与 root 守护通过安装器更新

> 有想优先看到的功能，去 [Issues](https://github.com/YOURSJEYO/claude-switcher/issues) 投票或提需求，热度高的先做。

## 帮忙吆喝一声

如果这个工具让你少被封了一个号，希望有条件的佬哥能帮我们在 [Linux.do](https://linux.do) 论坛发个帖子推荐一下——仓库地址 <https://github.com/YOURSJEYO/claude-switcher>，一句话定位：**"Claude 账号的 Fail-Closed 环境保护罩：硬性安全项不过就物理上不让启动"**。让更多被风控折磨的兄弟少走弯路。

## 致谢

- [@XuCe](https://github.com/XuCe) —— Linux 桌面版的主体工作：GTK 监测窗口、托盘菜单、A–D 桌面槽位切换与 Claude Code 启动联动（[#40](https://github.com/YOURSJEYO/claude-switcher/pull/40)）
- [@ArmedHelicopter](https://github.com/ArmedHelicopter) —— Windows 端 FlClash 控制端口自动发现（[#36](https://github.com/YOURSJEYO/claude-switcher/pull/36)）与深色主题 ComboBox 可见性修复（[#37](https://github.com/YOURSJEYO/claude-switcher/pull/37)），并在 Windows 真机完成了冒烟验证

## Star History

<a href="https://www.star-history.com/?repos=yoursjeyo%2Fclaude-switcher&type=timeline&legend=bottom-right">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=yoursjeyo/claude-switcher&type=timeline&theme=dark&legend=bottom-right" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=yoursjeyo/claude-switcher&type=timeline&legend=bottom-right" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=yoursjeyo/claude-switcher&type=timeline&legend=bottom-right" />
 </picture>
</a>

## License

AGPL-3.0-only © 2026 Claude Switcher Contributors

> 自 2026 年 11 月 2 日起发布的新版本采用 AGPL-3.0-only。此前发布的 MIT 版本仍按 MIT 授权，已授予的权利不受影响。

# TAG 适配与上游同步

本仓库是 [anyun-hy/claude-switcher](https://github.com/anyun-hy/claude-switcher)，基于原作者 [YOURSJEYO/claude-switcher](https://github.com/YOURSJEYO/claude-switcher) 维护。本次集成的上游代码基线是 [`ad0d2da19d1d48043c1c9c0f4f4a27a946d342bd`](https://github.com/YOURSJEYO/claude-switcher/commit/ad0d2da19d1d48043c1c9c0f4f4a27a946d342bd)。保留原作者署名、Git 历史和上游随代码提供的 [AGPL-3.0-only 许可证](../LICENSE)。

## TAG 适配范围

- 核心脚本支持 `tag` 客户端模式，按完整可执行文件路径识别 TAG 内核：`/Applications/TAG.app/Contents/Resources/bin/mihomo-universal-tag-darwin`，以及 TAG v2 系列可执行路径 `/Applications/TAGv2.app/Contents/MacOS/mihomotag-serv` 和 `/Applications/TAGv2.app/Contents/MacOS/tagv2`。其他客户端或任意包含 `mihomo` 的进程不能据此当成 TAG。
- 安装器、保镖模板和桌面界面支持同一客户端模式。安装器按实际客户端和出口写入配置，App 安装位置保留为「应用程序」文件夹。界面切换客户端或执行一键修复时，可请求管理员权限同步已安装 root 保镖的模式；完整守护代码升级仍通过安装器或界面更新完成。
- 这些改动提供 TAG 的基础兼容。Fake-IP 响应及相关网卡、DNS 行为只能作为检查信号，不能证明请求实际走了预期代理节点，也不能证明规则已置顶；仍须在 TAG 中核对 TUN、代理规则和实际出口。
- 核心脚本支持通过 TAG 本地 Unix socket（`/var/run/tag-service/users/<uid>/tag-mihomo.sock`）读取与下发内核路由模式。当 TAG 内核处于全局模式时，WebRTC 与规则检查自动按全局代理评估；在执行「一键修复」（`fix`）时，若检测到 TAG 内核处于 rule 模式导致 STUN 暴露真实国内 IP，会自动向内核接口同步切换为 Global 模式，确保所有 UDP/STUN 流量经由代理出口，彻底解决 WebRTC 泄漏。
- 切换器不会自动重写 TAG 的规则文件。启动客户端、检查状态及等待隧道就绪后仍不满足要求时，应由用户在 TAG 中调整配置。

## 更新通道与安装范围

macOS 核心的更新源固定为 **`anyun-hy/claude-switcher` 的 `main`**，与当前是否选择 `tag` 模式无关。原作者的新提交先由维护者合入自己的仓库，通过验证后再进入这条更新通道。

2026-11-09 的功能集成包括：

| 上游功能 | 本 fork 的接入方式 |
|---|---|
| ClashX Pro / Meta 识别 | 核心与保镖共用对应的识别逻辑，并用于本 fork 的多客户端冲突检测；保留 TAG 完整可执行文件路径验证。 |
| Bettbox 支持 | 接入安装识别、客户端菜单、核心与保镖，以及本 fork 的保镖模式同步白名单和多客户端冲突检测；不套用其他客户端的规则改写。安装器继续保留原有 7=auto、8=tag，新增 9=bettbox。 |
| 官方免费版本公告 | 保留上游的显式确认、持久化和手动复看，通过现有「关于」菜单和菜单栏访问；与工具箱等面板互斥，不替换现有主界面布局。 |
| Windows 网络探测 | 接入空响应处理和有界重试；每次重试前重新检查代理路径，检查失效即停止。进程与 TUN 信号不能证明实际路由，仍存在检查与发包之间的时间窗口。 |
| Clash Party 与有线网 IPv6 | 按本 fork 的 `libproc` 可执行路径标准识别 `/(Clash Party\|Mihomo Party)\.app/Contents/Resources/sidecar/mihomo*` 内核（排除常驻 root helper），纳入多客户端冲突检测与保镖同步白名单，安装器新增 `10) clash-party`；合入活跃有线/无线网络服务 IPv6 扫描与关闭逻辑。 |
| macOS 空闲自动退出与 Windows 硬闸 | 合入 Claude 桌面版空闲自动退出（`关闭 / 5 / 10 / 30 分钟`，融入检查设置与菜单栏，保留既有工具箱与巡检结构），同步 Windows 端 UTF-8 解码修复、保镖加固与 `$BOUND_IP` 绑定出口 IP 硬闸。 |

本地的保镖健康记录与历史事件分离、紧凑侧栏、Mac 网络重建和账号启动锁定均保留。集成验证使用假进程、假网络命令和隔离账号目录；Windows PowerShell 运行脚本与真实代理客户端行为仍需在对应环境验收。

| 入口 | 行为 |
|---|---|
| `update-check` / `update --check` | 下载自己仓库 `main` 的归档，使用归档内同一快照的 `SHA256SUMS` 校验后比较核心、`stun-probe.py`、界面与守护脚本。只检查，不替换已安装文件、不修改运行配置、不创建更新备份。 |
| 界面「立即更新」(`update --gui`) | 获取 `~/.claude-switcher/update.lock` 互斥锁并注册 `trap` 异常回滚（界面超时 600 秒），先更新核心脚本、`stun-probe.py` 并写入 `~/.claude-switcher/config.env`，**先执行 `checkdetail` 自检通过后**，再统一通过 `scripts/build-app.sh` 编译替换 `/Applications/Claude Switcher.app`、按需请求一次管理员权限同步 root 守护脚本（root 执行前二次校验临时文件 SHA256），完成后自动重启应用（失败或中断自动回滚）。 |
| `update` / `update --auto` | 命令行或 LaunchAgent 更新核心脚本与 `stun-probe.py`（命令行下若界面源码变化且目录可写也会在自检通过后同步重编 App）；`--auto` 供用户态 LaunchAgent 后台静默更新核心与探针，不弹窗、不中断运行中界面。 |
| 安装器 | 首次安装或手动完整重装核心、App、root 保镖与时区守护等组件，并将运行配置写入 `~/.claude-switcher/config.env`。 |

运行配置项 `PROXY_MODE`、`PROXY_GROUP`、`COUNTRY_TARGET`、`TZ_TARGET`、`LOCALE_TARGET` 持久化在 `~/.claude-switcher/config.env`（脚本头部保留默认兜底值以兼容老版本升级），使已安装的核心脚本保持与 `SHA256SUMS` 字节一致。归档内的 `SHA256SUMS` 用于防传输损坏与缺文件校验，信任根为 GitHub HTTPS 与自有仓库写权限；提权同步 root 守护与系统目录 App 时，会在 root 脚本内二次核验临时构建产物的 SHA-256 摘要。

修改仓库源码不会自动替换本机已经安装的核心、App 或系统守护；旧版本继续执行它原有的更新逻辑。首次迁移到本 fork 时应从自己的 `main` 运行安装器，之后核心更新才使用上述通道。原作者发布的安装包也不包含本 fork 的 TAG 适配。

## 后续接收上游更新

1. 确认工作区状态、远程地址和双方提交：`origin` 指向自己的仓库，`upstream` 指向原作者仓库。
2. 从自己的 `main` 建立 `anyun/` 前缀的临时集成分支，获取 `upstream/main` 并合并。保留上游历史，逐项处理冲突，保持 TAG 改动集中在客户端识别与模式接入处。
3. 核对核心、安装器、保镖与界面中的 TAG 支持，以及自己的更新仓库、分支和同一归档校验方式。上游新增功能沿用其实现，不把客户端适配扩展为整套实现的替换。
4. 执行隔离回归、Shell 语法检查和可用的构建检查，重新生成并验证 `SHA256SUMS`。`anyun/**` 推送与 `main` 一样触发现有 CI；macOS 专属行为以 macOS CI 和实际环境验证结果为准。
5. 验证通过后将集成结果并入自己的 `main`，记录本次采用的上游提交及保留的本地改动。需要更新 App 或 root 守护时，再通过安装器部署对应组件。

<div align="center">
  <img src="Resources/TermYesIcon-1024.png" width="128" alt="TermYes 图标">
  <h1>TermYes</h1>
  <p><strong>终端统一管理，危险指令及时拦截。</strong></p>
  <p>面向系统 Terminal 与 Agent 命令守卫的原生 macOS 菜单栏工具。</p>
  <p>
    <a href="https://github.com/zzusec/TermYes/actions/workflows/build.yml"><img src="https://github.com/zzusec/TermYes/actions/workflows/build.yml/badge.svg" alt="构建与测试"></a>
    <img src="https://img.shields.io/badge/macOS-13%2B-black" alt="macOS 13 或更高版本">
    <img src="https://img.shields.io/badge/Apple_Silicon_%2B_Intel-universal-blue" alt="macOS 通用架构应用">
  </p>
  <p><a href="README.md">English</a> · <strong>简体中文</strong></p>
  <p><a href="https://github.com/zzusec/TermYes/releases/latest">下载安装</a> · <a href="RELEASE_NOTES.md">更新说明</a> · <a href="AgentGuard/README.md">守卫详细说明</a></p>
</div>

TermYes 将 **Termosaic 的终端画布**与 **bypass-yes 的命令守卫**整合到一个应用：集中查看现有 Terminal 会话，隐藏窗口但不中断进程，并在菜单栏统一安装或恢复各 Agent 的 Shell 守卫。

> **先自动进入 YOLO，再硬拦危险。** TermYes 会检测已安装的 Agent，把支持权限模式的客户端修复为 YOLO/等效免确认，只支持启动参数的客户端使用受管 wrapper；危险命令仍由失败关闭的守卫硬拒绝。适配器 Hook 的真实客户端行为仍需验证。

## 主要功能

- **一张终端画布。** 系统 Terminal 窗口无缝平铺，自动消除字符网格取整留下的行列细缝，实时检测并自动修复运行中的窗口错位与滚动条收缩，并为每个窗口显示稳定的圆圈角标（`①`、`②`、`③`…，顺时针轮转位置时角标随窗口保持不变，当前激活操作的窗口角标亮绿色）：四个窗口组成 2×2，六个组成 3×2，奇数个窗口按左列多一个的两列排布。
- **单终端异常监控与自动恢复。**「终端监控」菜单可按窗口编号（`①`、`②`、`③`…，开启监控的非焦点窗口角标呈现青蓝守护态）独立勾选指定终端并支持按窗口自定义检测间隔（默认 4 分钟，支持快捷预设或输入 `4分30秒`、`4:30`、`270s` 等秒级时长），后台静默巡检且不抢夺键盘焦点：检测到流式断连或接口报错停滞（如 `stream disconnected`、`idle timeout waiting for SSE`、`HTTP 502`）经 1.5 秒静止确认后自动发送「重试」并回车提交；连续 20 分钟无实质输出进展自动发送「继续」；空闲裸 Shell 与输入框存在未提交草稿时自动保护跳过。
- **明确的 Shell 危险清单与夜间静音。** Shell 守卫仅拒绝 GitHub 上版本化的 `AgentGuard/danger-policy.json`（离线时使用已验证缓存或内置规则）及 `AgentGuard/core.py` 中 `rm -rf` 目标分级命中的命令；有效命令未命中清单就放行，不让 AI 二次否决。22:00–08:00 静音只关闭提示音，不降低拦截强度。
- **减少桌面干扰。** 窗口一起显示或隐藏，包含最小化窗口，内部进程继续运行。不显示 Dock 图标，不嵌入 Shell，不创建常驻控制窗口，也不调整其他应用的窗口。
- **快捷键呼出。** 可配置全局快捷键，默认 `⌘O`；若要保留其他应用的“打开”命令，请修改它。
- **统一管理 Agent 安全。** TermYes 启动时及此后每 5 分钟检查已检测到的 Agent，维护 YOLO/等效权限模式并安装、更新危险 Shell 命令守卫；被外部修改的守卫不会自动覆盖。
- **以实测确认 Agent 状态。** 启动后及定时检测完成后自动实测尚未通过的 Agent，也可手动再测。只有 YOLO/等效免确认、安全 Shell 执行和客户端实际调用守卫均通过，才显示勾选；安装文件或修复配置不等于就绪。实测会产生模型请求。
- **启动前失败关闭检查与完整退出恢复。** 受管 zsh 入口与 wrapper 在启动前检查守卫配置与 YOLO 就绪状态；协调器缺失、安装锁冲突或守卫校验失败时拒绝通过受管入口免确认启动，支持按客户端退出管理并恢复安装前权限与用户自维护的 Shell 规则。守卫文件就绪仍不等于客户端已实际加载并信任 Hook。
- **应用内更新。** 通过公开 GitHub Release 跳转检查版本（不占用匿名 API 配额），下载对应版本的安装包，验证校验和与应用签名，保留备份后替换并重新启动。
- **Agent 版本与自动升级。**打开「Agent 版本」可查看本机版本、发行源版本和检测结果，点「重新扫描版本」可只检查版本。TermYes 启动时及每 30 分钟检查一次，结合 ACP 目录和安装记录识别全局 npm、Bun、Homebrew 核心公式、uv 和 pipx 中的 Agent。自动发现的工具只做版本比对，已适配的客户端按原有渠道升级。
- **单个 Agent 限时免审。**「命令守卫 → 对应 Agent」可暂停 15 分钟或 1 小时，也可提前恢复。仅暂停该 Agent 的命令审查，YOLO 模式不变；暂停期间危险命令也不拦截，到期即使应用已退出也自动恢复。
- **登录时自启动。** 主菜单的「登录时自动启动」开关使用 macOS 原生登录项，不写自定义启动脚本；需要系统批准时会提供设置入口。

## 安装

支持 **macOS 13+**，同时提供 Apple Silicon 与 Intel 架构。

1. 从 [GitHub Releases](https://github.com/zzusec/TermYes/releases/latest) 下载已发布版本；v1.6.55 构建产物位于 `dist/TermYes-v1.6.55-macOS.dmg`。
2. 打开安装包，将 **TermYes.app** 拖入 **Applications**。
3. 启动 TermYes，按提示允许控制 Terminal：
   **系统设置 → 隐私与安全性 → 自动化 → TermYes → Terminal**。
4. 点击菜单栏四宫格图标，在「自动排列」中选择「显示终端」。

本次发布使用 Apple Development 证书签名，尚未经过 Apple 公证。如果 macOS 阻止首次启动，请在确认信任该版本后使用系统针对该应用的“仍要打开”流程；不需要关闭系统级安全保护。

窗口管理功能不需要 Python 或 Node.js。可选的**命令守卫模块**需要可用的 `/usr/bin/python3`，开发机上由 Xcode Command Line Tools 提供；应用不会自动安装依赖。在线更新需要网络连接。

### 从 Termosaic 升级

GitHub 仓库现更名为 **`zzusec/TermYes`**。旧的 Termosaic 链接会重定向到新仓库；Bundle ID、配置目录和兼容安装包名称保持不变。

- Bundle ID、已保存偏好、守卫运行目录和恢复记录沿用原标识，不因改名主动清空；macOS 仍可能再次请求自动化权限。
- v1.6.55 另有 **`Termosaic-v1.6.55-macOS.dmg` 旧版更新兼容包**。二者包含相同的已签名 TermYes 应用，仅外层应用目录名对应不同更新器的预期；发布版本时与正式安装包一同上传。
- 自动升级后，安装目录可能仍叫 `Termosaic.app`，应用显示名称则为 **TermYes**。请勿同时运行新旧两个副本。
- 安装守卫不会删除原 bypass-yes 仓库；新安装的运行文件不再依赖该仓库。

## 使用终端画布

| 菜单操作 | 快捷键 |
| --- | --- |
| 全局呼出并重新平铺 | 默认 `⌘O`，可修改 |

切换到其他应用时保持普通窗口层级，可将访达等窗口叠在终端上方并直接拖入文件；在菜单中隐藏画布不会停止窗口内的进程。TermYes **只管理 Apple 系统 Terminal.app**，不管理 iTerm2 或其他终端模拟器。

在「自动排列」中可显示或隐藏终端；配置的全局快捷键用于呼出并在鼠标所在显示器重新平铺。

**定时继续 → 设置首次时间**可设置起始时间，勾选 Claude、Codex 或两者。TermYes 运行期间每五小时检查所选 Agent 的守卫，再打开专用 Terminal 窗口，让每个 Agent 恢复各自目录下最近一次会话并发送「继续」，在窗口中显示模型的实际回复，本轮完成后自动关闭这些专用窗口（不影响用户自己的终端窗口）；不注入用户正在输入的交互会话——Codex 用后台 `exec` 恢复已记录的会话，Claude 用独立 print 模式进程。**立即发送继续**与 Timer 共用同一条执行路径，可不等五小时直接验收。继续请求消耗模型用量，成功不能保证供应商或账号的额度窗口重置，应用退出后不会定时触发。

## Agent 命令守卫

TermYes 启动后每 5 分钟检查检测到的客户端，并维护 YOLO/等效权限模式与命令守卫文件。在「命令守卫」菜单可查看各项配置与实测状态，修复配置后仍需实测通过才能打钩；守卫更新后请重启对应客户端，Codex 还需要在 `/hooks` 中检查并信任新 Hook。

内置适配器覆盖 Claude Code、Codex、CodeBuddy、zcode、pi、Qoder、Gemini CLI、Cursor、agy、OpenCode、Factory droid、Crush 和 GitHub Copilot CLI。

限时免审不会卸载 Hook、删除 wrapper 或改回逐次权限确认。暂停状态写入本机私有记录，每次调用守卫时检查 UTC 到期时间；恢复后仍需要客户端已加载 Hook 才能实际拦截。暂停期间不运行该 Agent 的端到端验证，也不显示保护通过。首次升级到支持暂停的版本后，旧会话需重启以加载新守卫。

Agent 更新只使用已确认的包管理器或客户端更新入口，并复查安装后的版本。无法确认安装归属、需要提权或暂不支持自动更新的客户端会保留版本/错误说明，不会下载不明脚本或切换发行渠道。插件仅使用客户端实际支持的更新命令。更新失败不阻止其他 Agent 的检测，现有会话可能仍使用旧进程，升级后请重启对应客户端。

### 策略与当前状态

| 情况 | TermYes 的处理 |
| --- | --- |
| 命中危险或警告规则 | 直接拒绝，不弹确认 |
| 输入无效，或捕获到守卫/桥接错误 | 返回拒绝，不静默放行 |
| 未命中危险规则 | 交回客户端原有权限流程 |
| 检测到客户端 | 修复 YOLO/等效权限模式并安装命令守卫；Hook 实际加载仍需验证 |
| 安装后文件被外部修改 | 拒绝自动覆盖或恢复 |

**“已安装”不等于“正在受保护”。** 所有适配器目前均处于真实客户端待验证状态；Copilot 的宿主超时处理与 agy 的 turbo 模式存在已知或尚未解决的兼容性问题。Hook 未加载、未信任、被禁用或宿主超时，都可能使守卫失效。

这是 **Shell 命令文本的事故防护层，不是沙箱**。它无法完整理解任意 Python、SQL、远程程序、别名或脚本的实际行为，也不拦截独立的文件编辑或 MCP 工具。`safe` 只表示“未命中规则”，不是“已经证明安全”。

安装器合并默认用户级配置、保留其他 Hook，并保存私有恢复记录；启动协调会开启受支持的 YOLO/等效权限模式，只能通过启动参数控制的客户端使用受管 wrapper。不管理自定义配置根目录或项目级配置。路径、错误边界和命令行用法见[守卫文档](AgentGuard/README.md)。

**不提供 Ctrl-C 自动确认或 AI 审批。** 普通命令采用 YOLO／等效免确认，危险命令按清单硬拦截；原生 Ctrl-C 与业务弹窗保持人工操作。

## 源码构建与测试

构建需要 Xcode Command Line Tools。守卫测试使用 Python；插件测试需要已安装、支持 `node:module.stripTypeScriptTypes` 的 Node.js，CI 使用 Node.js 24。

```sh
# 只构建，不替换已安装应用。
SKIP_INSTALL=1 ./build.sh

# 生成主安装包、旧版兼容包及可移植的 SHA-256 校验文件。
./create-dmg.sh
/usr/bin/python3 -B Tests/test_release.py
```

应用位于 `build/TermYes.app`；安装包和校验文件位于 `dist/`。直接运行 `./build.sh`、**不设置** `SKIP_INSTALL=1` 时，会安装到 `/Applications/TermYes.app`。

本机构建沿用已安装应用的签名身份，首次选择证书时优先使用 Developer ID Application，其次是 Apple Development。可用 `TERMYES_SIGN_IDENTITY` 指定证书。缺少证书时采用临时签名，升级后 macOS 可能反复要求授权。改用证书签名后，自动更新包必须满足已安装应用的签名要求。

```sh
PYTHONDONTWRITEBYTECODE=1 /usr/bin/python3 -B Tests/test_agent_guard.py
PYTHONDONTWRITEBYTECODE=1 /usr/bin/python3 -B Tests/test_quiet_hours.py
bash AgentGuard/test.sh
PYTHONDONTWRITEBYTECODE=1 bash AgentGuard/test-codex.sh
node Tests/test_guard_plugins.mjs
swiftc Sources/ContinueSchedule.swift Tests/ContinueScheduleTests.swift -o /tmp/termyes-continue-tests
/tmp/termyes-continue-tests
PYTHONDONTWRITEBYTECODE=1 /usr/bin/python3 -B Tests/test_continue_task.py
swiftc Sources/GridLayout.swift Tests/main.swift -o /tmp/termyes-grid-tests
/tmp/termyes-grid-tests
swiftc Sources/SemanticVersion.swift Tests/VersionTests.swift -o /tmp/termyes-version-tests
/tmp/termyes-version-tests
swiftc Sources/SemanticVersion.swift Sources/GitHubReleaseLocation.swift Tests/ReleaseLocationTests.swift -o /tmp/termyes-release-location-tests
/tmp/termyes-release-location-tests
bash Tests/test_update_installer.sh
```

守卫测试只分类命令字符串，不执行危险指令。插件测试模拟宿主 API，不代表真实客户端 YOLO 模式已通过验证。发布测试只读挂载安装包，并在临时副本上测试更新器，不启动应用。

## 更新、隐私与许可

TermYes 在启动后及之后每两小时检查公开 GitHub Release；仅发布更高版本的正式 Release 时自动安装。自动替换要求应用位于 `/Applications` 下，且当前用户有写入权限。校验和及递归严格 `codesign` 验证用于检测包损坏或不一致；ad-hoc 签名不等于 Apple 开发者身份认证。

私有仓库的匿名 Release 地址会返回 404。TermYes 在公开请求返回 401/403/404 时，改用本机已安装且已通过 `gh auth login` 登录的 GitHub CLI 读取同一仓库并下载精确版本的 DMG 和校验文件；没有可用 CLI/授权会明确报错。令牌继续由 GitHub CLI 管理，不写进应用、TermYes 配置或错误日志，也不改变仓库可见性。公开仓库仍不需要 GitHub CLI。

GitHub CLI 保留现有代理环境变量。若从 Finder/登录项启动时没有这些变量，而当前网络无法直连安装包域名，可为 TermYes 单独配置更新代理，例如 `defaults write io.github.zzusec.termosaic githubUpdateProxyURL -string 'http://127.0.0.1:7891'`；地址必须是无用户名/密码的 HTTP(S) 代理，修改后重启 TermYes。此设置仅传给应用启动的 GitHub CLI，不改变系统或其它 Agent 的网络。移除用 `defaults delete io.github.zzusec.termosaic githubUpdateProxyURL`。

主菜单直接显示检查、下载、校验及安装状态；失败可查看原因，有可用版本时可重试安装。登录自启动默认关闭，勾选后于下一次用户登录启动（不是未登录时运行的系统服务）；若 macOS 要求批准，进入「系统设置 → 通用 → 登录项」允许 TermYes。关闭开关会注销登录项。自动升级不会重置该系统设置。

危险清单独立维护在 GitHub 仓库的 `AgentGuard/danger-policy.json`：在 `main` 分支修改 `block`/`warn` 正则与说明，**递增整数 `version` 并发布文件**，已安装新版 TermYes 在启动及运行期间每两小时检查一次（菜单可立即检查）；发现更高版本时校验结构、大小、正则及来源后原子更新本机清单，新 Hook 调用立即使用，不需重装客户端。相同版本修改不会生效；回退版本、下载失败或无效数据保留上一份有效规则。若缓存无效，则回退到内置清单，菜单显示错误。`rm -rf` 路径分级仍随应用代码发布，不能通过 JSON 修改。关闭 TermYes 后不会定时联网；重新打开会继续检查。旧版客户端须先安装支持此功能的新版应用。

没有分析统计、账户体系、广告或遥测。应用联网仅用于公开应用版本与危险清单检查、下载；守卫安装和 Terminal 自动化都在本地进行。恢复记录可能含已有客户端配置中的敏感值，请勿分享。

采用 [MIT 许可](LICENSE)，迁入的守卫模块保留其[原始 MIT 许可](AgentGuard/LICENSE)。

# TermYes v1.6.55

## 简体中文

- **守卫启动失败关闭与完整事务恢复**：受管 wrapper 与 zsh 启动函数在协调器缺失、锁冲突或守卫检查失败时拒绝附加免确认参数启动；安装前先完成全量配置校验并共享失败回滚边界，保留用户自维护的 Shell `deny`/`ask`/`disallowedTools` 规则，支持按 Agent 退出受管模式并恢复安装前权限与 shell 启动配置。
- **危险清单 v4 与路径分级加固**：识别并跳过 Git 常见全局参数（如 `-C`、`-c`、`--no-pager`、`--git-dir`、`--work-tree`）后再匹配危险子命令；`rm -rf` 路径分级同时检查文本路径与解析父目录符号链接后的实际作用范围（区分删除末端链接本身与穿越中间链接），并支持 Git worktree、子模块与分离 gitfile 布局的项目根保护。
- **终端监控会话隔离与自动输入保护**：监控读写绑定终端标签页 TTY、底层会话身份与受支持的 Agent 进程，1.5 秒静止复核与 250ms 补发回车前均严格复验读取成功与空输入状态，覆盖多行/折行草稿、多类提示符与输入法组合态，非受管普通静默进程仅观察不自动输入，并新增「仅提醒（不自动输入）」开关。
- **定时继续、Claude 通道与更新器超时防护**：Codex 定时继续支持按项目会话 ID 与工作目录精确恢复并校验目录/会话存在性，结果以有界大小写入 `0600` 私有文件保留最多 7 天供菜单查看与清理；npm 安装的 Claude 遵循 `autoUpdatesChannel`（`stable`/`latest`）设置；应用更新器外部工具调用增加独立进程组超时与清理。

## English

- **Fail-closed guard launch and transactional restore**: Managed wrappers and zsh entry points now refuse YOLO launch when the coordinator is missing, locked, or readiness fails; guard installation validates inputs up front and rolls back permission/shell changes on failure, preserves user-authored Shell `deny`/`ask`/`disallowedTools` rules, and supports per-Agent opt-out with exact permission and shell restoration.
- **Danger policy v4 and symlink/gitfile path grading**: Command classification skips Git global options (`-C`, `-c`, `--no-pager`, `--git-dir`, `--work-tree`) before matching dangerous subcommands; `rm -rf` grading resolves parent symlinks without misclassifying leaf symlink unlinks and protects Git worktree, submodule, and separate-gitdir `.git` file roots.
- **Terminal Monitor session isolation and draft safety**: Watchdog reads and writes bind to verified tab TTY, session identity, and supported Agent processes, aborting on tab switches, session recreation, or failed confirmation/pre-Enter reads; draft detection covers multiline/wrapped prompts, `>`/`»` markers, and inline IME composition, while non-Agent processes remain observe-only alongside a per-window Notify-Only toggle.
- **Scheduled continue, Claude npm channel, and updater tool timeouts**: Codex continue resolves and validates explicit or most-recent project session IDs and working directories, saving bounded replies to `0600` private files (7-day retention) for post-run inspection; npm-installed Claude honors `autoUpdatesChannel` (`stable`/`latest`); app updater sub-tools enforce process-group timeouts and cleanup.

# TermYes v1.6.54

## 简体中文

- 修复长时间运行后应用卡死、全局快捷键（如 `⌘O`）与菜单栏无响应的问题：为窗口角标悬浮面板显式禁用 AppKit 窗口变换动画（`animationBehavior = .none`），避免反复显隐泄漏后台 `_NSWindowTransformAnimation` 线程并耗尽 GCD 线程池，进而引发主线程 AppleEvent 死锁。

## English

- Fixed an issue where TermYes could freeze after running for a while and stop responding to global shortcuts (such as `⌘O`) and menu bar clicks: window badge panels now explicitly disable AppKit window transform animations (`animationBehavior = .none`), preventing repeated show/hide cycles from leaking `_NSWindowTransformAnimation` threads, exhausting the GCD worker pool, and deadlocking main-thread AppleEvents.

# TermYes v1.6.53

## 简体中文

- 新增「Agent 版本」菜单，可自动发现守卫适配列表之外的 Agent，查看本机与发行源版本，并手动重新扫描。
- 新发现的 Agent 只做版本比对。若已适配的 npm 客户端启动失败，菜单会保留安装记录中的版本和失败原因。

## English

- The new Agent Versions menu discovers installed Agents beyond the guard adapters, compares local and upstream versions, and lets you rescan on demand.
- Newly discovered Agents receive read-only checks. If a supported npm CLI fails to start, its installed package version and the error remain visible.

# TermYes v1.6.52

## 简体中文

- 主程序和更新助手在本机构建时沿用已有的签名身份，减少升级后 macOS 反复请求权限的情况。首次从临时签名迁移时，系统可能再次请求授权。使用证书签名后，应用会在自动安装前核对新版的签名身份。

## English

- Local builds reuse the signing identity for TermYes and its update helper so macOS can recognize them across upgrades. You may need to grant permissions once when moving from an ad-hoc build. Certificate-signed installations check the new app’s signing identity before applying an automatic update.

# TermYes v1.6.51

## 简体中文

- 修复「显示并排列」全局快捷键（默认 `⌘O`）在应用持续运行期间偶发失效、按键无反应的问题：macOS 会在睡眠/休眠唤醒、锁屏解锁及快速用户切换后静默丢弃 Carbon 热键注册，进程仍在但快捷键不再触发；现在会在系统唤醒、屏幕唤醒、会话恢复与屏幕解锁时自动重新注册，并在唤醒后做一次延迟重试，无需重启应用即可恢复呼出与顺时针轮转。

## English

- Fix the display-and-arrange global shortcut (default `⌘O`) silently going dead while the app keeps running: macOS can drop Carbon hot-key registrations after sleep/hibernate, screen unlock and fast user switching. TermYes now re-registers on system wake, screen wake, session activation and screen unlock, with one delayed retry after wake, so recalling and cycling the canvas recovers without relaunching.

# TermYes v1.6.50

## 简体中文

- 新增单终端自定义秒级检测间隔（「终端监控 → 目标窗口 → 检测间隔」）：支持按窗口独立选择快捷预设（1 分钟、2 分钟、4 分钟、4 分 30 秒、5 分钟、10 分钟）或通过「自定义间隔…」自由输入任意秒级时长（支持 `4分30秒`、`4:30`、`4m30s`、`4.5`、`270s` 等多种格式，范围 10 秒 ～ 24 小时），确认后自动按该间隔对该窗口开启异常监控，并在含秒级间隔时精确到 `HH:mm:ss` 显示下次检测时间。
- 优化 Codex 在主目录 `~` 下的底部状态栏剥离规则（识别 `· ~` 底栏标记），并新增自定义秒级间隔解析/调度与 `HTTP 502` 断流识别回归测试。

## English

- Add per-window custom second-granularity check intervals (**Terminal Monitor → Window → Check Interval**): choose quick presets (`1m`, `2m`, `4m`, `4m 30s`, `5m`, `10m`) or enter any duration between 10 seconds and 24 hours via **Custom Interval…** (`4分30秒`, `4:30`, `4m30s`, `4.5`, `270s`), automatically enabling monitoring on that terminal and displaying `HH:mm:ss` next-check timestamps for sub-minute intervals.
- Refine Codex home-directory (`~`) footer chrome stripping and add automated regressions for custom `4m 30s` (`270s`) scheduling, multi-format interval parsing, and `HTTP 502` stream-disconnect recovery.

# TermYes v1.6.49

## 简体中文

- 新增单终端 4 分钟异常监控与自动恢复（「终端监控」菜单）：支持按圆圈编号（`①`、`②`、`③`…）针对任意单个或多个系统 `Terminal.app` 窗口独立开启后台巡检，并在已开启监控的非焦点窗口右上角展示青蓝守护角标（焦点激活窗口展示绿底青蓝内环），窗口关闭后自动清理绑定状态。
- 智能区分「报错/断流停滞」与「超时卡死」并后台无感投递指令：每隔 4 分钟读取目标终端最新会话轮次输出，若命中流式断连或接口错误（如 `stream disconnected before completion: idle timeout waiting for SSE`、`502/503/504/529`、`ECONNRESET` 等）且经 1.5 秒复采确认屏幕已静止（不打断客户端内置自动重连倒计时），自动向该终端发送「重试」并双步补发回车以兼容 Codex/Claude 等 raw-mode TUI 的粘贴突发保护，全程不抢夺当前应用焦点；若终端连续满 20 分钟无任何实质输出进展（自动归一化单纯旋转 spinner 与等待耗时秒数），自动发送「继续」并回车提交。
- 安全防误触保护：自动隔离上一轮已恢复的历史报错与模型正常总结语句，终端处于空闲裸 Shell（`zsh`/`bash` 等无前台任务进程）或底部输入框存在用户未提交草稿时自动跳过发送；同时提供立即检查、手动发送「重试」/「继续」与最近触发记录弹窗查看。
- 新增单终端隔离巡检、SSE 断流重试、1.5 秒重连防抢话、历史报错隔离、20 分钟卡死续跑、双步回车提交、裸 Shell/草稿保护、监控角标状态及菜单像素尺寸预算回归测试。

## English

- Add per-terminal 4-minute health monitoring and automatic recovery (**Terminal Monitor** menu): enable monitoring independently on any `Terminal.app` window by badge (`①`, `②`, `③`…), render a blue guardian badge on non-focused monitored windows (and a cyan inner ring when focused), and automatically clean up closed windows.
- Distinguish stopped stream/API errors from 20-minute stalls without stealing focus: inspect each monitored terminal every 4 minutes; when the latest turn ends on a stream disconnect or API error (such as `stream disconnected before completion: idle timeout waiting for SSE`, `502/503/504/529`, or `ECONNRESET`) and remains still across a 1.5s confirmation check (avoiding interference with active built-in reconnect timers), automatically deliver `重试` (Retry) followed by a separate Enter submission so raw-mode TUIs with paste-burst detection (such as OpenAI Codex and Claude Code) submit reliably in the background; when substantive output makes no progress for 20+ minutes (normalizing pure spinner glyphs and elapsed-time counters), automatically deliver `继续` (Continue).
- Built-in false-positive and input safeguards: isolate historical errors from prior turns, ignore narrative assistant summaries mentioning error terms, skip idle shells (`zsh`/`bash` with no foreground job), and preserve uncommitted user drafts in the bottom prompt; includes manual Check Now / Retry / Continue actions and bounded scrollable trigger logs.
- Add automated regressions covering per-window isolation, SSE disconnect retry, active-reconnect suppression, historical-error isolation, 20-minute stall continue, two-step raw-TUI Enter submission, idle-shell and draft protection, monitored window badges, and native menu pixel bounds.

# TermYes v1.6.48

## 简体中文

- 修复多终端窗口频繁上下抖动的问题：根因为 `TerminalManager` 长期缓存 `NSScreen` 实例导致程序坞（Dock）高度变化后仍沿用过期的 `visibleFrame`（将下排窗口持续推入程序坞区域，随后被 macOS 强行顶回，引发 0.2 秒周期的拉锯抖动）；现已改为按显示器 ID（`CGDirectDisplayID`）实时从 `NSScreen.screens` 读取最新屏幕几何，彻底消除过期屏幕边界。
- 修复 `GridLayout.packTopLeftSnappedFrames` 未校验屏幕右边界与底边界的问题：字符网格向上吸附或超界时自动钳位至可见区边界内，严禁将底排窗口推入程序坞或屏幕外。
- 优化纯位置偏移自愈与屏幕参数变更防抖：尺寸未变化的位置偏移改为单次直写目标紧凑坐标，不再先退回未紧凑网格再拉回导致上下跳动；无关的屏幕参数通知（如原彩显示/HDR）不再强行重排，短暂程序坞高度波动经 0.35 秒防抖吸收后再统一对齐。
- 新增多窗口防程序坞越界、单次直写防跳动及程序坞短暂高度抖动防抖回归测试。

## English

- Fix multi-window Terminal layouts jittering vertically up and down: `TerminalManager` previously retained an `NSScreen` instance whose `visibleFrame` snapshot could go stale after Dock height changes (`NSScreen.isEqual:` matches by display ID), causing TermYes to push bottom-row windows behind the Dock while macOS repeatedly constrained them back up every 0.2s. `TerminalManager` now tracks `CGDirectDisplayID` and always resolves the live `NSScreen` from `NSScreen.screens`.
- Clamp `GridLayout.packTopLeftSnappedFrames` strictly inside `screenBounds` horizontally and vertically so upward cell-snapped windows never protrude behind the Dock or past display edges.
- Heal position-only drift in a single direct write to packed bounds (eliminating two-pass slot-then-pack vertical bounces), ignore no-op `didChangeScreenParametersNotification` events when `visibleFrame` is unchanged, and debounce transient Dock height oscillations for 0.35s before re-tiling once cleanly.
- Add automated regressions for Dock-bound clamping, single-pass position-only drift healing, no-op screen parameter notifications, and transient Dock height debounce.

# TermYes v1.6.47

## 简体中文

- 修复在 `Terminal.app` 中使用 `agy` 输入（尤其拼写中文输入法候选词）时窗口频繁永久卡死的问题：根因为 `agy` 默认行内模式（`altScreenMode=default`、`clearScrollbackOnResize=true`）在主滚动缓冲区差异重绘与清屏时触发 `Terminal.app` 内部 `-[TTLogicalScreen expandUnicharOffsetCacheToLine:]` 抛出未捕获 `NSRangeException`，导致 `NSTextInputContext` 未回调 `completionHandler` 而永久锁死当前窗口的 `IMKInputSession`。现已在 `agy` 权限协调与自动修复链路中原子启用 `altScreenMode="always"` 与 `clearScrollbackOnResize=false`（完整保留原有模型、权限、状态栏与信任工作区配置），使交互式 `agy` 固定运行于独立备用屏幕缓冲区，从根源消除滚动行索引越界与输入法死锁。
- 修复关闭卡死或普通 `agy` 终端窗口后后台残留孤儿 `agy` 进程（`PPID=1, TTY=??`）的问题：针对 `agy` 默认忽略 `SIGHUP` 的行为，新增独立会话守护 `tty_hangup_guard.py`，在受管交互式 `agy` 启动时零读取监听控制终端 `POLLHUP` 与目标进程 `kqueue` `EVFILT_PROC` 退出事件，在终端窗口关闭时自动发送 `SIGTERM`（超时回退 `SIGKILL`）优雅回收 `agy` 进程，正常退出时自动释放句柄零残留。
- 新增 `agy` 备用屏幕安全设置幂等修复、符号链接防篡改及真实 PTY 断连优雅回收/`SIGKILL` 兜底回归测试。

## English

- Fix `agy` Terminal windows freezing permanently during keyboard and Chinese IME composition: in `agy`'s default inline mode (`altScreenMode=default`, `clearScrollbackOnResize=true`), primary scrollback differential redraws and scrollback clears trigger an uncaught `NSRangeException` inside `Terminal.app`'s `-[TTLogicalScreen expandUnicharOffsetCacheToLine:]`, unwinding `NSTextInputContext` without invoking its `completionHandler` and permanently deadlocking the window's `IMKInputSession`. `TermYes` now atomically enforces `altScreenMode="always"` and `clearScrollbackOnResize=false` in `~/.gemini/antigravity-cli/settings.json` while preserving all user permissions, models, `statusLine`, and `trustedWorkspaces`, keeping interactive `agy` in the fixed-height Alternate Screen buffer.
- Fix orphaned background `agy` processes (`PPID=1, TTY=??`) accumulating after closing Terminal windows: because `agy` ignores `SIGHUP`, the managed interactive wrapper now launches a detached `tty_hangup_guard.py` watcher that monitors controlling-TTY `POLLHUP` alongside `kqueue` `EVFILT_PROC` exit events without reading stdin, delivering `SIGTERM` (with `SIGKILL` fallback) on window close and exiting immediately on normal CLI termination.
- Add automated regressions covering idempotent `agy` Alternate Screen config repair, symlink protection, real-PTY hangup reaping, fd release on normal exit, and `SIGKILL` escalation.

# TermYes v1.6.46

## 简体中文

- 修复将单个终端切入 macOS 原生全屏（或 Split View 分屏全屏）时触发 `SIGWINCH` 尺寸拉扯导致 `agy` 等行内 TUI 垂直错位重影的问题：实时识别处于原生全屏空间的终端窗口（兼容刘海屏安全区、外接显示器、全屏顶部菜单栏滑出与双窗口 Split View），跳过单窗口默认尺寸回写与网格重排并隐藏无标题栏时的悬浮角标（保留永久编号），同时在桌面与全屏空间切换动画窗口内暂缓被动缩窗且在 AppleScript 层增加全屏边界二次保护；退出全屏返回桌面后自动恢复完整网格排布与原有角标。
- 新增刘海屏/外接屏/Split View 全屏几何判定、全屏过渡动画防抖、全屏菜单栏滑出保持及退出全屏恢复网格回归测试与 AppleScript 全屏防误写回归测试。

## English

- Fix `SIGWINCH` resize thrashing and vertical double-rendered lines in inline TUIs such as `agy` when entering macOS native Full Screen (or Split View Full Screen): detect native fullscreen Terminal windows across notched MacBooks, external displays, slide-down fullscreen menu bars, and Split View panes, skipping single-window `default settings` shrinkage, grid re-tiling, and titlebar badge overlays while preserving permanent badge identities, deferring passive single-window shrinkage across Space-transition animations, guarding fullscreen bounds inside AppleScript as defense-in-depth, and automatically restoring the tiled grid when exiting Full Screen.
- Add automated regressions covering fullscreen display geometry classification, mid-animation Space-transition suppression, fullscreen menu-bar hover retention, post-fullscreen grid restoration, and AppleScript fullscreen bounds protection.

# TermYes v1.6.45

## 简体中文

- 修复命令守卫拦截提示向 `/dev/tty` 裸写导致 `agy` 等全屏/内联 TUI 花屏错位的问题：结构化 Hook 适配器统一通过宿主协议返回拒绝原因，不再直接写 `/dev/tty`；直接调用 `notify_user` 时通过 `termios.tcgetattr` 校验终端处于规范行缓冲且启用 `OPOST`/`ONLCR` 后才输出净化控制字符的提示，避免在 Raw / 非规范模式下产生无回车阶梯叠印与差异渲染器行号失步，同时保留提示音与可选通知中心横幅。
- 统一补全全量十三类客户端适配器与插件向模型返回的拦截原因，明确附带「请改用安全方案；不要重复尝试或绕过守卫」提示，防止模型在命令被拒后盲目重试。
- 新增真实 PTY Raw Mode / Cbreak / 关闭 `OPOST` 及全客户端结构化 Hook 零 `/dev/tty` 泄漏回归测试。

## English

- Fix full-screen and inline TUI screen corruption when AgentGuard blocks a command in `agy` and other TUI hosts: structured Hook adapters now report denials solely through the host JSON protocol without writing raw text to `/dev/tty`, and direct `notify_user` calls verify canonical cooked `termios` flags (`ICANON`, `ECHO`, `OPOST`, `ONLCR`) and strip control characters before writing, preventing stair-stepped output and differential renderer row desynchronization while preserving chime playback and optional Notification Center banners.
- Standardize model-facing denial reasons across all 13 client adapters and plugins to explicitly instruct the model to switch to a safe alternative without retrying or bypassing the guard.
- Add real-PTY regressions covering Raw Mode, cbreak, disabled `OPOST`, and zero `/dev/tty` leakage across all structured Hook adapters.

# TermYes v1.6.44

## 简体中文

- 修复终端卡住与 TUI 重绘错乱问题：消除定时跟进排布在已对齐窗口上的重复 `force` 重写，仅在实际边界偏离目标时才写回 `bounds`，并预编译缓存窗口快照 AppleScript，避免连续多轮 `SIGWINCH` 与同步 AppleEvent 阻塞 `Terminal.app` 主线程及输入法上下文。
- 修复关闭确认面板与辅助窗口触发的自动化死循环：在窗口快照中安全跳过不含 `tabs` 属性的确认弹窗、设置与检查器窗口，并对在屏非标签窗口限制快照重试次数，消除 `NSUnknownKeyException` 报错及高频 AppleScript 重试风暴。
- 修复应用切换瞬间误判终端退出导致的自愈与角标失效：当 `NSRunningApplication` 在切换焦点瞬间返回空但进程仍存活时保留窗口基线与永久角标；物理尺寸收敛时同步锁定锚点避免对齐状态反复跳变，并消除被遮挡角标每 0.2 秒重复发送 `orderOut` 的 WindowServer 请求。
- 新增应用切换瞬态容错、非标签弹窗静默收敛、无变更跳过 `bounds` 写回及遮挡角标幂等隐藏回归测试。

## English

- Fix Terminal freezes and TUI redraw corruption: skip follow-up scheduled `force` passes when Window Server bounds already match expected packed frames, avoid redundant `set bounds` writes on unchanged windows, and cache the compiled snapshot AppleScript to prevent multi-pass `SIGWINCH` and synchronous AppleEvent main-thread stalls.
- Fix automation retry storms on close-confirmation sheets and utility windows: guard `tabs` inspection on non-tab windows without masking `-1743` permission denials, and quiesce polling after bounded incomplete-snapshot retries while dialogs remain onscreen.
- Preserve tracking and window badges across transient `NSRunningApplication` lookup blips during app switches (`SETFRONT`), lock converged physical-limit origins without toggling alignment state, and avoid redundant `orderOut` WindowServer calls on already-hidden badges.
- Add automated regressions for transient app-switch lookup misses, non-tab sheet resilience, idempotent follow-up passes, and idempotent badge hiding.

# TermYes v1.6.43

## 简体中文

- 当前激活窗口角标高亮为绿色：当 `Terminal.app` 处于前台操作状态时，根据 Window Server Z-order 与工作区应用切换通知实时识别当前拥有焦点的终端窗口，将其右上角圆圈角标（`①`、`②`、`③`…）高亮为绿色，其余非焦点窗口与切换到其他应用时保持深灰底色，直观标示当前正在操作的终端窗口。
- 新增激活窗口绿色角标切换、顺时针轮转焦点跟随及跨应用失焦状态回归测试。

## English

- Highlight the active Terminal window's badge in green: track the frontmost focused Terminal window via Window Server Z-order and workspace activation notifications, rendering its circled badge (`①`, `②`, `③`…) in emerald green while inactive windows and unfocused states remain dark gray so the currently operated terminal is immediately clear.
- Add automated regressions for active-window green badge highlighting across focus switches, clockwise rotations, and app deactivation.

# TermYes v1.6.42

## 简体中文

- 实时对齐检测与后台自动对齐：直接通过 Window Server 在屏窗口边界与监听显示器/Dock 可用区域变化、鼠标/触控板滚动条样式切换（`NSPreferredScrollerStyleDidChangeNotification`），实时检测多窗口网格是否发生收缩、溢出或移位；鼠标按住拖拽时不抢光标，松开后及尺寸漂移后自动重排回正，不抢占当前前台应用焦点，并对终端最小字号物理尺寸下限自动收敛防循环。
- 紧凑贴合消除字符网格取整细缝：多窗口排布写入后读取 `Terminal.app` 向下吸附至整数字符行列的实际尺寸，自动将相邻列与相邻行边缘零间隙贴合居中，消除字符取整留下的桌面壁纸细缝。
- 固定窗口圆圈角标（`①`、`②`、`③`…）：为每个用户终端窗口标题栏右上角分配绑定窗口 ID 的鼠标穿透圆圈数字角标；顺时针轮转切换窗口位置或关闭相邻窗口时，各窗口的原有角标保持不变；当访达等上层窗口遮挡角标区域或隐藏终端时自动隐身，不遮挡其他应用。
- 新增窗口角标生命周期、顺时针轮转跟随、Z-order 遮挡裁剪、字符网格紧凑贴合及实时漂移自愈回归测试。

## English

- Real-time alignment detection and non-activating self-healing: monitor live Window Server bounds alongside display/Dock `visibleFrame` and scroller-style transitions (`NSPreferredScrollerStyleDidChangeNotification`) to detect shrinkage, overflow, or drift even when window IDs do not change; defer while mouse buttons are held, snap windows back on release without stealing frontmost app focus, and converge cleanly at physical cell-size limits.
- Zero-gap character-cell snap packing: read `Terminal.app`'s post-snap integer-cell dimensions during multi-window layout and pack adjacent columns and rows edge-to-edge to eliminate sub-cell wallpaper seams.
- Stable circled window badges (`①`, `②`, `③`…): render click-through, non-activating circled number badges in each Terminal window's top-right titlebar tied to permanent window identity so badges stay unchanged when rotating positions clockwise or closing neighbors, while automatically hiding any badge obscured by higher Z-order windows.
- Add automated regressions for badge identity invariance, clockwise rotation tracking, Z-order occlusion, character-cell snap packing, and real-time alignment recovery.

# TermYes v1.6.41

## 简体中文

- 单窗口保持系统默认尺寸：仅有 1 个在屏终端窗口时沿用 `Terminal.app` 的 `default settings` 默认行列与原生位置，不再强制铺满全屏；从 2 个及以上分屏窗口关剩最后 1 个时，自动恢复为系统默认新开终端大小并居中显示；2 个及以上窗口继续自动无间隙网格平铺。
- 停止在排布时改写 `Terminal.app` 的 `default settings` 行列数，保留用户原有的终端描述文件设置。
- 区分在屏窗口、最小化窗口与其他桌面空间/全屏窗口：后台轮询保留最小化状态且不为其他空间的窗口预留网格槽位；显式呼出画布时恢复最小化窗口并纳入网格；顺时针快捷键轮转仅作用于当前在屏窗口并在切换空间返回后保持顺序。
- 新增单窗口默认尺寸、回退居中、最小化与跨空间窗口过滤的完整回归测试。

## English

- Preserve Terminal's default window size for a single onscreen window instead of maximizing it across the screen; closing from two or more tiled windows down to one restores `default settings` dimensions and centers the window, while two or more windows continue automatic zero-gap grid tiling.
- Stop mutating `Terminal.app` `default settings` columns and rows during layout so user profile settings remain untouched.
- Track per-window visibility and minimized states alongside Window Server onscreen windows: passive polling preserves minimized windows and excludes offscreen, fullscreen, and other-Space windows from reserving grid slots; explicit show/re-tile restores minimized windows; clockwise rotation rotates only onscreen windows and preserves order across Space switches.
- Add executable AppleScript and snapshot regressions for single-window default sizing, recentering, minimized preservation, and cross-Space filtering.

# TermYes v1.6.40

## 简体中文

- 修复危险命令漏拦：Codex 特殊 token 改写后继续执行危险分类；识别 `-lc`、引号中的选项、命令替换和传给 Shell 的 heredoc；复合删除按全部目标、目录变化及变量作用域判断。保持 YOLO 模式与危险规则硬拒绝，不把普通文本示例当作执行命令。
- 修复定时「继续」的 selector 异常，实时显示实际 stdout/stderr，并在超时或关闭专用窗口时回收请求进程组。
- 修复守卫验证与策略更新的并发覆盖、探针 CLI 与缓存指纹不一致、权限协调与 Hook 安装竞争、zcode 事件合并，以及模型切换掩盖受管 Hook 修改的问题。
- 修复已有 zsh 别名导致启动器加载失败、Codex 多行 TOML 被错误改写及普通启动器误识别；对依赖自身位置的启动脚本拒绝不安全迁移，保留原入口。
- Agent 与插件升级增加跨进程互斥，执行前复核版本和安装来源，防止过期计划降级；插件探测崩溃与超时会明确显示。应用更新避免大输出管道死锁，前置失败恢复原应用，清理失败保留已验证的新应用并报告错误。
- 检测失败不再沿用旧的「实测通过」；停止后不追加自动实测；显示登录项失败原因。修复首次启动 Terminal 的误报和空边界布局崩溃。
- 完整自动回归 37/37 步通过，包括 1104 项守卫检查、13 个适配器、45 项权限测试和 43 项 Agent 更新测试。新增安装、回滚、并发与输出捕获回归。协议及模拟测试不代表每个真实客户端已经加载并信任守卫。

## English

- Close command-guard gaps in Codex token rewriting, combined shell flags, quoted options, command substitutions, executable heredocs, compound removals, directory changes, and variable scope. Preserve YOLO execution and hard-deny danger rules without treating literal examples as executable commands.
- Fix the scheduled-continue selector failure, stream actual stdout/stderr to its dedicated window, and clean up request process groups on timeout or cancellation.
- Serialize policy and verification updates, align probe execution with executable fingerprints, coordinate permission repair with Hook installation, and preserve zcode events and managed-Hook ownership across provider changes.
- Fix zsh alias collisions, multiline Codex TOML edits, and wrapper identification. Refuse unsafe relocation of launchers that depend on their own location, leaving the original command intact.
- Serialize Agent/plugin upgrades across processes and recheck versions and installation sources before applying plans. Report plugin probe failures, prevent update-tool output deadlocks, relaunch the existing app on early installation failure, and retain the verified new app when cleanup fails.
- Invalidate stale success displays after failed checks, prevent follow-up verification after stopping, expose login-item errors, and fix initial Terminal activation and empty-bounds layout handling.
- Pass all 37 automated regression steps, including 1104 guard checks across 13 adapters, 45 permission tests, and 43 Agent-update tests. Add installation, rollback, concurrency, and output-capture coverage; protocol and mock tests do not certify real-client Hook loading or trust.

# TermYes v1.6.39

## 简体中文

- 切换到其他应用时保持普通窗口层级，不再自动隐藏终端，可将访达等窗口叠在终端上方直接拖入文件；从其他应用按快捷键呼出时保持原有窗口顺序。
- 校验完整窗口快照并容错窗口关闭瞬间的 `-1719` 索引竞争错误，避免局部快照或空屏幕候选误将单个窗口放大铺满。
- 每次排布 $N$ 个窗口后自动按第 $N+1$ 个网格单元预置 Terminal 默认新建窗口的行列数，新开窗口直接按目标分屏大小创建，不再先大后缩。

## English

- Keep Terminal at standard window level when switching applications instead of auto-hiding it, allowing Finder and other windows to sit above Terminal for drag-and-drop; invoking the shortcut from another app brings Terminal forward without rotating window order.
- Require complete Window Server snapshots and skip transient `-1719` window-index races when windows close, preventing partial snapshots or empty onscreen candidates from maximizing a single survivor.
- Pre-size Terminal's default new-window columns and rows to the $(N+1)$-th grid tile after arranging $N$ windows so new windows open directly at their target tile size without flashing large and shrinking.

# TermYes v1.6.38

## 简体中文

- 启动后以及定时检测完成后自动实测尚未通过的 Agent，不必再点菜单。已通过的不重复；暂停、暂不支持和配置未就绪的不测；失败一小时后再试。
- 仍可手动「全部实测」或对单个 Agent 再测。新增自动实测对象选择与冷却回归。

## English

- After launch and each scheduled configuration check, automatically verify Agents that are not yet passing. Skip passed, paused, unsupported, and unconfigured Agents; retry failures after one hour.
- Manual "Verify all" and per-Agent verify remain. Add regressions for pending selection and failure cooldown.

# TermYes v1.6.37

## 简体中文

- 去掉「状态详情…」；危险清单与 Agent 更新收进「更新」子菜单，检查更新文案缩短。
- 严格限制展开宽高：菜单不超过 280×320，标题超宽截断，Agent 每页 6 个，详情固定 320×140 滚动。命令守卫由 390 点高降到 272 点。
- 新增原生命单尺寸、分页和详情窗口回归。

## English

- Remove "Status details…"; move the danger list and Agent updates under Updates, and shorten the check-for-updates label.
- Bound expanded UI: menus stay within 280×320, wide titles truncate, Agents paginate 6 per page, and details use a fixed 320×140 scroller. Command Guard height falls from 390 to 272 points.
- Add regressions for native menu size, pagination, and the bounded detail window.

# TermYes v1.6.36

## 简体中文

- 补上 pi 扩展自动更新：定时检测与「检查更新」都会运行 `pi update --extensions --no-approve`，本体已是最新版时也会检查扩展，不自动信任项目包。
- 新增更新成功、失败、命令不支持及本体无更新时的回归；未确认版本变化时不计为已升级。

## English

- Update pi extensions during scheduled and manual Agent updates with `pi update --extensions --no-approve`, even when pi itself is current, without granting project trust.
- Add regressions for success, failure, unsupported commands, and an already-current CLI. Do not claim version changes from generic success output.

# TermYes v1.6.35

## 简体中文

- 精简「命令守卫」菜单文案：删除每次检测的状态摘要行，缩短实测、修复、暂停和详情入口，菜单宽度从 539 点降到 204 点。
- 保留全部原有功能与详情入口；「检查更新」照常执行检测，结果可在「更新详情…」查看。

## English

- Compact the Command Guard menu: drop the per-run status summary line and shorten the verify, repair, pause, and detail labels. Menu width falls from 539 to 204 points.
- Keep every action and detail view; "Check for updates" still runs the check and reports results under "Update details…".

# TermYes v1.6.34

## 简体中文

- 修复按 `⌘O` 无法呼出、排列或轮转终端的问题：Terminal 的窗口列表可能包含已失效的窗口引用，读取其标签页会触发 AppleEvent 错误。现在先检查窗口 ID，跳过失效和未就绪的窗口，正常窗口不再受影响。
- 保留零标签页空窗口过滤与隐藏，不通过关闭终端会话或重启 Terminal 来清理窗口。
- 新增可执行的 AppleScript 窗口快照回归，覆盖失效引用、未就绪窗口和无效 ID；权限拒绝与非预期自动化错误仍正常上报。

## English

- Fix `⌘O` failing to show, arrange, or rotate Terminal windows. Terminal may retain stale window references whose tabs raise an AppleEvent error. Validate window IDs first and skip stale or pending windows without interrupting healthy windows.
- Retain zero-tab window filtering and hiding without closing terminal sessions or restarting Terminal.
- Add executable AppleScript snapshot regressions for stale references, pending windows, and invalid IDs. Permission denials and unexpected automation errors still propagate.

# TermYes v1.6.33

## 简体中文

- 修复按 `⌘O` 排列或轮转窗口时重新显示透明空窗口的问题。Terminal 会保留已关闭且没有标签页的窗口对象；TermYes 现在在读取窗口列表时过滤并隐藏这些空壳，不再占用布局位置。
- 写入窗口布局前再次检查标签页，避免窗口在读取后关闭又被重新显示。保留原有终端会话及快捷键排列、轮转行为，不通过新建或关闭会话来清理空窗口。
- 新增空窗口过滤、隐藏、无效 ID 和布局二次检查回归；同步当前主分支已有的菜单与定时继续更新。

## English

- Fix transparent empty windows reappearing when `⌘O` arranges or rotates Terminal windows. Terminal retains closed window objects with no tabs; TermYes now filters and hides those frames while reading the window list, without reserving layout slots for them.
- Recheck tabs before applying a layout so a window closed after the snapshot cannot be shown again. Preserve existing terminal sessions and shortcut arrangement/rotation behavior; cleanup never creates or closes sessions.
- Add regressions for empty-window filtering and hiding, invalid IDs, and the layout recheck. Include existing menu and scheduled-continue updates from the current main branch.

# TermYes v1.6.32

## 简体中文

- 菜单精简：顶部只保留自动排列、命令守卫、定时激活三个入口；「Agent 官方更新」并入「命令守卫」。更新检测状态、各 Agent 官方版本对比与手动触发收进统一入口，不再单列菜单。
- 每个 Agent 子菜单重组：标题显示名称与本机版本号（如 `Claude Code · v2.0.76`），首行给出「本机 x / 官方 y」版本对比与更新状态，第二行显示命令守卫状态；暂停/恢复按钮改为「暂停命令守卫」与「重新开启命令守卫」直述文案，删去重复说明行。
- 主菜单底部精简：已为最新版本时不再重复显示版本与状态文字，只保留「检查 TermYes 在线更新」入口；仅在实际有待安装版本、更新中或失败时显示对应条目。修复按钮重复渲染的问题。
- 包含 v1.6.31 的私有仓库在线升级修复：公开 Release 请求返回 401/403/404 时使用本机已登录的 GitHub CLI 读取正式 Release 并下载精确版本安装包与校验文件，认证下载保留 SHA-256、Bundle ID、版本和严格签名检查。

## English

- Streamline the menu: keep three top-level entries (window arrangement, command guard, scheduled activation); merge "Agent official updates" into "Command guard" so update status, per-agent version comparison, and manual triggers share one entry.
- Reorganize each agent submenu: the title shows the agent name and installed version (e.g. `Claude Code · v2.0.76`), the first line compares installed vs. upstream versions with update status, the second line shows guard status, and pause/resume actions use plainer wording with the redundant caption removed.
- Compact the bottom of the main menu: when up to date, drop the duplicated version and status lines and keep only the "Check for TermYes updates" entry; show version, retry, and failure rows only when they apply. Fix a duplicated update button.
- Include v1.6.31's private-repository upgrade fix: authenticated GitHub CLI fallback for 401/403/404 Release lookups with unchanged checksum, bundle identity, version, and strict signature verification.

# TermYes v1.6.31

## 简体中文

- 修复私有仓库无法在线升级的问题：公开 Release 请求返回 401/403/404 时，使用本机已安装、已登录的 GitHub CLI 读取同一仓库的正式 Release 并下载精确版本安装包与校验文件。不改变仓库可见性，不在应用、配置或日志中保存 GitHub 令牌。
- 认证下载仍执行原有 SHA-256、Bundle ID、版本和严格签名检查，保留备份及失败回滚。没有可用 GitHub CLI 或授权时明确报错，不显示为最新、不静默跳过。
- 包含 v1.6.30 的各 Agent 官方版本检查与自动升级、单 Agent 限时免审、登录时自启动和在线升级状态入口。

## English

- Support online upgrades from private repositories. When public Release requests return 401/403/404, use the locally installed, authenticated GitHub CLI to read the same repository's published release and download exact versioned assets. Do not change repository visibility or store tokens in the app, settings, or logs.
- Authenticated downloads retain SHA-256, bundle identity, version, and strict signature checks, plus backup rollback. Missing CLI/authentication fails visibly instead of claiming to be current.
- Include v1.6.30's verified Agent updates, per-Agent timed review pauses, launch-at-login toggle, and update status controls.

# TermYes v1.6.30

## 简体中文

- 新增「Agent 官方更新」菜单，逐项显示本机/上游版本、来源、是否有更新及升级结果；每 30 分钟检查，有新版时沿原安装渠道自动升级，更新后复查版本。修正对不存在更新命令的调用，未知、失败或不支持自动更新不再冒充最新；第三方发行包单独标注。
- 每个 Agent 可临时停用命令审查 15 分钟或 1 小时，并可提前恢复。仅影响选定 Agent，不改变 YOLO/wrapper；危险命令在暂停期间也放行。独立 Hook 按私有 UTC 到期记录自动恢复，不依赖 TermYes 持续运行；暂停不算保护通过。
- 增加 macOS 原生「登录时自动启动」开关、待批准提示和系统设置入口。默认不擅自开启。
- 完善 TermYes 在线升级入口：主菜单直接显示检测/下载/安装状态、可复制失败原因，并允许重试可用版本。保留校验、签名、备份回滚与旧版兼容 DMG。

## English

- Add per-Agent installed/upstream versions, sources, availability, and verified update results in a dedicated menu. Check every 30 minutes and upgrade newer releases through the existing installation channel; unknown, unsupported, and failed checks do not claim to be current. Label third-party distributions explicitly.
- Pause one Agent's command review for 15 minutes or one hour, with early resume. Keep YOLO modes and wrappers intact. Dangerous commands are allowed during the pause; independent hooks restore review at the private UTC expiry even after TermYes exits. Paused review never counts as verified protection.
- Add an opt-in native macOS launch-at-login toggle, pending-approval state, and System Settings link.
- Surface TermYes online-update progress and copyable errors in the main menu, with installation retry. Retain checksum/signature checks, backup rollback, and legacy compatibility images.

# TermYes v1.6.29

## 简体中文

- 修复专用 Agent 激活窗口在请求已经结束后仍停留的问题。TermYes 现在按 Agent 记录对应的 Terminal 窗口 ID，每个 Agent 的结果文件一到达就立即关闭自己的窗口，不再等待同批其它 Agent 全部完成。
- 成功回复、模型错误、无回复和非零退出都会关闭对应窗口；超时、计划变更、取消或其它异常路径仍由整批收尾关闭任何遗漏窗口，用户原有 Terminal 窗口不受影响。
- 新增逐 Agent 成功／失败关闭和交错完成回归，并在真实 Terminal 中验证成功与失败激活窗口均关闭且原有窗口集合保持不变。完整发布自动化仍不替代真实模型服务可用性验收。

## English

- Fix dedicated Agent activation windows remaining open after their requests finish. TermYes now records the Terminal window ID for each Agent and closes that Agent's window as soon as its receipt arrives, without waiting for every other Agent in the batch.
- Successful replies, model errors, missing replies, and nonzero exits all close their corresponding windows. Batch cleanup still retires any remaining windows after timeouts, schedule changes, cancellation, or unexpected paths, without touching existing user Terminal windows.
- Add per-Agent success/failure and staggered-completion regressions, plus a real Terminal smoke test proving both successful and failed activation windows close while the pre-existing window set remains unchanged. Release automation still does not certify external model-service availability.

# TermYes v1.6.28

## 简体中文

- 全局快捷键在终端画布已经显示时改为顺时针轮转：每再按一次 `⌘O`（或用户选择的全局快捷键），所有终端窗口沿当前布局顺时针前进一格；首次呼出、应用重新打开或从隐藏状态恢复不会额外跳格。
- 窗口变化检测从只比较数量改为比较 Window Server 窗口 ID 集合，可捕获总数不变的一关一开；打开或关闭 Terminal 窗口后会立即执行一次重新排列，并保留延迟校正以等待新窗口完成初始化。
- 新增连续顺时针轮转、单窗口和空窗口边界回归；完整自动化发布回归、双架构构建、签名、正式与旧版兼容 DMG 及临时更新安装验证通过。自动化结果不替代真实菜单点击验收。

## English

- Make the global shortcut advance an already visible terminal canvas clockwise: each additional press of `⌘O` (or the selected global shortcut) moves every Terminal window forward by one clockwise position. Initial showing, app reopen, and restoration from a hidden state do not add an extra step.
- Detect window changes by the Window Server window-ID set instead of count alone, covering close-and-open replacements that keep the same total. Opening or closing a Terminal window triggers an immediate re-tile, with delayed correction passes retained while new windows finish materializing.
- Add regression coverage for repeated clockwise advancement and zero/one-window boundaries. The full release regression, universal build, signatures, primary and compatibility DMGs, and temporary updater installation checks pass. Automated checks do not replace real menu-click validation.

# TermYes v1.6.27

## 简体中文

- 统一 Agent 的 YOLO／等效免确认启动与危险命令硬拦截：有效 Shell 命令仅按 GitHub 版本化清单判断，命中即拒绝，其余放行；无效 Hook 输入和未闭合 Shell 语法仍拒绝执行。
- 危险清单升级为 v3，将 `rm` 路径分类规则纳入同一 JSON；应用和独立 Hook 运行时携带相同离线副本，不再保留独立 Python 危险规则。修复相对通配符、Shell 注释与 ANSI-C 引号的误判。
- 迁移并清理旧 canary Hook 注册、原生 Shell deny／ask 和自动生成的 Codex rules；保留非 Shell 权限、第三方 Hook、模型与账户设置，旧安装记录直接卸载也不会恢复旧 Shell 限制。
- CodeBuddy 启动和后台验证同时设置 `CODEBUDDY_IS_SANDBOX=1` 与免确认参数，解决其原生 HIGH／CRITICAL 确认；Codex、Claude 的验证与定时激活也显式使用免确认参数。已有 Agent 会话需退出后重新启动。
- 本机 8 个已安装 Agent 的权限与守卫配置验收通过；Codex、CodeBuddy、agy 的真实免确认 Shell 与 Hook 拦截通过。Claude 请求超时，zcode／pi／Qoder 额度不足，OpenCode 上游 503，未将这些客户端标记为实测通过。

## English

- Unify Agent YOLO-equivalent launches with hard command guards: valid Shell commands are denied only when they match the versioned GitHub danger policy. Invalid hook inputs and unclosed Shell syntax still fail closed.
- Upgrade the policy to v3, moving `rm` path categories into the same JSON and bundling identical offline copies with the app and independent hooks. Remove separate Python danger rules and fix false positives involving relative globs, Shell comments, and ANSI-C quoting.
- Retire legacy canary hook registrations, native Shell deny/ask entries, and generated Codex rules while preserving non-Shell permissions, third-party hooks, model settings, and accounts. Direct removal of old installations no longer restores retired Shell restrictions.
- Set `CODEBUDDY_IS_SANDBOX=1` together with the permission-bypass flag for CodeBuddy launches and live checks, removing native HIGH/CRITICAL confirmations. Codex and Claude checks and scheduled activation also pass explicit bypass flags. Existing Agent sessions must be restarted.
- All eight installed clients passed local permission and guard configuration checks. Codex, CodeBuddy, and agy passed real automatic Shell execution and hook interception. Claude timed out; zcode, pi, and Qoder lacked quota; OpenCode returned an upstream 503. These clients remain unverified.

# TermYes v1.6.26

## 简体中文

- 新增 Agent 与插件自动更新：启动即检查一次，之后每 30 分钟检测已安装客户端（Claude Code、Codex、OpenCode、CodeBuddy、Qoder、agy、pi、zcode）及其插件市场，发现新版本立即用各自官方命令更新（`claude/codex/opencode/codebuddy/qoder/pi/agy update`、`claude plugin update`、`codex plugin marketplace upgrade`、`opencode plugin update`、`codebuddy plugin update`、`qoder plugins update`、`zcode plugins update` + `marketplace update`、`pi update` 含 extensions 与模型目录）。
- 菜单栏「命令守卫」新增自动更新区块：显示上次检查时间、更新汇总，可手动「立即检测并更新」、复制更新详情。
- 未安装的客户端（如 Gemini CLI、Crush、Copilot、Cursor、droid）自动跳过；更新失败按项记录详情，不阻塞其它客户端。

## English

- Add automatic Agent and plugin updates: check once at launch, then every 30 minutes for installed clients (Claude Code, Codex, OpenCode, CodeBuddy, Qoder, agy, pi, zcode) and their plugin marketplaces, applying new versions immediately via each client's official command (`claude/codex/opencode/codebuddy/qoder/pi/agy update`, `claude plugin update`, `codex plugin marketplace upgrade`, `opencode plugin update`, `codebuddy plugin update`, `qoder plugins update`, `zcode plugins update` + `marketplace update`, and `pi update` covering extensions and model catalogs).
- The menu-bar Command Guard menu gains an auto-update section showing the last check time and summary, with manual "check and update now" and copyable details.
- Uninstalled clients (Gemini CLI, Crush, Copilot, Cursor, droid) are skipped; per-item failures are recorded without blocking other clients.

# TermYes v1.6.25

## 简体中文

- 修复 TermYes 因命令守卫或 YOLO 就绪检查失败而阻止 Codex 等 Agent 启动的问题。启动检查改为尽力修复：协调器缺失、安装锁冲突或修复失败时仅显示警告，仍启动客户端；检查成功时不输出状态 JSON。
- 保留失败详情，不再只显示笼统的「已阻止启动」提示；失败不会被报告为守卫就绪。已加载的 Hook 仍照常拒绝危险命令，缺失或未加载的 Hook 不能保证保护。
- 保留受管 wrapper 的 YOLO 参数、PATH 优先级与权限降级参数冲突检查；Codex、Claude Code、CodeBuddy 的 Shell 入口也显式附加免确认参数，不依赖启动修复成功。
- 新增回归覆盖协调器缺失、空错误、JSON 错误报告、stderr 保留、成功输出不污染 CLI、检查失败仍继续启动及 YOLO 参数保留。受管 wrapper 缺失时仍以对应免确认参数调用 PATH 中的客户端，并避免重复添加 Codex 已有的 `--yolo` 或等效参数。本机已验证 Codex 交互界面能打开并显示 YOLO mode；本次未发送模型请求，也不声称所有客户端已完成端到端守卫验收。

## English

- Fix TermYes preventing Codex and other agents from starting when the Command Guard or YOLO readiness check fails. Startup repair is now best-effort: a missing coordinator, installation lock contention, or a repair failure produces a warning but does not block the CLI. Successful status JSON remains silent.
- Preserve failure details instead of showing only a generic startup-blocked message, without reporting failed checks as guard readiness. Loaded hooks still reject dangerous commands; missing or unloaded hooks cannot guarantee protection.
- Retain managed-wrapper YOLO flags, PATH precedence, and checks against permission downgrade arguments. The Codex, Claude Code, and CodeBuddy shell launchers also pass explicit automatic-execution flags independently of repair success.
- Add regression coverage for missing coordinators, empty failures, JSON error reports, stderr preservation, clean successful output, continued startup after failed checks, and retained YOLO flags. Missing managed wrappers still launch the CLI on PATH with its automatic-execution flags, and existing Codex `--yolo` or equivalent flags are not duplicated. A local Codex interactive launch displayed YOLO mode; no model request was sent, and this release does not claim end-to-end guard verification for every client.

# TermYes v1.6.24

## 简体中文

- 「定时激活5h窗口」与「立即激活一次（发送 hi）」打开的专用 Terminal 窗口，现在会在激活流程结束后自动关闭：成功、失败、超时与取消都会收尾，模型的实际回复仍先在窗口中完整显示。
- 只关闭 TermYes 自己打开的窗口：打开时记录窗口 ID，关闭脚本仅针对这批 ID 并逐窗口检查存在性，用户自己的终端窗口不受影响；无记录时不执行任何脚本，权限拒绝时不会留下可误关的记录。
- 回归新增覆盖：开窗脚本返回并记录窗口 ID、关闭脚本仅含记录 ID 且带存在性保护、无记录不关闭、权限拒绝不留记录、手动与定时激活完成后必被调用、未激活的控制器不关闭任何窗口；20/20 代码回归通过。
- 真实冒烟：新建窗口记录 ID 后由同一关闭脚本关闭，窗口数 3→4→3，用户窗口不受影响；本机安装版已同步更新到本版本。

## English

- Dedicated Terminal windows opened by **Scheduled 5h Windows** and **Activate now (send hi)** now close themselves once the activation finishes: success, failure, timeout, and cancellation all retire the windows after the model replies have been shown in them.
- Only windows opened by TermYes are closed: window IDs are recorded at open time, and the close script targets exactly that batch with a per-window existence check, leaving user windows untouched; nothing runs without a recorded batch, and denied automation never leaves closable records behind.
- Regression now covers: open scripts returning and recording window IDs, close-script content (recorded IDs only, existence-guarded), no script without a recorded batch, denied automation leaving no closable records, manual and timer activations invoking the close, and idle controllers never closing anything; 20/20 code-regression steps pass.
- Live smoke: a new window's recorded ID was closed by the same script, window count 3→4→3 with user windows unaffected; the local install has been updated to this version.

# TermYes v1.6.23

## 简体中文

- 修复 Terminal 已可见时 `unhide()` 的无操作返回值被误判为连接失败，导致 `⌘O` 无法显示/重排的问题；已显示、已隐藏与重复快捷键操作实测通过。
- 重复确认相同的自选首次时间也会重新安排，而非沿用旧日期起点；保留首次触发后每五小时一轮。
- 菜单显示实际 Timer 的下次日期、24 小时时间和本机时区；选择器明确今天已过则明天首次，避免只显示旧的“05:17 起”。
- 保留命令守卫与原生 Ctrl-C；不恢复 AI reviewer 或自动确认输入。

## English

- Treat `unhide()` as a no-op when Terminal is already visible, fixing false connection errors and failed Command-O re-tiling; visible, hidden, and repeated-key cases passed live checks.
- Reconfirming a selected HH:mm rearms its next occurrence instead of retaining an obsolete anchor; the subsequent five-hour interval remains unchanged.
- Show the actual next Timer date, 24-hour time, and local timezone, with explicit next-day behavior for a time already passed.
- Preserve command guards and native Ctrl-C without restoring AI approval or automatic input confirmation.

# TermYes v1.6.22

## 简体中文

- 删除未要求的 Ctrl-C 自动确认、窗口监听、AI reviewer、审核模型设置与独立辅助功能授权入口。原生 Ctrl-C 与业务弹窗保持人工操作。
- 命令安全入口改名为“命令守卫”，仅保留 YOLO／等效免确认、危险命令清单和真实 Agent 验证；不使用 AI 审批普通命令。
- 保留 Codex / Claude 的专用窗口定时 `hi`、立即激活、终端排列、快捷键与更新。
- 新版不再安装 AI 审核模块；兼容旧守卫安装记录，避免删除功能导致现有守卫失效。
- 自动回归 20/20 步、13 类客户端旧安装记录迁移检查及两个兼容 DMG 检查通过。真实 Agent 请求仍取决于客户端认证、服务额度和模型协议，失败项不会打钩。
- 这次删除的是自动确认功能，不是键盘 Ctrl-C。没有新增模型服务，也不会把设备账号或密钥打进安装包。

## English

- Remove Ctrl-C automatic confirmation, window polling, AI reviewer/model settings, and the separate Accessibility authorization entry. Native Ctrl-C and business prompts remain manual.
- Rename the safety menu to Command Guard, retaining only YOLO-equivalent execution, explicit danger rules, and live Agent verification.
- Keep dedicated Codex/Claude scheduled `hi` windows, manual activation, terminal arrangement, shortcuts, and updates.
- Retire the AI review module with migration of existing guard receipts so command protection remains intact.
- All 20 code-regression steps, migration checks across 13 adapters, and both compatibility-image checks passed. Authentication, quota, and model-protocol errors remain visible and unverified.
- This removes automatic confirmation, not native keyboard Ctrl-C. No new model service is added and local account credentials are not packaged.

# TermYes v1.6.21

## 简体中文

- Agent 勾选改为端到端实测依据：真实模型请求、安全 Shell 免确认执行、实际守卫调用都通过才就绪；修复配置、超时、异常退出或过期记录不再冒充成功。新增全面实测、单项实测和可滚动/复制的诊断。
- Codex / Claude 每五小时在专用 Terminal 窗口发送 `hi` 并显示真实回复；新增“立即激活一次（发送 hi）”，与 Timer 共用路径，不碰正在工作的会话，不发送重复后台请求。两者的真实定时窗口链路已验收通过。
- 迁移 OpenCode 守卫到 v2 插件 API；修复 `run --auto` 参数位置和共享 daemon 的实际守卫验证，正常后台服务已实测通过。
- 保留 CodeBuddy / Qoder 的独立追加 Hook，修复 wrapper 检测、路径优先级与权限降级参数冲突；守卫错误和外部修改仍可见、失败关闭。
- 修复排列错误被轮询抹掉、模型配置保存伪成功、停用/修改调度后的旧结果、Ctrl-C 窗口复核和更新安装器回滚问题。
- 本地自动回归 23/23 步通过，双架构应用、两个兼容 DMG 和临时更新路径验证通过。适配器协议测试不等于所有真实客户端已认证。

### 使用说明与已知边界

- 实测和 `hi` 激活会产生真实模型请求，可能消耗现有服务额度。
- 未配置、未登录、额度不足或实测失败的 Agent 不显示就绪；本轮设备上 Qoder、zcode、agy 仍未通过，发布不代表这三项问题已解决。设备上的账号或模型配置不会打进安装包。
- 本地 ad-hoc 签名变更后，Ctrl-C 自动确认可能需要在系统设置中重新授予 TermYes 辅助功能权限。
- 守卫检查 Shell 文本，不是沙箱，也不保护未加载 Hook 或非 Shell 工具。

## English

- Check Agent readiness only after a real model request, automatic safe Shell execution, and actual guard invocation pass. Installed files, configuration repairs, crashes, timeouts, and stale records no longer count as success; add full/individual live checks and copyable diagnostics.
- Send `hi` for Codex/Claude in dedicated Terminal windows at each five-hour boundary, showing real replies. Activate Now shares the Timer path, avoids active user sessions, and removes duplicate background requests; both real timer paths passed local acceptance.
- Migrate the OpenCode guard to the v2 plugin API, fix `run --auto`, and verify guard invocation in the normal shared daemon.
- Preserve additive third-party CodeBuddy/Qoder hooks, harden wrappers/PATH and conflicting permission flags, and retain visible fail-closed errors.
- Fix hidden tiling errors, false-positive model saves, obsolete schedule results, Ctrl-C window revalidation, and updater rollback failures.
- All 23 local regression steps passed, including universal builds, both compatibility images, and temporary update tests. Mock adapter checks are not blanket real-client certification.

### Notes and limitations

- Live checks and activation make real model requests and may consume service credits.
- Unconfigured, unauthenticated, quota-exhausted, or failing clients remain unverified; Qoder, zcode, and agy did not pass on the acceptance device. Local credentials/model routes are not packaged.
- Changed ad-hoc signatures may require reauthorizing Accessibility for Ctrl-C confirmation. Shell guards are not a sandbox and do not protect unloaded hooks or non-Shell tools.

# TermYes v1.6.20

## 简体中文

- 恢复全局“显示并排列”快捷键默认值为 `⌘O`；已保存的自定义快捷键保持不变。

## English

- Restore `⌘O` as the default global show-and-arrange shortcut; keep saved custom shortcuts unchanged.

# TermYes v1.6.19

## 简体中文

- 更新检查改用公开 GitHub Release 跳转，避免匿名 API 配额耗尽导致 HTTP 403；严格校验正式版本和下载地址，保留 SHA-256、应用身份与签名校验。
- 精简菜单：自动排列集中显示终端与快捷键；自动审批集中展示 Agent 状态、修复和危险命令清单；定时激活5h窗口单独设置。
- 移除发送“继续”入口及其旧逻辑；默认全局快捷键改为 `⌘P`。

## English

- Check public GitHub Release redirects instead of the rate-limited anonymous API; validate stable tags and download locations while retaining checksum, app identity, and signature checks.
- Simplify menus for window arrangement, Agent auto-approval and guard policy, and scheduled five-hour activation.
- Remove the manual Continue command and legacy logic; set the default global shortcut to `⌘P`.

# TermYes v1.6.18

## 简体中文

- 一级菜单「自动化」更名为「定时激活5h窗口」，内部只显示起始时间设置与最近激活状态；保留手动「发送“继续”」，不恢复自动发送。

## English

- Rename the Automation menu to Scheduled 5h Windows, with start-time settings and latest activation status; manual Continue remains available without a scheduled send.

# TermYes v1.6.17（待发布）

## 简体中文

- 移除自动发送“继续”的定时器、间隔与范围设置；旧版偏好不会再触发终端输入。
- 保留手动「发送“继续”」（仅匹配 Codex / Claude 会话并跳过待确认提示）与独立的「定时激活5h」。AI 自动审核仍只处理 Ctrl-C 确认。

## English

- Remove scheduled auto-continue and its interval/scope settings; saved settings no longer trigger terminal input.
- Keep manual Continue for matching Codex/Claude sessions and independent scheduled 5h activation. AI Auto Review still covers Ctrl-C prompts only.

# TermYes v1.6.16（待发布）

## 简体中文

- 「Agent自动审批」简化为「自动审批」；单独修复 Agent 后弹出明确的成功或失败结果。
- Claude Code 新增的第三方 Hook 不再阻止安全重基；TermYes 自身守卫被改动时仍拒绝覆盖。
- 定时激活 5h 可选择 Claude、Codex 或两者；自动“继续”的间隔与范围移入紧凑设置窗口。

## English

- Rename Agent Auto Approval to Auto Approval and show a repair result for individual agents.
- Preserve independently added Claude Code hooks while rejecting edits to the managed guard.
- Choose Claude, Codex, or both for scheduled five-hour activation; move auto-continue options into a compact settings panel.

# TermYes v1.6.15（待发布）

## 简体中文

- 将菜单「Ctrl-C 审核」更名为「AI自动审核」，「每 5h 请求」更名为「定时激活5h」；菜单内继续标明 AI 审核范围是 Ctrl-C 窗口确认，不改变实际逻辑。

## English

- Rename the Ctrl-C Review menu to AI Auto Review and the five-hour request setting to Scheduled 5h activation; neither changes behavior.

# TermYes v1.6.14（待发布）

## 简体中文

- 修复 agy 已使用 TermYes 免确认 wrapper 时，点击「修复」被自身符号链接误拦截的问题；独立添加的 `orca-status` 配置会保留，守卫本身被改动仍拒绝覆盖。卸载守卫时同样保留独立配置。
- 未修复原因与目标 Agent 直接显示在菜单中，完整诊断仍可复制；菜单栏图标固定为四宫格，不再因窗口或守卫状态变形。
- 「Ctrl-C 辅助功能权限」只在开启 Ctrl-C 自动确认但尚未授权时显示；此权限与 Agent 免确认无关。

## English

- Fix agy repair rejecting TermYes's own YOLO wrapper symlink. Preserve independent `orca-status` additions, including on uninstall, while refusing edits to the managed guard.
- Show targeted repair failures in the menu and keep the menu-bar icon stable. Only show the Ctrl-C Accessibility shortcut when that separate feature is enabled and permission is missing.

# TermYes v1.6.13（待发布）

## 简体中文

- 主菜单「Agent」更名为「Agent自动审批」；各 Agent 在同一层显示免确认开关状态（勾/叉），未就绪时点击该项可单独修复；守卫未就绪但免确认已开启时保持勾号并提示待修复。
- 审核模型、自动化选项和快捷键选项统一放在各自的二级菜单内，移除所有三级及更深层菜单。

## English

- Rename the Agent menu to Agent Auto Approval and display check/cross icons for each detected client's permission state; clicking an unready client repairs it.
- Flatten model review, automation, and shortcut choices into their second-level menus; no third-level menus remain.

# TermYes v1.6.12（待发布）

## 简体中文

- 自动化菜单新增独立于自动“继续”的每 5 小时定时请求。按用户指定时间启动缺失的 Claude/Codex Terminal 窗口，并分别发送一句简短问候以触发模型请求，不向可能退回 Shell 的标签页键入文字。守卫未就绪、命令失败或模型无回复时显示失败并可复制详情。

## English

- Add a five-hour scheduled model request independent of Auto Continue. Open missing Claude/Codex Terminal windows and make a short non-interactive request for each agent, reporting guard, CLI, and empty-response failures without typing into a shell.

# TermYes v1.6.11（待发布）

## 简体中文

- 菜单栏仅保留状态图标，不再常驻显示「配置 8/8」；主菜单及 Agent 子菜单缩短文案、收起完整错误信息，诊断信息仍可复制。

## English

- Show only the status icon in the menu bar. Shorten main and Agent menu labels while keeping full error details available through copy actions.

# TermYes v1.6.10（待发布）

## 简体中文

- 菜单栏「一键检查并修复 Agent」可展开查看每个已检测 Agent 的 YOLO/守卫状态；可只修复一个未就绪 Agent，或一次只修复所有未就绪项，不重复安装已就绪项。
- 显式修复时若免确认启动 wrapper 被原有独立可执行文件占用，先迁移保留原文件再安装 wrapper；修复失败会恢复原命令，外部修改的 Hook 文件仍不会被覆盖。菜单展示具体失败原因。

## English

- Expand the menu-bar Agent action to inspect readiness and repair either one client or only those not ready.
- Explicit repairs can preserve an existing standalone client executable under the local vendor directory before installing the YOLO wrapper; a failed repair restores the original command and exposes the error.

# TermYes v1.6.9（待发布）

## 简体中文

- GitHub `main` 的 `AgentGuard/danger-policy.json` 独立维护危险命令清单；递增 `version` 后，客户端启动时及每两小时检查并在校验通过后原子更新，Hook 下一次调用生效。失败保留上版规则并在菜单显示。
- GitHub 正式版应用检查周期缩短为两小时；仅发布更高版本的 Release 时自动下载、验证并更新。旧版应用需先升级才支持规则热更新。

## English

- Independently versioned GitHub danger list, checked at launch and every two hours while the app runs. Valid higher revisions activate atomically for subsequent hooks; errors preserve the last valid policy and appear in the menu.
- Published application releases are checked every two hours; older clients must upgrade to support data-only rule updates.

# TermYes v1.6.8

## 简体中文

- Codex Shell Hook 只按 `AgentGuard/rules.py` 危险清单与 `AgentGuard/core.py` 的 `rm -rf` 目标分级拒绝；未命中规则的有效命令直接放行，不再由 AI 二次否决。
- 模型缺失、离线或给出保守判断不会再阻拦清单外命令。无效 Hook 输入和无法可靠解析的命令仍拒绝；窗口级 Ctrl-C 可选模型审核与 Shell 放行完全分离。
- 已保存的旧版 AI 拒绝记录与学习记忆不参与 Shell 放行决策。

## English

- Codex Shell hooks deny only commands matching the shared danger list or high-impact `rm -rf` target rules. Valid unmatched commands are permitted without an AI veto, including when the reviewer is unavailable.
- Invalid hook input and unclassifiable shell syntax still deny. Optional AI review applies only to the separate Ctrl-C terminal-input workflow; old reviewer history and learning memory do not control Shell commands.

# TermYes v1.6.7

## 简体中文

- 未配置独立 AI 审批模型时，Codex Shell 守卫自动使用 Codex 用户级配置的默认模型复核未被确定性规则拦截的命令；模型故障或无效响应拒绝执行，不依赖 YOLO 下可能缺失的 `PermissionRequest`。单次启动参数与项目级模型覆盖不在自动跟随范围内。
- 自动模式不使用已学习命令的放行缓存；菜单显示“跟随 Codex”，已手动配置并主动关闭的模型仍保持关闭。
- 当前仅覆盖 Codex Shell Hook；其他客户端、独立文件编辑及 MCP 不在本次 AI 审批范围内。

## English

- Codex shell hooks now review non-blocked commands with the user-configured default Codex model. Missing or invalid model responses deny rather than silently allowing commands, even without `PermissionRequest` under YOLO. CLI and project-level model overrides are not tracked.
- Automatic review bypasses learned allow caches; explicitly disabled custom reviewers remain disabled. The menu displays the active mode.

# TermYes v1.6.6

## 简体中文

- 增加常驻检查：启动后每 5 分钟检查已检测到的 Agent，修复 YOLO/等效权限模式并安装或更新危险命令守卫。
- 启动器会在启动 Agent 前确认守卫文件与权限配置就绪；检查失败则拒绝启动，不再只提示后继续运行。
- 菜单分别显示 YOLO 状态与守卫文件状态；配置被外部修改时拒绝覆盖并报告错误。守卫文件就绪不代表客户端实际加载或信任 Hook，仍须逐客户端验证。
- 菜单栏图标旁显示就绪数；展开后直接显示 YOLO/守卫汇总和“一键检查并修复 Agent”，异常时使用警示图标。
- 危险与警告级 Shell 指令继续硬拒绝，普通指令交回客户端；守卫不覆盖独立文件编辑、MCP 等操作。

本地构建产物：`TermYes-v1.6.6-macOS.dmg` 与旧版更新兼容包 `Termosaic-v1.6.6-macOS.dmg`。未自动发布到 GitHub。

## English

- Monitor detected agents at launch and every five minutes, maintaining YOLO-equivalent modes and installing or updating shell-command guards.
- Agent launchers fail closed when guard files or permissions cannot be prepared; changed files are reported, not overwritten.
- The menu distinguishes YOLO readiness from installed guard files. Client-side hook loading and trust remain unverified; file edits and MCP calls are outside the shell guard.
- The menu bar shows a ready count, a prominent one-click repair action, and a warning icon when a check fails.

# TermYes v1.6.5

## 简体中文

本版新增 Agent 权限模式的自动检测、修复和启动前加载。

### 本次更新

- TermYes 启动时自动检测本机已安装的 Agent，并在菜单中显示权限模式与修复状态。
- Codex、Claude Code、CodeBuddy、Qoder、zcode 会直接修复为 YOLO 或等效免确认配置；pi 默认无需审批。
- Gemini、Cursor、agy、OpenCode、Factory droid、Crush、Copilot 使用 `~/.local/bin` 下的幂等启动 wrapper 强制附加免确认参数。
- 新开的 zsh 终端加载 `termyes-agent-yolo-shell`；每次启动已安装 Agent 前先调用 `enable-yolo <client>`，无需为加载 YOLO 重启客户端。
- 启动前修复失败会明确提示；TermYes `danger-guard` 仍是独立的失败关闭安全层，危险命令即使在 YOLO/`bypassPermissions` 下也硬拒绝。
- 安装守卫前先协调权限模式，恢复守卫时不会把 YOLO 配置一起回退。
- 菜单新增“自动检测并修复 YOLO”，并展示每个客户端的检测结果、权限模式和守卫安装状态。

### 下载与升级

- **新安装：** `TermYes-v1.6.5-macOS.dmg`。
- **旧版自动更新：** `Termosaic-v1.6.5-macOS.dmg`，为兼容包，不是另一个产品版本。
- 两个包均为 macOS 13+ 的 Apple Silicon / Intel 通用架构，附各自的 `.sha256` 文件。

### 重要限制

本次修改的是 Agent 权限模式和启动参数，不等于已完成十三类客户端 Hook 的真实端到端验证。Hook 未加载、未信任、被宿主超时或客户端自身绕过仍可能使守卫失效；守卫不是沙箱，也不覆盖全部危险语义、独立文件编辑或 MCP 工具。

窗口管理无需 Python；可选守卫需要可用的 `/usr/bin/python3`。社区构建为 ad-hoc 签名，尚未 Apple 公证。

## English

This release adds automatic detection, repair, and pre-launch loading of Agent YOLO-equivalent permission modes.

### What's new

- TermYes scans installed agents at startup and shows each client's permission mode and repair state in the menu.
- Codex, Claude Code, CodeBuddy, Qoder, and zcode are repaired directly to YOLO or equivalent no-confirmation settings; pi requires no approval configuration.
- Gemini, Cursor, agy, OpenCode, Factory droid, Crush, and Copilot use idempotent launchers under `~/.local/bin` that add their no-confirmation flags.
- New zsh terminals load `termyes-agent-yolo-shell`. Each installed agent runs `enable-yolo <client>` before its real command, so YOLO can load without restarting the client.
- Repair failures are reported explicitly. The TermYes `danger-guard` remains an independent fail-closed safety layer and hard-denies dangerous commands even under YOLO or `bypassPermissions`.
- Guard installation reconciles permissions first, and restoring a guard no longer rolls back YOLO configuration.
- Adds a **Detect and repair YOLO** menu action with per-client detection, permission, and guard-install status.

### Downloads and migration

- **New installs:** `TermYes-v1.6.5-macOS.dmg`.
- **Older automatic updaters:** `Termosaic-v1.6.5-macOS.dmg`, a compatibility image of the same application.
- Both support macOS 13+ on Apple Silicon and Intel, with matching `.sha256` files.

### Important limitations

This change covers permission modes and launch parameters, not real-client end-to-end certification of all thirteen hook adapters. Missing or untrusted hooks, host timeouts, or client-specific bypasses can still prevent interception. The guard is not a sandbox and does not cover every dangerous operation, independent file editing, or MCP calls.

Window management does not require Python; optional guards require a working `/usr/bin/python3`. Community builds are ad-hoc signed and not Apple-notarized.

# TermYes v1.6.4

## 简体中文

本版将产品和 GitHub 仓库统一更名为 TermYes。

### 本次更新

- 增加可选的 Codex `PermissionRequest` 独立 AI reviewer。危险命令仍由确定性规则先行拒绝；仅高置信度、可验证且局限于批准工作区的命令可自动放行。
- 在菜单栏的 Agent 命令守卫中新增“AI 审批模型”，可添加、选择和删除多个模型配置。
- AI reviewer 默认放行构建、测试、脚本、本地 Git 操作和软件包安装；明确危险仍拒绝。
- 允许在 `/tmp` 和 `/private/tmp` 内写入及清理构建暂存，不会仅因路径在工作区外而拒绝。
- 增加精确命令学习：只记忆“完整命令 + 工作目录”哈希，重复的同一命令可跳过模型，明文命令不落盘。
- 精确命令累计 3 次后，可提升为受限安全模式，例如 `git status`、`swift test` 或 `npm run lint`。
- 含管道、重定向、变量和内联解释器的命令不会生成模式；危险规则始终先执行并覆盖学习结果。
- 新增“同步记忆到 iCloud”开关，本机记忆与 iCloud Drive 文件自动合并。
- 命令记忆改为跨电脑哈希，不再绑定本机绝对工作目录；每次放行仍按当前电脑的路径执行危险规则。
- reviewer 请求超时或网络中断时会自动重试一次；只有重试仍失败才拒绝。
- 每次允许、拒绝、规则拦截和超时都会写入本地 `0600` 历史文件，记录命令、目录、原因和时间。
- 同一条命令再次出现时，最近的拒绝原因会随审批请求交给 reviewer 复审；确认安全后再学习放行。
- 原始命令历史只存本机；iCloud 只同步命令哈希和受限模式，不上传命令明文。
- 新增窗口级 Ctrl-C 审批：获得辅助功能权限后，只自动确认输入严格为 `\u{3}` 的终端输入弹窗。
- 回车、普通文本、未知控制序列、密码和权限弹窗不会自动处理；发送前会再次核对窗口内容。
- 一级菜单仅保留画布操作、AI 审批、自动化、设置和退出。
- 自动继续与 Agent 命令守卫并入“自动化”；快捷键与更新并入“设置”。
- 菜单打开时暂停窗口审批状态发布，且只在状态真正变化时刷新，避免 SwiftUI 重建并关闭菜单。
- 窗口标题每 0.25 秒检查一次，只有出现 `Action Required` 才读取正文；正文最多每 0.5 秒扫描一次。
- GitHub 仓库更名为 `zzusec/TermYes`，应用内更新检查改用新仓库地址。
- 将 AI 审批提升为顶层菜单，直接显示当前模型；审批模型、启用状态和自动学习都集中在同一子菜单。
- AI 审批菜单显示已学习的精确命令数量，并提供自动学习开关。
- reviewer 超时、接口错误、无效响应、中低置信度、越界路径和无法核实的脚本均拒绝，不会退回无提示放行。
- AI reviewer 不处理密码、终端输入、Computer Use、MCP 或其他应用级弹窗。
- 增加本地时间 22:00–08:00 夜间静音配置；静音只跳过提示音，不改变命令拦截、AI 决策或审计日志。
- 保留奇数窗口左列多一个的两列布局，以及旧版更新兼容包。

### 下载与升级

- **新安装：** `TermYes-v1.6.4-macOS.dmg`。
- **旧版自动更新：** `Termosaic-v1.6.4-macOS.dmg`，为兼容包，不是另一个产品版本。
- 两个包均为 macOS 13+ 的 Apple Silicon / Intel 通用架构，附各自的 `.sha256` 文件。
- 保留原 Bundle ID 与配置路径；旧版自动升级后应用目录可能仍叫 `Termosaic.app`，但显示名称为 TermYes。
- GitHub 仓库更名为 `zzusec/TermYes`，旧地址会自动重定向。请勿同时运行新旧应用副本。

### 重要限制

**本版本不自动开启任何客户端的 YOLO，也不自动批准原生权限请求。** 十三类适配器尚未完成真实客户端端到端验证，已有权限配置保持不变。Hook 加载/信任与宿主超时行为仍可能影响拦截；守卫不是沙箱，不覆盖全部危险语义、独立文件编辑或 MCP 工具。

窗口管理无需 Python；可选守卫需要可用的 `/usr/bin/python3`。社区构建为 ad-hoc 签名，尚未 Apple 公证。

## English

This release unifies the product and GitHub repository under the TermYes name.

### What's new

- Adds an optional independent AI reviewer for Codex `PermissionRequest` events. Deterministic rules still block dangerous commands first; only high-confidence, verifiable actions within approved workspace roots can be auto-approved.
- Adds an **AI approval models** menu with add, select, and delete controls.
- Defaults builds, tests, scripts, local Git operations, and package installation to allow; explicit high-impact dangers still deny.
- Allows build staging and cleanup under `/tmp` and `/private/tmp`.
- Adds exact-context learning: the reviewer remembers a command/working-directory hash after a high-confidence allow, while deterministic danger rules always run first.
- Promotes an exact command to a narrow learned pattern after three uses, such as `git status`, `swift test`, or `npm run lint`.
- Shell composition, redirection, variables, and inline interpreters never produce learned patterns; danger rules always override learning.
- Adds a **Sync memory to iCloud** toggle that merges local and iCloud Drive memory.
- Makes command memory portable across Macs while still evaluating each approval against the current local paths and danger rules.
- Retries reviewer timeouts and network failures once before denying.
- Stores every allow, deny, rule block, and timeout in a local `0600` history with command, directory, reason, and time.
- Feeds recent denial reasons back into the reviewer when the same command appears again; only a safe re-review can learn and allow it.
- Keeps raw command history local; iCloud sync stores only command hashes and bounded patterns.
- Adds window-level Ctrl-C approval: with Accessibility permission, only terminal-input prompts whose requested input is exactly `\u{3}` can be confirmed automatically.
- Enter, ordinary text, unknown control sequences, password prompts, and permission prompts remain manual; window contents are rechecked before sending Return.
- Keeps the top level focused on canvas actions, AI approval, Automation, Settings, and Quit.
- Moves auto-continue and Agent guard controls under Automation; moves shortcuts and updates under Settings.
- Pauses window-approval status publishing while a menu is open and publishes only real changes, preventing SwiftUI from rebuilding and closing the menu.
- Checks Terminal window titles every 0.25 seconds and reads full contents only for `Action Required`, with full scans capped at once per 0.5 seconds.
- Renames the GitHub repository to `zzusec/TermYes` and switches in-app update checks to the new repository.
- Promotes AI approval to a top-level menu showing the active model, enable state, model selection, and learning controls.
- Shows the learned exact-command count and allows learning to be disabled without removing existing memory.
- Reviewer timeouts, API errors, invalid responses, medium/low confidence, out-of-scope paths, and unverifiable scripts are denied without falling back to silent approval.
- The reviewer does not handle passwords, terminal input, Computer Use, MCP, or other app-level prompts.
- Adds a configurable 22:00–08:00 local quiet period that suppresses audible alerts without weakening blocking, AI decisions, or audit logging.
- Retains the two-column odd-window layout and the legacy-updater compatibility image.

### Downloads and migration

- **New installs:** `TermYes-v1.6.4-macOS.dmg`.
- **Older automatic updaters:** `Termosaic-v1.6.4-macOS.dmg`, a compatibility image of the same application.
- Both support macOS 13+ on Apple Silicon and Intel, with matching `.sha256` files.
- Existing bundle identity and configuration paths remain stable. Automatic upgrades may keep the installed folder named `Termosaic.app` while displaying TermYes.
- The repository is now `zzusec/TermYes`; old URLs redirect automatically. Do not run old and new copies simultaneously.

### Important limitations

**This release does not enable client YOLO modes or auto-approve native permission requests.** All thirteen adapters await real-client end-to-end validation; existing permission settings are unchanged. Hook loading/trust and host timeout behavior can still prevent interception. The guard is not a sandbox and does not cover every dangerous operation, independent file-editing tools, or MCP calls.

Window management does not require Python; optional guards require a working `/usr/bin/python3`. Community builds are ad-hoc signed and not Apple-notarized.

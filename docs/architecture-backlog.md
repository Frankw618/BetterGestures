# BetterGestures 后续开发计划、模块职责与回归要求


build 49 提出的[四项解耦任务](#已实施的四项任务)已完成。build 55 修复了 build 54 的事件线程启动崩溃。build 56 补齐了[签名启动和键盘事件失败测试](#构建与启动验收)。

## 后续开发计划

2026-12-11 制定，以下事项尚未排期。先观察日常版，再决定是否改代码。优先保证识别精度、按键收件窗口、拖移连续性与现有手感。

### P1 响应速度与稳定性

| 调查项 | 下一步 | 判断依据 |
|---|---|---|
| 偶发长延迟 | 按已聚焦、需要激活、工具栏和 AX 缺值分组，分别记录捕获、排队、派发及归还。复现时查看原窗口采样、激活与最终复核的时间点。 | build 53 旧日志中两次已派发 ⌘W 分别耗时 189 和 284.59 ms。邻近有 AX 超时记录，具体成因尚未确认。 |
| 单指固定、左侧轻点返回 | 记录期望操作、应用、指针落点、当时前台及窗口变化。对照识别、选窗、焦点与实际收件，区分未识别、正常拒发和误拒。 | 旧日志出现连续 `targetUnavailable`。需证明目标稳定、允许操作且本应收到按键，才能判定为误拒。 |
| AX 查询成本 | 分别统计系统焦点、`AXWindows` 和 WindowServer 清单查询，优先检查同一阶段内的重复读取。 | 无编号窗口仍需在 AX 枚举后重新验证。参考查询次数对照。 |
| 主线程等待 | 测量慢查询期间的主线程等待、在途查询峰值和取消后下个动作的延迟。 | 用短查询压力测试复核积压和后续正常查询的成功率，另测真实应用收键。 |
| 长时间运行 | 区分空闲、频繁手势、设置窗口打开及关闭、睡眠唤醒。对同一进程分时采样 CPU、物理内存、事件端口和设备状态，记录中途退出或重启。 | 与相同负载比较。单点 RSS、一次设置窗口峰值或离线回放均不足以判断长期内存增长。 |

旧对照测量的是 build 53 和 54。build 56 通过了五项窗口绑定测试，尚未重跑同等规模的收键计时对照。

日常日志可用于筛查耗时较长的动作。需要复现时再短暂开启调试日志，它会记录触点数据。阶段记录是从识别开始的相对时间，可能重叠。正常日志中的派发成功不证明目标已执行动作。分析完成后恢复原来的日志设置。

### P2 有证据再拆分的模块

- [CloseWindowEnvironment](../Sources/BetterGestures/CloseWindowEnvironment.swift) 优先隔离原窗口采样、对话框识别、原生标签判断和焦点写入。用整窗关闭、仅关标签、保存提示、切走再切回及连续关闭验证。
- [InputFilter](../Sources/BetterGestures/InputFilter.swift) 分开物理按压归属、提前释放与重新拖移。验证中断、迟到回执、重复释放和新按压接管，确保按下与释放正确配对。
- [TouchPipeline](../Sources/BetterGestures/TouchPipeline.swift) 在设备和识别逻辑需要独立修改时再拆分。保留动作顺序、设备代次与拖移锁边界。
- [PointerWindow](../Sources/BetterGestures/PointerWindow.swift) 按命中、工具栏归属、几何匹配和激活职责评估拆分。用无编号窗口、同框兄弟窗口、遮挡和撤销验证身份。

### P3 工程质量

- 补充实机睡眠唤醒、蓝牙触控板断开重连、多设备交替及重连时已有按压的回归记录。验证不会启动重复监听器或误处理旧事件。
- 对没有调用方的实现和旧兼容分支，先核对调用方、历史配置及反例，再逐项清理。保留对旧配置的读取和未知字段保护。
- 维护可重复的性能对照，保存输入摘要、样本数、两种顺序、异常轮次及实测范围。每次安装后，按下文的文档同步清单更新版本记录。

### 五阶段路线

1. **日常观察**。建议按原习惯使用 build 56 约 3–7 天，出现明显问题可立即调查。记录失效场景和使用感受，无需持续开启调试。
2. **定位问题**。整理延迟分布、拒绝原因与资源样本。列出能复现的问题、符合预期的拒绝和仍缺证据的案例。
3. **按数据优化**。以冻结的 build 56 为新对照，每次只验证一项改动。普通窗口、面板和 AX 缺值分别比较实际收键与派发的中位数、P95 和最大值。
4. **按需解耦**。优先处理确实妨碍维护的关窗和输入逻辑。结构改动与提速实验分别评估，保留单进程、逐行选窗及现有手势阈值和触感。

目前[窗口对照工具](../Support/FocusAcceptance/README.md)的同代归档参数为 `53`。与 build 56 比较前，先增加并测试其冻结输入支持，核对候选摘要，不能将旧基线的数据记作 build 56。沿用 ABBA 与 BAAB，对派发耗时和两项收键指标分别检查，中位数或 P95 增幅超过 `max(2 ms, 基线值的 20%)` 时用相同输入独立复测。纯提速改动需在两种顺序下都显示稳定收益。

## 文档与验收记录同步

- 更新 [README 当前版本](../README.md#current-personal-build)与本页的日常版本、源码提交和安装记录。以实际运行的完整 App 及安装回读为准。保留原来各版本的验收结论和回滚约定。
- 分开记录构建、验证与安装。以 build 56 为例，验收时日常版仍为 55，正式安装后才变为 56。两份记录的时间点不同。
- 修改行为、工具或命令时，同步检查[手势和配置](../README.md#gestures)、[窗口路由](../Support/FocusAcceptance/README.md)、[关闭与归还](../Support/RestoreCloseAcceptance/README.md)、[设置](../Support/GestureSettingsAcceptance/README.md)和 [Finder Quick Look](../Support/QuickLookAcceptance/README.md)。核对命令、基线、实际覆盖范围、权限、输出文件及清理步骤。
- `build.noindex/` 下的记录保存在本机。四份工具指南随 `Support/` 进入构建摘要，修改文档也会改变这些文件的哈希。复核旧版使用原配套快照，后续构建生成新的验证清单。

## 已实施的四项任务

### 1. 分离键盘事件发送

[KeyboardEventSender](../Sources/BetterGestures/KeyboardEventSender.swift) 由普通派发与关窗流程共用。创建完整的键盘事件后再检查收件条件，主键按下必须配对释放。只释放程序拥有且用户没有接管的修饰键。[CommandClickSender](../Sources/BetterGestures/CommandClickSender.swift) 单独生成带标记的鼠标事件对。

### 2. 让发送和取消共用协调器

[ShortcutSender](../Sources/BetterGestures/ShortcutSender.swift) 将捕获和取消成组交给 [GestureActionDispatcher](../Sources/BetterGestures/GestureActionDispatcher.swift)。[ShortcutRouter](../Sources/BetterGestures/ShortcutRouter.swift) 通过同一个协调器执行普通动作、查询刚归还的窗口、连续关窗和处理失效。保留识别顺序和每个动作独立的截止时间。异步恢复可以早于发送函数返回，每个手势只能发布一次最终结果。

[派发回归](../Tests/BetterGesturesTests/RouteReplayTests.swift) 覆盖点击前目标变化、撤权、取消、两个独立实例和识别到归还的事件顺序。[排队取消测试](../Tests/BetterGesturesTests/WindowRoutingCancellationTests.swift) 覆盖阻塞及早到回调。

### 3. 复用配置编辑

[GestureConfigEditor](../Sources/BetterGestures/GestureConfigEditor.swift) 统一加载、编辑、冲突和错误处理。[ConfigStore](../Sources/BetterGestures/ConfigStore.swift) 负责磁盘协调、合并及备份。设置窗口保留逐行开关，冲突导入项可见并暂停。[隔离设置验收](../Support/GestureSettingsAcceptance/README.md) 独立重读临时配置，覆盖重新录入、取消和双向冲突。

### 4. 收拢设备监听生命周期

[AppState](../Sources/BetterGestures/AppState.swift) 决定是否监听。[TrackpadMonitoring](../Sources/BetterGestures/TrackpadMonitoring.swift) 管理扫描、重试和 HID 映射。旧预约只能在所属监听周期生效。停用时等待在途回调结束，再更新设备代次。单独重试失败设备时保留正常设备的手势。[InputFilter](../Sources/BetterGestures/InputFilter.swift) 在事件线程上处理端口中断和恢复，旧回调不能撤销新按压。

## 后续维护边界

- [WindowLookup](../Sources/BetterGestures/WindowLookup.swift) 管理 AX 查询和剩余时间预算。[CloseWindowEvidence](../Sources/BetterGestures/CloseWindowEvidence.swift) 提供窗口状态与原生标签的判断依据。保留 AX 枚举后的独立窗口记录复查。每个新手势重新验证目标身份，连续关窗只保留待核验的原窗口和标签关联。
- [CloseFocusContinuity](../Sources/BetterGestures/CloseFocusContinuity.swift) 区分本次动作的截止时间与后续连续操作的有效期。失效后停止后续读取及写入，仍须撤销观察器。
- 单进程内使用独立的 `LiveSnapshot` 和 `TrackpadDevice` 值类型供 UI 读取。
- [TouchPipeline](../Sources/BetterGestures/TouchPipeline.swift) 在同一把锁内处理手势识别、模式切换和动作排队。捕获目标窗口、发送快捷键或 ⌘ + Click、通知观察者都在锁外执行。怀疑漏收按钮事件时，在锁内读取 HID 按钮状态。
- 首次原生拖拽需要提前释放时，`InputFilter` 在锁外创建 `mouseUp` 事件。`commitDragRelease` 在锁内完成最后校验并发送带标记的 `mouseUp`，避免触点或设置在两步之间改变。事件过滤器收到并确认匹配的释放事件后，才允许续拖。参见[释放前校验测试](../Tests/BetterGesturesTests/NativeReleasePreparationTests.swift)。
- 调试模式下的手势日志包含阶段相对时间。多个队列可同时读取窗口，禁止把重叠阶段直接相加作为总时延。

## 构建与启动验收

- [键盘发送回归](../Tests/BetterGesturesTests/RouteReplayTests.swift) 在程序按下、借用部分和借用全部修饰键三种情况下，逐个模拟事件创建失败。任一步失败都不能发送按键或修饰键。
- [完整启动验收](../Support/StartupAcceptance.swift) 由 `make verify` 调用。通过 LaunchServices 启动签名候选，核对候选路径、设备、配置加载和实际事件端口，跨过状态轮询后正常退出。日常实例正在使用时，只有显式设置 `VERIFY_RESTART_DAILY=1` 才允许临时退出并恢复该实例。
- [启动状态与清理测试](../Tests/Packaging/StartupAcceptanceTests.swift) 可离线运行。`make verify-build` 不启动应用，只产生 `BUILD-PASS`。新候选的完整验收记录还需包含 `startup.json` 与 `PASS`。

## 修改窗口路径后必须保留的行为

使用[窗口路由验收](../Support/FocusAcceptance/README.md)和[关闭恢复验收](../Support/RestoreCloseAcceptance/README.md)中的隔离窗口与临时配置。每次调整收件窗口或焦点归还时，重新验证以下行为。

| 场景 | 预期结果 |
| --- | --- |
| 同一 App 双窗、跨 App 双窗 | 每行开关关闭时前台收件，开启时指针下的目标窗口收件 |
| 未勾选的 ⌘W、⇧⌘W、⌘T、⌘ + Click | 均不启动返回原窗口的流程 |
| 勾选的精确 ⌘W | 仅确认整扇目标窗口已关闭且用户未接管时，才允许返回原窗口 |
| 只关标签、应用忽略按键、出现保存提示或无法确认结果 | 不抢回焦点，不补发按键 |
| 连续关闭标签，随后关闭整窗 | 连续性仍成立时可沿用最初的原窗口。用户切走再切回后重新计算，之后手动关窗不得触发旧恢复 |

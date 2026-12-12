# BetterGestures 模块解耦与回归要求

2026-12-11 · 日常安装为 build 55。build 49 提出的四项任务已实施。build 55 修复了 build 54 的事件线程启动崩溃，正式回滚槽固定为 build 36。后续开发前按 [AGENTS.md](../AGENTS.md) 复核上游。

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

- [WindowLookup](../Sources/BetterGestures/WindowLookup.swift) 管理 AX 查询和剩余时间预算。[CloseWindowEvidence](../Sources/BetterGestures/CloseWindowEvidence.swift) 提供窗口状态与原生标签的判断依据。保留 AX 枚举后的独立窗口记录复查，禁止跨动作复用窗口身份。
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

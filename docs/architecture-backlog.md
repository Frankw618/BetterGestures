# BetterGestures 后续开发计划、模块职责与回归要求


build 49 提出的[四项解耦任务](#已实施的四项任务)已完成。build 55 修复了 build 54 的事件线程启动崩溃。build 56 补齐了[签名启动和键盘事件失败测试](#构建与启动验收)。

## Build 56 工程复核

2026-12-11 安装后单独完成。修改范围为验收工具、测试、文档和测试命令。日常程序仍使用 `df566b4` 的生产源码，原始签名验收记录保持不变。本轮验证索引和详细测量保存在本机。

- **基准与窗口**。核对 build 53 的 136 项、build 56 的 149 项冻结输入。Focus 的两侧各有 13 和 19 个路由相关输入，使用相同受限事件接口。每版 17 个场景各跑 3 次，另外跑 5 组 ABBA 和 BAAB，共 1,422 次。每组、每顺序、每版、每条路径有 20 个预热后样本。另用 build 56 对相同生产源码做了 234 次工具自检，两侧的 19 个输入摘要一致，结果单列。10 份跨版本计时报告中有 5 份触发复测，涉及普通窗口、Panel 和 AX 缺值的不同统计项。最后一组独立确认两种顺序均通过。按顺序分别汇总也均在门槛内。保留全部异常轮次，无法据此确认实际收键稳定提速。
- **实际收键**。下表时间从捕获目标到测试窗口收到主键，各含 200 个预热后样本，两种顺序合列。数据不含识别及应用自身的视觉响应。完整结果分列派发、主键到达和元数据读取结束三项。

| 场景 | 53 中位 / P95 / 最大值（ms） | 56 中位 / P95 / 最大值（ms） |
|---|---:|---:|
| 普通窗口 | 11.50 / 18.72 / 21.25 | 11.24 / 18.31 / 25.23 |
| Panel | 10.91 / 16.59 / 22.53 | 11.07 / 16.75 / 22.12 |
| AX 缺值 | 12.75 / 18.68 / 20.93 | 12.25 / 18.86 / 21.38 |

- **手势与设备**。两轮各 12 组重放每组 236,588 帧。6,226 帧内建触控板实录中的 26 次已配对操作，开启和关闭拖移优化时两版的识别帧和方向均一致。开启优化时，每帧批次平均耗时的配对降幅中位数为 3.92% 和 4.26%。[监听回归](../Tests/BetterGesturesTests/TrackpadMonitoringTests.swift)模拟内建板重扫、HID 晚恢复及事件端口先后恢复。实机睡眠唤醒和主观手感仍需日常观察。外接触控板不在本轮适配或专项验证范围。
- **资源与取消**。离线压力测试比较了 CPU、物理内存、队列阻塞与取消。资源取值范围重叠。模拟短读的在途峰值为 8，后续 600 次短读和 600 次直读都取得预期结果。已进入的同步 AX 长读仍需等待返回，取消会阻止使用迟到结果。无编号窗口唯一匹配的完整窗口清单读取由 3 次降至 2 次。
- **应用行为**。关闭与归还覆盖 37 项关闭场景及 5 项绑定，另测 11 项窗口边界、Finder 五个位置及[临时设置编辑](../Support/GestureSettingsAcceptance/README.md)。Finder 切回前台后显示了后台清单遗漏的两个样例窗口。逐个核验并关闭后，从 Finder 前台完成全部位置验证。设置工具通过 LaunchServices 启动，仅读取自己的窗口并等候控件就绪，最终连续 5 次通过。准备失败的轮次单独保留。

## 后续开发计划

2026-12-11 制定，本轮工程复核已完成，以下事项按实际使用情况决定。优先保证识别精度、按键收件窗口、拖移连续性与现有手感。

### P1 响应速度与稳定性

| 调查项 | 下一步 | 判断依据 |
|---|---|---|
| 偶发长延迟 | 按已聚焦、需要激活、工具栏和 AX 缺值分组，分别记录捕获、排队、派发及归还。复现时查看原窗口采样、激活与最终复核的时间点。 | build 53 旧日志中两次已派发 ⌘W 分别耗时 189 和 284.59 ms。邻近有 AX 超时记录，具体成因尚未确认。 |
| 单指固定、左侧轻点返回 | 记录期望操作、应用、指针落点、当时前台及窗口变化。对照识别、选窗、焦点与实际收件，区分未识别、正常拒发和误拒。 | 旧日志出现连续 `targetUnavailable`。需证明目标稳定、允许操作且本应收到按键，才能判定为误拒。 |
| AX 查询成本 | 分别统计系统焦点、`AXWindows` 和 WindowServer 清单查询，优先检查同一阶段内的重复读取。 | 无编号窗口仍需在 AX 枚举后重新验证。参考查询次数对照。 |
| 主线程等待 | 测量慢查询期间的主线程等待、在途查询峰值和取消后下个动作的延迟。 | 用短查询压力测试复核积压和后续正常查询的成功率，另测真实应用收键。 |
| 长时间运行 | 区分空闲、频繁手势、设置窗口打开及关闭、睡眠唤醒。对同一进程分时采样 CPU、物理内存、事件端口和设备状态，记录中途退出或重启。 | 与相同负载比较。单点 RSS、一次设置窗口峰值或离线回放均不足以判断长期内存增长。 |

旧对照测量的是 build 53 和 54。后续优化以 build 56 的冻结输入和本轮实测为参照。

#### 日常日志精简（观察期后）

**观察期内保留 build 56 现有基础日志，保持原始触摸记录关闭。** 用日常日志排查偶发长延迟和返回手势失效。派发成功不代表目标窗口已执行动作。需要复现时再短暂开启调试日志，分析后恢复原设置。调试日志包含触点数据，各阶段时间从识别开始计算，可能重叠。

观察期结束后，与下一轮性能优化一起评估以下改动。

- 根据实测延迟分布确定慢操作的记录标准。保留异常、失败、超时和明显偏慢的动作，包括最终成功的慢操作，以便追查原因。
- 评估将[常规手势派发](../Sources/BetterGestures/GestureActionDispatcher.swift)和[关闭窗口与焦点归还](../Sources/BetterGestures/CloseWindowCoordinator.swift)的正常成功明细移至调试模式。跳过无需输出的日志格式化，保留[最近 80 条内存历史](../Sources/BetterGestures/GestureHistory.swift)和界面反馈。
- 用相同输入与 build 56 对照日志量、CPU 占用和实际收键延迟。复测正常、失败和慢操作，确认仍能定位异常，手势识别、按键收件和焦点归还行为保持一致。

#### 日常版隐藏 Debug 入口（观察期后）

日常使用无需手动开启调试。下一轮与日志精简一起处理，build 56 在观察期内保持原样。

- 从[通用设置](../Sources/BetterGestures/UI/GeneralPane.swift)隐藏“记录原始触摸”开关及空出的“开发者”分组。简化 [AppState](../Sources/BetterGestures/AppState.swift) 的调试状态，普通启动忽略旧的 `debug` 偏好，不再保存开关状态。即使旧值为真，也不能在没有明确请求时记录触点或维持额外监听。
- 保留 `--debug` 作为单次启动的诊断入口。排查时显式启用，退出后正常启动即关闭。同步更新 [README](../README.md) 的设置与诊断说明。现有 `make debug` 会重新构建并安装，验证时用独立候选，避免覆盖日常版。
- 用隔离偏好分别验证旧值为真、旧值为假、没有旧值、带参数启动及随后普通重启。检查普通模式不输出原始触帧、不创建 `RouteTrace`，关闭手势并关掉设置窗口后不因旧偏好继续监听。确认基础异常日志、内存历史和手势反馈正常，显式调试时仍能定位故障。

### P2 按实际维护需要调整模块，避免过度设计

**以下四个模块默认保持现状。** 文件长度、模块数量和观察期结束都不构成拆分理由。把共享状态、需要按顺序执行、通常一起修改的逻辑放在一起，让维护者能在一处看清完整行为。

遇到具体维护困难时，先比较保持现状、在原文件内整理、合并重复逻辑和提取独立职责这几种做法。用一次真实改动检验方案，看看需要理解的状态、跨文件修改和测试准备能否减少。只有收益明确、职责能独立变化且不损害准确性、响应速度和手感时，才做最小范围的拆分。若只是增加转发、回调、协议或文件跳转，就保留原结构或合并简化。

| 模块 | 何时值得考虑调整 | 必须保留并验证的行为 |
|---|---|---|
| [CloseWindowEnvironment](../Sources/BetterGestures/CloseWindowEnvironment.swift) | 原窗口采样、对话框识别、原生标签判断和焦点写入共用一次关窗的上下文。若某项规则经常独立变化，却每次都要改动无关的恢复流程，可只提取该规则。 | 整窗关闭、仅关标签、保存提示、切走再切回和连续关闭都应正确判断是否归还焦点。 |
| [InputFilter](../Sources/BetterGestures/InputFilter.swift) | 按压归属、提前释放与续拖共同决定一次拖移的状态。优先在原处理清状态转换。只有某项判断能独立验证，且无需在多处同步按压状态时，才考虑提取。 | 中断、迟到回执、重复释放和新按压接管时，按下与释放仍正确配对。 |
| [TouchPipeline](../Sources/BetterGestures/TouchPipeline.swift) | 设备变化和手势识别共用触帧状态。若修改设备处理反复牵连识别规则，可评估提取独立计算。避免在每帧处理时增加状态复制、锁或队列切换。 | 保留动作顺序、设备代次和拖移锁的保护范围。用同一批触帧核对识别帧、动作和耗时。 |
| [PointerWindow](../Sources/BetterGestures/PointerWindow.swift) | 命中、工具栏归属、几何匹配与激活需要一致的窗口身份。若某项规则重复实现或难以单独验证，先检查现有查询逻辑能否复用，再考虑提取。 | 在无编号窗口、同框兄弟窗口、遮挡和取消场景中核对目标身份与最终收件，保留必要的重新验证。 |

#### 本轮审查发现的五项精简机会（观察期后）

结合日常反馈和复测结果逐项判断，优先在现有模块内简化。每项单独验证，保留涉及输入变化、收件窗口和焦点的必要复核。

| 项目 | 拟议调整 | 验证重点 |
|---|---|---|
| 1. 统一 ⌘W 判定 | 让 [GestureActionDispatcher](../Sources/BetterGestures/GestureActionDispatcher.swift) 和 [ShortcutRouter](../Sources/BetterGestures/ShortcutRouter.swift) 共用同一条规则，确保分配焦点归还回调与选择关窗流程的条件一致。 | 仅开启指针选窗的精确 ⌘W 进入该流程。普通 ⌘W、⇧⌘W 和 ⌘T 不进入。验证早到、重复及取消后的回调只产生一次最终结果。 |
| 2. 复用普通快捷键的验证对象 | 评估将捕获时已创建的 [DispatchCheck](../Sources/BetterGestures/ActionContext.swift) 直接传给 `postPlainShortcut`，避免同一动作再次分配失败状态。 | 只在本次动作内复用对象。保留发送前对权限、前台变化、取消和截止时间的实时检查，确认失败原因准确。 |
| 3. 清理旧同步重试方法 | [RetryDelay.attemptIfDue](../Sources/BetterGestures/TrackpadMonitoring.swift) 只剩[旧测试](../Tests/BetterGesturesTests/InputFilterTests.swift)调用。先改测 `AppState.syncInputFilter` 实际使用的异步安装流程，再删除旧方法。 | 验证连续设置变更不会绕过重试间隔，安装中不会重复请求，成功后重置退避，停用后迟到回调不会恢复监听。 |
| 4. 简化测试依赖注入 | 评估合并 [TouchPipeline](../Sources/BetterGestures/TouchPipeline.swift) 与派发器中重复的 `captureAction` 测试构造逻辑。[InputFilter](../Sources/BetterGestures/InputFilter.swift) 的初次安装和故障重建共用同一端口创建方式。 | 生产路径的发送和取消仍使用同一协调器。模拟端口重启失败时不得意外创建真实端口，旧端口通知不能打断新按压。确认现有重放工具仍可用。 |
| 5. 精简分阶段诊断 | 配合 P1 的日志调整，复查 build 56 中分散在 7 个文件的 53 处 `trace?.mark`。合并重复标记，删除对定位无帮助的记录，避免新增转发层。 | 调试时仍能区分捕获、排队、目标解析、焦点确认与激活、最终验证、发键和焦点归还。分别测量普通模式和调试模式的开销。 |

### P3 工程质量

- 日常使用时留意内建触控板睡眠唤醒和已有按压的恢复。蓝牙触控板及多设备适配暂缓，保留现有行为。
- 对没有调用方的实现和旧兼容分支，先核对调用方、历史配置及反例，再逐项清理。保留对旧配置的读取和未知字段保护。
- 维护可重复的性能对照，保存输入摘要、样本数、两种顺序、异常轮次及实测范围。每次安装后，按下文的文档同步清单更新版本记录。

### 五阶段路线

1. **日常观察**。建议按原习惯使用 build 56 约 3–7 天，出现明显问题可立即调查。记录失效场景和使用感受，无需持续开启调试。
2. **定位问题**。整理延迟分布、拒绝原因与资源样本。列出能复现的问题、符合预期的拒绝和仍缺证据的案例。
3. **按数据优化**。以冻结的 build 56 为新对照，每次只验证一项改动。普通窗口、面板和 AX 缺值分别比较实际收键与派发的中位数、P95 和最大值。
4. **按需评估结构**。按 P2 的原则复核实际维护成本。没有明确收益就跳过结构调整。结构改动与提速实验分别评估，保留单进程、逐行选窗及现有手势阈值和触感。

[窗口对照工具](../Support/FocusAcceptance/README.md)支持冻结基线 `53` 和 `56`。下一版用 `56`，候选从工作区编译，核对候选摘要及实际输入。用 `report.rb --pair` 校验两种顺序的源码和工具清单、实际收件及结束标记。沿用 ABBA 与 BAAB，对派发耗时和两项收键指标分别检查，中位数或 P95 增幅超过 `max(2 ms, 基线值的 20%)` 时用相同输入独立复测。纯提速改动需在两种顺序下都显示稳定收益。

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

# C2.2 原生检查点交接（B1 `4db3935`）

## 本批可调用的原生切片

- `Pet_checkpoint_observe.snapshot`：native 初始化前接入 `Coq.Init.load_module` 与 `Coq.Loader.plugin_handler`，记录实际交给 Findlib 的包列表、最终交给 Dynlink 的文件参数以及返回/抛错；在 ordinary 串行点读当前 OCaml ABI 字段、主程序与公开动态 units。日志满时明确标记 `overflow`。这些是 NC01 的局部输入，不能构造 `complete=true` 的 IR18 文档。
- `Pet_checkpoint_export.capture`：对同一 native scope/context/environment 的无别名主线，核实际 line revision、已 ACK 的明确 frontier、执行操作与封存源。沿执行时记录的父边及 Fleche `prev` 对象采集同一脚本从初始化根到前沿的状态、AST 与字节边界。执行边索引不额外保活 doc/state；源换绑、未 ACK、无 witness、跨脚本续接和探索线都不能退化为猜测前沿。这里的本地未决检查不证明 Manager 已封写者或排空借用。
- `Pet_checkpoint_export.encode_prefix`：把真实初始化状态和所有采集步作为一张对象图，一次 `Marshal.to_buffer []` 写入有上限的缓冲；结果是本地帧及有效长度，不复制整包，不改原热 owner。调用方在 Marshal 前后检查实际期限/取消标记；`Cutoff` 只表示本次编码不交付。序列化失败不补 `Closures`、不改共享语义。此本地帧不含 v1 manifest/TOC，不是 `checkpoint_bundle`，未注册下载 lease。

ordinary 上 observe/collect/encode 都仍是未开始的错误终态。import/activate 也已切断旧空 map 成功发布；Arena 的结构检查不能充当导入状态探测。原 request/budget 配对仍然必须通过，错误终态按原 binding 重放，不推断任何 proof 操作停稳。

## NC04 原操作交接（续 `f0b1dbf`）

- `Pet_checkpoint_dispatch.publish_export` 是唯一的私有成对提交口。只接受 `Pet_checkpoint_product.encode` 返回的不可构造 `pair`，复核原 boot、encode args、登记预算和两对象实际字节，要求仍是未取消、未退役的同一 `Executing` 操作。Arena → Registry 锁序下同时登记两租约和原操作 export 回执。失败不留下半套租约；普通入口没有接入该提交口，仍拒绝成功。
- 已登记的 `checkpoint_blob_pull/ack/release` 复用现有 view 通道。pull 核全 transfer 身份和 boot epochs，ACK 核原操作及块摘要；每流最多一个 pending，最多 8192 字节，原 offset/seq/credit 可精确重读。两对象同时占原预算的输出额度及 checkpoint 下载总账；不靠 finish、retire、超时或块 ACK 释放。驱动可在原输出期限内用已有 `download_checkpoint_material` 完整接收并校验。只有 Driver 带回已核的整对象记录才可 release；封存分支要求两流均已收齐、同一个 PS27 记录，放弃分支须有明确决定，缺记录则继续占用。Pet 核关联与进度，不把记录 ID 当成 Store 提交的证明。
- **唯一下一生产者：Manager 的 export 执行适配器（M2 调度／M4 持久材料消费者）**。它需交给原操作：①真实 control/attempt 的冻结 selection/plan、requirements/compatibility 原字节及已登记且实际生效的预算；②同一停稳快照的 Entry/Step→native Node、读域、无别名与 view 排空事实；③当前完整 NC01/IR18 观察。它须登记并启动原 encode operation，在同一执行点调用 `encode` → `publish_export`，校验原回执后按同一预算读取两制品；PS02 完整持久化、PS27 明确提交后才回送 release。未接入此生产者前，不报告真实 PS27 或退役，也不启用公开成功。
- 定向实测从真实 Rocq v1 格式写入器取得 961 字节 manifest 和 1,104,112 字节 bundle，经现有 typed NC04 请求/回复和 transfer 顺序完整收齐，核了全文摘要、块重放、错身份、额度、过期保留及明确放弃的释放。测试直接装配低层租约，不生成成功终态、真实 Store 记录或落盘替身；此前的跨进程恢复证据未重跑。

## rmcp-13 正式导出材料生产边界（续 `5095b57`）

- `Pet_checkpoint_product.collect/encode` 是 NC02/03 的进程内交接口，使用现有 typed request/budget、PS34 selection、PS26 plan 和 requirements 的原字节，逐对象核 kind/长度/SHA-256，并调用现有 IR18 字段比较。把可信历史逐行与真实已 ACK 的原生节点交叉核对，encode 重新采集并与 requirements 对账。只支持无别名、单线、首个实执行节点即采用 Entry 的连续覆盖；无 AST/字节范围的 bootstrap 不写成 manifest 节点。TOC 来自捕获节点执行时的 AST 符号，区间/父行不合法则拒绝。
- `Pet_checkpoint_format` 按 §9.2 生成 v1 布局，一次有界 `Marshal.to_buffer []`，在包内嵌入逐字节同一份规范 manifest。生产接口输出不可变 requirements 或 manifest/bundle 对，每份含真实字节以及绑定 operation/seq/control/attempt 的 `checkpoint_transfer`（内含 `ArtifactRef`），经过输出矩阵；支持以此原样登记 NC04 下载材料。编码预算含目标缓冲与封存副本，调用方仍须给共享表和对象图留实际内存额度。没有落盘、打开下载租约或发布成功终态。
- **接入所需输入**：M2/PS34 提供原 control/attempt 已停稳并排空借用的事实；可信历史适配器须提供已采用 Entry/Step → native Node 的冻结关联、真实 `cursor/read_end/saw_eof`、逻辑文件与 target、无别名证明。请合同 owner 确认源无跨度的 bootstrap 在该窄切片中可排除（首个实执行 Entry 作根）；若需要额外 support roots，先明确它们的 v1 表示，不能填假区间。IR18/NC01 须供应当前完整 observation 与实际 compatibility 原字节。本树目前无此生产者，因此普通路由继续拒绝，不让调用方自填 `complete` 或用测试向量替代。
- **从本交接口到 Qed 的联调顺序**：接入上述可信输入与已授 ND04 额度 → 原子登记 NC04 输出租约与原 export 回执 → Driver 完整校验并由 PS02/PS27 持久封存 → 保核原热 owner 退役时序 → PS29/IR21 在新 Pet 预加载，IR19 后 PS36 准入 → NC06/07 按已验 v1 字节实际探测根并构建新映射 → PS30/NC08/PS31 后续证。尚无一次真实 PS27 封存或正式新实例载入可报告。
- 定向验证新 target `checkpoint_format_probe.exe`（`rocq90`、本树 `_build`、全机锁、`-j 1`）：从真实 Rocq 定义节点用同一个 v1 写入器生成 **1,104,110 字节**，核了包内规范 manifest 原字节、TOC、输出有效长度、共享和缓冲/截止拒绝。引用只用于 codec 测试，不生成许可或发布制品；已有同进程和跨进程恢复证据未重跑。

## 接正式生产者所需输入及候选来源

| 缺口 | 需对齐的输入与候选来源 |
|---|---|
| NC01 / NC10 | IR05/IR13 已验实际 exec 容器与静态链接角色；ND01 driver 的同宿主 `uname` 平台事实，以及受管安装根、不可变加载文件身份和可信传入通道。当前 `NativeBootBinding` 不能替代这些事实。文件参数日志可补成每次加载前的实际文件身份、成功步骤/顺序和 load revision；仍须核 `Summary.dump` 的实际注册对、公开 units、旁路/私有加载支持面与已接通 capability。导入 preload 的授权来源是 IR21/PS29，不从请求里的路径或版本字符串推导。 |
| NC02 selection / plan | M4 PS26 的 preliminary group 与正式 plan/requirements 关联；M2 的 durable control/attempt、scope 封派发、ACK 对账及 view 借用排空。现有协议 `checkpoint_selected_group`、`checkpoint_line_identity`、`checkpoint_plan_group` 可解包，不是授权来源。需要 M4 的 Entry/Step 到原 native Node 的可核实桥接，以及 target、logical file 和源锚事实；不得把 `CbStep` 的逻辑记录 ID 当 native node ID。B1 的成功步可从新 journal/`step_nodes` 交叉核，`root_nodes` 只能定位无命令区间的初始化根。须明确如何在 v1 `start < end` 约束下表示这种 support root，或者以具有实际命令范围的已 ACK 声明边界为起点；不能给初始化根填假 span。 |
| NC03 / NC04 | NC01 当前兼容性重核、NC02 exact-set 重采、v1 manifest/TOC/doc 投影，以及对已授 ND04 额度的一次 buffer 与实际 spool 双份占用记账。真实输出要在终态前建立同 operation 的有界下载 lease；配对沿 `native-driver.md` §9.3–9.5，释放依据 PS02/PS27 整对象消费证据，不能把逐块 ACK 当持久事实。 |
| NC06–NC08 | PS36 permit、可信材料及 exact source allowlist；恢复后实际探测每个根、生成新 locator 的完整 mapping、PS30/PS31 的发表与当前性证据。旧的空 mapping 仅有结构含义。 |

## 私有跨进程恢复见证（续 `02aa94f`）

- `checkpoint_probe` 在 Rocq 初始化前 `fork`，父子用同一探针二进制各自执行同一 Pet 初始化及空文档 bootstrap。子进程只从本探针在 fork 前创建的匿名管道接收父进程刚导出的完整帧；无外部参数、文件路径或公开 wire 可触发反序列化。此测试配方的实际加载观察未增加，不替代 IR21 preload 或 NC01 兼容核验。
- `Pet_checkpoint_restore.prepare` 仅接收类型化私有 prefix：核源 ID/摘要/长度、根额度与实际父边/字节区间；逐根 unfreeze、访问解析、program 和目标结构，再回到 bootstrap。末根用于创建只含原源后缀的真实 Pet 文档（后缀坐标从零起，保留原停点偏移）。初始化根不构造伪 AST，失败子进程退出，不登记旧 locator 或对 Registry 发布线。
- 用原 `rocq90` 依赖及锁单线程跑 `dune runtest -j 1 --profile release petanque/json_shell/test` 通过。子进程从字节 **29**（`Proof.` 后）恢复唯一聚焦目标 `True`，只执行 `exact I.` 与 `Qed.`，达到 EOF，且在内核查到已关闭的 opaque 定理；父进程随后也在原热线 ACK 到 `Qed.`。同长异内容源与不足的根额度均被拒绝。
- 生产导入仍拒绝：待供应的硬前置是 IR21/PS29 可信 preload 与封存材料、NC01 当前完整加载/注册事实及 IR19 精确比对、PS36 本次导入 permit 与额度；此外还需 v1 manifest/源集合与新 locator mapping、PS30/PS31 发布闸。私有帧不进入该链。

## 窗口释放后的实际结果

- 指定的 `fcil` 命令在 `ppx_import` 缺失处停止；指定协议库可发现，但还需要 `digestif.ocaml`。只读依赖补齐试跑后，`fcil` 与现成 `ppxlib` 仍因 `Location` implementation CRC 不同而无法链接，不能把同为 OCaml 4.14.2 视为可混用。成功验证改用同为 Rocq 9.0.0 的 `rocq90` 编译器与内核，协议库仍取 `/tmp/opencode/c2-1127-lib`；缺少的 `digestif`/`eqaf` 通过本树 `_build/c2-deps` 的只读链接提供（用 META，避免较新版 Dune 元数据）。编译和运行都持 `flock -x /tmp/opencode/ccv-build-1127.lock`，`dune -j 1 --profile release`，不修改共享安装。`release` 避开与本切片无关的既有未用声明告警；本切片修复了 Rocq `Option` 遮蔽下的编译错误。
- `pet_native.exe` 构建成功，`petanque/json_shell/test` 通过。既有 cold locate 走真实四通道。新增 `checkpoint_probe` 在同进程串行调用生产初始化、source 封存与 `BeginLine` / `PullStep` / `AckStep` 处理器；请求和回执经过 typed codec，ACK 键取自实际 step 回执。
- `Lemma ck_probe : True. Proof. exact I. Qed.` 的前两步 ACK 后采集到两个证明态及 AST；边、区间、源摘要与回执/原字节一致，初始化根单独保留且没有伪造 AST 或范围。一次 `Marshal.to_buffer []` 得 **1,107,899 字节**，本进程回读后两个证明态都能经 `Coq.State.in_state` / `Coq.Goals.reify` 访问各自聚焦目标。1 字节缓冲真实溢出；陈旧版本、未 ACK 前沿、根额度不足和编码后 cutoff 都拒绝，原热线上第三步仍能 ACK。因包只在测试进程内解码，这一见证不代表跨进程兼容或已走通 import。
- 同一探针还核了真实失败加载的观测记录，以及五个公开阶段在匹配预算下稳定重放 `not_started` 错误（没有新增调试 wire 方法）。后续仍需对补齐依赖且 ABI 一致的 `fcil` 重验，并在正式生产者接通后验证换源/候选拒绝、输出租约和 Manager 的完整链路。

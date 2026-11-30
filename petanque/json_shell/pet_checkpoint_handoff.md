# C2.2 原生检查点交接（B1 `4db3935`；本文件随 wire 树 `c2-native-checkpoint-wire` 更新）

## 本批可调用的原生切片

- `Pet_checkpoint_observe.snapshot`：native 初始化前接入 `Coq.Init.load_module` 与 `Coq.Loader.plugin_handler`，记录实际交给 Findlib 的包列表、最终交给 Dynlink 的文件参数以及返回/抛错；在 ordinary 串行点读当前 OCaml ABI 字段、主程序与公开动态 units。日志满时明确标记 `overflow`。这些是 NC01 的局部输入，不能构造 `complete=true` 的 IR18 文档。
- `Pet_checkpoint_export.capture`：对同一 native scope/context/environment 的无别名主线，核实际 line revision、已 ACK 的明确 frontier、执行操作与封存源。沿执行时记录的父边及 Fleche `prev` 对象采集同一脚本从初始化根到前沿的状态、AST 与字节边界。执行边索引不额外保活 doc/state；源换绑、未 ACK、无 witness、跨脚本续接和探索线都不能退化为猜测前沿。这里的本地未决检查不证明 Manager 已封写者或排空借用。
- `Pet_checkpoint_export.encode_prefix`：把真实初始化状态和所有采集步作为一张对象图，一次 `Marshal.to_buffer []` 写入有上限的缓冲；结果是本地帧及有效长度，不复制整包，不改原热 owner。调用方在 Marshal 前后检查实际期限/取消标记；`Cutoff` 只表示本次编码不交付。序列化失败不补 `Closures`、不改共享语义。此本地帧不含 v1 manifest/TOC，不是 `checkpoint_bundle`，未注册下载 lease。

ordinary 上 observe/collect/encode 仍是未开始的错误终态；import / activate 自 `4cf2c66` 之后按下文「NC06 / NC08 实接与落盘跨进程恢复」真实执行（此前切断了旧空 map 的成功发布）。Arena 的结构检查不能充当导入状态探测。原 request/budget 配对仍然必须通过，错误终态按原 binding 重放，不推断任何 proof 操作停稳。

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

## 私有跨进程恢复见证（续 `02aa94f`；已被下文「NC06 / NC08 实接与落盘跨进程恢复」取代——`Restore.prepare` 与匿名管道传输已删除）

- `checkpoint_probe` 在 Rocq 初始化前 `fork`，父子用同一探针二进制各自执行同一 Pet 初始化及空文档 bootstrap。子进程只从本探针在 fork 前创建的匿名管道接收父进程刚导出的完整帧；无外部参数、文件路径或公开 wire 可触发反序列化。此测试配方的实际加载观察未增加，不替代 IR21 preload 或 NC01 兼容核验。
- `Pet_checkpoint_restore.prepare` 仅接收类型化私有 prefix：核源 ID/摘要/长度、根额度与实际父边/字节区间；逐根 unfreeze、访问解析、program 和目标结构，再回到 bootstrap。末根用于创建只含原源后缀的真实 Pet 文档（后缀坐标从零起，保留原停点偏移）。初始化根不构造伪 AST，失败子进程退出，不登记旧 locator 或对 Registry 发布线。
- 用原 `rocq90` 依赖及锁单线程跑 `dune runtest -j 1 --profile release petanque/json_shell/test` 通过。子进程从字节 **29**（`Proof.` 后）恢复唯一聚焦目标 `True`，只执行 `exact I.` 与 `Qed.`，达到 EOF，且在内核查到已关闭的 opaque 定理；父进程随后也在原热线 ACK 到 `Qed.`。同长异内容源与不足的根额度均被拒绝。
- 生产导入仍拒绝：待供应的硬前置是 IR21/PS29 可信 preload 与封存材料、NC01 当前完整加载/注册事实及 IR19 精确比对、PS36 本次导入 permit 与额度；此外还需 v1 manifest/源集合与新 locator mapping、PS30/PS31 发布闸。私有帧不进入该链。

## 窗口释放后的实际结果

- 指定的 `fcil` 命令在 `ppx_import` 缺失处停止；指定协议库可发现，但还需要 `digestif.ocaml`。只读依赖补齐试跑后，`fcil` 与现成 `ppxlib` 仍因 `Location` implementation CRC 不同而无法链接，不能把同为 OCaml 4.14.2 视为可混用。成功验证改用同为 Rocq 9.0.0 的 `rocq90` 编译器与内核，协议库仍取 `/tmp/opencode/c2-1127-lib`；缺少的 `digestif`/`eqaf` 通过本树 `_build/c2-deps` 的只读链接提供（用 META，避免较新版 Dune 元数据）。编译和运行都持 `flock -x /tmp/opencode/ccv-build-1127.lock`，`dune -j 1 --profile release`，不修改共享安装。`release` 避开与本切片无关的既有未用声明告警；本切片修复了 Rocq `Option` 遮蔽下的编译错误。
- `pet_native.exe` 构建成功，`petanque/json_shell/test` 通过。既有 cold locate 走真实四通道。新增 `checkpoint_probe` 在同进程串行调用生产初始化、source 封存与 `BeginLine` / `PullStep` / `AckStep` 处理器；请求和回执经过 typed codec，ACK 键取自实际 step 回执。
- `Lemma ck_probe : True. Proof. exact I. Qed.` 的前两步 ACK 后采集到两个证明态及 AST；边、区间、源摘要与回执/原字节一致，初始化根单独保留且没有伪造 AST 或范围。一次 `Marshal.to_buffer []` 得 **1,107,899 字节**，本进程回读后两个证明态都能经 `Coq.State.in_state` / `Coq.Goals.reify` 访问各自聚焦目标。1 字节缓冲真实溢出；陈旧版本、未 ACK 前沿、根额度不足和编码后 cutoff 都拒绝，原热线上第三步仍能 ACK。因包只在测试进程内解码，这一见证不代表跨进程兼容或已走通 import。
- 同一探针还核了真实失败加载的观测记录，以及五个公开阶段在匹配预算下稳定重放 `not_started` 错误（没有新增调试 wire 方法）。后续仍需对补齐依赖且 ABI 一致的 `fcil` 重验，并在正式生产者接通后验证换源/候选拒绝、输出租约和 Manager 的完整链路。

## NC06 / NC08 实接与落盘跨进程恢复（续 `4cf2c66`，未提交）

**证据层级：只有原生层（Pet 进程内的真实处理器 + typed codec + 真实 Rocq 内核）。** 没有已安装 main、Manager、Store、Driver 参与：ControlGrant、PS27 封存、PS29/PS36 许可、PS30/PS31 当前性、IR18 受管安装身份、IR21 preload 都不在本证据里；「main 触发 Suspend 全链」没有任何一步被走过。

### 现在 Pet 侧真实成立的

- `Pet_checkpoint_format.decode`：NC06 唯一读入口——长度 ≥ `Marshal.header_size`、`Marshal.total_size` 恰为完整长度（截断 / 尾随都拒）、`format_version = 1`、包内嵌 manifest 与**外层已核 manifest 原字节**逐字节相等。Marshal 不是安全解析器，类型混淆不在宠物侧拦截；只有前面全部可信前置通过才调用它。
- `Pet_checkpoint_observe.loaded`：IR18 共享 `LoadedArtifactObservation` 的原生投影——`Sys.*` 字段、boot 平台（ND01 uname）、**实际可执行容器的 sha256 / 长度**（embedded 的 pet / rocq / ocaml_runtime 三角色都指向它）、ledger 的初始化步骤与运行期插件（每个已加载文件读实际 sha256）、`Summary.dump`。ledger 溢出、init 未标记、任一文件读不到、非 Native/Bytecode 后端 ⇒ `None`（不完整，消费者不得判兼容）。`init_kernel` 现在调 `mark_init_done` 划分初始化步骤与运行期加载；`event` 多了 `nested`（Packages 调用的直接子文件数）。
- `run_request` 的 import 分支（NC06）。顺序固定，**全部可信前置在 Marshal 解码之前**，每一项只取既有可信来源：① 实例为空（没有任何导入 arena、没有业务线；在登记操作前核，不推进序号）；② 材料实际字节与**请求 Ref** 的 kind / 长度 / 摘要一致（包身份来自可信 driver 请求，封存表只核 begin 时的 Ref，这里对 import 请求的 Ref 再核）；③ plan 解码并把其引用的 requirements 按请求 Ref 登记进本 cache；④ manifest / requirements 元数据解码 + Graph 校验（requirements 由 manifest 的历史引用按 **(kind, digest, bytes) 三元组**解析到当前登记材料，不按包内 id）+ plan / manifest / requirements 交叉引用；⑤ **实际兼容性**：compat 原字节 ↔ 当前进程 `O.loaded` 观测逐字段（`checkpoint_observation_matches`）；⑥ retained 源：manifest 描述符 ↔ Registry 里 NB05 已登记的 Sealed 源（id / sha256 / 长度）；⑦ 才到 `format.decode`；⑧ NC07 全根真实 unfreeze + 结构访问并回 bootstrap（基线在任何 unfreeze 之前取；期间加载 ledger 事件数与 `Summary.dump` 必须不变）、分配新 `rnode-<cache>-<i>` / `rline-<cache>`、map 行覆盖 manifest 全部边界（revision 0、`validated_node_count = nodes`）、NR07 `Pet_checkpoint_history` 索引；⑨ `publish_import`：Prepared + mapping 下载租约（绑定原 import 操作与预算）→ `checkpoint_imported`。任一步失败：本地清本次 Preparing 条目，错误终态按实际到达处记 stage / extent（材料缺失 = `checkpoint_decode` + `not_started`；元数据之后 = `partial_known`）。
- activate 分支（NC08）：按 `permit.import_operation` 找原导入操作，其 aux 的 key 须等于 `import_receipt` 与 permit 的 key，且该操作在 arena 里有 **Prepared** 条目（这才是「确曾导入成功」的依据，aux 值本身不可读）；核 scope / context / environment 相同、序号更早、instance / epochs = boot、`binding_revision > 0`、activate 预算与导入预算的 control / attempt 一致、mapping Ref 与 arena 发布的一致；再一次 Arena → Registry 锁序内发布：新线 `revision=0`、frontier = 末边界新 node、`frontier_state = 其真实 state`、NR07 索引挂到线（`release_lines` 随线删除）。不执行 tactic、不解除任何 pause。
- 发布后续证走生产同款 `Continue`：同线 `begin_line(expected_revision=0)` + **只含余下命令的新脚本源**、cursor 从 0 起、以前沿 state 为 root——与 Rust `native_pet_probe.rs::continue_line` 同一形状，Pet 这条路径零改动。
- NC10 / NC02 / NC03 是 ordinary 通道的**普通线路由**（`Dispatch.run_observe / run_collect_route / run_encode_route`），从 wire 可达；原进程内适配器入口 `run_collect / run_encode` 已删除。与其它 ordinary 请求同款准入（预算 purpose 配对、序号、材料 Ref）→ 登记并启动原 operation（Executing）→ `Product.collect / encode` → requirements / manifest+bundle 租约与终态成对提交。`E.capture_locked` 的忙扫描不再把发起采集的 export 操作自身算作在途。路由拒绝在 wire 上是 `FUnknown` 诊断 + stderr 行（见「stderr 诊断」）。OCaml 探针经 `R.step_reply` 在进程内直调同一处理器（真实 typed codec 与 Coq 文档，不过帧层；子进程是 fork+execv），真帧层证据只有 Rust `ccv-driver` 的 `tests/native_checkpoint.rs`。

### 探针 `checkpoint_probe`（替换了原私有管道见证）

- 原进程（测试二进制充当尚不存在的控制适配器，可信输入取自真实 ACK 回执 / 线表 / 本进程 NC01 观测）：3 步 durable ACK（第 3 步 `idtac "ck-prefix-marker"`，标记消息真实落在执行节点上）→ `run_collect` → 真实 NC04 下载 requirements → PS26 形状的 plan（抽象类型，按 wire JSON 构造并经 typed 解码校验）→ `run_encode` → 真实 NC04 下载 manifest (1583 B) + bundle (1,109,725 B) → 内容寻址落盘 + fsync 文件与目录；热线继续到 `Qed.`。
- 新进程 = `fork + execv` 自身，**只读磁盘**：逐文件核 sha256 / 长度；真实 NB05 登记 retained 源；真实 NC04 上传 plan / requirements / compatibility / manifest / bundle；反例 N5 缺 retained 源（`checkpoint_validate`）、N1 坏摘要（finish 拒登记 → import 报材料缺失 `not_started`）、N2 截断、N3 尾随（自洽 Ref，只有解码能拦）、N6 二次 import（`invalid_state`，不推进序号）、N7 错 permit（`checkpoint_activate` 错误终态）；然后真实 import → mapping 下载核对（行覆盖全部边界、`rnode-cache-0..2`、revision 0）→ 内核探视恢复根（聚焦目标 `True`）→ activate → `begin_line` 续接 → `exact I.`、`Qed.` → EOF；内核里 `ck_probe` 为 opaque 常量；续接 doc 只含两个新节点、无前缀标记消息；导入与续接期间加载 ledger 事件数不变。
- 另一个新进程用 **aarch64 boot** 走同样材料：导入在兼容性处被拒（`checkpoint_validate / partial_known`），**未解码**，无 arena、无线。
- 反向验证（各单点变异，均红在要测的性质上）：激活不发布前沿 state ⇒ 续接步失败；跳过兼容性比较 ⇒ 错平台进程导入成功；解码忽略尾随 ⇒ N3 导入成功。还原后全套绿。
- 构建 / 运行命令同前（`flock ccv-build-1127.lock`、`rocq90`、`OCAMLPATH=c2-1127-lib:_build/c2-deps`、`-j 1 --profile release`）；`dune runtest petanque/json_shell/test` 全绿；`git diff --check` 干净。

### 仍是接缝 / 未验（诚实记录）

- 导出侧可信输入（selection、plan、history 的 Entry/Step→Node 桥、compat 文档）由测试适配器派生；真正的生产者仍是 Manager 的 export 适配器（M2 调度 / M4 持久材料消费者）。ordinary 路由对 observe / collect / export 继续只回错误终态。
- compat 文档由 IR18 角色的测试替身从真实 NC01 观测逆向派生，`installation_id` 取实际可执行容器摘要：它不是 U7 受管安装根身份。导出与导入两侧是同一测试二进制，所以兼容性正例成立；换二进制按规则就是真不兼容。
- 新 Pet 是测试二进制的新进程（链接同一 `pet_native_runtime` / `pet_native_support`，处理器与 `pet_native.exe` 同一份），不是 exec `pet_native.exe` 经真 wire 帧；四通道帧层由既有 `cold_locate_probe` 覆盖。
- 只支持单线、无别名、单文档、首节点即 Entry 的链状包；多 lineage / 别名 / 支持根 / 从更早边界续接（需要按任意节点 fork）未做。
- 恢复后的线没有 Fleche doc：`locate_context` / `query` / `inspect` 对恢复节点仍按单 doc 近似（既有接缝），对恢复线再导出会以 `Unavailable` 干净拒绝（Journal 没有恢复节点的边）——不支持从恢复线再暂停。
- NC05a preload、NC01 对 Summary 注册集合在 unfreeze 后的「预期兼容」比较只做了「不变」判定（基线 = 导入前），没有与 sealed compatibility 里的 `summary_registrations` 做 unfreeze 后重核。
- 导入失败后已上传材料仍占输入配额直到 EndScope Closed（既有口径）。

## wire 路由与集中修复（wire 树 `c2-native-checkpoint-wire`，自被审快照 `4cf2c66`+ 未提交改动开出；被审树未动）

五个 checkpoint 分支现在全部经 ordinary wire 实接；进程内适配器入口已删，只留一条路径。

### NC10 / NC02 / NC03 的真实 wire 路由
- **NC10 `checkpoint_observe`**：export 的安全点观测（preload 不适用）或 import 的预加载后观测（preload = IR21 的 `checkpoint_preload_plan`，经 NC04 上传到本操作预算）。顺序：材料按请求 Ref 取原字节 → `Pet_checkpoint_observe.preload`（NC05a：当前 ledger 的初始化步骤须是计划的真实前缀，每个 resolved 文件先核实际 sha256/size，加载经同一 ledger，加载后核实际产生的文件事件与计划 exact）→ NC01 类型化观测（`O.loaded`）→ 编码为 observation 制品、开本操作的下载租约 → `checkpoint_observed`。观测不完整或预加载失败 ⇒ `checkpoint_validate / partial_known`，不生成任何 compatibility；已加载部分不能卸载。
- **NC02 `checkpoint_export collect`**：selection / compatibility 按请求 Ref 经 NC04 取原字节；`Product.history_of` 从 selection 的组 / 路径 / 线绑定**逐项核实**派生 history，不按列表下标配对：组绑定本操作（group_id / native scope = B.scope / context / environment / instance / epoch）、单路径单线绑定、路径 lineage / source / environment 与线绑定及 B.source 一致、首边界是 Entry、frontier 是最后一个边界、全部边界同 lineage、线表里该线是无组主线且版本 = 线绑定版本、从该线当前 ACK 前沿逆行核每个节点的 ACK 序号 / parent / line / 执行操作 / 源 / Journal 边、节点数 = 边界数（选择恰好覆盖 Entry..当前前沿）。任一不符即错、原状态不动。行的 boundary 取自路径（`CbStep` 的逻辑 step id 不在 Pet 侧：M4 按 `cnm_old_node` 与自己的步记录核对），node / cursor 取自实际节点，read_end / saw_eof 取**所选前沿** doc 的读域。wire 不携带逻辑文件 / target 名字：`packed_line.target` / `packed_doc.logical_file` 取路径的 proof / source_anchor 身份（NR07 不消费这两个字段）。随后 `Product.collect` 再以同一 selection 重核一遍。
- **NC03 `checkpoint_export encode`**：plan / requirements / compatibility 按请求 Ref 取原字节，解码 plan 取本 group，history 同样逐项核实，`Product.encode`（编码额度 = 两倍 bundle_bytes：目标缓冲 + 封存副本）→ 成对提交口 `publish_export`。
- **能力表**：观测的 capabilities 现列全六个已接线能力（IR18 的 `supports_observe` 要求含 `checkpoint_observe_v1`）。summary_registrations 按 IR18 的规范序（先 name、再 tag_decimal）输出——Pet 侧 `checkpoint_observation_matches` 对它做精确相等比较，IR18 投影会排序，观测若用别的序会把同一事实判成不兼容。
- **运行期 findlib 插件进观测**：init 之后的 `Findlib_file` 成功加载与 `Coq_module` 一样记为动态插件载荷；任一已加载文件身份读不到 ⇒ 观测不完整 ⇒ 导出观测 / 导入 compat 在解码前拒。

### stderr 诊断（不进 wire）
`pet_checkpoint_dispatch.ml` 在四处向 stderr 写运维定位行，wire 上的诊断字段保持 `FUnknown`，不是授权或结果：`blob begin has no paired budget`（无配对预算的上传）、`blob begin rejected by arena`（arena 拒绝的上传）、`checkpoint import refused (stage=… started=… poisoned=…)`（导入 / 激活路由被拒）、`checkpoint <route> refused (<reason>)`（NC10 / NC02 / NC03 路由拒绝，`refused`）。Driver 不读 stderr；排障时看 Pet 进程的 stderr。

### 集中修复单（M1、S1–S6）

**原审返修落账（第 4 批在安全点暂停时的状态；只读复核员 review-pet 对 M1、S1–S6 的定向复核，最终以其给 build 的报告为准）**

| 项 | 原审发现 | 本树处理（未提交） | 验证状态 |
|---|---|---|---|
| M1 / S2 / S4 / S5 / S6 | 代码核过，修复成立；Rust E2E（真帧层）Entry+3 ACK → 只续后缀到 EOF 成立 | 无新增改动 | OCaml 探针在返修前通过；清插桩后的完整 runtest 未重跑 |
| S1 回归面 | `Rejected_pre` 对所有登记前拒绝都按 **operation id** 调 `Arena.discard_operation`；`Registry.find_operation` 按完整 binding 查，同 id 异 seq 的请求会落到预登记分支并清掉在途操作的上传材料 / 配额 / Prepared / Activated arena 条目 | 新增 `Arena.discard_rejected ~operation ~seq`（arena.ml）：只回收 (operation, operation_seq) 与被拒 binding 一致的上传暂存与封存材料；`sealed_material` 记 `operation_seq`；下载 spool 与 import arena 条目不碰。dispatch.ml 的 `` `Rejected_pre `` 分支改调它，并在 `Arena.with_lock` 内（原调用不在 Arena 锁内，scope Closed 的同款调用在锁内）。探针 S1 块加回归段：(op-11, seq 11) 上传在 op-11/seq-12 请求被拒后原样保留，(11, 11) 自己被拒才回收、`highest_seen` 仍 9 | **未验证**：未编译、探针未重跑 |
| S3 只修一半 | `mainline_doc_holder` 返回线上最早登记的操作而非持 doc 的操作：续接首步后恢复线成唯一候选，最早操作是激活操作（M1 让它引用恢复线；doc=None、cursor=0、source=原脚本），`locate_context` 的 ensure_doc 会给它挂一份按原脚本建的未执行 doc 并报 cursor 0，`sync_source` 的 build_materials 会按「主线未执行」把恢复线标 closing；探针原断言只核线 key | `mainline_doc_holder` 只看 `doc <> None` 的操作（registry.ml），返回最早的持 doc 操作。探针加断言：续接首步后返回的操作 doc≠None、cursor≥1、binding 是 op-14 | **未验证**：未编译、探针未重跑 |
| 口径更正 | 「清掉临时插桩后重建」：dispatch.ml:140,166,428,664 的 stderr `prerr_endline` 仍在（不进 wire，handoff 未写）；「OCaml 探针不跨进程」不准确：它是 fork+execv，只是不过帧层 | 加「stderr 诊断（不进 wire）」一节；更正探针口径 | — |
| 帧层日志 | 磁盘上只有 `/tmp/opencode/b4-rust-regress.log` 的 `native_checkpoint … ok`，`--nocapture` 的字节数行无法复核 | 待窗口：Rust E2E 输出重定向到文件并保留封存包目录 | 待办 |
- **M1 恢复线属主**：import 发布（Prepared）即预留恢复线 id（`Registry.reserved_lines`）；BeginLine 对预留 / 墓碑 id 不走「新线」分支（`invalid_state`）——激活前与真释放后同 id 都必拒，不再静默从 init 建新线；激活操作自身引用恢复线（`operation.line`），线的属主是激活操作所在 scope：无关 scope 的 EndScope Closed 不动它（`release_lines` 只删无操作引用的线），属主 scope 真释放（操作删除）后线与 NR07 索引一起删除，id 墓碑保留。成功路径：激活后关闭无关 scope，首步 parent = 映射前沿，续到 Qed。
- **S1 预登记拒绝的精确回收**：登记前被拒的请求（序号 / 退役 / 预算 / 配对 / 实例非空）在 Registry 锁外、Arena 锁内调 `Arena.discard_rejected ~operation ~seq`：只回收属主 (operation, operation_seq) 与被拒 binding 一致的上传暂存与封存材料（含请求未点名的上传）并释放其输入配额；**同 id 异 seq 的在途操作**（已登记、有自己的上传与 arena 条目）不受影响——`Registry.find_operation` 按完整 binding 查，同 id 异 seq 的请求会落到预登记分支，按 id 回收会清掉在途操作的材料（复核发现，已改）。下载 spool 与 import arena 条目只由登记后的 run_* 产生，预登记拒绝不碰。探针：(op-11, seq 11) 的上传在 op-11/seq-12 请求被拒后原样保留，(11, 11) 自己被拒才回收。按 id 的 `discard_operation` 只用于 scope Closed 的整属主回收。
- **S2 运行期 findlib 插件身份**：见上；实测：真实加载 `nums.cmxs` 副本后观测含该动态插件，副本删除后观测不完整，NC10 以 `checkpoint_validate / partial_known` 拒。
- **S3 无 doc / 歧义恢复线**：`Registry.mainline_doc_holder`（唯一有操作持有 doc 的 Mainline 线；候选 ≠ 1 ⇒ None）是 `locate_context` 与 NN03 `resolve_context` 的唯一查找；恢复线续接前没有 doc 持有者、不是候选，多候选不任选。返回的上下文操作是该线上**最早登记且持有 doc** 的操作——不是登记更早但 doc=None 的激活操作（M1 让它引用恢复线；若返回它，`locate_context` 的 ensure_doc 会按原脚本另建未执行的 doc 并报 cursor 0，`sync_source` 会把恢复线当「主线未执行」标 closing；复核发现，已改）。探针：续接首步后返回的操作 doc≠None、cursor≥1、是续接操作。
- **S4 NC07 回不到 bootstrap**：`Restore.Environment_changed` ⇒ 实例毒化（`Registry.poison`）：拒一切新工作（`invalid_state`），只允许对既有操作查态 / 结束 / 落定；隔离与核停交 M2。导入失败时 NC07 用的 token 不入操作账本：RequestCancel 只落 `stop_requested`、在边界生效，不在 in_state 中途打断。
- **S5 激活等源**：激活核 `imported.binding.source == activation.binding.source`（两个仍登记的不同源也拒）且该源仍登记（Sealed）。
- **S6 边界核取消 / 期限**：导入在每个关键边界核 `stop_requested` 与执行期限，命中即按到达阶段出错误终态（Decode / Validate，`partial_known`），不把迟到结果当准时成功；NC07 根之间也可停。导出 / 观测路由同样核。实测：期限已过的预算在首个边界停；真实控制通道取消落在导入执行期间 ⇒ 错误终态、无 arena。
- **PS36**：授权由 Manager / Driver 在发可信帧之前核；Pet 只核预算 purpose 与 control / attempt 的配对、材料身份与实际兼容——compat 不是授权。

### Entry 的路径模型（已按合同原文对齐，取代此前「Entry ↔ 首个实执行节点」的窄切片）
合同：native-driver §9.3「Boundary 为 entry(lineage) 或 step(lineage, step)，每 path 保 entry 至 frontier 完整已采用 durable 序列」；proof-store §8.1「零步主线只有 entry，frontier=entry」、PS05「parent 为空仅允许 step_seq=1 且原 op 绑定已登记零步根 / 真实原生入口」。因此 **零步 Entry 是原起点（该线已登记的根：`root-<line>`，初始化根状态，无 AST / loc，字节区间 start=end=0，不填假跨度），与 n 个已 ACK 步是不同节点**：n 步 ⇒ n+1 个边界 / 节点，节点 i 的 parent = i-1、节点 0 的 parent = not_applicable。Pet 侧：
- `Product.history_of` 的行 = Entry（节点 = `prefix.root`，须是该线已登记的根——`capture_locked` 逆行到 seq 0 时核 `root_nodes`）+ 每步一行；边界数 ≠ 步数 + 1 即拒。
- `Product.capture` 对行 0 核「节点 = 根、cursor 0」，对行 i>0 核「节点 ≠ 根、= 第 i 步节点、cursor = 步末」；Entry 指向实执行节点、步指向根或错位一律拒（不静默接受）。
- 包内节点 0 = 初始化根状态（`ast = None`）；TOC 的第 i 步符号归节点 i+1。
- `Pet_checkpoint_graph.check_ranges` 与导入侧 `Restore.check_nodes`：只有 index 0 / parent not_applicable 的节点允许 start=end=0 且无 AST；其余节点必须有 AST 与实跨度。
本切片仍只支持起点是初始化根的新线（`capture_locked` 的既有约束）；起点为真实定位节点（prefix-reached 入口）的线留给后续。

### 探针（`checkpoint_probe`，替换了进程内适配器版本）
- 原进程：3 步 ACK → NC10（wire）observation 21,772 B → IR18 角色派生 compat → NC02（wire）requirements（Entry 根 + 3 步）→ 5 个与 ACK 前沿 / 线版本 / scope / 源不符或把 Entry 并入首步的 selection 全部按 history 核实拒（`unsupported_coverage` ×3、`bad_binding` ×2），原线不动 → NC03（wire）manifest 1,583 B + bundle 1,109,710 B → NC04 下载 → 落盘 fsync → 热线续到 Qed → S1（被拒 import 的 1.1 MB 材料精确回收）→ S2（运行期插件身份）→ S4（毒化拒新工作、仍可对账）。
- 新进程 A（aarch64 boot）：NC10 import 观测（空 preload）→ IR19 角色见不匹配 → 导入在兼容性处拒、未解码。
- 新进程 B：NC10 import 观测 → IR19 精确 → 拒 6 个坏 import（缺源 / 坏摘要 / 截断 / 尾随 / 期限 / 取消）→ NC06 导入 3 根 → 激活前同 id begin_line 拒（M1）→ 二次 import 拒 → S5 不同源激活拒 + 错 permit 拒 → 激活 → S3 无 doc 恢复线不是 context 候选 → M1 关闭无关 scope 后续接首步 parent = 映射前沿 → Qed / EOF、内核 opaque 定理、无标记重放 → 释放 mapping 租约、关闭属主 scope → 线与索引删除 → 同 id begin_line 拒（墓碑）。

# C2.2 原生检查点交接（B1 `4db3935`）

## 本批可调用的原生切片

- `Pet_checkpoint_observe.snapshot`：native 初始化前接入 `Coq.Init.load_module` 与 `Coq.Loader.plugin_handler`，记录实际交给 Findlib 的包列表、最终交给 Dynlink 的文件参数以及返回/抛错；在 ordinary 串行点读当前 OCaml ABI 字段、主程序与公开动态 units。日志满时明确标记 `overflow`。这些是 NC01 的局部输入，不能构造 `complete=true` 的 IR18 文档。
- `Pet_checkpoint_export.capture`：对同一 native scope/context/environment 的无别名主线，核实际 line revision、已 ACK 的明确 frontier、执行操作与封存源。沿执行时记录的父边及 Fleche `prev` 对象采集同一脚本从初始化根到前沿的状态、AST 与字节边界。执行边索引不额外保活 doc/state；源换绑、未 ACK、无 witness、跨脚本续接和探索线都不能退化为猜测前沿。这里的本地未决检查不证明 Manager 已封写者或排空借用。
- `Pet_checkpoint_export.encode_prefix`：把真实初始化状态和所有采集步作为一张对象图，一次 `Marshal.to_buffer []` 写入有上限的缓冲；结果是本地帧及有效长度，不复制整包，不改原热 owner。调用方在 Marshal 前后检查实际期限/取消标记；`Cutoff` 只表示本次编码不交付。序列化失败不补 `Closures`、不改共享语义。此本地帧不含 v1 manifest/TOC，不是 `checkpoint_bundle`，未注册下载 lease。

ordinary 上 observe/collect/encode 都仍是未开始的错误终态。import/activate 也已切断旧空 map 成功发布；Arena 的结构检查不能充当导入状态探测。原 request/budget 配对仍然必须通过，错误终态按原 binding 重放，不推断任何 proof 操作停稳。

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

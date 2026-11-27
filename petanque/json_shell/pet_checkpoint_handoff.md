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

## D1 窗口释放后定向验证

1. 在本树编译 `petanque/json_shell/pet_native.exe`，只运行 `petanque/json_shell/test` 的小型既有回归；核普通 Shell 初始化、native loader 回调类型及 B1 cold locate/ACK/query 均不回归。
2. 用真实 Pet 小脚本（至少两个成功步，含 proof 内取样），在测试构建的 ordinary 串行点以实际 `BeginLine`/`PullStep`/`AckStep` 结果调用两个私有入口。断言 pending 时拒绝，ACK 后父边、源摘要/字节范围与两步实际 AST/状态一致；真实加载记录能区分成功和失败，不把静态链接单位或零新增加载伪作新制品。
3. 用同一进程的自生成本地包做测试侧解码，检查有效长度、全部根可读与共享对象；另测根/缓冲不足、切换 source、陈旧 revision、候选前沿、Marshal 返回后 cutoff。实际运行态若含不支持值，记录失败的句子与载荷组合，不放宽 Marshal flags。核错误路径无 spool、无成功终态，原线还能继续 ACK/推进。
4. 检查五个公开分支的真实四通道往返：匹配预算只得到可重读的错误终态；不匹配不占准入序号；仅上传结构合法的 manifest/bundle 不产生 map，也不可激活。接齐上表合同之后再验 Manager 的完整制品链。

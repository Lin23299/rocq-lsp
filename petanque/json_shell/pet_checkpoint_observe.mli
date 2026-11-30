type call =
  | Coq_module of string
  | Findlib_file of string
  (* findlib 包加载：实际加载的包 + 触发它的 Declare ML Module 声明的包名（有则记）。 *)
  | Packages of string list * string option
type event = { call : call; returned : bool; nested : int }

type observation = {
  ocaml_version : string;
  word_size : int;
  big_endian : bool;
  backend : Sys.backend_type;
  os_type : string;
  executable : string;
  main_units : string list;
  public_dynamic_units : string list;
  events : event list;
  overflow : bool;
}

val load_module : string -> unit
(* Fl_dynload 为包解析出的单个文件（与 Coq.Init 初始化相同的 checked_load 接缝）。 *)
val load_findlib_file : string -> unit
val load_plugin : Mltop.PluginSpec.t -> unit

(* 只在 ordinary 串行点调用。局部观察不含已核载荷身份或兼容结论。 *)
val snapshot : unit -> observation

(* init_kernel 在 Coq 初始化返回后调用一次，划分初始化步骤与运行期加载。 *)
val mark_init_done : unit -> unit

(* 根边界：在建根点（Shell.make_doc 返回且 completed 非 Failed）调用；实例级只升一次，
   之后的文档 / 文档内容触发的额外插件加载不重标。 *)
val mark_root_boundary : unit -> unit

(* NC01 root_loads 的值：0 = 实例没有初始化根；≥ 3 = 边界时点 Dynamic 条目的 ordinal 上界
   （embedded 身份项占 0..2）。 *)
val root_loads_bound : unit -> int64

(* 当前 ledger 里 Dynamic 条目的 ordinal 上界（与 root_loads_bound 同一计法；init 未标记 ⇒ None）。
   供探针核对「边界之后的加载不重标」。 *)
val dynamic_count : unit -> int64 option

(* IR18 共享 LoadedArtifactObservation 的原生投影（NC01）：字段全部来自当前
   进程真实运行时事实、本 ledger 与 boot 平台；ledger 溢出、init 未标记、
   任一已加载文件或自身可执行容器身份读不到 ⇒ None（不完整，消费者不得
   判兼容）。不含 U7 受管安装根身份；capabilities 由调用方给真正接线的
   处理器能力。只在 ordinary 串行点调用（会读取实际文件计算 sha256）。 *)
val loaded :
  boot:Ccv_protocol.Types.native_boot_binding -> capabilities:string list -> unit ->
  Ccv_protocol.Types.loaded_artifact_observation option

(* 根边界之后的加载步骤（与 initialization_steps 同形、ordinal 从「初始化 + 根步骤数」起续编）：根集合
   （doc_init 复现，不重放）不含在内；文档触发的 Declare ML Module 在这里以 findlib 包名出现。
   任一文件身份读不到、或账与根边界不一致 ⇒ None。 *)
val steps_after_root : unit -> Ccv_protocol.Types.runtime_init_step list option

(* NC05a：按 IR21 计划执行尚未完成的初始化步骤。当前 ledger 的初始化步骤须是计划的
   真实前缀；每个 resolved 文件先核实际 sha256 / size，加载经同一 ledger，加载后核
   实际产生的文件事件与计划 exact。任一不符 ⇒ Error；已加载部分不能卸载，调用方
   保持新实例隔离。不核安装根 / 受管路径（归 IR20/IR21），不执行 proof source。
   只在 ordinary 串行点调用。 *)
val preload : Ccv_protocol.Types.checkpoint_preload_plan -> (unit, string) result

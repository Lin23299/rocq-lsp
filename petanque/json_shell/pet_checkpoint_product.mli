module T = Ccv_protocol.Types

(* 来自已冻结的 M4 Path / M2 NativeLine 映射与原执行读域记录；不是 wire
   参数，也不是授权凭据。仅支持第一个实执行节点就是已采用 Entry 的单线。 *)
type covered_step = {
  boundary : T.checkpoint_boundary;
  node : T.Id.t;
  cursor : T.U.t;
  read_end : T.U.t;
  saw_eof : bool;
}

type history = {
  rows : covered_step list;
  target : T.Id.t;
  logical_file : string;
}

type error =
  | Bad_binding | Bad_material | Unsupported_coverage | Incompatible
  | Limit | Cutoff | Capture of Pet_checkpoint_export.failure | Marshal_failed of string

type material = private { transfer : T.checkpoint_transfer; bytes : string }
type pair = private {
  manifest : material;
  bundle : material;
  origin : T.native_boot_binding * T.native_budget * T.args_checkpoint_export_encode;
}

val matches_origin : pair -> boot:T.native_boot_binding -> budget:T.native_budget ->
  args:T.args_checkpoint_export_encode -> bool

(* 生产适配器先核真实停稳/借用、IR18 当前性及已登记预算；仅将可信控制材料
   传入。调用方还须核组的 alias 闭包为空、逻辑文件/target 和读域来自同一
   冻结历史，且合同同意首个实执行 Entry 是图根。输出是不可变字节和逐对象
   Ref，尚未登记 NC04 lease 或 PS02/PS27。 *)
val collect :
  boot:T.native_boot_binding -> budget:T.native_budget ->
  request:T.native_request -> args:T.args_checkpoint_export_collect ->
  selection_bytes:string -> compatibility_bytes:string ->
  observe:(unit -> T.loaded_artifact_observation option) -> history:history ->
  cancelled:(unit -> bool) -> (material, error) result

(* marshal_working_bytes 是实际为 buffer + 封存副本预留的额度；共享表、
   根和元数据另占工作内存，不从此整数推导域已生效。 *)
val encode :
  boot:T.native_boot_binding -> budget:T.native_budget ->
  request:T.native_request -> args:T.args_checkpoint_export_encode ->
  plan_bytes:string -> requirements_bytes:string -> compatibility_bytes:string ->
  observe:(unit -> T.loaded_artifact_observation option) -> history:history ->
  cancelled:(unit -> bool) -> marshal_working_bytes:int64 -> (pair, error) result

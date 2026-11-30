type error =
  | Stopped                     (* 根之间核到取消 / 期限：本次不交付 *)
  | Graph of string             (* 包结构与 manifest 不一致 *)
  | Source of string            (* 节点引用的源不在 retained 集合 / 区间越界 *)
  | Root_access of int          (* NC07：第 i 个根无法作为当前 Rocq 状态访问 *)
  | Environment_changed of int  (* NC07：第 i 个根 unfreeze 期间加载 ledger / Summary 变化 *)
  | Limit                       (* 根数达到或超过预算 root_count *)
  | Unsupported of string       (* 多线 / 别名等本切片不接受的形状 *)

type restored = private {
  map : Ccv_protocol.Types.checkpoint_import_map;
  nodes : (Ccv_protocol.Types.Id.t * Coq.State.t) array;   (* 按 meta index *)
  frontier_node : Ccv_protocol.Types.Id.t;                 (* manifest 末边界对应的新 node id *)
  frontier : Coq.State.t;                 (* 该节点的真实 state *)
  index : Pet_checkpoint_history.index;
  line : Ccv_protocol.Types.Id.t;
}

(* NC06 内核 + NC07。前置由调用方以可信来源完成：材料全长/摘要、compat 与当前
   NC01 观测逐字段一致、manifest/requirements/plan 交叉引用、format.decode 帧
   检查；sources 是 NB05 已登记并与 manifest 描述符逐项相等的 retained 源原字节。
   bootstrap 是新实例的真实初始化根状态。成功结果尚未发布：NC08 才向 Registry
   登记线与历史索引。token 为普通可取消 token；在 ordinary 串行点调用。 *)
val restore :
  token:Coq.Limits.Token.t -> bootstrap:Coq.State.t ->
  boot:Ccv_protocol.Types.native_boot_binding -> cache:Ccv_protocol.Types.Id.t ->
  binding:Ccv_protocol.Types.op_binding -> context:Ccv_protocol.Types.Id.t ->
  group:Ccv_protocol.Types.Id.t -> manifest_ref:Ccv_protocol.Types.artifact_ref ->
  manifest:Ccv_protocol.Types.checkpoint_coverage_manifest ->
  graph:Pet_checkpoint_format.packed_graph ->
  sources:(Ccv_protocol.Types.checkpoint_source_identity * string) list ->
  root_cap:int64 -> should_stop:(unit -> bool) -> (restored, error) result

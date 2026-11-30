module T = Ccv_protocol.Types

(* 须持 Registry 锁且尚未更新 op.parent/cursor。记录不等于 ACK。 *)
val record_step_locked :
  Pet_registry.operation -> seq:int64 -> node:T.Id.t -> stop:int64 ->
  Fleche.Doc.Node.t -> unit

type failure = Unavailable | Busy | Limit | Cutoff | Marshal_failed of string

type packed_step = private {
  node : string;
  parent : string;
  start : int64;
  stop : int64;
  state : Coq.State.t;
  ast : Coq.Ast.t;
}

type prefix = private {
  root : string;
  root_state : Coq.State.t;
  source : string;
  source_digest : string;
  source_bytes : int;
  steps : packed_step array;
}

(* 前沿 doc 的读域（NR05 / NB08 口径）：read_end = 下一未验证字节起点，无则最后
   节点末端；saw_eof = 前沿 doc 已 completed。 *)
type horizon = { read_end : int64; saw_eof : bool }

(* 只在 ordinary 执行线程调用，不是 Manager 的冻结/准入证据。prefix
   持有实际状态；调用方不得跨此次同步采集长期保留。 *)
val capture :
  binding:T.op_binding -> line:T.Id.t -> revision:int64 -> frontier:T.Id.t ->
  root_cap:int64 -> (prefix, failure) result

(* 同一次采集读取各已 ACK 节点执行时记录的 AST 符号与前沿读域；不重新执行。 *)
val capture_with_symbols :
  binding:T.op_binding -> line:T.Id.t -> revision:int64 -> frontier:T.Id.t ->
  root_cap:int64 -> (prefix * Lang.Ast.Info.t list option array * horizon, failure) result

(* byte_cap 限制目标 buffer；should_stop 在普通执行线程检查取消/绝对期限，
   不保证 Marshal 中可中断。只有 [0, used) 是本地包；没有 wire loader。 *)
val encode_prefix :
  binding:T.op_binding -> line:T.Id.t -> revision:int64 -> frontier:T.Id.t ->
  root_cap:int64 -> byte_cap:int64 -> should_stop:(unit -> bool) ->
  (bytes * int, failure) result

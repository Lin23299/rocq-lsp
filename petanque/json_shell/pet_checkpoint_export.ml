(* 仅供 native 内部试验的无别名单线、单脚本切片。保留 B1 状态对象，
   不执行句子、不重建文档、不产生可提交给 Manager 的 ArtifactRef。 *)
module T = Ccv_protocol.Types
module Registry = Pet_registry

module Journal = Ephemeron.K1.Make (struct
  type t = Registry.operation
  let equal a b = a == b
  let hash (op : t) = Hashtbl.hash (T.U.get (T.op_seq op.binding))
end)

type edge = {
  node : T.Id.t;
  parent : T.Id.t;
  start : int64;
  stop : int64;
  witness : Fleche.Doc.Node.t Weak.t;
}

let journal = Journal.create 17

(* 须持 Registry 锁。日志不额外保活 operation/doc/node；超过日志上限的
   前沿无法采集，不截断为一个假完整的包。ACK 门在采集时再核。 *)
let record_step_locked (op : Registry.operation) ~seq ~node ~stop executed =
  if seq > 0L && seq <= 65536L then begin
    let edges =
      match Journal.find_opt journal op with
      | Some edges -> edges
      | None ->
          let edges = Hashtbl.create 7 in
          Journal.replace journal op edges;
          edges
    in
    let witness = Weak.create 1 in
    Weak.set witness 0 (Some executed);
    Hashtbl.replace edges seq { node; parent = op.parent; start = op.cursor; stop; witness }
  end

type failure = Unavailable | Busy | Limit | Cutoff | Marshal_failed of string

type packed_step = {
  node : string;
  parent : string;
  start : int64;
  stop : int64;
  state : Coq.State.t;
  ast : Coq.Ast.t;
}

type prefix = {
  root : string;
  root_state : Coq.State.t;
  source : string;
  source_digest : string;
  source_bytes : int;
  steps : packed_step array;
}

(* 前沿 doc 的读域：read_end = 下一未验证字节（保守高水位），saw_eof = 已到 EOF。 *)
type horizon = { read_end : int64; saw_eof : bool }

let ( let* ) = Result.bind
let require b failure = if b then Ok () else Error failure

(* doc.nodes 以最新节点在前；头部可能有初始化反馈节点（doc_init 的警告，ast = None，
   不是已执行步，fcil 无 serlib 时就有 7 条）。只按带 AST 的节点计步：前沿必须是
   最近 count 个已执行步之一，反馈节点既不占位也不打断计数。 *)
let rec member_within count node = function
  | [] -> false
  | head :: tail when count > 0L ->
      if head == node then true
      else match Fleche.Doc.Node.ast head with
        | Some _ -> member_within (Int64.pred count) node tail
        | None -> member_within count node tail
  | _ -> false

(* 第一个已执行步之前只允许初始化反馈节点（ast = None；它们不执行文本、不是步）。
   前驱一旦是带 AST 的节点，所选前沿就不是从根起的完整前缀。 *)
let rec feedback_chain = function
  | None -> true
  | Some node -> Fleche.Doc.Node.ast node = None && feedback_chain node.Fleche.Doc.Node.prev

(* 从已 ACK 的真实前沿逆行；每一条边同时核 B1 索引、原操作及 Fleche
   prev 对象。源换绑、跨脚本续接、fork/select 的候选前沿均不猜。 *)
let capture_locked ~binding ~line ~revision ~frontier ~root_cap =
  let* line_state = match Registry.find_line line with
    | Some s -> Ok s | None -> Error Unavailable in
  let* () = require
      (line_state.kind = Registry.Mainline && line_state.group = None
       && line_state.revision = revision && line_state.frontier = frontier) Unavailable in
  let* (op, seq, stop) =
    match Hashtbl.find_opt Registry.step_nodes (T.Id.get frontier) with
    | Some (b, seq, stop) ->
        (match Registry.find_operation b with
         | Some op -> Ok (op, seq, stop) | None -> Error Unavailable)
    | None -> Error Unavailable in
  let context, scope, environment = T.op_binding_line_owner binding in
  (* 发起采集的 export 操作自身按构造处于 Executing，不计入在途；同 scope 的其它
     操作若有未 ACK 步 / 中断快照 / 在途执行 / 退役中 ⇒ 忙，不猜前沿。 *)
  let busy = ref false in
  Registry.iter_operations (fun (candidate : Registry.operation) ->
      let _, owner, _ = T.op_binding_line_owner candidate.binding in
      if owner = scope && not (T.op_binding_equal candidate.binding binding)
         && (candidate.pending <> None || candidate.interrupt_snapshot <> None
             || candidate.state = Registry.Executing || candidate.state = Registry.WaitAck
             || candidate.state = Registry.Retiring)
      then busy := true);
  let* () = require (not !busy && not op.stop_requested && op.state <> Registry.Retiring) Busy in
  let* () = require
      (T.op_binding_line_owner op.binding = (context, scope, environment)
       && op.line = line && op.parent = frontier && op.cursor = stop
       && op.acked_through = seq && op.line_revision = revision
       && T.U.get op.expected_revision = 0L && revision = seq
       && op.source = T.op_binding_source op.binding
       && op.source = T.op_binding_source binding && Stdlib.Option.is_none op.root_state) Unavailable in
  (* 初始化根也计入 root cap。 *)
  let* () = require (seq > 0L && seq < root_cap && seq <= 65536L) Limit in
  (* 读域以「所选前沿」的 cursor 为准：walk 逆行会改写 stop。 *)
  let frontier_stop = stop in
  let* doc = match op.doc with Some doc -> Ok doc | None -> Error Unavailable in
  let* (raw, digest) = match Registry.find_source (T.Id.get op.source) with
    | Some { data = Registry.Sealed raw; expected_digest; _ } -> Ok (raw, expected_digest)
    | _ -> Error Unavailable in
  let* () = require (doc.contents.raw = raw && doc.contents.text = raw) Unavailable in
  let* edges = match Journal.find_opt journal op with
    | Some edges -> Ok edges | None -> Error Unavailable in
  let size = String.length raw in
  let rec walk seq node stop next acc =
    if seq = 0L then
      let* () = require (stop = 0L && feedback_chain next
        && Hashtbl.find_opt Registry.root_nodes (T.Id.get node) = Some line) Unavailable in
      let steps, infos = List.split acc in
      let horizon = Pet_source_prefix.horizon_of doc (Int64.to_int frontier_stop) in
      Ok ({ root = T.Id.get node; root_state = doc.root; source = T.Id.get op.source;
            source_digest = digest; source_bytes = size; steps = Array.of_list steps },
          Array.of_list infos,
          { read_end = Int64.of_int horizon.Pet_source_prefix.read_end;
            saw_eof = horizon.Pet_source_prefix.saw_eof })
    else
      match Hashtbl.find_opt edges seq, Hashtbl.find_opt Registry.step_nodes (T.Id.get node) with
      | Some edge, Some (b, s, e)
        when edge.node = node && edge.stop = stop && edge.start >= 0L && edge.start < stop
             && stop <= Int64.of_int size && T.op_binding_equal b op.binding && s = seq && e = stop ->
          (match Weak.get edge.witness 0 with
           | Some n ->
               let state = Fleche.Doc.Node.state n in
               let linked = match acc, next, line_state.frontier_state with
                 | [], _, Some tip -> tip == state && member_within seq n doc.nodes
                 | _ :: _, Some expected, _ -> expected == n
                 | _ -> false in
               (match Fleche.Doc.Node.ast n with
                | Some ast when linked && Int64.of_int n.range.end_.offset = stop ->
                    let step : packed_step =
                      { node = T.Id.get node; parent = T.Id.get edge.parent;
                        start = edge.start; stop; state; ast = ast.v } in
                    walk (Int64.pred seq) edge.parent edge.start n.prev ((step, ast.ast_info) :: acc)
                | _ -> Error Unavailable)
           | None -> Error Unavailable)
      | _ -> Error Unavailable
  in
  walk seq frontier stop None []

let capture_with_symbols ~binding ~line ~revision ~frontier ~root_cap =
  Registry.with_tables (fun () -> capture_locked ~binding ~line ~revision ~frontier ~root_cap)

let capture ~binding ~line ~revision ~frontier ~root_cap =
  Result.map (fun (prefix, _, _) -> prefix)
    (capture_with_symbols ~binding ~line ~revision ~frontier ~root_cap)

(* 只在 ordinary 串行点调用；不持账本锁运行 Marshal。整图一次编码，
   保留根与各步之间的 OCaml 共享，不含 doc/env/Registry。此私有格式
   没有 v1 manifest/TOC；不得经 checkpoint_blob 下载或送 PS27。 *)
let encode_prefix ~binding ~line ~revision ~frontier ~root_cap ~byte_cap ~should_stop =
  let check () = require (not (should_stop ())) Cutoff in
  let* () = check () in
  let* () = require (byte_cap > 0L && byte_cap <= Int64.of_int Sys.max_string_length) Limit in
  let* prefix = capture ~binding ~line ~revision ~frontier ~root_cap in
  let* () = check () in
  let buf = Bytes.create (Int64.to_int byte_cap) in
  let* () = check () in
  let result =
    match Marshal.to_buffer buf 0 (Bytes.length buf) ("pet-local-prefix", prefix) [] with
    | used -> Ok used
    | exception (Failure reason | Invalid_argument reason) -> Error (Marshal_failed reason) in
  let* () = check () in
  let* used = result in
  (* 返回有效长度而非复制一份 spool；尾部未使用字节不是制品。 *)
  Ok (buf, used)

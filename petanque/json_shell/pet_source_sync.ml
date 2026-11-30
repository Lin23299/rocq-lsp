(* 源码同步(spec §2 / NN03, devlog 六项 #2)。
   职责：SyncSource 的 prepare 六步(核验/幂等/拒绝与未知区分/同内容 no-op 完整
   线表/变化 retain+逐线回收/context revision+1/line_updates 封存与原子映射发布)、
   RETIRING 未决语义(context 有 pending 步 ⇒ 不发终态, 同 binding 续调)、以及
   view 通道的 line_updates spool 服务(pull/ack/release)。
   不承诺的事：本批单 context 近似——context 载体取第一条 Mainline 线及其
   BeginLine 操作(与 pet_native.locate_context_line 同款查找), 多 context 挂钩
   留待后续 item；不伪造保留前缀(句界由 Fleche 官方 check 的真实节点决定)；
   spool 是 $TMPDIR 下本进程私有易失材料, 真实清理(unlink)后才报 Released。
   锁序约定：本模块锁 → Registry 锁, 禁止反序(pet_native 路由不持 Registry 锁
   调用本模块)。 *)

module T = Ccv_protocol.Types
module S = Ccv_protocol.Strict_json
module Registry = Pet_registry
module Shell = Petanque_shell.Shell
module Prefix = Pet_source_prefix

let get = function Ok value -> value | Error _ -> invalid_arg "pet_source_sync"
let uint value = get (T.U.make value)
let id_value value = get (T.Id.make value)

(* —— 状态(全部在模块锁内访问)—— *)

type context_state = {
  mutable revision : int64;                       (* context 版本；变更 +1 *)
  mutable sync_in_progress : T.op_binding option; (* 在途同步(Retiring 续调期间保留) *)
}

type spool = {
  view : T.Id.t;
  operation : T.Id.t;                      (* 属主操作 id(binding.operation_id) *)
  digest_hex : string;                     (* 全文 SHA-256(64 小写 hex) *)
  bytes : int;                             (* 全文字节数 *)
  path : string;                           (* temp 文件路径；release 后已 unlink *)
  mutable offset : int64;                  (* 已确认偏移 *)
  mutable seq : int64;                     (* 最后确认块 seq；0 = 从未确认 *)
  mutable pending : (int64 * int64 * string) option; (* (seq, end_offset, text) *)
  mutable released : bool;
}

let lock = Mutex.create ()

(* boot 绑定(make_native_line_update_document / 视图配额用), serve() 时注入。 *)
let boot_ref : T.native_boot_binding option ref = ref None

let contexts : (string, context_state) Hashtbl.t = Hashtbl.create 7
let spools : (string, spool) Hashtbl.t = Hashtbl.create 7

(* C4.1：一次 NN03 只登记一份字节前缀（rmcp-27）。键是
   (new_source, old_source)，与 CheckpointAliasFact 的
   (source, ancestor_source) 同粒度；不登记节点身份，节点凭据归 checkpoint
   boundary/node table。模块锁内访问。 *)
type source_alias = {
  alias_unchanged_prefix_end : int64;
  alias_publication : T.Id.t;
}
(* 结构化 (source, ancestor) 键：Id 允许 NUL，不能用字符串拼接做单射。 *)
let aliases : ((string * string), source_alias) Hashtbl.t = Hashtbl.create 7
let alias_key source ancestor = (T.Id.get source, T.Id.get ancestor)
let alias_equal a ~(prefix_end : int64) ~publication =
  a.alias_unchanged_prefix_end = prefix_end
  && T.Id.get a.alias_publication = T.Id.get publication
(* 调用方须持模块锁。同键同内容幂等；不同内容返回 true，由调用方在
   Registry 图提交前拒绝。 *)
let alias_conflict_locked ~source ~ancestor ~(prefix_end : int64) ~publication =
  if T.Id.get source = T.Id.get ancestor || Int64.compare prefix_end 0L <= 0 then false
  else match Hashtbl.find_opt aliases (alias_key source ancestor) with
    | None -> false
    | Some a -> not (alias_equal a ~prefix_end ~publication)
(* 仅在 alias_conflict_locked 为 false（或同内容）后调用。 *)
let remember_alias_locked ~source ~ancestor ~(prefix_end : int64) ~publication =
  if T.Id.get source <> T.Id.get ancestor && Int64.compare prefix_end 0L > 0 then begin
    let key = alias_key source ancestor in
    match Hashtbl.find_opt aliases key with
    | None -> Hashtbl.add aliases key { alias_unchanged_prefix_end = prefix_end; alias_publication = publication }
    | Some a when alias_equal a ~prefix_end ~publication -> ()
    | Some _ -> () (* 预检已拒绝；保留首条，避免发布后覆盖 *)
  end

(* 该操作名下未 release 的 line_updates spool 数（item 5 EndScope 借用枚举用；
   本模块锁内）。 *)
let unreleased_views ~operation =
  Mutex.lock lock;
  Fun.protect
    ~finally:(fun () -> Mutex.unlock lock)
    (fun () ->
       let count = ref 0 in
       Hashtbl.iter
         (fun _ (s : spool) ->
            if not s.released && T.Id.get s.operation = T.Id.get operation then
              incr count)
         spools;
       !count)

(* 该 context 的同步记账版本（NN01 locate 的 expected_context.rev 核的是它：变化同步
    后 context 版本 +1 而主线线版本不变；无记账 ⇒ None，调用方按首次播种口径以
    主线线版本核对）。本模块锁内；调用方不得持 Registry 锁（锁序 Sync→Registry）。 *)
let context_revision ~context =
  Mutex.lock lock;
  Fun.protect
    ~finally:(fun () -> Mutex.unlock lock)
    (fun () ->
       match Hashtbl.find_opt contexts (T.Id.get context) with
       | Some state -> Some state.revision
       | None -> None)

let uri_counter = ref 0

let init ~boot =
  boot_ref := Some boot;
  Hashtbl.reset contexts;
  Hashtbl.reset spools;
  Hashtbl.reset aliases

(* C4.2/NC02 读取入口：键与 CheckpointAliasFact 同粒度；返回 None 表示无 alias。 *)
let alias_of ~source ~ancestor =
  Mutex.lock lock;
  Fun.protect
    ~finally:(fun () -> Mutex.unlock lock)
    (fun () -> Hashtbl.find_opt aliases (alias_key source ancestor))

(* 诊断/定向探针：读取某 operation 的 line_updates spool 原字节。 *)
let spool_text ~operation =
  Mutex.lock lock;
  Fun.protect
    ~finally:(fun () -> Mutex.unlock lock)
    (fun () ->
       let found = ref None in
       Hashtbl.iter
         (fun _ (s : spool) ->
            if not s.released && T.Id.get s.operation = T.Id.get operation then
              found := Some s)
         spools;
       match !found with
       | None -> None
       | Some s ->
           let ic = open_in_bin s.path in
           Fun.protect
             ~finally:(fun () -> close_in_noerr ic)
             (fun () -> Some (really_input_string ic s.bytes)))

let fresh_uri () =
  incr uri_counter;
  Lang.LUri.of_string
    (Format.asprintf "file:///tmp/ccv_sync_%d_%d.v" (Unix.getpid ()) !uri_counter)
  |> Lang.LUri.File.of_uri |> get

(* —— Registry 投影辅助(须在 with_tables 内调用)—— *)

(* context 归属：一条线的全部操作必须属于同一 context；无操作或跨 context
   都是无法隔离的生产输入，必须在产生图/文档前拒绝。 *)
type line_owner = Owner of string | No_owner | Mixed_owner

let line_owner line_key =
  let seen = ref None and mixed = ref false in
  Registry.iter_operations (fun op ->
      if T.Id.get op.line = line_key then
        match T.op_binding_line_owner op.binding with
        | ctx, _, _ ->
            let current = T.Id.get ctx in
            (match !seen with
             | None -> seen := Some current
             | Some known when String.equal known current -> ()
             | Some _ -> mixed := true));
  if !mixed then Mixed_owner
  else match !seen with Some ctx -> Owner ctx | None -> No_owner

(* 该线最早登记且**持有 doc** 的操作（operations 列表新→旧，取最后一次命中）。
   线上登记更早但不持 doc 的操作（如引用恢复线的 checkpoint 激活操作：doc=None、
   cursor=0）不能当上下文操作——否则 locate 会为它按原脚本另建未执行的 doc 并报
   cursor 0、sync 会把恢复线当成「主线未执行」。没有任何操作持 doc 时回最早登记的
   操作（由调用方按 doc=None 的既有口径处理）。 *)
let context_op_for_line line_key =
  let found = ref None and holding = ref None in
  Registry.iter_operations (fun op ->
      if T.Id.get op.line = line_key then begin
        found := Some op;
        if op.doc <> None then holding := Some op
      end);
  match !holding with Some op -> Some op | None -> !found

(* carrier 按请求 context 选择：只考虑该 context 的 Mainline；多候选取最早
   登记的操作，同序不同线视为歧义并拒绝。 *)
let resolve_context context_id =
  let target = T.Id.get context_id in
  let best = ref None and ambiguous = ref false in
  Registry.iter_lines (fun key state ->
      if state.kind = Registry.Mainline then
        match line_owner key with
        | Owner ctx when String.equal ctx target -> (
            match context_op_for_line key with
            | Some op ->
                let seq = T.U.get (T.op_seq op.binding) in
                (match !best with
                 | None -> best := Some (seq, key, op)
                 | Some (best_seq, _, _) when seq < best_seq ->
                     best := Some (seq, key, op);
                     ambiguous := false
                 | Some (best_seq, best_key, _) when seq = best_seq && not (String.equal key best_key) ->
                     ambiguous := true
                 | Some _ -> ())
            | None -> ())
        | Owner _ | No_owner | Mixed_owner -> ());
  match !best with
  | Some (_, key, op) when not !ambiguous -> Some (key, op)
  | _ -> None

(* 只枚举请求 context 的公开线；发现无操作/跨 context 的线即返回该线 key，
   由调用方在 build_materials 之前拒绝。 *)
let public_lines context_id =
  let target = T.Id.get context_id in
  let rows = ref [] and missing = ref None in
  Registry.iter_lines (fun key state ->
      match line_owner key with
      | Owner ctx when String.equal ctx target ->
          rows := (key, state.revision, state.frontier) :: !rows
      | Owner _ -> ()
      | No_owner | Mixed_owner ->
          if !missing = None then missing := Some key);
  match !missing with
  | Some key -> `Error key
  | None -> `Ok (List.sort (fun (a, _, _) (b, _, _) -> String.compare a b) !rows)

(* 该 context 是否有未决步(pending receipt 或执行中的操作占 doc)。 *)
let has_unsettled_work context_id =
  let unsettled = ref false in
  Registry.iter_operations (fun op ->
      if not !unsettled then
        let active = op.pending <> None || op.state = Registry.Executing in
        if active then
          match T.op_binding_line_owner op.binding with
          | ctx, _, _ -> if T.Id.get ctx = T.Id.get context_id then unsettled := true);
  !unsettled

let retiring_status header binding stop_requested =
  T.make_retiring_status header binding
    ~highest_seen:(uint !Registry.highest_seen)
    ~retired_through:(uint !Registry.retired_through)
    ~stop_requested

(* —— prepare 材料(模块锁内、Registry 锁外构建；失败即弃, context 不动)—— *)

type snapshot = {
  context : T.Id.t;
  ctx_key : string;
  ctx_rev : int64;                         (* 快照时 context 版本 *)
  line_key : string;                       (* 主线线 key(context 载体) *)
  line_rev : int64;
  line_frontier : T.Id.t;
  lines : (string * int64 * T.Id.t) list;  (* 按 line ID 排序的公开线投影 *)
  node_records : (int64 * int64 * T.Id.t * T.Id.t) list; (* 该线实际节点(start,stop,node,source) *)
  sync_op : Registry.operation;            (* 本 binding 的 aux 操作 *)
  context_op : Registry.operation;         (* 主线操作(doc 持有者) *)
  old_raw : string;
  new_raw : string;
  publication : T.Id.t;
  budget : T.native_budget;
}

type materials = {
  changed : bool;
  doc : Fleche.Doc.t;
  prefix_end : int;
  carrier_open : bool;                     (* carrier 前沿是否实际落在保留前缀内 *)
  closing : (string * int64) list;         (* 回收线 (key, before_rev), 发布时 +1 *)
  last_retained : (int * int * T.Id.t) option; (* 最后保留的实际节点(start,end,node) *)
  doc_bytes : string;
  digest_hex : string;
  digest : T.Digest.t;
  path : string;
  view : T.Id.t;
  after_ctx_rev : int64;
  reclaim : T.Id.t;
}

(* 保留前缀的实际节点：只认 pet_native 每步记下的 node id 与字节区间，
   不按 node-<line>-<k> 拼串；跨 operation 的节点都在同一线账本里。 *)
let source_is ~source (_, _, _, src) = T.Id.get src = T.Id.get source

let carrier_frontier_end snap ~source =
  let frontier = T.Id.get snap.line_frontier in
  let root = Format.asprintf "root-%s" snap.line_key in
  if String.equal frontier root then Some 0L
  else
    List.fold_left
      (fun acc (_, stop, node, src) ->
         match acc with
         | Some _ -> acc
         | None ->
             if T.Id.get node = frontier && T.Id.get src = T.Id.get source
             then Some stop else None)
      None snap.node_records

(* 实际节点选择：按 stop 取前缀内最后一个；records 可跨 operation 混合，
   source 过滤保证不跨源代际。 *)
let select_last_retained ~source ~prefix_end records =
  let limit = Int64.of_int prefix_end in
  List.fold_left
    (fun acc (start, stop, node, src) ->
       if source_is ~source (start, stop, node, src)
          && Int64.compare stop limit <= 0 then
         match acc with
         | None -> Some (start, stop, node)
         | Some (_, best_stop, _) when Int64.compare stop best_stop > 0 ->
             Some (start, stop, node)
         | _ -> acc
       else acc)
    None records

let last_retained_node snap ~source prefix_end =
  select_last_retained ~source ~prefix_end snap.node_records

(* spool 文件写入：写失败返回 None(调用方按拒绝处理, 不留半成品)。 *)
let write_spool_file bytes =
  let path = try Filename.temp_file "ccv_line_updates" "" with _ -> "" in
  if path = "" then None
  else
    let written =
      try
        let oc = open_out_bin path in
        Fun.protect
          ~finally:(fun () -> close_out_noerr oc)
          (fun () ->
             output_string oc bytes;
             flush oc;
             true)
      with _ -> false
    in
    if written then Some path
    else begin
      (try Unix.unlink path with _ -> ());
      None
    end

let build_materials header binding (snap : snapshot) ~old_source ~new_source =
  match !boot_ref with
  | None ->
      (* init 未注入 boot：无法构造线表文档, 拒绝口径(可重试)。 *)
      `Rejected T.invalid_input
  | Some boot -> (
      (* retain：原子 token(同步不是可取消的执行步)。 *)
      let token = Coq.Limits.create_atomic () in
      let old_doc =
        match snap.context_op.doc with
        | Some doc -> doc
        | None ->
            (* 主线尚未执行过：从旧源建初始 doc(只建不执行, retain 自 bump 起)。 *)
            Shell.make_doc ~token ~uri:(fresh_uri ()) ~raw:snap.old_raw
      in
      let result =
        Prefix.retain ~token ~env:old_doc.Fleche.Doc.env
          ~uri:old_doc.Fleche.Doc.uri ~old_raw:snap.old_raw ~old_doc
          ~new_raw:snap.new_raw
      in
      (* 线表逐线(spec §2 步骤 5)：只有 carrier 前沿的实际节点落在保留前缀内
         才 before=after；否则该线 closing(Retiring, frontier 保留原值, 版本 +1)。
         节点身份取自 pet_native 的步进账本，跨 operation 覆盖。 *)
      let carrier_end = carrier_frontier_end snap ~source:old_source in
      let carrier_open =
        (not result.changed)
        || match carrier_end with
           | Some stop -> Int64.compare stop (Int64.of_int result.prefix_end) <= 0
           | None -> false
      in
      let last_retained =
        match last_retained_node snap ~source:old_source result.prefix_end with
        | Some (start, stop, node) ->
            Some (Int64.to_int start, Int64.to_int stop, node)
        | None -> None
      in
      let closing = ref [] in
      let changes =
        List.map
          (fun (key, rev, frontier) ->
             let line_id = id_value key in
             let retained_line =
               (not result.changed)
               || (String.equal key snap.line_key && carrier_open)
             in
             if retained_line then
               get
                 (T.make_native_line_change ~line:line_id
                    ~before_revision:(uint rev) ~after_revision:(uint rev)
                    ~frontier:(T.FKnown frontier) ~state:T.LineOpen)
             else begin
               closing := (key, rev) :: !closing;
               get
                 (T.make_native_line_change ~line:line_id
                    ~before_revision:(uint rev) ~after_revision:(uint (Int64.succ rev))
                    ~frontier:(T.FKnown frontier) ~state:T.LineRetiring)
             end)
          snap.lines
      in
      let after_ctx_rev =
        if result.changed then Int64.succ snap.ctx_rev else snap.ctx_rev
      in
      let document =
        get
          (T.make_native_line_update_document ~boot ~binding ~context:snap.context
             ~old_source ~new_source ~before_context_revision:(uint snap.ctx_rev)
             ~after_context_revision:(uint after_ctx_rev)
             ~unchanged_prefix_end:(uint (Int64.of_int result.prefix_end)) changes)
      in
      let doc_bytes =
        get (T.encode_native_line_update_document S.message_limits document)
      in
      let total = Int64.of_int (String.length doc_bytes) in
      let output_cap = T.U.get (T.budget_output_bytes snap.budget) in
      let view_cap = T.U.get (T.boot_view_quota boot) in
      if total <= 0L || total > output_cap || total > view_cap then `Rejected T.Capacity
      else
        match write_spool_file doc_bytes with
        | None -> `Rejected T.Capacity
        | Some path ->
            let digest_hex = S.sha256 doc_bytes in
            let view =
              id_value
                (Format.asprintf "view-%s-%Ld"
                   (T.Id.get (T.op_binding_operation binding))
                   (T.U.get (T.op_seq binding)))
            in
            let reclaim =
              id_value
                (Format.asprintf "reclaim-sync-%s"
                   (T.Id.get (T.op_binding_operation binding)))
            in
            `Built
              { changed = result.changed; doc = result.doc;
                prefix_end = result.prefix_end; carrier_open;
                closing = !closing; last_retained; doc_bytes; digest_hex;
                digest = get (T.Digest.make digest_hex); path; view;
                after_ctx_rev; reclaim })

(* —— prepare 主入口(spec §2 六步；自取模块锁, 锁序 模块锁→Registry 锁)—— *)

let prepare_locked ~header ~binding ~context ~expected_ctx ~expected_rev ~old_source
    ~new_source ~publication =
  Mutex.lock lock;
  Fun.protect
    ~finally:(fun () -> Mutex.unlock lock)
    (fun () ->
       let reject code =
         `Reply (T.make_protocol_error header code T.not_admitted T.fact_unknown)
       in
       (* 步骤 1/2/3：核验、幂等、拒绝与新试区分(Registry 锁内, 只读)。 *)
       let phase_one =
         Registry.with_tables (fun () ->
             match Registry.find_operation binding with
             | Some { aux = Some aux; _ } ->
                 (* 幂等：同 binding 已有 aux ⇒ 原样重放原事实。 *)
                 `Reply (T.locator_reply header aux)
             | Some sync_op -> (
                 match resolve_context context with
                 | None -> reject T.invalid_input
                 | Some (line_key, context_op) -> (
                     let binding_ctx =
                       match T.op_binding_line_owner binding with
                       | ctx, _, _ -> ctx
                     in
                     if T.Id.get binding_ctx <> T.Id.get context then
                       reject T.invalid_input
                     else if T.Id.get expected_ctx <> T.Id.get context then
                       (* Rust 前置同款：expected_context.id == context。 *)
                       reject T.invalid_input
                     else
                       match
                         Registry.source_bytes old_source,
                         Registry.source_bytes new_source
                       with
                       | Some old_raw, Some new_raw -> (
                           match Registry.find_budget (T.op_binding_budget binding) with
                           | None -> reject T.invalid_input
                           | Some budget
                             when T.U.get (T.budget_output_bytes budget) <= 0L ->
                               (* Rust 前置同款：output_bytes>0。entry_uses_budget
                                  已在路由 admit_new 核对。 *)
                               reject T.invalid_input
                           | Some budget -> (
                               let ctx_key = T.Id.get context in
                               let ctx_state =
                                 match Hashtbl.find_opt contexts ctx_key with
                                 | Some state -> state
                                 | None -> (
                                     (* 首次见到该 context：以主线线版本播种记账。 *)
                                     match Registry.find_line (id_value line_key) with
                                     | Some line ->
                                         let state =
                                            { revision = Registry.initial_context_revision context ~line_revision:line.revision;
                                             sync_in_progress = None }
                                         in
                                         Hashtbl.add contexts ctx_key state;
                                         state
                                     | None -> assert false)
                               in
                               if ctx_state.revision <> T.U.get expected_rev then
                                 reject T.StaleRevision
                               else if T.Id.get old_source
                                       <> T.Id.get context_op.source then
                                 (* 旧 source 不是登记在案的 context 源。 *)
                                 reject T.invalid_input
                               else
                                 match ctx_state.sync_in_progress with
                                 | Some other
                                   when not (T.op_binding_equal other binding) ->
                                     `Reply
                                       (T.make_protocol_error header T.BindingConflict
                                          T.ExistingOperation T.fact_unknown)
                                 | _ -> (
                                     match public_lines context with
                                     | `Error _ -> reject T.invalid_input
                                     | `Ok lines ->
                                     match
                                       List.find_opt
                                         (fun (key, _, _) -> key = line_key)
                                         lines
                                     with
                                     | None -> reject T.invalid_input
                                     | Some (_, line_rev, line_frontier) ->
                                         let snapshot =
                                           { context; ctx_key;
                                             ctx_rev = ctx_state.revision; line_key;
                                             line_rev; line_frontier; lines;
                                             node_records = Registry.line_nodes line_key;
                                             sync_op;
                                             context_op; old_raw; new_raw; publication; budget }
                                         in
                                         (* 步骤 7：RETIRING 未决语义——context 有
                                            pending/执行中 ⇒ 不发终态, 同 binding
                                            续调至完成(devlog/Rust 的 Retiring 分支)。 *)
                                         if has_unsettled_work context then begin
                                           ctx_state.sync_in_progress <- Some binding;
                                           sync_op.state <- Registry.Retiring;
                                           `Reply
                                             (retiring_status header binding
                                                sync_op.stop_requested)
                                         end
                                          else `Prepare (snapshot, ctx_state))))
                       | _ ->
                           (* 旧/新源材料缺失(未 sealed)：拒绝口径(可重试)。 *)
                           reject T.invalid_input))
             | None -> reject T.unknown_operation)
       in
       match phase_one with
       | `Reply reply -> reply
       | `Prepare (snap, ctx_state) -> (
           (* 步骤 4/5/6 的材料构建(Registry 锁外)：retain/线表/编码/spool 文件。
              GraphTxn 语义：全部成功才发布；失败即弃(context 不动)。 *)
           match build_materials header binding snap ~old_source ~new_source with
           | `Rejected code ->
               Registry.with_tables (fun () ->
                   ctx_state.sync_in_progress <- None);
               T.make_protocol_error header code T.not_admitted T.fact_unknown
           | `Built mat -> (
               if alias_conflict_locked ~source:new_source ~ancestor:old_source
                    ~prefix_end:(Int64.of_int mat.prefix_end) ~publication:snap.publication
               then begin
                 (* 预检在模块锁内、图提交前；冲突时不发布任何图/文档。 *)
                 (try Unix.unlink mat.path with _ -> ());
                 T.make_protocol_error header T.BindingConflict T.not_admitted T.fact_unknown
               end else
               (* 原子发布：图变化(Registry 线表/context 记账/doc 替换)与 spool
                  登记在同一 with_tables 临界区内提交。 *)
               Registry.with_tables (fun () ->
                   let drift () =
                     (* 复验：构建期间主线线状态/未决/终态不得漂移, 否则弃材料。 *)
                     let mainline_ok =
                       match Registry.find_line (id_value snap.line_key) with
                       | Some line ->
                           line.revision = snap.line_rev
                           && T.Id.get line.frontier = T.Id.get snap.line_frontier
                       | None -> false
                     in
                     let ctx_ok =
                       match Hashtbl.find_opt contexts snap.ctx_key with
                       | Some state -> state.revision = snap.ctx_rev
                       | None -> false
                     in
                     (not mainline_ok) || (not ctx_ok)
                     || has_unsettled_work snap.context
                     || snap.sync_op.aux <> None
                   in
                   if drift () then begin
                     (try Unix.unlink mat.path with _ -> ());
                     snap.sync_op.state <- Registry.Retiring;
                     retiring_status header binding snap.sync_op.stop_requested
                   end
                   else begin
                     (* 图变更：回收线版本 +1；doc 替换为 retain 结果；主线前沿
                        失效时把主线操作账本回卷到保留前缀(frontier 原值保留在
                        线表——Retiring 报原前沿的口径)。 *)
                     if mat.changed then begin
                       List.iter
                         (fun (key, _) ->
                            match Registry.find_line (id_value key) with
                            | Some line -> line.revision <- Int64.succ line.revision
                            | None -> ())
                         mat.closing;
                       snap.context_op.doc <- Some mat.doc;
                       if not mat.carrier_open then begin
                         snap.context_op.cursor <- Int64.of_int mat.prefix_end;
                         snap.context_op.parent <-
                           (match mat.last_retained with
                            | Some (_, _, node) -> node
                            | None -> id_value (Format.asprintf "root-%s" snap.line_key))
                       end;
                       (* 回卷后旧源上越过前缀的节点不再属于当前分支；所有
                          closing 线（含 carrier）都要清，避免下次选到废弃节点。 *)
                       List.iter
                         (fun (key, _) ->
                            Registry.drop_nodes_after ~line:(id_value key)
                              ~source:old_source
                              ~limit:(Int64.of_int mat.prefix_end))
                         mat.closing
                     end;
                     ctx_state.revision <- mat.after_ctx_rev;
                     ctx_state.sync_in_progress <- None;
                     Hashtbl.replace spools (T.Id.get mat.view)
                       { view = mat.view;
                         operation = T.op_binding_operation binding;
                         digest_hex = mat.digest_hex;
                         bytes = String.length mat.doc_bytes; path = mat.path;
                         offset = 0L; seq = 0L; pending = None; released = false };
                     (* 终态：revision=新 context revision(变化)或原 revision
                        (no-op)；last_valid=主线前沿；boundary：同内容 N/A, 
                        变化且保留前缀非空 ⇒ 最后保留节点, 否则 Unknown；
                        view/digest/bytes 用 spool ref；extent 由构造器内定。 *)
                      let boundary =
                        if not mat.changed then T.FNotApplicable
                        else
                          match mat.last_retained with
                          | None -> T.FUnknown
                          | Some (start, end_, node) ->
                              (* Rust 端核 fact.source==SourceSynced.source(=new_source)，
                                 而 make_entry_boundary 取 binding.source；两者不一致时
                                 只能报 Unknown，不能发布注定对不上的 Known 边界。 *)
                              if T.Id.get (T.op_binding_source binding)
                                 <> T.Id.get new_source then T.FUnknown
                              else
                                T.FKnown
                                  (T.make_entry_boundary header binding
                                     ~target:new_source
                                     ~node
                                     ~command_start:(uint (Int64.of_int start))
                                     ~command_end:(uint (Int64.of_int end_)))
                      in
                     let aux =
                       T.make_source_synced_terminal binding ~context
                         ~revision:(uint mat.after_ctx_rev) ~source:new_source
                         ~last_valid:(T.FKnown snap.line_frontier)
                         ~reclaim:mat.reclaim ~boundary ~view:mat.view
                         ~digest:mat.digest
                         ~bytes:(uint (Int64.of_int (String.length mat.doc_bytes)))
                     in
                     snap.sync_op.aux <- Some aux;
                     snap.sync_op.state <- Registry.TerminalState;
                     remember_alias_locked ~source:new_source ~ancestor:old_source
                       ~prefix_end:(Int64.of_int mat.prefix_end) ~publication:snap.publication;
                     T.locator_reply header aux
                   end))))

(* —— view 通道服务(pet_native 路由先查本模块 spool；None ⇒ 未接管)—— *)

(* [0, len) 内最大完整 UTF-8 前缀的字节长度(不切多字节字符)。 *)
let utf8_prefix_length text len =
  let rec boundary n =
    if n = 0 then 0
    else if (Char.code text.[n - 1] land 0xc0) = 0x80 then boundary (n - 1)
    else n
  in
  boundary len

let read_spool_text (spool : spool) offset len =
  match
    try
      let ic = open_in_bin spool.path in
      Fun.protect
        ~finally:(fun () -> close_in_noerr ic)
        (fun () ->
           seek_in ic (Int64.to_int offset);
           really_input_string ic len)
    with _ -> ""
  with
  | text when String.length text = len -> Some text
  | _ -> None

let find_spool view operation =
  match Hashtbl.find_opt spools (T.Id.get view) with
  | None -> `Absent
  | Some spool ->
      if T.Id.get spool.operation <> T.Id.get operation then `Mismatch
      else `Owned spool

let capture_of (spool : spool) =
  get
    (T.make_capture_status ~complete:true
       ~captured_bytes:(uint (Int64.of_int spool.bytes))
       ~total_bytes:(T.FKnown (uint (Int64.of_int spool.bytes)))
       ~digest:(T.FKnown (get (T.Digest.make spool.digest_hex)))
       ~missing_ranges:[]
       ~reason:T.FNotApplicable)

(* 块语义按 spec §2：credit 4..8192、seq=last_ack+1 或重放 pending、
   offset=已确认偏移、eof=到达 bytes；capture 逐项对 Rust
   checked_line_update_pull(complete/总 bytes/Known digest/missing=[]/N/A)。 *)
let serve_view_pull header ~view ~operation ~seq ~offset ~credit =
  Mutex.lock lock;
  Fun.protect
    ~finally:(fun () -> Mutex.unlock lock)
    (fun () ->
       match find_spool view operation with
       | `Absent -> None
       | `Mismatch ->
           Some (T.make_view_pull_error header T.invalid_input T.not_admitted)
       | `Owned spool ->
           let seq = T.U.get seq and offset = T.U.get offset
           and credit = T.U.get credit in
           let retired () =
             Some
               (T.make_view_pull_retired header ~view ~operation
                  ~requested_seq:(uint seq) ~acked_through:(uint spool.seq)
                  ~end_offset:(uint spool.offset))
           in
           let error () =
             Some (T.make_view_pull_error header T.invalid_input T.not_admitted)
           in
           if spool.released then retired ()
           else if credit < 4L || credit > 8192L then error ()
           else if seq <= spool.seq then retired ()
           else if seq <> Int64.succ spool.seq then error ()
           else if offset <> spool.offset then error ()
           else if offset >= Int64.of_int spool.bytes then error ()
           else
             let make_chunk text end_offset =
               let eof = end_offset = Int64.of_int spool.bytes in
               Some
                 (get
                    (T.make_view_chunk header ~view ~operation ~seq:(uint seq)
                       ~offset:(uint offset) ~text ~eof ~capture:(capture_of spool)))
             in
             match spool.pending with
             | Some (pending_seq, pending_end, text) ->
                 if pending_seq = seq then make_chunk text pending_end else error ()
             | None ->
                 let want =
                   Int64.to_int
                     (Int64.sub
                        (min (Int64.add offset credit) (Int64.of_int spool.bytes))
                        offset)
                 in
                 match read_spool_text spool offset want with
                 | None -> error ()
                 | Some text ->
                     let len = utf8_prefix_length text (String.length text) in
                     let text = String.sub text 0 len in
                     let end_offset = Int64.add offset (Int64.of_int len) in
                     spool.pending <- Some (seq, end_offset, text);
                     make_chunk text end_offset)

(* ack：核 seq/end_offset/块 digest(文本 SHA-256)⇒ 推进游标；同 seq 同 end_offset 的
    重发（Rust ack_line_updates 经排空原帧重试）⇒ 幂等回 Acked 不推进；更小 seq ⇒
    make_view_ack_retired。 *)
let serve_view_ack header ~view ~operation ~seq ~end_offset ~digest =
  Mutex.lock lock;
  Fun.protect
    ~finally:(fun () -> Mutex.unlock lock)
    (fun () ->
        match find_spool view operation with
        | `Absent -> None
        | `Mismatch ->
            Some (T.make_view_ack_error header T.invalid_input T.not_admitted)
        | `Owned spool ->
            let seq = T.U.get seq in
            let error () =
              Some (T.make_view_ack_error header T.invalid_input T.not_admitted)
            in
            match spool.pending with
            | Some (pending_seq, pending_end, text) when pending_seq = seq ->
                if T.U.get end_offset = pending_end
                   && S.sha256 text = T.Digest.get digest
                then begin
                  spool.pending <- None;
                  spool.offset <- pending_end;
                  spool.seq <- seq;
                  Some
                    (T.make_view_acked header ~view ~operation ~seq:(uint seq)
                       ~end_offset)
                end
                else error ()
            | _ when seq = spool.seq && seq > 0L
                      && T.U.get end_offset = spool.offset ->
                (* 已确认过的同一 ACK 原样重发：幂等重放，游标不动。 *)
                Some (T.make_view_acked header ~view ~operation ~seq:(uint seq) ~end_offset)
            | _ when seq < spool.seq ->
                Some
                  (T.make_view_ack_retired header ~view ~operation
                     ~requested_seq:(uint seq) ~acked_through:(uint spool.seq)
                     ~end_offset:(uint spool.offset))
            | _ -> error ())

(* release：核 last_acked fact；真实清理(文件无常开句柄, unlink)后才
   Released；有 pending 未清 ⇒ Closing(spool 保留, 可续读原 pull)。 *)
let serve_view_release header ~view ~operation ~last_acked =
  Mutex.lock lock;
  Fun.protect
    ~finally:(fun () -> Mutex.unlock lock)
    (fun () ->
       match find_spool view operation with
       | `Absent -> None
       | `Mismatch ->
           Some (T.make_view_release_error header T.invalid_input T.not_admitted)
       | `Owned spool ->
           let fact_ok =
             match (last_acked : T.U.t T.fact) with
             | T.FKnown seen -> T.U.get seen = spool.seq
             | T.FNotApplicable -> spool.seq = 0L
             | T.FUnknown -> false
           in
           if not fact_ok then
             Some (T.make_view_release_error header T.invalid_input T.not_admitted)
           else if spool.pending <> None then
             Some (T.make_view_released header ~view ~operation ~status:T.ClosingStatus)
           else begin
             (try Unix.unlink spool.path with _ -> ());
             spool.released <- true;
             Some (T.make_view_released header ~view ~operation ~status:T.ReleasedStatus)
           end)

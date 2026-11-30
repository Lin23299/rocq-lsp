(* checkpoint 公共入口分发（spec §3 / item 3 交付 B）。
    职责：
    - source 通道上传分支 serve_upload：按 blob_request_view 处理 begin/
      chunk/finish——配对矩阵与预算核对走 T.checkpoint_input_budget（返回
      (metadata 上界, bundle 上界)，期限用预算 execution deadline）+ boot
      输入配额；块 ≤8192；Base64 自解自编（标准字母表精确 padding，与
      pet_native 的 decode 对称）；已完整同身份 begin ⇒ BlobRegistered 幂等；
      回复 T.checkpoint_blob_result（header 逐字回显）。
    - view 通道：登记时绑定原预算；pull/ack/release 只查已登记租约，不按预算
      反查另一个操作。块 ACK 只推进游标；release 须带整份材料的持久记录。
    - ordinary 通道 run_request：完整材料生产者未接通的分支只产生错误 aux；
      arena 的结构校验及空 map 不等于状态恢复，不能发布 imported/activated。
      幂等：同 binding 已有 aux 重放原事实。准入：admit（序号/退役/预算登记/entry_uses_budget/
      budget_for_checkpoint_entry）+ checkpoint_budget_binding 与 args 的
      control/attempt 核对。
    不承诺的事：本地观察和单脚本状态包不是协议制品；环境占用/隔离
    （require_new_work/quarantine）是驱动侧状态，Pet 侧无从核对，不伪造。 *)

module T = Ccv_protocol.Types
module S = Ccv_protocol.Strict_json
module Registry = Pet_registry
module Arena = Pet_checkpoint_arena
module Product = Pet_checkpoint_product

let get = function Ok value -> value | Error _ -> invalid_arg "pet_checkpoint_dispatch"
let uint value = get (T.U.make value)

(* boot 绑定（budget_for_checkpoint_entry / 输入输出配额 / epoch 核对用），
   serve() 时注入。 *)
let boot_ref : T.native_boot_binding option ref = ref None

let init ~boot =
  boot_ref := Some boot;
  Arena.init ()

(* —— Base64（标准字母表、精确 padding；与 pet_native 的 decode 对称）—— *)

let b64_char = function
  | value when value < 26 -> Char.chr (value + 65)
  | value when value < 52 -> Char.chr (value - 26 + 97)
  | value when value < 62 -> Char.chr (value - 52 + 48)
  | 62 -> '+'
  | _ -> '/'

let base64_encode raw =
  let n = String.length raw in
  let buffer = Buffer.create (4 * ((n + 2) / 3)) in
  let rec loop index =
    if index >= n then ()
    else begin
      let remaining = n - index in
      let b0 = Char.code raw.[index] in
      let b1 = if remaining > 1 then Char.code raw.[index + 1] else 0 in
      let b2 = if remaining > 2 then Char.code raw.[index + 2] else 0 in
      Buffer.add_char buffer (b64_char (b0 lsr 2));
      Buffer.add_char buffer (b64_char (((b0 land 3) lsl 4) lor (b1 lsr 4)));
      Buffer.add_char buffer
        (if remaining > 1 then
           b64_char (((b1 land 15) lsl 2) lor (b2 lsr 6))
         else '=');
      Buffer.add_char buffer
        (if remaining > 2 then b64_char (b2 land 63) else '=');
      loop (index + 3)
    end
  in
  loop 0;
  Buffer.contents buffer

let b64_value = function
  | 'A'..'Z' as c -> Char.code c - 65
  | 'a'..'z' as c -> Char.code c - 97 + 26
  | '0'..'9' as c -> Char.code c - 48 + 52
  | '+' -> 62
  | '/' -> 63
  | _ -> invalid_arg "pet_checkpoint_dispatch: invalid base64 alphabet"

let base64_decode text =
  let n = String.length text in
  if n = 0 || n mod 4 <> 0 then
    invalid_arg "pet_checkpoint_dispatch: invalid base64 length";
  let buffer = Buffer.create (n * 3 / 4) in
  let rec loop index =
    if index >= n then ()
    else begin
      let c0 = b64_value text.[index] in
      let c1 = b64_value text.[index + 1] in
      let p2 = text.[index + 2] in
      let p3 = text.[index + 3] in
      let c2 = if p2 = '=' then 0 else b64_value p2 in
      let c3 = if p3 = '=' then 0 else b64_value p3 in
      Buffer.add_char buffer (Char.chr ((c0 lsl 2) lor (c1 lsr 4)));
      if p2 <> '=' then
        Buffer.add_char buffer (Char.chr (((c1 land 15) lsl 4) lor (c2 lsr 2)));
      if p3 <> '=' then
        Buffer.add_char buffer (Char.chr (((c2 land 3) lsl 6) lor c3));
      loop (index + 4)
    end
  in
  loop 0;
  Buffer.contents buffer

(* 只有上传 begin 在操作建立前反查预算。下载使用生产时绑定的原预算。 *)
let find_upload_budget (transfer : T.checkpoint_transfer) :
    (T.native_budget * (T.U.t * T.U.t)) option =
  Registry.with_tables (fun () ->
      let found = ref None in
      Registry.iter_budgets (fun budget ->
          if !found = None then
            match T.checkpoint_input_budget budget transfer with
            | Some caps -> found := Some (budget, caps)
            | None -> ());
      !found)

(* —— source 通道：上传 begin/chunk/finish —— *)

let serve_upload (request : T.checkpoint_blob_request) : T.checkpoint_blob_reply =
  let header, view = T.checkpoint_blob_request_view request in
  let error code = T.checkpoint_blob_error header code T.not_admitted in
  match view with
  | T.BlobBeginRequest transfer -> (
      (* operation_seq=0 是 Rust 侧显式拒绝的非法身份。 *)
      if T.U.get transfer.T.ct_operation_seq <= 0L then error T.invalid_input
      else
        match find_upload_budget transfer with
        | None -> error T.invalid_input
        | Some (budget, (metadata_cap, bundle_cap)) -> (
            let artifact = transfer.T.ct_artifact in
            let cap =
              if artifact.T.artifact_kind = T.CkBundle then bundle_cap
              else metadata_cap
            in
            match !boot_ref with
            | None -> error T.invalid_input
            | Some boot ->
                if
                  Int64.compare (T.U.get artifact.T.artifact_bytes)
                    (T.U.get (T.boot_input_quota boot)) > 0
                then error T.Capacity
                else if Registry.deadline_expired budget `Execution then
                  error T.invalid_input
                else
                  match Arena.begin_upload transfer ~cap:(T.U.get cap) with
                  | `Registered sealed ->
                      T.checkpoint_blob_result header
                        (T.BlobRegistered { reg_artifact = sealed })
                  | `Begun next_offset ->
                      T.checkpoint_blob_result header
                        (T.BlobBegun
                           { transfer = transfer.T.ct_transfer;
                             next_offset = uint next_offset })
                  | `Rejected -> error T.invalid_input))
  | T.BlobChunkRequest (transfer, operation, offset, encoded) -> (
      match (try Ok (base64_decode encoded) with Invalid_argument _ -> Error ()) with
      | Error () -> error T.invalid_input
      | Ok chunk -> (
          match Arena.chunk_upload transfer operation (T.U.get offset) chunk with
          | `Acked (start, stop, sha) ->
              T.checkpoint_blob_result header
                (T.BlobChunkAck
                   { transfer; offset = uint start; end_offset = uint stop;
                     ack_digest = get (T.Digest.make sha) })
          | `Rejected -> error T.invalid_input))
  | T.BlobFinishRequest (transfer, operation) -> (
      match Arena.finish_upload transfer operation with
      | `Registered sealed ->
          T.checkpoint_blob_result header (T.BlobRegistered { reg_artifact = sealed })
      | `Rejected -> error T.invalid_input)
  | _ ->
      (* pull/ack/release 不属于 source 通道：配对矩阵直接拒绝。 *)
      error T.invalid_input

(* —— view 通道：下载 pull/ack —— *)

let serve_download (request : T.checkpoint_blob_request) : T.checkpoint_blob_reply =
  let header, view = T.checkpoint_blob_request_view request in
  let error code = T.checkpoint_blob_error header code T.not_admitted in
  if not (match !boot_ref with Some boot -> T.header_matches_boot boot header | None -> false)
  then error T.invalid_input
  else match view with
  | T.BlobPullRequest (transfer, seq, offset, credit) -> (
      match Arena.pull_download transfer ~seq:(T.U.get seq)
              ~offset:(T.U.get offset) ~credit:(T.U.get credit) with
      | `Chunk (start, stop, text, eof) ->
          T.checkpoint_blob_result header
            (T.BlobChunkOut { transfer = transfer.T.ct_transfer; seq;
               offset = uint start; end_offset = uint stop;
               out_bytes = base64_encode text; out_end = eof })
      | `Retired next_offset ->
          T.checkpoint_blob_result header
            (T.BlobRetired { transfer = transfer.T.ct_transfer;
               next_offset = uint next_offset })
      | `Rejected -> error T.invalid_input
      | `Absent -> error T.unknown_operation)
  | T.BlobAckRequest (transfer, operation, seq, end_offset, digest) -> (
      match
        Arena.ack_download transfer ~operation ~seq:(T.U.get seq)
          ~end_offset:(T.U.get end_offset) ~digest:(T.Digest.get digest)
      with
      | `Acked (acked_seq, stop) ->
          T.checkpoint_blob_result header
            (T.BlobAcked
               { transfer; seq = uint acked_seq; end_offset = uint stop })
      | `Retired next_offset ->
          T.checkpoint_blob_result header
            (T.BlobRetired { transfer; next_offset = uint next_offset })
      | `Rejected -> error T.invalid_input
      | `Absent -> error T.unknown_operation)
  | _ ->
      (* begin/chunk/finish 不属于 view 通道。 *)
      error T.invalid_input

(* —— view 通道：release（只接受整份材料的封存/消费或放弃记录；
      reason/durable_record 不用于推导块 ACK——Rust 同口径）。 —— *)
let serve_release (request : T.checkpoint_blob_request) : T.checkpoint_blob_reply =
  let header, view = T.checkpoint_blob_request_view request in
  let error code = T.checkpoint_blob_error header code T.not_admitted in
  if not (match !boot_ref with Some boot -> T.header_matches_boot boot header | None -> false)
  then error T.invalid_input
  else match view with
  | T.BlobReleaseRequest (transfer, operation, reason, Some record) -> (
      match Arena.release_download transfer ~operation ~reason ~record with
      | `Released ->
          T.checkpoint_blob_result header
            (T.BlobReleased { transfer; rel_status = T.ReleasedStatus })
      | `Rejected -> error T.invalid_input
      | `Absent -> error T.unknown_operation)
  | _ -> error T.invalid_input

(* —— ordinary 通道：CheckpointRequest 五分支 —— *)

(* 新 aux 操作的空账本：line 记 binding.context（checkpoint 操作不占执行栈，
   终态后填 aux）。 *)
let make_aux_operation binding =
  let context =
    match T.op_binding_line_owner binding with context, _, _ -> context
  in
  { Registry.binding; state = Registry.Ready; line = context;
    source = T.op_binding_source binding; expected_revision = uint 0L;
    cursor = 0L;
    parent = get (T.Id.make (Format.asprintf "root-%s" (T.Id.get context)));
    pending = None; terminal = None; aux = None; last_ack = None;
    acked_through = 0L; line_revision = 0L; doc = None;
    cancel_seq_seen = 0L; cancel_generation = 1L; stop_requested = false;
    token = None; interrupt_snapshot = None; terminal_receipt = None;
    root_state = None }

(* 预算准入（须在 with_tables 内调用；与 pet_native.admit_new 同款 +
   checkpoint 专属预算核对）。 *)
let admit header binding (request : T.native_request) =
  let reject code = T.make_protocol_error header code T.not_admitted T.fact_unknown in
  let seq = T.U.get (T.op_seq binding) in
  if seq <= !Registry.retired_through then
    `Rejected
      (T.make_past_unavailable header (T.op_seq binding) (uint !Registry.highest_seen))
  else if seq <> Int64.succ !Registry.highest_seen then
    `Rejected (reject T.SequenceGap)
  else
    match Registry.find_budget (T.op_binding_budget binding) with
    | None -> `Rejected (reject T.invalid_input)
    | Some budget -> (
        match !boot_ref with
        | None -> `Rejected (reject T.invalid_input)
        | Some boot ->
            if
              not
                (T.entry_uses_budget S.message_limits budget request
                && T.budget_for_checkpoint_entry boot budget)
            then `Rejected (reject T.invalid_input)
            else `Admitted budget)

(* args 的 control/attempt（activate 的 permit 无 attempt 字段：entry_uses_budget
   同口径只核 control）。 *)
let view_control_attempt (view : T.checkpoint_request_view) :
    T.Id.t * T.Id.t option =
  match view with
  | T.ObserveCheckpoint args -> args.T.co_control, Some args.T.co_attempt
  | T.CollectCheckpoint args -> args.T.ec_control, Some args.T.ec_attempt
  | T.EncodeCheckpoint args -> args.T.ee_control, Some args.T.ee_attempt
  | T.ImportCheckpoint args -> args.T.ci_control, Some args.T.ci_attempt
  | T.ActivateCheckpoint args ->
      args.T.activation.T.ap_control_id, None

(* 预算配对：checkpoint_budget_binding 的 (control, attempt, metadata, bundle,
   root_count) 与 args 的 control/attempt 一致（entry_uses_budget 已核
   purpose 配对，此处显式再核一次）。 *)
let budget_pairing_ok budget view =
  match T.checkpoint_budget_binding budget with
  | None -> false
  | Some (control, attempt, _, _, _) -> (
      let args_control, args_attempt = view_control_attempt view in
      T.Id.get control = T.Id.get args_control
      && (match args_attempt with
          | Some value -> T.Id.get attempt = T.Id.get value
          | None -> true))

(* NC03 → NC04 私有提交口。只接真实生产器的 pair，不可从 wire 或上传字节
   构造。外层可信编排负责登记/启动原操作与检查 stop、兼容性等生产前置；
   ordinary stub 不调用这里。租约与终态在 Arena → Registry 锁序内同时可见。 *)
let publish_export ~request (pair : Product.pair) =
  match !boot_ref, T.native_request_view request with
  | Some boot, T.CheckpointRequest (header, (T.EncodeCheckpoint args as view))
    when T.header_matches_boot boot header ->
      let binding = args.T.ee_binding in
      let manifest = pair.manifest.transfer, pair.manifest.bytes in
      let bundle = pair.bundle.transfer, pair.bundle.bytes in
      if not (Arena.matches_download_bytes manifest && Arena.matches_download_bytes bundle) then
        Error `Rejected
      else
        let terminal = T.make_checkpoint_terminal
            (T.ExportedArtifacts (args, pair.manifest.transfer.ct_artifact,
                                  pair.bundle.transfer.ct_artifact)) in
        Arena.with_lock (fun () -> Registry.with_tables (fun () ->
            match Registry.find_operation binding, Registry.find_budget (T.op_binding_budget binding) with
            | Some op, Some budget
              when op.state = Registry.Executing && op.aux = None && op.terminal = None
                   && op.pending = None && not op.stop_requested
                   && T.U.get (T.op_seq binding) > !Registry.retired_through
                   && Pet_scope_lifecycle.admits ~binding
                   && Product.matches_origin pair ~boot ~budget ~args
                   && T.entry_uses_budget S.message_limits budget request
                   && budget_pairing_ok budget view ->
                (match Arena.open_export_locked ~boot ~budget ~manifest ~bundle with
                 | `Opened ->
                     op.aux <- Some terminal;
                     op.state <- Registry.TerminalState;
                     Ok terminal
                 | (`Conflict | `Rejected | `Capacity) as error -> Error error)
            | _ -> Error `Rejected))
  | _ -> Error `Rejected

(* 错误终态存 aux 并回复（重读/finish 走 aux 原事实）。 *)
let error_publish header binding operation stage started =
  let aux = T.make_checkpoint_error binding stage ~started in
  operation.Registry.aux <- Some aux;
  operation.Registry.state <- Registry.TerminalState;
  T.locator_reply header aux

(* 须持 Registry 锁。只记录本次未开始，不推断原 proof 操作已停稳。 *)
let unavailable header binding operation view =
  let stage = match view with
    | T.ObserveCheckpoint _ | T.EncodeCheckpoint _ | T.ImportCheckpoint _ -> T.ValidateStage
    | T.CollectCheckpoint _ -> T.CollectStage
    | T.ActivateCheckpoint _ -> T.ActivateStage
  in
  error_publish header binding operation stage false

let run_request ~request ~header ~view =
  match !boot_ref with
  | None -> T.make_protocol_error header T.invalid_input T.not_admitted T.fact_unknown
  | Some boot ->
      if not (T.header_matches_boot boot header) then
        T.make_protocol_error header T.invalid_input T.not_admitted T.fact_unknown
      else
        let binding = T.checkpoint_request_binding view in
         Registry.with_tables (fun () ->
               match Registry.find_operation binding with
               | Some { aux = Some aux; _ } ->
                   (* 幂等：同 binding 已有 aux ⇒ 原样重放。 *)
                   T.locator_reply header aux
               | Some _ ->
                   T.make_protocol_error header T.BindingConflict T.ExistingOperation
                     T.fact_unknown
               | None -> (
                   match admit header binding request with
                   | `Rejected reply -> reply
                   | `Admitted budget when not (budget_pairing_ok budget view) ->
                       T.make_protocol_error header T.invalid_input T.not_admitted T.fact_unknown
                   | `Admitted _ ->
                       Registry.highest_seen := T.U.get (T.op_seq binding);
                       let operation = make_aux_operation binding in
                       Registry.register_operation binding operation;
                       unavailable header binding operation view))

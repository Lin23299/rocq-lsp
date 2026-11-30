(* checkpoint 公共入口分发（spec §3 / item 3 交付 B；rmcp-13 NC04/NC06/NC08）。
    职责：
    - source 通道上传分支 serve_upload：按 blob_request_view 处理 begin/
      chunk/finish——配对矩阵与预算核对走 T.checkpoint_input_budget（返回
      (metadata 上界, bundle 上界)，期限用预算 execution deadline）+ boot
      输入配额；块 ≤8192；Base64 自解自编（标准字母表精确 padding，与
      pet_native 的 decode 对称）；已完整同身份 begin ⇒ BlobRegistered 幂等；
      回复 T.checkpoint_blob_result（header 逐字回显）。
    - view 通道：登记时绑定原预算；pull/ack/release 只查已登记租约，不按预算
      反查另一个操作。块 ACK 只推进游标；release 须带整份材料的持久记录。
    - ordinary 通道 run_request：五个 checkpoint 分支全部实接（NC10 观测、NC02
      collect、NC03 encode、NC06 导入、NC08 激活）；输入只有原已授权的 control /
      operation、经 NC04 按请求 Ref 上传的材料与原加载观测。导入在任何 Marshal
      解码之前，只用既有
      可信来源核控制许可（已登记预算的 purpose 配对）、包身份（请求 Ref）、
      长度/摘要（实际字节）与实际兼容性（当前进程 NC01 观测），包内元数据
      只做交叉引用、不当授权输入；NC07 全根可访问才发布 imported，激活才向
      Registry 发布新线。幂等：同 binding 已有 aux 重放原事实。准入：admit
      （序号/退役/预算登记/entry_uses_budget/budget_for_checkpoint_entry）+
      checkpoint_budget_binding 与 args 的 control/attempt 核对。
    - 导出的 history 由 Product.history_of 按 PS34 selection 的组 / 路径 / 线绑定 /
      线表版本 / 当前 ACK 前沿 / 逆行节点逐项核实派生，不按列表下标配对。
    不承诺的事：本地观察和单脚本状态包不是协议制品；环境占用/隔离
    （require_new_work/quarantine）是驱动侧状态，Pet 侧无从核对，不伪造；
    PS27 封存、Manager pause 解除均不在 Pet。 *)

module T = Ccv_protocol.Types
module S = Ccv_protocol.Strict_json
module F = Pet_checkpoint_format
module O = Pet_checkpoint_observe
module Shell = Petanque_shell.Shell
module Registry = Pet_registry
module Arena = Pet_checkpoint_arena
module Product = Pet_checkpoint_product
module E = Pet_checkpoint_export
module Restore = Pet_checkpoint_restore
module History = Pet_checkpoint_history

let get = function Ok value -> value | Error _ -> invalid_arg "pet_checkpoint_dispatch"
let uint value = get (T.U.make value)

(* boot 绑定（budget_for_checkpoint_entry / 输入输出配额 / epoch 核对用），
   serve() 时注入。 *)
let boot_ref : T.native_boot_binding option ref = ref None

let init ~boot =
  boot_ref := Some boot;
  Arena.init ();
  History.init ()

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
        | None -> prerr_endline (Format.asprintf "pet: blob begin has no paired budget (%s)" (T.Id.get transfer.T.ct_operation)); error T.invalid_input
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
                  (match Arena.begin_upload transfer ~cap:(T.U.get cap) with
                  | `Registered sealed ->
                      T.checkpoint_blob_result header
                        (T.BlobRegistered { reg_artifact = sealed })
                  | `Begun next_offset ->
                      T.checkpoint_blob_result header
                        (T.BlobBegun
                           { transfer = transfer.T.ct_transfer;
                             next_offset = uint next_offset })
                  | `Rejected -> prerr_endline "pet: blob begin rejected by arena"; error T.invalid_input)))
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

(* 错误终态存 aux 并回复（重读/finish 走 aux 原事实）。须持 Registry 锁。 *)
let error_publish header binding operation stage started =
  let aux = T.make_checkpoint_error binding stage ~started in
  operation.Registry.aux <- Some aux;
  operation.Registry.state <- Registry.TerminalState;
  T.locator_reply header aux

(* —— NC06 / NC08（rmcp-13）—— *)

(* 当前真正接线的 checkpoint 处理器能力（NC01 观测的 capabilities 字段；兼容比较不含
   它，但 IR18 的 supports_observe 要求观测里含 checkpoint_observe_v1）。 *)
let wired_capabilities =
  ["checkpoint_observe_v1"; "checkpoint_export_v1"; "checkpoint_import_v1"; "checkpoint_activate_v1";
   "checkpoint_blob_upload_v1"; "checkpoint_blob_download_v1"]

(* 新实例的受限初始化根（NC05 bootstrap）：当前环境 + 空文档，不执行任何待恢复前缀。
   只创建一次并缓存：工作区初始化会加载 init 期插件，NC05a 预加载之后再建文档会以
   「模块已加载」失败——所以带 preload 的 observe 在预加载之前先取根；初始化失败 ⇒ None。 *)
let bootstrap_cache = ref None

let bootstrap_root () =
  match !bootstrap_cache with
  | Some root -> Some root
  | None ->
      let created =
        match
          Lang.LUri.of_string (Format.asprintf "file:///tmp/ccv_checkpoint_bootstrap_%d.v" (Unix.getpid ()))
          |> Lang.LUri.File.of_uri
        with
        | Error _ -> None
        | Ok uri ->
            let doc = Shell.make_doc ~token:(Coq.Limits.create_atomic ()) ~uri ~raw:"" in
            (match doc.Fleche.Doc.completed with
             | Fleche.Doc.Completion.Failed _ -> None
             | _ ->
                 (* 受限初始化根建成（空文档、doc_init 已完成）：observe 路径的建根点。 *)
                 O.mark_root_boundary ();
                 Some doc.Fleche.Doc.root)
      in
      bootstrap_cache := created;
      created

(* 已封存内容里的历史引用只按 (kind, digest, bytes) 与当前请求材料相接。 *)
let same_material (a : T.artifact_ref) (b : T.artifact_ref) =
  a.artifact_kind = b.artifact_kind && a.artifact_digest = b.artifact_digest
  && a.artifact_bytes = b.artifact_bytes

let ( let* ) = Result.bind
let check ok error = if ok then Ok () else Error error

let all results =
  List.fold_left (fun acc r -> match acc, r with Ok acc, Ok v -> Ok (v :: acc) | (Error _ as e), _ -> e | _, (Error _ as e) -> e)
    (Ok []) results |> Result.map List.rev

(* NC06：导入。顺序固定——全部可信前置在 Marshal 解码之前，且每一项只取既有可信来源：
    0 实例为空（run_request 在登记操作前核：没有任何导入 arena、没有业务线）；
    1 材料实际字节与请求 Ref（kind / 长度 / 摘要）一致——包身份来自可信请求；
    2 plan 解码，其引用的 requirements 按请求 Ref 登记进本 cache；
    3 manifest / requirements 元数据解码 + Graph 校验（requirements 由 manifest 的
      历史引用按三元组解析到当前登记材料）+ plan / manifest / requirements 交叉引用；
    4 实际兼容性：compat 原字节 ↔ 当前进程 NC01 观测逐字段。compat 不是授权：PS36
      的准入由 Manager / Driver 在发可信帧之前核，Pet 只核预算 purpose 与 control /
      attempt 的配对、材料身份与实际兼容；
    5 retained 源：manifest 描述符 ↔ Registry 里 NB05 已登记的 Sealed 源；
    6 bundle 帧解码（format.decode：长度 / total_size / 版本 / 内嵌 manifest）；
    7 NC07 全根真实访问 + 新 node / line / 映射；
    8 发布 Prepared（mapping 租约、恢复线 id 预留）→ imported 终态。
   每个关键边界核取消（控制通道 RequestCancel 落在操作账本的 stop_requested）与执行
   期限：命中即按到达阶段出错误终态，不把迟到结果当准时成功；NC07 的根之间也可停。
   NC07 回不到 bootstrap ⇒ 实例毒化（拒新工作，交 M2 核停）。任一步失败：本地清本次
   Preparing 条目。 *)
let run_import ~header ~boot ~budget ~(args : T.args_checkpoint_import) (operation : Registry.operation) =
  let binding = args.ci_binding in
  let context, _, _ = T.op_binding_line_owner binding in
  let metadata_cap, root_cap =
    match T.checkpoint_budget_binding budget with
    | Some (_, _, m, _, r) -> T.U.get m, T.U.get r
    | None -> 0L, 0L in
  let cache = args.ci_cache and group = args.ci_group in
  let poison = ref false in
  Registry.with_tables (fun () -> operation.state <- Registry.Executing);
  let stopped () =
    Registry.deadline_expired budget `Execution
    || Registry.with_tables (fun () -> operation.stop_requested) in
  let fail stage started =
    prerr_endline (Format.asprintf "pet: checkpoint import refused (stage=%s started=%b poisoned=%b)"
      (match stage with T.DecodeStage -> "decode" | T.ValidateStage -> "validate" | T.CollectStage -> "collect"
       | T.EncodeStage -> "encode" | T.ActivateStage -> "activate") started !poison);
    Arena.fail_import ~cache;
    if !poison then Registry.poison ();
    Registry.with_tables (fun () -> error_publish header binding operation stage started) in
  let material (ref : T.artifact_ref) =
    match Arena.import_bytes ~cache ref with
    | `Ok bytes -> Ok bytes
    | `Missing | `Inexact -> Error (T.DecodeStage, false) in
  let step =
    let* () = check (not (stopped ())) (T.DecodeStage, true) in
    let* manifest_bytes = material args.ci_manifest in
    let* plan_bytes = material args.ci_plan in
    let* compatibility_bytes = material args.ci_compatibility in
    let* bundle_bytes = material args.ci_bundle in
    let after_metadata = (T.DecodeStage, true) in
    let after_decode = (T.ValidateStage, true) in
    let* () = check (not (stopped ())) after_metadata in
    (* plan 是当前请求传入的可信材料：先解码，把它引用的 requirements 按 Ref 登记
       进本 cache（PS29 租约下的当前材料），供 manifest 的历史引用按三元组解析。 *)
    let* plan =
      match T.decode_scope_checkpoint_plan S.message_limits plan_bytes with
      | Error _ -> Error after_metadata | Ok plan -> Ok plan in
    let* control, plan_group, selection, requirement_refs, source_materials =
      match T.checkpoint_plan_group plan ~group with
      | Some found -> Ok found | None -> Error after_decode in
    List.iter (fun (ref : T.artifact_ref) -> ignore (Arena.admit_material ~cache ref)) requirement_refs;
    let* () = check (not (stopped ())) after_metadata in
    let* decoded =
      match Arena.decode_import_metadata ~cache ~manifest_cap:metadata_cap args.ci_manifest with
      | `Decoded decoded -> Ok decoded
      | `Missing _ -> Error (T.DecodeStage, false)
      | `Decode _ -> Error after_metadata
      | `Validate _ -> Error after_decode in
    let manifest = decoded.Arena.di_manifest and requirements = decoded.Arena.di_requirements in
    (* 交叉引用：只核一致性，不把包内自述当授权。 *)
    let* () =
      check
        (manifest.T.ccm_group = group && requirements.T.cr_group = group
         && plan_group.T.cg_group_id = group
         && same_material manifest.ccm_plan args.ci_plan
         && same_material manifest.ccm_compatibility args.ci_compatibility
         && same_material requirements.cr_selection selection
         && List.exists (fun ref -> same_material ref decoded.Arena.di_requirements_ref) requirement_refs
         && requirements.cr_nodes = manifest.ccm_nodes
         && requirements.cr_boundaries = manifest.ccm_boundaries
         && requirements.cr_source_descriptors = manifest.ccm_source_descriptors
         && List.for_all
           (fun (d : T.checkpoint_source_identity) -> List.mem d.csi_source source_materials)
           manifest.ccm_source_descriptors)
        after_decode in
    let* () = check (not (stopped ())) after_decode in
    let* compatibility =
      match T.decode_checkpoint_compatibility S.message_limits compatibility_bytes with
      | Error _ -> Error after_metadata | Ok c -> Ok c in
    (* 实际兼容性：比较对象是当前进程的真实 NC01 观测，不是包内声明。 *)
    let* observed =
      match O.loaded ~boot ~capabilities:wired_capabilities () with
      | Some observed -> Ok observed | None -> Error after_decode in
    let* () =
      match Product.observe_current boot (fun () -> Some observed) compatibility with
      | Ok _ -> Ok () | Error _ -> Error after_decode in
    let* () = check (not (stopped ())) after_decode in
    let* sources =
      all
        (List.map
           (fun (descriptor : T.checkpoint_source_identity) ->
              match
                Registry.with_tables (fun () ->
                    Registry.find_source (T.Id.get descriptor.csi_source))
              with
              | Some { data = Registry.Sealed raw; expected_digest; _ }
                when expected_digest = T.Digest.get descriptor.csi_digest
                     && S.sha256 raw = expected_digest
                     && Int64.of_int (String.length raw) = T.U.get descriptor.csi_bytes ->
                  Ok (descriptor, raw)
              | _ -> Error after_decode)
           manifest.ccm_source_descriptors) in
    (* 解码前最后核一次取消 / 期限；此前全部前置已以可信来源通过。 *)
    let* () = check (not (stopped ())) after_decode in
    let* graph =
      match F.decode ~manifest_bytes bundle_bytes with
      | Ok graph -> Ok graph | Error _ -> Error (T.DecodeStage, true) in
    let* () = check (not (stopped ())) after_decode in
    let* bootstrap =
      match bootstrap_root () with Some root -> Ok root | None -> Error after_decode in
    (* NC07 的 token 不入操作账本：RequestCancel 只落 stop_requested，在边界生效；
       不在 in_state 中途打断（打断后的 bootstrap 回退本身可能失败）。 *)
    let token = Coq.Limits.Token.create () in
    let restored =
      Restore.restore ~token ~bootstrap ~boot ~cache ~binding ~context ~group
        ~manifest_ref:args.ci_manifest ~manifest ~graph ~sources ~root_cap ~should_stop:stopped in
    let* restored =
      match restored with
      | Ok restored -> Ok restored
      | Error Restore.Environment_changed _ ->
          (* 回不到 bootstrap：当前 Rocq 状态不可信 ⇒ 实例毒化。 *)
          poison := true;
          Error after_decode
      | Error _ -> Error after_decode in
    let* () = check (not (stopped ())) after_decode in
    match Arena.publish_import ~boot ~budget ~cache ~binding ~group ~restored with
    | Ok lease -> Ok lease
    | Error _ -> Error after_decode
  in
  match (try step with _ -> Error (T.ValidateStage, true)) with
  | Ok (transfer, _) ->
      let terminal = T.make_checkpoint_terminal (T.ImportedArtifact (args, transfer.ct_artifact)) in
      Arena.with_lock (fun () -> Registry.with_tables (fun () ->
          operation.aux <- Some terminal;
          operation.state <- Registry.TerminalState));
      T.locator_reply header terminal
  | Error (stage, started) -> fail stage started

(* NC08：激活。核导入终态（按 permit.import_operation 找原导入操作，其 aux 的
   key 须等于 import_receipt 与 permit 的 key；该操作在 arena 里有 Prepared 条目
   才证明确曾导入成功）、permit / 实例 / epochs / 预算配对 / mapping Ref、原导入
   binding 的源须等于激活 binding 的源且仍登记（NB05 等源：两个仍登记的不同源也
   拒），再一次 Registry 发布：新线 revision=0、frontier=末边界的真实 state、NR07
   历史索引；激活操作自身引用该线（线的属主：无关 scope 关闭不动它，本 scope 真释
   放后才随操作一起消失，线 id 墓碑化后同 id begin_line 必拒）。
   不执行 tactic、不解除 Manager pause；旧权限不由反序列化恢复。 *)
let run_activate ~header ~boot ~budget ~(args : T.args_checkpoint_activate) (operation : Registry.operation) =
  let binding = args.ca_binding and permit = args.activation in
  let context, scope, environment = T.op_binding_line_owner binding in
  let rejected = Error () in
  let result =
    let* imported =
      match Registry.with_tables (fun () -> Registry.find_operation_by_id permit.import_operation) with
      | Some imported -> Ok imported | None -> rejected in
    let* key = match imported.aux with Some aux -> Ok (T.locator_terminal_key aux) | None -> rejected in
    let* () =
      check
        (T.receipt_key_equal key args.ca_import_receipt
         && T.receipt_key_equal key permit.import_receipt_key) () in
    let import_context, import_scope, import_environment = T.op_binding_line_owner imported.binding in
    (* 源：原导入 binding 的源 = 激活 binding 的源（不只查仍登记），且该源仍登记。 *)
    let* () =
      check
        (T.op_binding_source imported.binding = T.op_binding_source binding
         && match Registry.with_tables (fun () ->
                  Registry.find_source (T.Id.get (T.op_binding_source binding))) with
            | Some { data = Registry.Sealed _; _ } -> true | _ -> false) () in
    let* import_budget =
      match Registry.with_tables (fun () -> Registry.find_budget (T.op_binding_budget imported.binding)) with
      | Some budget -> Ok budget | None -> rejected in
    let* () =
      check
        (match T.checkpoint_budget_binding budget, T.checkpoint_budget_binding import_budget with
         | Some (control, attempt, _, _, _), Some (control', attempt', _, _, _) ->
             control = control' && attempt = attempt' && permit.ap_control_id = control
         | _ -> false) () in
    let* () =
      check
        (context = import_context && scope = import_scope && environment = import_environment
         && T.U.get (T.op_seq imported.binding) < T.U.get (T.op_seq binding)
         && permit.ap_instance = T.boot_instance boot
         && permit.ap_backend_epoch = T.boot_backend_epoch boot
         && permit.ap_manager_epoch = T.boot_manager_epoch boot
         && T.U.get permit.binding_revision > 0L) () in
    let* entry =
      match Arena.take_for_activation permit.ap_cache_id with
      | Some entry -> Ok entry | None -> rejected in
    let* restored = match entry.Arena.restored with Some r -> Ok r | None -> rejected in
    let* () =
      check
        (match entry.Arena.mapping with
         | Some mapping -> same_material mapping args.ca_mapping
         | None -> false) () in
    let* () =
      check
        (match entry.Arena.import_binding with
         | Some bound -> T.op_binding_equal bound imported.binding
         | None -> false) () in
    let* group = match entry.Arena.group with Some group -> Ok group | None -> rejected in
    (* 一次发布（Arena → Registry 锁序）：新线不存在才登记；历史索引与新线同寿命；
       激活操作引用恢复线。 *)
    let* () =
      check
        (Arena.with_lock (fun () -> Registry.with_tables (fun () ->
             let line = restored.Pet_checkpoint_restore.line in
             if Registry.find_line line <> None then false
             else begin
               Registry.register_line line ~revision:0L
                 ~frontier:restored.Pet_checkpoint_restore.frontier_node
                 ~frontier_state:(Some restored.Pet_checkpoint_restore.frontier)
                 ~group:None ~kind:Registry.Mainline;
               History.register ~line restored.Pet_checkpoint_restore.index;
               operation.line <- line;
               entry.Arena.phase <- Arena.Activated;
               true end))) () in
    Ok group
  in
  match result with
  | Ok group ->
      let terminal = T.make_checkpoint_terminal (T.ActivatedArtifact (args, group)) in
      Registry.with_tables (fun () ->
          operation.aux <- Some terminal;
          operation.state <- Registry.TerminalState);
      T.locator_reply header terminal
  | Error () ->
      Registry.with_tables (fun () -> error_publish header binding operation T.ActivateStage true)

(* —— NC10 / NC02 / NC03：ordinary 路由（rmcp-13）——
   输入只有原已授权的 control / operation（请求 + 已登记预算的 purpose 配对）、经 NC04
   上传到本操作预算的材料（按请求 Ref 取原字节）与原加载观测（NC01）。 *)

let material (ref : T.artifact_ref) =
  match Arena.material_bytes ref with
  | `Ok bytes -> Ok bytes
  | `Missing | `Inexact -> Error `Material

let root_cap_of budget =
  match T.checkpoint_budget_binding budget with
  | Some (_, _, _, _, roots) -> T.U.get roots
  | None -> 0L

let observe () = O.loaded ~boot:(Option.get !boot_ref) ~capabilities:wired_capabilities ()

(* 路由拒绝原因的 stderr 诊断（wire 上的诊断字段保持 FUnknown；这不是授权或结果，
   只给运维定位）。 *)
let product_error = function
  | Product.Bad_binding -> "bad_binding" | Product.Bad_material -> "bad_material"
  | Product.Unsupported_coverage -> "unsupported_coverage" | Product.Incompatible -> "incompatible"
  | Product.Limit -> "limit" | Product.Cutoff -> "cutoff"
  | Product.Capture E.Unavailable -> "capture_unavailable" | Product.Capture E.Busy -> "capture_busy"
  | Product.Capture E.Limit -> "capture_limit" | Product.Capture E.Cutoff -> "capture_cutoff"
  | Product.Capture (E.Marshal_failed reason) -> "capture_marshal:" ^ reason
  | Product.Marshal_failed reason -> "marshal:" ^ reason
let route_error = function
  | `Material -> "material" | `Decode -> "decode" | `Group -> "group" | `History -> "history"
  | `Collect e -> "collect:" ^ product_error e | `Encode e -> "encode:" ^ product_error e
  | `History_of e -> "history:" ^ product_error e
  | `Stopped -> "stopped" | `Observe -> "observe" | `Preload -> "preload" | `Lease -> "lease" | `Budget -> "budget"
  | `Bootstrap -> "bootstrap"
let refused route reason = prerr_endline (Format.asprintf "pet: checkpoint %s refused (%s)" route (route_error reason))

(* 取消（操作账本的 stop_requested）或执行期限：每个 ordinary 路由的关键边界都核。 *)
let stopped (operation : Registry.operation) budget =
  Registry.deadline_expired budget `Execution
  || Registry.with_tables (fun () -> operation.stop_requested)

(* NC10：export 的安全点观察（preload 不适用）或 import 的预加载后观察（preload 是
   IR21 的 checkpoint_preload_plan）。顺序：材料按请求 Ref 取原字节 → NC05a 预加载
   （import）→ NC01 类型化观测 → 编码为 observation 制品、开本操作的下载租约 →
   checkpoint_observed 终态。观测不完整或预加载失败 ⇒ validate 错误终态，不生成
   任何 compatibility；预加载已发生的部分不能卸载（实例保持隔离，由 M2 处置）。 *)
let run_observe ~header ~boot ~budget ~(args : T.args_checkpoint_observe) (operation : Registry.operation) =
  let binding = args.co_binding in
  Registry.with_tables (fun () -> operation.state <- Registry.Executing);
  let step =
    let* () = match args.preload with
      | T.KNotApplicable -> Ok ()
      | T.KKnown ref ->
          (* 预加载之前先固定本实例的受限初始化根（之后的 NC07 以它为回退基线）。 *)
          let* _ = match bootstrap_root () with Some root -> Ok root | None -> Error `Bootstrap in
          let* bytes = material ref in
          let* plan = match T.decode_checkpoint_preload_plan S.message_limits bytes with
            | Error _ -> Error `Decode | Ok plan -> Ok plan in
          (match O.preload plan with Ok () -> Ok () | Error _ -> Error `Preload) in
    let* () = check (not (stopped operation budget)) `Stopped in
    let* observed = match observe () with Some observed -> Ok observed | None -> Error `Observe in
    let bytes = match T.encode_loaded_artifact_observation S.message_limits observed with
      | Error _ -> Error `Observe | Ok bytes -> Ok bytes in
    let* bytes = bytes in
    let* ref =
      match T.Digest.make (S.sha256 bytes),
            T.Id.make (Format.asprintf "observation-%s" (T.Id.get (T.op_binding_operation binding))) with
      | Ok artifact_digest, Ok artifact_id ->
          Ok { T.artifact_id; artifact_digest; artifact_bytes = uint (Int64.of_int (String.length bytes));
               artifact_kind = T.CkObservation }
      | _ -> Error `Observe in
    match T.checkpoint_budget_binding budget with
    | None -> Error `Budget
    | Some (control, attempt, _, _, _) ->
        let transfer =
          { T.ct_transfer = ref.artifact_id; ct_operation = T.op_binding_operation binding;
            ct_operation_seq = T.op_seq binding; ct_control = control; ct_attempt = attempt;
            ct_artifact = ref } in
        let terminal = T.make_checkpoint_terminal (T.ObservedArtifact (args, ref)) in
        let published =
          Arena.with_lock (fun () -> Registry.with_tables (fun () ->
              match Arena.open_single_locked ~boot ~budget ~kind:T.CkObservation ~lease:(transfer, bytes) with
              | `Opened ->
                  operation.aux <- Some terminal;
                  operation.state <- Registry.TerminalState;
                  Some terminal
              | _ -> None)) in
        (match published with Some terminal -> Ok terminal | None -> Error `Lease) in
  match step with
  | Ok terminal -> T.locator_reply header terminal
  | Error reason ->
      refused "observe" reason;
      Registry.with_tables (fun () -> error_publish header binding operation T.ValidateStage true)

(* NC02 collect：材料（selection / compatibility）按请求 Ref 取原字节，解码 selection
   取本 control / group 的组，history 由 Product.history_of 从该组逐项核实派生（不是
   按下标配对），再走 Product.collect 重核；requirements 租约与 collected 终态在
   Arena → Registry 锁序内同时可见。 *)
let run_collect_route ~request ~header ~boot ~budget
    ~(args : T.args_checkpoint_export_collect) (operation : Registry.operation) =
  let binding = args.ec_binding in
  Registry.with_tables (fun () -> operation.state <- Registry.Executing);
  let result =
    let* selection_bytes = material args.selection in
    let* compatibility_bytes = material args.ec_compatibility in
    let* group =
      match T.decode_checkpoint_selection S.message_limits selection_bytes with
      | Error _ -> Error `Decode
      | Ok selection ->
          (match T.checkpoint_selected_group selection ~control:args.ec_control ~group:args.ec_group with
           | Some group -> Ok group | None -> Error `Group) in
    let* history = Product.history_of ~boot ~binding ~group ~group_id:args.ec_group ~root_cap:(root_cap_of budget)
        |> Result.map_error (fun e -> `History_of e) in
    let* () = check (not (stopped operation budget)) `Stopped in
    (match Product.collect ~boot ~budget ~request ~args ~selection_bytes ~compatibility_bytes ~observe
             ~history ~cancelled:(fun () -> stopped operation budget) with
     | Ok material -> Ok material
     | Error e -> Error (`Collect e)) in
  match result with
  | Ok material ->
      let terminal = T.make_checkpoint_terminal (T.CollectedArtifact (args, material.Product.transfer.ct_artifact)) in
      let published =
        Arena.with_lock (fun () -> Registry.with_tables (fun () ->
            match
              Arena.open_single_locked ~boot ~budget ~kind:T.CkRequirements
                ~lease:(material.Product.transfer, material.Product.bytes)
            with
            | `Opened ->
                operation.aux <- Some terminal;
                operation.state <- Registry.TerminalState;
                Some terminal
            | _ -> None)) in
      (match published with
       | Some terminal -> T.locator_reply header terminal
       | None -> Registry.with_tables (fun () -> error_publish header binding operation T.CollectStage true))
  | Error reason ->
      refused "collect" reason;
      Registry.with_tables (fun () -> error_publish header binding operation T.CollectStage true)

(* NC03 encode：材料（plan / requirements / compatibility）按请求 Ref 取原字节，解码
   plan 取本 group 的组，history 同样逐项核实派生，走 Product.encode（编码额度 = 两倍
   bundle_bytes：目标缓冲 + 封存副本）与成对提交口。 *)
let run_encode_route ~request ~header ~boot ~budget
    ~(args : T.args_checkpoint_export_encode) (operation : Registry.operation) =
  let binding = args.ee_binding in
  Registry.with_tables (fun () -> operation.state <- Registry.Executing);
  let result =
    let* plan_bytes = material args.plan in
    let* requirements_bytes = material args.requirements in
    let* compatibility_bytes = material args.ee_compatibility in
    let* group =
      match T.decode_scope_checkpoint_plan S.message_limits plan_bytes with
      | Error _ -> Error `Decode
      | Ok plan ->
          (match T.checkpoint_plan_group plan ~group:args.ee_group with
           | Some (_, group, _, _, _) -> Ok group | None -> Error `Group) in
    let* history = Product.history_of ~boot ~binding ~group ~group_id:args.ee_group ~root_cap:(root_cap_of budget)
        |> Result.map_error (fun e -> `History_of e) in
    let marshal_working_bytes =
      match T.checkpoint_budget_binding budget with
      | Some (_, _, _, bundle, _) -> Int64.mul 2L (T.U.get bundle)
      | None -> 0L in
    let* () = check (not (stopped operation budget)) `Stopped in
    (match Product.encode ~boot ~budget ~request ~args ~plan_bytes ~requirements_bytes ~compatibility_bytes
            ~observe ~history ~cancelled:(fun () -> stopped operation budget) ~marshal_working_bytes with
     | Ok pair -> Ok pair
     | Error e -> Error (`Encode e)) in
  match result with
  | Ok pair ->
      (match publish_export ~request pair with
       | Ok terminal -> T.locator_reply header terminal
       | Error _ ->
           refused "encode" `Lease;
           Registry.with_tables (fun () -> error_publish header binding operation T.EncodeStage true))
  | Error reason ->
      refused "encode" reason;
      Registry.with_tables (fun () -> error_publish header binding operation T.EncodeStage true)

(* ordinary 通道入口。幂等：同 binding 已有 aux 重放原事实。import 要求实例为空
   （没有任何导入 arena、没有任何业务线）——在登记操作之前核，不推进序号。
   登记之前被拒的请求（序号 / 退役 / 预算 / 配对 / 实例非空）：该操作已上传的材料
   没有操作账本可挂、EndScope 永远回收不到 ⇒ 在 Registry 锁外按该操作精确回收
   （Arena 锁 → Registry 锁序），不动其它操作的材料。
   import / activate 等的实际工作在 Registry 锁外执行，只在发布时回到锁内。 *)
let run_request ~request ~header ~view =
  match !boot_ref with
  | None -> T.make_protocol_error header T.invalid_input T.not_admitted T.fact_unknown
  | Some boot ->
      if not (T.header_matches_boot boot header) then
        T.make_protocol_error header T.invalid_input T.not_admitted T.fact_unknown
      else
        let binding = T.checkpoint_request_binding view in
        let needs_empty_instance = match view with T.ImportCheckpoint _ -> true | _ -> false in
        let instance_empty =
          Arena.import_arena_count () = 0
          && Registry.with_tables (fun () ->
              let count = ref 0 in
              Registry.iter_lines (fun _ _ -> incr count);
              !count = 0) in
        let outcome =
          Registry.with_tables (fun () ->
              match Registry.find_operation binding with
              | Some { aux = Some aux; _ } ->
                  (* 幂等：同 binding 已有 aux ⇒ 原样重放。 *)
                  `Reply (T.locator_reply header aux)
              | Some _ ->
                  `Reply (T.make_protocol_error header T.BindingConflict T.ExistingOperation T.fact_unknown)
              | None -> (
                  match admit header binding request with
                  | `Rejected reply -> `Rejected_pre reply
                  | `Admitted budget when not (budget_pairing_ok budget view) ->
                      `Rejected_pre (T.make_protocol_error header T.invalid_input T.not_admitted T.fact_unknown)
                  | `Admitted budget when needs_empty_instance && not instance_empty ->
                      `Rejected_pre (T.make_protocol_error header T.invalid_state T.not_admitted T.fact_unknown)
                  | `Admitted budget ->
                      Registry.highest_seen := T.U.get (T.op_seq binding);
                      let operation = make_aux_operation binding in
                      Registry.register_operation binding operation;
                      match view with
                      | T.ImportCheckpoint args ->
                          `Run (fun () -> run_import ~header ~boot ~budget ~args operation)
                      | T.ActivateCheckpoint args ->
                          `Run (fun () -> run_activate ~header ~boot ~budget ~args operation)
                      | T.ObserveCheckpoint args ->
                          `Run (fun () -> run_observe ~header ~boot ~budget ~args operation)
                      | T.CollectCheckpoint args ->
                          `Run (fun () -> run_collect_route ~request ~header ~boot ~budget ~args operation)
                      | T.EncodeCheckpoint args ->
                          `Run (fun () -> run_encode_route ~request ~header ~boot ~budget ~args operation)))
        in
        match outcome with
        | `Reply reply -> reply
        | `Rejected_pre reply ->
            (* 只回收本被拒 binding (operation, seq) 的上传材料：同 id 异 seq 的在途操作
               （已登记、有自己的上传与 arena 条目）不受影响；Arena 锁内、Registry 锁外。 *)
            ignore (Arena.with_lock (fun () ->
                Arena.discard_rejected ~operation:(T.op_binding_operation binding)
                  ~seq:(T.U.get (T.op_seq binding))));
            reply
        | `Run run -> run ()

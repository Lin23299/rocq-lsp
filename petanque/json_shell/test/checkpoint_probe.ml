(* rmcp-13 原生恢复探针（复用真实处理器与真实 Rocq 内核；仅 ACK 的 durable_record
   由探针本地写临时日志，不声称完成 Manager 持久化协议）。

   原进程（导出侧）：证明前缀 3 步 durable ACK（第 3 步带 idtac 标记），然后全部走
   ordinary wire 路由：NC10 安全点观测 → observation 制品 → NC02 collect（selection /
   compatibility 按 PS34 形状构造，history 由 Pet 按 selection 逐项核实派生）→
   requirements → NC03 encode → NC04 下载 manifest + bundle → 内容寻址落盘 + fsync。
   导出用的 compatibility 由 IR18 角色的测试替身从真实 NC01 观测逆向派生。
   新进程（导入侧，fork + execv 自身，只读磁盘）：NC10 import 观测（IR21 preload 计划）
   → IR19 角色核 compat → 反例 → NC06 导入 → NC08 激活 → 生产同款同线续接到 Qed。
   同一探针还覆盖集中修复单：M1 恢复线属主、S1 拒绝前材料回收、S2 运行期插件身份、
   S3 无 doc / 歧义恢复线、S4 实例毒化、S5 激活等源、S6 取消 / 期限边界。
   不产生 PS27 / ControlGrant / IR18 安装身份；compat 的 installation_id 取实际可执行
   容器摘要，不代表受管安装根。 *)
module T = Ccv_protocol.Types
module S = Ccv_protocol.Strict_json
module R = Pet_native_runtime
module E = Pet_native_support.Pet_checkpoint_export
module O = Pet_native_support.Pet_checkpoint_observe
module A = Pet_native_support.Pet_checkpoint_dispatch
module Arena = Pet_native_support.Pet_checkpoint_arena
module Registry = Pet_native_support.Pet_registry
module Product = Pet_native_support.Pet_checkpoint_product
module History = Pet_native_support.Pet_checkpoint_history
module Restore = Pet_native_support.Pet_checkpoint_restore
module Shell = Petanque_shell.Shell
module J = Yojson.Safe

let get label = function Ok x -> x | Error _ -> failwith label
let require msg cond = if not cond then failwith msg
let member = J.Util.member
let json = J.to_string
let str = J.Util.to_string
let int = J.Util.to_int
let id x = get "id" (T.Id.make x)
let uint n = get "uint" (T.U.make (Int64.of_int n))
let digest s = get "digest" (T.Digest.make s)          (* 只校验 64 位小写 hex，不再哈希 *)
let na = {|{"status":"not_applicable"}|}
let seq = ref 0
let request meth args =
  incr seq;
  Printf.sprintf
    {|{"method":%S,"header":{"version":1,"instance":"probe","backend_epoch":1,"manager_epoch":1,"rpc_seq":%d},"args":%s}|}
    meth !seq args
let header = {|{"version":1,"instance":"probe","backend_epoch":1,"manager_epoch":1,"rpc_seq":0}|}

let decode raw = get ("request: " ^ raw) (T.decode_native_request S.message_limits raw)
let send raw =
  let req = decode raw in
  get "reply encoding" (T.encode_native_reply S.message_limits (R.step_reply ~request:req (T.native_request_view req)))
  |> J.from_string
(* 真实控制通道处理器（取消 / 查态），typed 请求 / 回复。 *)
let control raw =
  let req = get ("control: " ^ raw) (T.decode_control_request S.message_limits raw) in
  J.from_string (get "control reply" (T.encode_control_reply S.message_limits (R.control_handle req)))
let cancel operation_id =
  control (Printf.sprintf
    {|{"action":"cancel","header":%s,"operation_id":%S,"token_generation":1,"cancel_seq":1,"reason":"cancel"}|}
    header operation_id)
let result kind reply =
  match member "result" reply with
  | `Null -> failwith ("expected " ^ kind ^ " but got: " ^ json reply)
  | r -> require ("expected " ^ kind ^ ": " ^ json reply) (member "kind" r = `String kind); r
let is_error code reply =
  member "kind" reply = `String "protocol_error"
  && member "code" (member "error" reply) = `String code
let terminal_of reply = result "aux_terminal" reply |> member "terminal"
let error_stage reply =
  let terminal = terminal_of reply in
  require "aux error terminal" (member "kind" (member "value" terminal) = `String "error");
  member "stage" (member "value" terminal) |> str, member "execution_extent" terminal |> str
let expect_error label reply stage extent =
  let got_stage, got_extent = error_stage reply in
  require (label ^ ": expected " ^ stage ^ "/" ^ extent ^ ", got " ^ got_stage ^ "/" ^ got_extent ^ ": " ^ json reply)
    (got_stage = stage && got_extent = extent)

let binding ?(budget_id = None) ?(scope = "scope") op digest_value source =
  Printf.sprintf {|{"operation_id":"op-%d","operation_seq":%d,"request_digest":%S,"context":"ctx","scope":"%s","source":"%s","environment":"env","budget":"%s"}|}
    op op digest_value scope source
    (Stdlib.Option.value ~default:(Printf.sprintf "budget-%d" op) budget_id)

(* 请求摘要排 binding.request_digest：先用占位解码取真摘要，再以真摘要重建并复核。 *)
let prepare ?budget_id ?scope ~source meth op args =
  let raw = request meth (args (binding ?budget_id ?scope op (String.make 64 '0') source)) in
  let digest_value = get "request digest" (T.native_operation_digest S.message_limits (decode raw)) in
  let bound = binding ?budget_id ?scope op digest_value source in
  let raw = request meth (args bound) in
  require "request digest stable"
    (get "digest again" (T.native_operation_digest S.message_limits (decode raw)) = digest_value);
  digest_value, bound

let budget ?(id = None) ?(scope = "scope") ?(output = 2097152) ?(execution_ms = 60_000) ?(recovery_ms = 60_000) ?(output_ms = 60_000)
    meth op digest_value source purpose caps phase =
  let now = Registry.now_us () in
  let at ms = Int64.add now (Int64.of_int (ms * 1000)) in
  let deadline = at execution_ms in
  request "register_budget" (Printf.sprintf
    {|{"budget":{"budget":"%s","operation":"op-%d","operation_seq":%d,"scope":"%s","source":"%s","environment":"env","grant":"grant","grant_revision":1,"clock_boot":"clock","execution_deadline_us":%Ld,"recovery_deadline_us":%Ld,"output_deadline_us":%Ld,"output_bytes":%d,"purpose":%s,"checkpoint_limits":%s,"initial_request":{"method":%S,"phase":%s,"digest":%S}},"applied_grant":"grant"}|}
    (Stdlib.Option.value ~default:(Printf.sprintf "budget-%d" op) id) op op scope source deadline (at recovery_ms) (at output_ms) output purpose caps meth phase digest_value)
  |> send |> result "budget_registered" |> ignore

let boot ?(architecture = "x86_64") () =
  Printf.sprintf
    {|{"instance":"probe","backend_epoch":1,"manager_epoch":1,"artifact":"probe-artifact","environment":"env","clock_boot":"clock","platform":{"system":"Linux","architecture":"%s"},"channel_nonces":{"ordinary":"nonce-o","control":"nonce-c","source":"nonce-s","view":"nonce-v"},"ordinary_operation_capacity":64,"input_byte_quota":16777216,"view_byte_quota":16777216}|}
    architecture

let caps = {|{"status":"known","value":{"bundle_bytes":4194304,"metadata_bytes":1048576,"root_count":8}}|}
let export_purpose = {|{"kind":"checkpoint_control","control":"ctrl","operation":"export","attempt":"attempt"}|}
let import_purpose = {|{"kind":"checkpoint_control","control":"ctrl","operation":"import","attempt":"attempt"}|}
let phase x = Printf.sprintf {|{"status":"known","value":%S}|} x

let kind_name = function
  | T.CkSelection -> "checkpoint_selection" | T.CkRequirements -> "checkpoint_requirements"
  | T.CkPlan -> "checkpoint_plan" | T.CkManifest -> "checkpoint_manifest" | T.CkMap -> "checkpoint_map"
  | T.CkBundle -> "checkpoint_bundle" | T.CkCompatibility -> "checkpoint_compatibility"
  | T.CkObservation -> "checkpoint_observation" | T.CkPreloadPlan -> "checkpoint_preload_plan"
let kind_of = function
  | "checkpoint_selection" -> T.CkSelection | "checkpoint_requirements" -> T.CkRequirements
  | "checkpoint_plan" -> T.CkPlan | "checkpoint_manifest" -> T.CkManifest | "checkpoint_map" -> T.CkMap
  | "checkpoint_bundle" -> T.CkBundle | "checkpoint_compatibility" -> T.CkCompatibility
  | "checkpoint_observation" -> T.CkObservation | "checkpoint_preload_plan" -> T.CkPreloadPlan
  | other -> failwith ("artifact kind " ^ other)
let ref_json (ref : T.artifact_ref) =
  Printf.sprintf {|{"id":%S,"digest":%S,"bytes":%Ld,"kind":"%s"}|}
    (T.Id.get ref.artifact_id) (T.Digest.get ref.artifact_digest) (T.U.get ref.artifact_bytes)
    (kind_name ref.artifact_kind)
let ref_of j =
  { T.artifact_id = id (str (member "id" j)); artifact_digest = digest (str (member "digest" j));
    artifact_bytes = uint (int (member "bytes" j)); artifact_kind = kind_of (str (member "kind" j)) }
(* M4-origin 引用：id = digest = 实际字节摘要（PS02 后的 BlobRef 形状）。 *)
let m4ref kind bytes =
  let sha = S.sha256 bytes in
  { T.artifact_id = id sha; artifact_digest = digest sha;
    artifact_bytes = uint (String.length bytes); artifact_kind = kind }
let transfer ~operation (ref : T.artifact_ref) : T.checkpoint_transfer =
  { T.ct_transfer = ref.artifact_id; ct_operation = id (Printf.sprintf "op-%d" operation);
    ct_operation_seq = uint operation; ct_control = id "ctrl"; ct_attempt = id "attempt"; ct_artifact = ref }
let transfer_json (tr : T.checkpoint_transfer) = ref_json tr.ct_artifact
  |> fun artifact -> Printf.sprintf {|{"transfer":%S,"operation":%S,"operation_seq":%Ld,"control":"ctrl","attempt":"attempt","artifact":%s}|}
    (T.Id.get tr.ct_transfer) (T.Id.get tr.ct_operation) (T.U.get tr.ct_operation_seq) artifact

(* 真实 NC04 下载：经 typed 请求 / 回复把已登记租约里的整对象收齐并核摘要。 *)
let download (transfer : T.checkpoint_transfer) =
  let artifact = transfer.ct_artifact in
  let call meth args =
    let raw = request meth args in
    let reply = get ("blob request: " ^ raw) (T.decode_checkpoint_blob_request S.message_limits raw) in
    let encoded = get "blob reply" (T.encode_checkpoint_blob_reply S.message_limits (A.serve_download reply)) in
    let j = J.from_string encoded in
    require ("blob reply must echo header: " ^ encoded)
      (member "rpc_seq" (member "header" j) = `Int !seq);
    if member "kind" j = `String "protocol_error" then failwith ("NC04 download refused: " ^ encoded);
    member "result" j in
  let out = Buffer.create (Int64.to_int (T.U.get artifact.artifact_bytes)) in
  let rec loop n offset =
    let r = call "checkpoint_blob_pull"
        (Printf.sprintf {|{"transfer":%s,"expected_seq":%d,"offset":%d,"credit_bytes":8192}|} (transfer_json transfer) n offset) in
    require "blob chunk" (member "kind" r = `String "checkpoint_blob_chunk");
    let block = A.base64_decode (str (member "bytes" r)) in
    let stop = int (member "end_offset" r) in
    require "bounded contiguous chunk"
      (String.length block > 0 && String.length block <= 8192 && stop = offset + String.length block);
    Buffer.add_string out block;
    let eof = J.Util.to_bool (member "end" r) in
    let acked =
      call "checkpoint_blob_ack"
        (Printf.sprintf {|{"transfer":%S,"operation":%S,"seq":%d,"end_offset":%d,"digest":%S}|}
           (T.Id.get transfer.ct_transfer) (T.Id.get transfer.ct_operation) n stop (S.sha256 block)) in
    require "blob acked" (member "kind" acked = `String "checkpoint_blob_acked");
    if eof then () else loop (n + 1) stop
  in
  loop 1 0;
  let bytes = Buffer.contents out in
  require "whole object matches its ArtifactRef"
    (Int64.of_int (String.length bytes) = T.U.get artifact.artifact_bytes
     && S.sha256 bytes = T.Digest.get artifact.artifact_digest);
  bytes

(* 真实 NC04 上传：按请求 Ref 以 8192 字节块经 typed begin / chunk / finish。
   finish 的全文摘要不符 ⇒ Pet 拒绝登记，返回 false。 *)
let upload (transfer : T.checkpoint_transfer) bytes =
  let call meth args =
    let raw = request meth args in
    let reply = get ("blob upload request: " ^ raw) (T.decode_checkpoint_blob_request S.message_limits raw) in
    let encoded = get "blob reply" (T.encode_checkpoint_blob_reply S.message_limits (A.serve_upload reply)) in
    J.from_string encoded in
  let begun = call "checkpoint_blob_begin" (Printf.sprintf {|{"transfer":%s}|} (transfer_json transfer)) in
  require ("blob begin: " ^ json begun) (member "kind" begun = `String "result");
  (* 同一不可变 artifact 已完整登记 ⇒ 幂等回 registered，不再续传。 *)
  if member "kind" (member "result" begun) = `String "checkpoint_blob_registered" then true
  else begin
  require "blob begun" (member "kind" (member "result" begun) = `String "checkpoint_blob_begun");
  let size = String.length bytes in
  let rec chunk offset =
    if offset >= size then ()
    else
      let length = min 8192 (size - offset) in
      let block = String.sub bytes offset length in
      let r = call "checkpoint_blob_chunk"
          (Printf.sprintf {|{"transfer":%S,"operation":%S,"offset":%d,"bytes":%S}|}
             (T.Id.get transfer.ct_transfer) (T.Id.get transfer.ct_operation) offset (A.base64_encode block)) in
      require (Printf.sprintf "blob chunk ack (%s offset %d len %d): %s" (kind_name transfer.ct_artifact.T.artifact_kind) offset length (json r))
        (member "kind" r = `String "result"
         && member "kind" (member "result" r) = `String "checkpoint_blob_chunk_ack"
         && member "end_offset" (member "result" r) = `Int (offset + length));
      chunk (offset + length) in
  chunk 0;
  let finished = call "checkpoint_blob_finish"
      (Printf.sprintf {|{"transfer":%S,"operation":%S}|} (T.Id.get transfer.ct_transfer) (T.Id.get transfer.ct_operation)) in
  member "kind" finished = `String "result"
  && member "kind" (member "result" finished) = `String "checkpoint_blob_registered"
  end

(* 真实 NC04 release：整份材料已消费 / 明确放弃后才释放租约。 *)
let release (transfer : T.checkpoint_transfer) reason record =
  let raw = request "checkpoint_blob_release"
      (Printf.sprintf {|{"transfer":%S,"operation":%S,"reason":%S,"durable_record":%s}|}
         (T.Id.get transfer.ct_transfer) (T.Id.get transfer.ct_operation) reason record) in
  let reply = get "blob release request" (T.decode_checkpoint_blob_request S.message_limits raw) in
  let encoded = get "blob release reply" (T.encode_checkpoint_blob_reply S.message_limits (A.serve_release reply)) in
  member "kind" (J.from_string encoded) = `String "result"

(* IR18 角色的测试替身：从当前进程真实 NC01 观测按 checkpoint_observation_matches
   的逆向关系派生 compatibility；installation_id 取实际可执行容器摘要（无 U7
   安装根）；abi_digest = 规范化文档（去 abi_digest）的 sha256。 *)
let compatibility_of (observed : T.loaded_artifact_observation) =
  let source = J.from_string (get "observation" (T.encode_loaded_artifact_observation S.message_limits observed)) in
  let loads = J.Util.to_list (member "loads" source) in
  let role load r = member "role" load = `String r in
  let artifacts r = List.filter (fun load -> role load r) loads |> List.map (fun load -> member "artifact" load) in
  let pets = artifacts "pet" and rocq = artifacts "rocq" and runtimes = artifacts "ocaml_runtime" in
  require "one embedded pet artifact" (List.length pets = 1 && rocq <> [] && runtimes <> []);
  let plugins = List.filter (fun load -> role load "plugin") loads
    |> List.mapi (fun i load -> `Assoc [("ordinal", `Int i); ("logical_name", member "logical_name" load); ("artifact", member "artifact" load)]) in
  let doc =
    `Assoc [("schema_version", `Int 1); ("format_id", `String "ccv-rocq-state-graph"); ("format_version", `Int 1);
            ("installation_id", member "sha256" (List.hd pets));
            ("pet", List.hd pets); ("rocq", `List rocq);
            ("ocaml", `Assoc [("version", member "ocaml_version" source); ("runtime_artifacts", `List runtimes);
                              ("word_size", member "word_size" source); ("endian", member "endian" source); ("mode", member "mode" source)]);
            ("platform", member "platform" source); ("loaded_plugins", `List plugins);
            ("initialization_steps", member "initialization_steps" source);
            ("summary_registrations", member "summary_registrations" source)] in
  let canonical = get "canonical" (S.canonical S.message_limits (get "compat decode" (S.decode S.message_limits (J.to_string doc)))) in
  let doc = `Assoc (J.Util.to_assoc doc @ [("abi_digest", `String (S.sha256 canonical))]) in
  (* 自检：协议解码并按同一观察核一遍，确认派生关系正确。 *)
  let decoded = get "compat typed" (T.decode_checkpoint_compatibility S.message_limits (J.to_string doc)) in
  require "derived compatibility matches its own observation" (T.checkpoint_observation_matches decoded observed);
  J.to_string doc

(* 落盘：内容寻址文件 + fsync；目录项也 fsync。 *)
let write_file path bytes =
  let fd = Unix.openfile path [Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL] 0o600 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
      let rec all offset =
        if offset < String.length bytes then
          all (offset + Unix.write fd (Bytes.unsafe_of_string bytes) offset (String.length bytes - offset)) in
      all 0;
      Unix.fsync fd)
let fsync_dir dir =
  let fd = Unix.openfile dir [Unix.O_RDONLY] 0 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> Unix.fsync fd)
let read_file path =
  let ic = open_in_bin path in
  Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () ->
      really_input_string ic (in_channel_length ic))
let read_verified dir (ref : T.artifact_ref) =
  let bytes = read_file (Filename.concat dir (T.Digest.get ref.artifact_digest)) in
  require "disk material matches its sealed ref"
    (Int64.of_int (String.length bytes) = T.U.get ref.artifact_bytes
     && S.sha256 bytes = T.Digest.get ref.artifact_digest);
  bytes

let check_goal st expect_name =
  let token = Coq.Limits.create_atomic () in
  let goals = Coq.State.in_state ~token ~st ~f:(fun () ->
      let proof = match Coq.State.lemmas ~st with
        | Some p -> p | None -> failwith "proof stack missing" in
      require "proof name" (Coq.State.Proof.name proof = expect_name);
      let truth = match Nametab.locate (Libnames.qualid_of_string "True") with
        | Names.GlobRef.IndRef i -> Constr.mkIndU (i, UVars.Instance.empty)
        | _ -> failwith "True did not resolve to an inductive" in
      let goals = Coq.Goals.reify ~compact:false
          ~ppx:(fun _ sigma ty -> Constr.equal (EConstr.to_constr sigma ty) truth) proof in
      match goals.goals with [goal] -> goal.ty | _ -> false) () in
  match goals.r with
  | Coq.Protect.R.Completed (Ok true) -> ()
  | _ -> failwith "restored root did not expose the focused True goal"

let script = "Lemma ck_probe : True.\nProof.\nidtac \"ck-prefix-marker\".\nexact I.\nQed.\n"
let marker = "ck-prefix-marker"

(* 节点消息 = (级别, payload)；免重放判据看 payload 的正文。 *)
let message_text ((_, payload) : Fleche.Doc.Node.Message.t) =
  Format.asprintf "%a" Pp.pp_with payload.Coq.Message.Payload.msg
let contains hay needle =
  let n = String.length needle in
  let rec go i = i + n <= String.length hay && (String.sub hay i n = needle || go (i + 1)) in
  go 0
let index_sub hay needle =
  let n = String.length needle in
  let rec go i = if i + n > String.length hay then failwith "index_sub" else if String.sub hay i n = needle then i else go (i + 1) in
  go 0

let init ?architecture () =
  let boot_binding = get "boot" (T.decode_native_boot_binding S.message_limits (boot ?architecture ())) in
  R.init_kernel ~roots:[Sys.getcwd ()];
  R.init_tables ~boot:boot_binding;
  let uri = Lang.LUri.of_string "file:///tmp/ck_probe_bootstrap.v"
    |> Lang.LUri.File.of_uri |> get "bootstrap file URI" in
  let doc = Shell.make_doc ~token:(Coq.Limits.create_atomic ()) ~uri ~raw:"" in
  (match doc.completed with
   | Fleche.Doc.Completion.Failed _ -> failwith "checkpoint bootstrap failed"
   | _ ->
       (* 探针自己扮演 bootstrap_root（dispatch 的受限初始化根）：建根点紧跟 make_doc。 *)
       O.mark_root_boundary ());
  boot_binding

let loaded ~boot () = O.loaded ~boot ~capabilities:A.wired_capabilities ()

(* 真实 NB05：source_begin / chunk / finish（id 与字节由调用方给）。 *)
let upload_source source_id script_text =
  let send meth args =
    let raw = request meth args in
    let req = get raw (T.decode_source_request S.message_limits raw) in
    get "source reply" (T.encode_source_reply S.message_limits (R.source_handle req)) |> J.from_string
  in
  ignore (send "source_begin" (Printf.sprintf {|{"source":"%s","size":%d,"digest":%S}|} source_id (String.length script_text) (S.sha256 script_text)));
  ignore (send "source_chunk" (Printf.sprintf {|{"source":"%s","offset":0,"bytes":"%s"}|} source_id (A.base64_encode script_text)));
  ignore (result "registered" (send "source_finish" (Printf.sprintf {|{"source":"%s"}|} source_id)))

let ack binding_text n receipt =
  let key = member "key" receipt in
  let path, oc = Filename.open_temp_file ~temp_dir:"." "checkpoint-ack-" ".json" in
  Fun.protect ~finally:(fun () -> close_out_noerr oc; Sys.remove path) (fun () ->
      output_string oc (json receipt); flush oc;
      Unix.fsync (Unix.descr_of_out_channel oc);
      let reply = send (request "ack_step" (Printf.sprintf {|{"binding":%s,"proof":{"receipt":%s,"durable_record":"record-%d"}}|} binding_text (json key) n)) in
      let acked = result "ack" reply |> member "ack" in
      require "ack key" (member "receipt" acked = key);
      require "ack sequence" (int (member "acked_through" acked) = n);
      Int64.of_int (int (member "line_revision" acked)))

let proof_doc binding_value =
  Option.get (Option.get (Registry.with_tables (fun () -> Registry.find_operation binding_value))).doc

(* EndScope 回执里的事实：Ended 载荷本身就是 {kind=ended; scope; status=closing|closed;
   reclaim}（Step 载荷才再包一层 fact）。 *)
let ended_status reply =
  match member "result" reply with
  | `Null -> "protocol_error"
  | r when member "kind" r = `String "protocol_error" -> "protocol_error"
  | r ->
      let payload = member "payload" (member "receipt" r) in
      require ("ended receipt expected: " ^ json r) (member "kind" payload = `String "ended");
      member "status" payload |> str

(* 真实 EndScope（N05）：对 scope 关闭；返回 reply。 *)
let end_scope op scope_name =
  let args b = Printf.sprintf {|{"binding":%s,"scope":"%s","expected_revision":0}|} b scope_name in
  let digest_value, bound = prepare ~budget_id:(Some (Printf.sprintf "budget-%d-end" op)) ~scope:scope_name ~source:"src" "end_scope" op args in
  budget ~id:(Some (Printf.sprintf "budget-%d-end" op)) ~scope:scope_name "end_scope" op digest_value "src" {|{"kind":"task"}|} na na;
  send (request "end_scope" (args bound))

(* —— 导出侧（原进程）—— *)
let run_parent () =
  let boot_binding = init () in
  (* S5 根边界（NC01 root_loads 的生产事实）：init 的 bootstrap 空文档已建根 ⇒ 值 ≥ 3，
     且等于那一刻 Dynamic 条目的 ordinal 上界。 *)
  let bound0 = O.root_loads_bound () in
  require "S5 root boundary recorded at the bootstrap root" (bound0 >= 3L);
  require "S5 root boundary equals the dynamic ordinal bound at that point"
    (O.dynamic_count () = Some bound0);
  let source_digest = S.sha256 script in
  upload_source "src" script;
  let begin_args b = Printf.sprintf {|{"binding":%s,"line":"line","expected_revision":0,"edit":{"kind":"append"},"script_source":"src"}|} b in
  let digest_value, bound = prepare ~source:"src" "begin_line" 1 begin_args in
  budget ~output:1048576 "begin_line" 1 digest_value "src" {|{"kind":"task"}|} na na;
  let b = match T.native_request_view (decode (request "begin_line" (begin_args bound))) with
    | T.BeginLineRequest (_, b, _, _, _, _) -> b | _ -> failwith "begin binding" in
  ignore (send (request "begin_line" (begin_args bound)));
  let pull n =
    let r = send (request "pull_step" (Printf.sprintf {|{"binding":%s,"expected_step_seq":%d}|} bound n)) |> result "receipt" |> member "receipt" in
    r, member "fact" (member "payload" r) in
  let step n =
    let receipt, fact = pull n in
    ignore (ack bound n receipt);
    fact in
  let one, first = pull 1 in
  require "pending frontier was collectable"
    (Result.is_error (E.capture ~binding:b ~line:(id "line") ~revision:0L ~frontier:(id (str (member "node" first))) ~root_cap:8L));
  ignore (ack bound 1 one);
  let two, second = pull 2 in
  let revision = ack bound 2 two in
  let p = get "ACKed capture" (E.capture ~binding:b ~line:(id "line") ~revision ~frontier:(id (str (member "node" second))) ~root_cap:8L) in
  require "source identity" (p.source = "src" && p.source_digest = source_digest && p.source_bytes = String.length script);
  require "two real steps" (Array.length p.steps = 2);
  Array.iteri (fun i (step : E.packed_step) ->
      let fact = if i = 0 then first else second in
      require "receipt node and parent" (step.node = str (member "node" fact) && step.parent = str (member "parent" fact));
      require "receipt offsets" (step.start = Int64.of_int (int (member "command_start" fact)) && step.stop = Int64.of_int (int (member "command_end" fact)));
      require "proof state and AST" (Coq.State.lemmas ~st:step.state <> None && Coq.Ast.loc step.ast <> None)) p.steps;
  require "unadorned initialization root" (p.root = p.steps.(0).parent && Coq.State.lemmas ~st:p.root_state = None);
  require "stale revision" (E.capture ~binding:b ~line:(id "line") ~revision:(Int64.pred revision) ~frontier:(id (str (member "node" second))) ~root_cap:8L = Error E.Unavailable);
  require "root limit includes init" (E.capture ~binding:b ~line:(id "line") ~revision ~frontier:(id (str (member "node" second))) ~root_cap:2L = Error E.Limit);
  (* 第三步：带标记的 idtac——免重放判据的真实消息来源。 *)
  let three, _ = pull 3 in
  (* S5 续：已有文档的步进不新增 Dynamic 加载 ⇒ 边界不变。文档内容触发的加载
     （Require Import Lia ⇒ micromega 插件）会改变本实例的插件集，放到独立子进程
     --root-boundary-child 里核对（不污染下面 IR19 用的本实例观测）。 *)
  require "S5 root boundary unchanged after stepping the first document"
    (O.root_loads_bound () = bound0 && O.dynamic_count () = Some bound0);
  let revision = ack bound 3 three in
  let p = get "ACKed capture with marker"
      (E.capture ~binding:b ~line:(id "line") ~revision ~frontier:(id "node-1-3") ~root_cap:8L) in
  require "three real steps" (Array.length p.steps = 3);
  let doc = proof_doc b in
  let marker_node = List.find (fun (n : Fleche.Doc.Node.t) -> Int64.of_int n.range.end_.offset = p.steps.(2).stop) doc.Fleche.Doc.nodes in
  require "the idtac marker is a real message on the executed node"
    (List.exists (fun m -> contains (message_text m) marker) (Fleche.Doc.Node.messages marker_node));
  require "marker step kept the proof open" (Coq.State.lemmas ~st:p.steps.(2).state <> None);
  Printf.printf "original process %d: three ACKed steps captured (marker message on node 3), line revision %Ld\n%!"
    (Unix.getpid ()) revision;
  (* —— NC10 export observe：安全点观测 → observation 制品（wire）—— *)
  let observe_args b = Printf.sprintf {|{"binding":%s,"control":"ctrl","attempt":"attempt","preload":%s}|} b na in
  let digest2, bound2 = prepare ~source:"src" "checkpoint_observe" 2 observe_args in
  budget "checkpoint_observe" 2 digest2 "src" export_purpose caps na;
  let observed_terminal = terminal_of (send (request "checkpoint_observe" (observe_args bound2))) in
  require ("observed terminal: " ^ json observed_terminal)
    (member "kind" (member "value" observed_terminal) = `String "checkpoint_observed");
  let observation_ref = ref_of (member "observation" (member "value" observed_terminal)) in
  let observation_bytes = download (transfer ~operation:2 observation_ref) in
  let observation = get "observation" (T.decode_loaded_artifact_observation S.message_limits observation_bytes) in
  let compatibility_bytes = compatibility_of observation in
  let compatibility = m4ref T.CkCompatibility compatibility_bytes in
  Printf.printf "original process %d: NC10 observation %d bytes sealed as artifact; compatibility derived\n%!"
    (Unix.getpid ()) (String.length observation_bytes);
  (* —— NC02 collect（wire）：selection 按 PS34 形状按 wire JSON 构造并经 typed 解码校验 —— *)
  let lineage = id "lineage" in
  (* 合同形状（native-driver §9.3 / proof-store §8.1）：每 path 保 entry 至 frontier 的完整
     已采用序列——零步 Entry 是原起点（该线已登记的根，与 n 个已 ACK 步区分），之后每个
     已 ACK 步一个 Step 边界（step id 即该步到达的 native node）。前沿 = 最后一个 Step。 *)
  let steps = Array.length p.steps in
  let boundary i = T.CbStep (lineage, id p.steps.(i).node) in
  let boundaries = T.CbEntry lineage :: List.init steps boundary in
  let frontier_boundary = boundary (steps - 1) in
  let boundary_json = function
    | T.CbEntry l -> `Assoc [("kind", `String "entry"); ("lineage", `String (T.Id.get l))]
    | T.CbStep (l, step) -> `Assoc [("kind", `String "step"); ("lineage", `String (T.Id.get l)); ("step", `String (T.Id.get step))] in
  let path_json ?(boundaries = boundaries) ?(frontier = frontier_boundary) ?(source = "src") () =
    `Assoc [("lineage", `String "lineage"); ("path_revision", `Int (Int64.to_int revision)); ("proof", `String "proof");
            ("entry_proof", `String "entry-proof"); ("source_anchor", `String "anchor"); ("source", `String source);
            ("environment", `String "env"); ("frontier", boundary_json frontier);
            ("boundaries", `List (List.map boundary_json boundaries))] in
  let group_json ?(native_scope = "scope") ?(path = path_json ()) ?(line_revision = Int64.to_int revision) () =
    `Assoc [("group_id", `String "group"); ("owner_scope", `String "scope"); ("native_scope", `String native_scope);
            ("workspace", `String "workspace"); ("instance", `String (T.Id.get (T.boot_instance boot_binding)));
            ("backend_epoch", `Int (Int64.to_int (T.U.get (T.boot_backend_epoch boot_binding)))); ("context", `String "ctx");
            ("environment", `String "env"); ("paths", `List [path]);
            ("line_bindings", `List [`Assoc [("lineage", `String "lineage");
                  ("native_line", `Assoc [("id", `String "line"); ("revision", `Int line_revision)])]])] in
  let covered = `List [`Assoc [("scope", `String "scope"); ("revision", `Int 1); ("parent", `Assoc [("kind", `String "none")])]] in
  let selection_bytes_of group =
    J.to_string (`Assoc [("schema_version", `Int 1); ("selection_id", `String "selection"); ("control_id", `String "ctrl");
            ("run_id", `String "run"); ("scope", `String "scope"); ("pause_revision", `Int 1); ("covered_scopes", covered);
            ("groups", `List [group]); ("reused_bindings", `List []); ("selected_lineages", `List [`String "lineage"]);
            ("input_facts", `List []); ("stop_facts", `List [])]) in
  let collect_args selection_ref b =
    Printf.sprintf {|{"binding":%s,"control":"ctrl","attempt":"attempt","phase":"collect","selection":%s,"group":"group","compatibility":%s}|}
      b (ref_json selection_ref) (ref_json compatibility) in
  let collect op selection_bytes =
    let selection_ref = m4ref T.CkSelection selection_bytes in
    ignore (get "selection" (T.decode_checkpoint_selection S.message_limits selection_bytes));
    let args = collect_args selection_ref in
    let digest, bound = prepare ~source:"src" "checkpoint_export" op args in
    budget "checkpoint_export" op digest "src" export_purpose caps (phase "collect");
    require "selection uploaded" (upload (transfer ~operation:op selection_ref) selection_bytes);
    require "compatibility uploaded" (upload (transfer ~operation:op compatibility) compatibility_bytes);
    let reply = send (request "checkpoint_export" (args bound)) in
    selection_ref, reply in
  let selection_bytes = selection_bytes_of (group_json ()) in
  let selection_ref, reply = collect 3 selection_bytes in
  let collected = terminal_of reply in
  require ("collected terminal: " ^ json collected)
    (member "kind" (member "value" collected) = `String "checkpoint_collected");
  let requirements_ref = ref_of (member "requirements" (member "value" collected)) in
  let requirements_bytes = download (transfer ~operation:3 requirements_ref) in
  let requirements_typed = get "requirements" (T.decode_checkpoint_requirements S.message_limits requirements_bytes) in
  require "requirements describe the zero-step entry and the three acknowledged steps" (List.length requirements_typed.cr_nodes = 4);
  require "requirements record the registered root then the actual native nodes"
    (List.map (fun (m : T.checkpoint_node_meta) -> T.Id.get m.cnm_old_node) requirements_typed.cr_nodes
     = p.root :: List.map (fun (s : E.packed_step) -> s.node) (Array.to_list p.steps));
  require "the zero-step entry has no command span and no parent"
    (match requirements_typed.cr_nodes with
     | entry :: _ -> entry.cnm_parent = T.KNotApplicable && entry.cnm_start = uint 0 && entry.cnm_end = uint 0
     | [] -> false);
  Printf.printf "original process %d: NC02 collect produced requirements for %d real nodes\n%!" (Unix.getpid ()) steps;
  (* —— NC02 负例：selection 与实际 ACK 前沿 / 线版本 / scope / 源不符 ⇒ 拒，原状态不动 —— *)
  let line_frontier () = (Option.get (Registry.with_tables (fun () -> Registry.find_line (id "line")))).Registry.frontier in
  let refused op label selection_bytes =
    let _, reply = collect op selection_bytes in
    expect_error label reply "checkpoint_collect" "partial_known";
    require (label ^ ": original line untouched")
      (line_frontier () = id "node-1-3" && Registry.with_tables (fun () -> !Registry.highest_seen) = Int64.of_int op) in
  (* 漏掉前沿：边界止于第 2 步（选择没有覆盖到当前 ACK 前沿）。 *)
  refused 4 "collect with a selection that omits the current frontier"
    (selection_bytes_of (group_json ~path:(path_json ~boundaries:[T.CbEntry lineage; boundary 0; boundary 1] ~frontier:(boundary 1) ()) ()));
  (* 不齐的映射：把零步 Entry 与第 1 步合并的旧形状（Entry 之后只剩 2 个 Step）⇒ 拒，
     不静默接受。 *)
  refused 5 "collect with a misaligned entry merged into the first step"
    (selection_bytes_of (group_json ~path:(path_json ~boundaries:[T.CbEntry lineage; boundary 1; boundary 2] ~frontier:(boundary 2) ()) ()));
  (* 线版本不符。 *)
  refused 6 "collect with a stale line revision" (selection_bytes_of (group_json ~line_revision:(Int64.to_int revision - 1) ()));
  (* native scope 不是本操作的 owner scope。 *)
  refused 7 "collect for another native scope" (selection_bytes_of (group_json ~native_scope:"other-scope" ()));
  (* 路径源不是执行源。 *)
  refused 8 "collect for a path with a different source" (selection_bytes_of (group_json ~path:(path_json ~source:"src-x" ()) ()));
  Printf.printf "original process %d: NC02 refused 5 selections that do not match the acknowledged line (including the collapsed entry shape)\n%!" (Unix.getpid ());  (* —— PS26 plan（抽象类型：按 wire JSON 构造并经 typed 解码校验）→ NC03 encode（wire）—— *)
  let requirements_m4 = m4ref T.CkRequirements requirements_bytes in
  let plan_bytes =
    J.to_string (`Assoc [("schema_version", `Int 1); ("plan_id", `String "plan"); ("control_id", `String "ctrl"); ("run_id", `String "run");
            ("scope", `String "scope"); ("scope_revision", `Int 1); ("pause_revision", `Int 1);
            ("manager_epoch", `Int (Int64.to_int (T.U.get (T.boot_manager_epoch boot_binding)))); ("authority_ref", `String "authority");
            ("input_facts", `List []); ("stop_facts", `List []); ("covered_scopes", covered); ("groups", `List [group_json ()]);
            ("reused_bindings", `List []); ("selected_lineages", `List [`String "lineage"]);
            ("selection", J.from_string (ref_json selection_ref)); ("requirements", `List [J.from_string (ref_json requirements_m4)]);
            ("source_materials", `List [`String "src"]); ("budget", `String "budget-9")]) in
  ignore (get "plan" (T.decode_scope_checkpoint_plan S.message_limits plan_bytes));
  let plan_ref = m4ref T.CkPlan plan_bytes in
  let encode_args b =
    Printf.sprintf {|{"binding":%s,"control":"ctrl","attempt":"attempt","phase":"encode","plan":%s,"requirements":%s,"group":"group","compatibility":%s}|}
      b (ref_json plan_ref) (ref_json requirements_m4) (ref_json compatibility) in
  let digest9, bound9 = prepare ~source:"src" "checkpoint_export" 9 encode_args in
  budget "checkpoint_export" 9 digest9 "src" export_purpose caps (phase "encode");
  List.iter (fun (ref, bytes) -> require ("upload " ^ kind_name ref.T.artifact_kind) (upload (transfer ~operation:9 ref) bytes))
    [(plan_ref, plan_bytes); (requirements_m4, requirements_bytes); (compatibility, compatibility_bytes)];
  let exported = terminal_of (send (request "checkpoint_export" (encode_args bound9))) in
  require ("exported terminal: " ^ json exported)
    (member "kind" (member "value" exported) = `String "checkpoint_exported");
  let manifest_ref = ref_of (member "manifest" (member "value" exported)) in
  let bundle_ref = ref_of (member "bundle" (member "value" exported)) in
  let manifest_bytes = download (transfer ~operation:9 manifest_ref) in
  let bundle_bytes = download (transfer ~operation:9 bundle_ref) in
  let manifest = get "manifest" (T.decode_checkpoint_coverage_manifest S.message_limits manifest_bytes) in
  require "manifest covers the entry root and three acknowledged steps" (List.length manifest.ccm_nodes = 4);
  Printf.printf "original process %d: NC03 encode produced manifest %d + bundle %d bytes over the wire\n%!"
    (Unix.getpid ()) (String.length manifest_bytes) (String.length bundle_bytes);
  (* 落盘：内容寻址 + 记录；fsync 文件与目录。 *)
  let dir = Filename.concat (Sys.getcwd ()) (Printf.sprintf "checkpoint-disk-%d" (Unix.getpid ())) in
  Unix.mkdir dir 0o700;
  List.iter (fun bytes -> write_file (Filename.concat dir (S.sha256 bytes)) bytes)
    [manifest_bytes; bundle_bytes; plan_bytes; requirements_bytes; compatibility_bytes; script];
  let manifest_ref = m4ref T.CkManifest manifest_bytes and bundle_ref = m4ref T.CkBundle bundle_bytes in
  let plan_ref = m4ref T.CkPlan plan_bytes in
  let requirements_m4 = m4ref T.CkRequirements requirements_bytes in
  let compatibility_m4 = m4ref T.CkCompatibility compatibility_bytes in
  let record =
    `Assoc [("manifest", J.from_string (ref_json manifest_ref)); ("bundle", J.from_string (ref_json bundle_ref));
            ("plan", J.from_string (ref_json plan_ref)); ("requirements", J.from_string (ref_json requirements_m4));
            ("compatibility", J.from_string (ref_json compatibility_m4));
            ("source", `Assoc [("id", `String "src"); ("digest", `String source_digest); ("bytes", `Int (String.length script))]);
            ("group", `String "group"); ("control", `String "ctrl"); ("attempt", `String "attempt");
            ("lineage", `String "lineage"); ("cache", `String "cache")] in
  write_file (Filename.concat dir "record.json") (J.to_string record);
  fsync_dir dir;
  Printf.printf "original process %d: v1 manifest %d bytes + bundle %d bytes sealed to disk (fsync) at %s\n%!"
    (Unix.getpid ()) (String.length manifest_bytes) (String.length bundle_bytes) dir;
  (* 热线继续：导出没有扰动原热 owner。 *)
  ignore (step 4);
  let five, fact = pull 5 in
  let start = int (member "command_start" fact) and stop = int (member "command_end" fact) in
  require "hot parent reached Qed" (String.trim (String.sub script start (stop - start)) = "Qed.");
  ignore (ack bound 5 five);
  (* —— 新进程导入：错平台反例（compat 必须在解码前拒）+ happy 路径 —— *)
  let exe = if Filename.is_relative Sys.executable_name then Filename.concat (Sys.getcwd ()) Sys.executable_name else Sys.executable_name in
  let spawn args =
    match Unix.fork () with
    | 0 -> (try Unix.execv exe (Array.of_list (exe :: args)) with _ -> Unix._exit 127)
    | pid ->
        let _, status = Unix.waitpid [] pid in
        require ("fresh Pet child " ^ String.concat " " args ^ " failed") (status = Unix.WEXITED 0) in
  spawn ["--restore-child"; dir; "wrong-platform"];
  spawn ["--restore-child"; dir; "happy"];
  spawn ["--root-boundary-child"];
  List.iter (fun f -> Sys.remove (Filename.concat dir f))
    ["record.json"; S.sha256 manifest_bytes; S.sha256 bundle_bytes; S.sha256 plan_bytes;
     S.sha256 requirements_bytes; S.sha256 compatibility_bytes; S.sha256 script];
  Unix.rmdir dir;
  (* 观察 / 失败加载 *)
  let obs = O.snapshot () in
  require "runtime observation" (obs.word_size = Sys.word_size && obs.ocaml_version = Sys.ocaml_version && obs.main_units <> [] && not obs.overflow);
  let missing, oc = Filename.open_temp_file ~temp_dir:"." "checkpoint-missing-" ".cmxs" in
  close_out oc;
  Sys.remove missing;
  (match O.load_module missing with
   | () -> failwith "unexpected successful load"
   | exception Dynlink.Error _ -> ());
  let after = O.snapshot () in
  require "real failed load is recorded"
    (after.events = obs.events @ [{ O.call = O.Coq_module missing; returned = false; nested = 0 }]
     && after.public_dynamic_units = obs.public_dynamic_units);
  (* —— S1：登记前被拒的请求，其已上传材料须精确回收 —— *)
  let import_args b =
    Printf.sprintf {|{"binding":%s,"control":"ctrl","attempt":"attempt","cache":"cache-x","plan":%s,"group":"group","manifest":%s,"bundle":%s,"compatibility":%s}|}
      b (ref_json plan_ref) (ref_json manifest_ref) (ref_json bundle_ref) (ref_json compatibility_m4) in
  let digest10, bound10 = prepare ~source:"src" "checkpoint_import" 10 import_args in
  budget "checkpoint_import" 10 digest10 "src" import_purpose caps na;
  let reserved_before = Registry.with_tables (fun () -> !Registry.input_reserved) in
  List.iter (fun (ref, bytes) -> require ("S1 upload " ^ kind_name ref.T.artifact_kind) (upload (transfer ~operation:10 ref) bytes))
    [(plan_ref, plan_bytes); (requirements_m4, requirements_bytes); (compatibility_m4, compatibility_bytes);
     (manifest_ref, manifest_bytes); (bundle_ref, bundle_bytes)];
  let reserved_uploaded = Registry.with_tables (fun () -> !Registry.input_reserved) in
  require "S1: uploads reserved input quota" (reserved_uploaded > reserved_before);
  let reply = send (request "checkpoint_import" (import_args bound10)) in
  require "S1: import into a non-empty instance is not admitted" (is_error "invalid_state" reply);
  require "S1: the rejected operation's materials are reclaimed precisely"
    (Registry.with_tables (fun () -> !Registry.input_reserved) = reserved_before
     && Registry.with_tables (fun () -> !Registry.highest_seen) = 9L);
  Printf.printf "original process %d: S1 reclaimed %Ld bytes uploaded for a request rejected before registration\n%!"
    (Unix.getpid ()) (Int64.sub reserved_uploaded reserved_before);
  (* S1 回归面：同 id 异 seq 的在途上传不受被拒请求影响。为 (op-11, seq 11) 上传同一
     bundle（上传须经配对预算准入，所以先为 op-11 登记 import 预算），再发 op-11/seq-12
     的请求——序号缺口 ⇒ 登记前被拒，回收只按 (operation, seq) 命中，(11, 11) 的材料与
     配额必须原样保留；随后 (11, 11) 自己的请求被拒（序号仍未被消费，最高已见仍是 9）
     才精确回收它。 *)
  let binding_seq op seq digest_value source =
    Printf.sprintf
      {|{"operation_id":"op-%d","operation_seq":%d,"request_digest":%S,"context":"ctx","scope":"scope","source":"%s","environment":"env","budget":"budget-%d"}|}
      op seq digest_value source op in
  let prepare_seq meth op seq args =
    let raw = request meth (args (binding_seq op seq (String.make 64 '0') "src")) in
    let digest_value = get "request digest" (T.native_operation_digest S.message_limits (decode raw)) in
    let bound = binding_seq op seq digest_value "src" in
    require "request digest stable"
      (get "digest again" (T.native_operation_digest S.message_limits (decode (request meth (args bound)))) = digest_value);
    bound in
  ignore (prepare_seq "checkpoint_import" 11 11 import_args);
  let bound11 = prepare_seq "checkpoint_import" 11 11 import_args in
  let digest11 = get "request digest" (T.native_operation_digest S.message_limits (decode (request "checkpoint_import" (import_args bound11)))) in
  budget "checkpoint_import" 11 digest11 "src" import_purpose caps na;
  let reserved_clean = Registry.with_tables (fun () -> !Registry.input_reserved) in
  require "S1 regression: upload for the in-flight (op-11, seq 11) registers"
    (upload (transfer ~operation:11 bundle_ref) bundle_bytes);
  let reserved_inflight = Registry.with_tables (fun () -> !Registry.input_reserved) in
  require "S1 regression: the in-flight upload holds quota" (reserved_inflight > reserved_clean);
  let gap = send (request "checkpoint_import" (import_args (prepare_seq "checkpoint_import" 11 12 import_args))) in
  require ("S1 regression: same id with another seq is rejected before registration: " ^ json gap)
    (is_error "sequence_gap" gap);
  require "S1 regression: the rejected (op-11, seq 12) request leaves the (op-11, seq 11) material and quota untouched"
    ((match Arena.material_bytes bundle_ref with `Ok _ -> true | _ -> false)
     && Registry.with_tables (fun () -> !Registry.input_reserved) = reserved_inflight);
  let own = send (request "checkpoint_import" (import_args (prepare_seq "checkpoint_import" 11 11 import_args))) in
  require ("S1 regression: (op-11, seq 11) itself is rejected before registration: " ^ json own)
    (is_error "sequence_gap" own);
  require "S1 regression: its own rejection reclaims exactly its material"
    (Arena.material_bytes bundle_ref = `Missing
     && Registry.with_tables (fun () -> !Registry.input_reserved) = reserved_clean
     && Registry.with_tables (fun () -> !Registry.highest_seen) = 9L);
  (* —— S2：运行期 findlib 插件加载后文件身份读不到 ⇒ 观测不完整 ⇒ 在任何解码前拒 —— *)
  let plugin_dir = Filename.concat (Sys.getcwd ()) (Printf.sprintf "checkpoint-plugin-%d" (Unix.getpid ())) in
  Unix.mkdir plugin_dir 0o700;
  let plugin = Filename.concat plugin_dir "nums.cmxs" in
  write_file plugin (read_file "/home/ubuntu/.opam/rocq90/lib/ocaml/nums.cmxs");
  O.load_findlib_file plugin;
  (match loaded ~boot:boot_binding () with
   | Some observed ->
       require "S2: the runtime findlib plugin is part of the observation as a dynamic plugin load"
         (List.exists (fun (load : T.loaded_artifact) -> load.T.la_role = T.LdPlugin && load.la_kind = T.LkDynamic) observed.T.lao_loads)
   | None -> failwith "S2: a complete observation was expected right after a real plugin load");
  Sys.remove plugin;
  Unix.rmdir plugin_dir;
  require "S2: an unreadable loaded plugin makes the observation incomplete" (loaded ~boot:boot_binding () = None);
  (* S1 的请求在登记前被拒、不消费序号 ⇒ 这里仍用 op-10。 *)
  let digest10b, bound10b = prepare ~budget_id:(Some "budget-10-observe") ~source:"src" "checkpoint_observe" 10 observe_args in
  budget ~id:(Some "budget-10-observe") "checkpoint_observe" 10 digest10b "src" export_purpose caps na;
  expect_error "S2: incomplete runtime identity is refused before anything" (send (request "checkpoint_observe" (observe_args bound10b)))
    "checkpoint_validate" "partial_known";
  Printf.printf "original process %d: S2 runtime plugin identity enforced\n%!" (Unix.getpid ());
  (* —— S4：实例毒化后拒新工作、仍可对账 —— *)
  Registry.poison ();
  let begin_digest, begin_bound = prepare ~source:"src" "begin_line" 12 begin_args in
  require "S4: a poisoned instance refuses new work" (is_error "invalid_state" (send (request "begin_line" (begin_args begin_bound))));
  let status_reply = send (request "operation_status" (Printf.sprintf {|{"binding":%s}|} bound)) in
  require ("S4: a poisoned instance still answers reconciliation: " ^ json status_reply)
    (member "kind" status_reply = `String "result"
     && member "kind" (member "result" status_reply) = `String "status");
  Printf.printf "original process %d: S4 poisoned instance refuses new work\n%!" (Unix.getpid ());
  Printf.printf "checkpoint probe: original hot parent %d ACKed through Qed; fresh processes restored from disk.\n%!" (Unix.getpid ())

(* —— 导入侧（新进程，只读磁盘）—— *)
let restore_child dir mode =
  let architecture = match mode with "wrong-platform" -> "aarch64" | _ -> "x86_64" in
  let _boot_binding = init ~architecture () in
  let observed = O.snapshot () in
  let record = J.from_string (read_file (Filename.concat dir "record.json")) in
  let manifest_ref = ref_of (member "manifest" record) and bundle_ref = ref_of (member "bundle" record) in
  let plan_ref = ref_of (member "plan" record) and requirements_m4 = ref_of (member "requirements" record) in
  let compatibility = ref_of (member "compatibility" record) in
  let manifest_bytes = read_verified dir manifest_ref and bundle_bytes = read_verified dir bundle_ref in
  let plan_bytes = read_verified dir plan_ref and requirements_bytes = read_verified dir requirements_m4 in
  let compatibility_bytes = read_verified dir compatibility in
  let source_ref = member "source" record in
  let source_bytes = read_verified dir { T.artifact_id = id (str (member "id" source_ref));
    artifact_digest = digest (str (member "digest" source_ref)); artifact_bytes = uint (int (member "bytes" source_ref));
    artifact_kind = T.CkCompatibility } in
  let manifest = get "manifest" (T.decode_checkpoint_coverage_manifest S.message_limits manifest_bytes) in
  let cache = str (member "cache" record) in
  let import_args ~cache ~bundle ~compatibility b =
    Printf.sprintf {|{"binding":%s,"control":"ctrl","attempt":"attempt","cache":"%s","plan":%s,"group":"group","manifest":%s,"bundle":%s,"compatibility":%s}|}
      b cache (ref_json plan_ref) (ref_json manifest_ref) (ref_json bundle) (ref_json compatibility) in
  (* 预算先登记（blob 上传按预算配对），发送延后：返回发送闭包与原请求字节。 *)
  let prepare_attempt ?budget_id ?execution_ms n ~cache ~bundle ~compatibility =
    let args = import_args ~cache ~bundle ~compatibility in
    let digest_value, bound = prepare ?budget_id ~source:"src" "checkpoint_import" n args in
    budget ?id:budget_id ?execution_ms "checkpoint_import" n digest_value "src" import_purpose caps na;
    let raw = request "checkpoint_import" (args bound) in
    (fun () -> send raw), raw in
  let materials = [(plan_ref, plan_bytes); (requirements_m4, requirements_bytes); (compatibility, compatibility_bytes);
                   (manifest_ref, manifest_bytes); (bundle_ref, bundle_bytes)] in
  (* —— NC10 import 观测（IR21 preload 计划：本例无插件，steps 为空）→ IR19 角色核 compat —— *)
  let preload_bytes =
    let installation = str (member "installation_id" (J.from_string compatibility_bytes)) in
    Printf.sprintf {|{"installation_id":"%s","compatibility_digest":"%s","steps":[]}|} installation (S.sha256 compatibility_bytes) in
  ignore (get "preload" (T.decode_checkpoint_preload_plan S.message_limits preload_bytes));
  let preload_ref = m4ref T.CkPreloadPlan preload_bytes in
  let observe_args b = Printf.sprintf {|{"binding":%s,"control":"ctrl","attempt":"attempt","preload":{"status":"known","value":%s}}|} b (ref_json preload_ref) in
  let digest1, bound1 = prepare ~source:"src" "checkpoint_observe" 1 observe_args in
  budget "checkpoint_observe" 1 digest1 "src" import_purpose caps na;
  require "preload plan uploaded" (upload (transfer ~operation:1 preload_ref) preload_bytes);
  let observed_terminal = terminal_of (send (request "checkpoint_observe" (observe_args bound1))) in
  require ("import observe terminal: " ^ json observed_terminal)
    (member "kind" (member "value" observed_terminal) = `String "checkpoint_observed");
  let observation_ref = ref_of (member "observation" (member "value" observed_terminal)) in
  let observation_bytes = download (transfer ~operation:1 observation_ref) in
  let observation = get "observation" (T.decode_loaded_artifact_observation S.message_limits observation_bytes) in
  let compat_typed = get "compat" (T.decode_checkpoint_compatibility S.message_limits compatibility_bytes) in
  Printf.printf "fresh process %d: NC10 import observation %d bytes\n%!" (Unix.getpid ()) (String.length observation_bytes);
  if mode = "wrong-platform" then begin
    require "wrong platform: IR19 role sees the mismatch" (not (T.checkpoint_observation_matches compat_typed observation));
    let send_import, _ = prepare_attempt 2 ~cache ~bundle:bundle_ref ~compatibility in
    upload_source "src" source_bytes;
    List.iter (fun (ref, bytes) -> require ("upload " ^ kind_name ref.T.artifact_kind) (upload (transfer ~operation:2 ref) bytes)) materials;
    expect_error "platform-mismatched import" (send_import ()) "checkpoint_validate" "partial_known";
    require "no arena left after a refused import" (Arena.import_arena_count () = 0);
    require "no line published" (Registry.with_tables (fun () -> let n = ref 0 in Registry.iter_lines (fun _ _ -> incr n); !n = 0));
    Printf.printf "fresh process %d (boot platform aarch64): import refused at compatibility before any decode\n%!" (Unix.getpid ());
    exit 0
  end;
  require "IR19 role: the current observation matches the sealed compatibility" (T.checkpoint_observation_matches compat_typed observation);
  (* IR19 已消费：释放观测租约（测试即 owner；明确放弃，不冒充 PS02 记录）。 *)
  require "observation lease released" (release (transfer ~operation:1 observation_ref) "discarded" {|{"status":"known","value":"probe-discard-observation"}|});
  (* —— 导入反例：缺源 / 坏摘要 / 截断 / 尾随 / 期限 / 取消 —— *)
  let n2, _ = prepare_attempt 2 ~cache ~bundle:bundle_ref ~compatibility in
  let truncated_bytes = String.sub bundle_bytes 0 (String.length bundle_bytes - 1) in
  let truncated = m4ref T.CkBundle truncated_bytes in
  let n4, _ = prepare_attempt 4 ~cache ~bundle:truncated ~compatibility in
  let padded = bundle_bytes ^ "\000" in
  let trailing = m4ref T.CkBundle padded in
  let n5, _ = prepare_attempt 5 ~cache ~bundle:trailing ~compatibility in
  (* S6a：执行期限已过的预算（材料已由 op-2 上传，按 artifact id 全局可见）。 *)
  let n6, _ = prepare_attempt ~execution_ms:(-1000) 6 ~cache ~bundle:bundle_ref ~compatibility in
  (* S6b：真实控制通道取消落在导入执行期间。 *)
  let n7, raw7 = prepare_attempt ~budget_id:(Some "budget-7-cancel") 7 ~cache ~bundle:bundle_ref ~compatibility in
  let n8, raw8 = prepare_attempt ~budget_id:(Some "budget-8-import") 8 ~cache ~bundle:bundle_ref ~compatibility in
  let upload_all operation =
    List.iter (fun (ref, bytes) -> require ("upload " ^ kind_name ref.T.artifact_kind) (upload (transfer ~operation ref) bytes)) materials in
  (* N5：retained 源尚未登记 ⇒ 兼容性通过后在源核对处拒。 *)
  upload_all 2;
  expect_error "import without the retained source" (n2 ()) "checkpoint_validate" "partial_known";
  upload_source "src" source_bytes;
  (* N1：bundle 字节与请求 Ref 不符 ⇒ finish 拒登记；import 时材料缺失。 *)
  let corrupted = Bytes.of_string bundle_bytes in
  Bytes.set corrupted 100 (Char.chr (Char.code (Bytes.get corrupted 100) lxor 1));
  let corrupted_ref = { bundle_ref with T.artifact_id = id "ck-n1-corrupted" } in
  let n3, _ = prepare_attempt 3 ~cache ~bundle:corrupted_ref ~compatibility in
  require "corrupted bundle is refused at finish" (not (upload (transfer ~operation:3 corrupted_ref) (Bytes.to_string corrupted)));
  expect_error "import with a digest-mismatched bundle" (n3 ()) "checkpoint_decode" "not_started";
  (* N2 / N3：自洽 Ref 但帧被截断 / 尾随 ⇒ 只有解码能拦。 *)
  require "truncated bundle accepted as opaque bytes" (upload (transfer ~operation:4 truncated) truncated_bytes);
  expect_error "import with a truncated bundle" (n4 ()) "checkpoint_decode" "partial_known";
  require "padded bundle accepted as opaque bytes" (upload (transfer ~operation:5 trailing) padded);
  expect_error "import with a trailing-byte bundle" (n5 ()) "checkpoint_decode" "partial_known";
  expect_error "S6: an import whose execution deadline already passed stops at its first boundary" (n6 ())
    "checkpoint_decode" "partial_known";
  (* S6b：导入在另一线程真实执行；主线程等操作登记后立即经真实控制通道取消。 *)
  let reply7 = ref None in
  let worker = Thread.create (fun () -> reply7 := Some (n7 ())) () in
  let rec await_registered () =
    if Registry.with_tables (fun () -> Stdlib.Option.is_some (Registry.find_operation_by_id (id "op-7"))) then ()
    else (Thread.yield (); await_registered ()) in
  await_registered ();
  let cancel_reply = cancel "op-7" in
  Thread.join worker;
  let stage, extent = error_stage (Option.get !reply7) in
  require ("S6: a cancelled import ends with an error terminal at its current boundary: " ^ stage ^ "/" ^ extent)
    ((stage = "checkpoint_decode" || stage = "checkpoint_validate") && extent = "partial_known");
  require "S6: the cancel was acknowledged" (member "kind" cancel_reply = `String "result");
  require "S6: the cancelled import left no arena" (Arena.import_arena_count () = 0);
  require "no arena left after refused imports" (Arena.import_arena_count () = 0);
  Printf.printf "fresh process %d: refused 6 bad imports (source / digest / truncated / trailing / deadline / cancel)\n%!" (Unix.getpid ());
  (* happy：真实材料。 *)
  let terminal = terminal_of (n8 ()) in
  require ("imported terminal: " ^ json terminal) (member "kind" (member "value" terminal) = `String "checkpoint_imported");
  require "imported extent is complete" (member "execution_extent" terminal = `String "complete_known");
  require "import terminal replay" (terminal_of (send raw8) = terminal);
  let mapping_ref = ref_of (member "mapping" (member "value" terminal)) in
  let mapping_bytes = download (transfer ~operation:8 mapping_ref) in
  let map = get "map" (T.decode_checkpoint_import_map S.message_limits mapping_bytes) in
  require "map covers every manifest boundary"
    (List.map (fun (row : T.checkpoint_map_row) -> row.mr_boundary) map.cim_rows = List.map (fun (row : T.checkpoint_boundary_row) -> row.cbr_boundary) manifest.ccm_boundaries
     && T.U.get map.cim_validated_node_count = Int64.of_int (List.length manifest.ccm_nodes));
  require "new line and context at revision 0"
    (List.for_all (fun (row : T.checkpoint_map_row) ->
        row.mr_new_line = id "rline-cache" && row.mr_new_context = id "ctx" && T.U.get row.mr_new_line_revision = 0L) map.cim_rows);
  require "new node ids follow meta index (entry root first)"
    (List.map (fun (row : T.checkpoint_map_row) -> T.Id.get row.mr_new_node) map.cim_rows = ["rnode-cache-0"; "rnode-cache-1"; "rnode-cache-2"; "rnode-cache-3"]);
  let restored = (Option.get (Arena.take_for_activation (id cache))).Arena.restored |> Option.get in
  (* 节点 0 是零步 Entry（初始化根，无证明）；节点 i>0 是各已 ACK 步的证明态。 *)
  (match restored.Restore.nodes.(0) with _, entry_state -> require "entry root has no proof" (Coq.State.lemmas ~st:entry_state = None));
  Array.iteri (fun i (_, state) -> if i > 0 then check_goal state "ck_probe") restored.Restore.nodes;
  Printf.printf "fresh process %d: NC06 imported %d roots; mapping verified\n%!" (Unix.getpid ()) (List.length manifest.ccm_nodes);
  (* —— M1：激活前同 id 不得当新线 —— *)
  (* 前沿 = manifest 最后一个节点（节点 0 是零步 Entry，之后每个已 ACK 步一个）。 *)
  let frontier_end = Int64.to_int (T.U.get (List.nth manifest.ccm_nodes (List.length manifest.ccm_nodes - 1)).cnm_end) in
  let suffix = String.sub source_bytes frontier_end (String.length source_bytes - frontier_end) in
  require "suffix is exactly the remaining commands" (String.trim suffix = "exact I.\nQed.");
  upload_source "src-2" suffix;
  let begin_args b = Printf.sprintf {|{"binding":%s,"line":"rline-cache","expected_revision":0,"edit":{"kind":"append"},"script_source":"src-2"}|} b in
  let digest9b, bound9b = prepare ~budget_id:(Some "budget-9-begin") ~source:"src-2" "begin_line" 9 begin_args in
  budget ~id:(Some "budget-9-begin") "begin_line" 9 digest9b "src-2" {|{"kind":"task"}|} na na;
  require "M1: begin_line on a restored line before activation is refused"
    (is_error "invalid_state" (send (request "begin_line" (begin_args bound9b))));
  require "M1: the refused begin_line left the restored line unpublished"
    (Stdlib.Option.is_none (Registry.with_tables (fun () -> Registry.find_line (id "rline-cache"))));
  (* BeginLine 在线准入之前就消费了序号（既有行为）：之后的请求用下一个序号。 *)
  require "sequence after the refused begin_line" (Registry.with_tables (fun () -> !Registry.highest_seen) = 9L);
  (* N6：实例已有导入 arena ⇒ 新 import 不受理。 *)
  let again, _ = prepare_attempt ~budget_id:(Some "budget-10-again") 10 ~cache:"cache-2" ~bundle:bundle_ref ~compatibility in
  require "second import in the same instance is not admitted" (is_error "invalid_state" (again ()));
  (* —— S5 / N7：激活核源与 permit —— *)
  let import_key = json (member "key" terminal) in
  let bad_key =
    let key = "\"receipt_seq\":" in
    let rec digit j = if import_key.[j] >= '0' && import_key.[j] <= '9' then j else digit (j + 1) in
    let j = digit (index_sub import_key key + String.length key) in
    require "original import receipt_seq is 1" (import_key.[j] = '1');
    (String.sub import_key 0 j) ^ "2" ^ (String.sub import_key (j + 1) (String.length import_key - j - 1)) in
  let activate_args ~key ~activation_id ~source b =
    Printf.sprintf {|{"binding":%s,"import_receipt":%s,"activation":{"activation_id":"%s","control_id":"ctrl","cache_id":"%s","import_operation":"op-8","import_receipt_key":%s,"instance":"probe","backend_epoch":1,"manager_epoch":1,"binding_revision":1},"mapping":%s}|}
      b key activation_id cache key (ref_json mapping_ref) in
  let activate ~budget_id n ~source ~key ~activation_id =
    let args = activate_args ~key ~activation_id ~source in
    let digest_value, bound = prepare ~budget_id ~source "checkpoint_activate" n args in
    budget ~id:budget_id "checkpoint_activate" n digest_value source import_purpose caps na;
    send (request "checkpoint_activate" (args bound)) in
  (* S5：激活 binding 的源（src-2，已登记）≠ 原导入 binding 的源（src）⇒ 拒。 *)
  expect_error "S5: activation bound to a different registered source"
    (activate ~budget_id:(Some "budget-10-src2") 10 ~source:"src-2" ~key:import_key ~activation_id:"act-0")
    "checkpoint_activate" "partial_known";
  expect_error "activate with a wrong import receipt"
    (activate ~budget_id:(Some "budget-11-permit") 11 ~source:"src" ~key:bad_key ~activation_id:"act-1")
    "checkpoint_activate" "partial_known";
  let activated = terminal_of (activate ~budget_id:(Some "budget-12-ok") 12 ~source:"src" ~key:import_key ~activation_id:"act-2") in
  require ("activated terminal: " ^ json activated) (member "kind" (member "value" activated) = `String "checkpoint_activated");
  let line = id "rline-cache" in
  let line_state = Option.get (Registry.with_tables (fun () -> Registry.find_line line)) in
  require "published line: revision 0, frontier = mapped frontier node"
    (line_state.Registry.revision = 0L && line_state.frontier = id "rnode-cache-3" && line_state.kind = Registry.Mainline);
  require "history index attached to the restored line"
    (Stdlib.Option.is_some (Registry.with_tables (fun () -> History.find ~line)));
  (* —— S3：恢复线在续接前没有 doc 持有者 ⇒ 单 context 查找（locate / NN03 共用）不任选它 —— *)
  require "S3: a restored line without a doc holder is not a context candidate"
    (Registry.with_tables (fun () -> Registry.mainline_doc_holder ()) = None);
  (* —— M1：激活与首步之间关闭无关 scope ⇒ 恢复线与映射前沿不动 —— *)
  let other_closed = end_scope 13 "other" in
  require ("M1: unrelated scope closed: " ^ json other_closed) (ended_status other_closed = "closed");
  require "M1: the restored line survives an unrelated scope close"
    (Stdlib.Option.is_some (Registry.with_tables (fun () -> Registry.find_line line))
     && Stdlib.Option.is_some (Registry.with_tables (fun () -> History.find ~line)));
  (* 生产同款续接：同线新操作 + 只含余下命令的新脚本源，cursor 从 0 起。 *)
  let digest14, bound14 = prepare ~source:"src-2" "begin_line" 14 begin_args in
  budget "begin_line" 14 digest14 "src-2" {|{"kind":"task"}|} na na;
  let began = send (request "begin_line" (begin_args bound14)) in
  require ("M1: continuation admitted on the restored line after the unrelated close: " ^ json began)
    (member "kind" began = `String "result" && member "kind" (member "result" began) = `String "status");
  let pull n =
    let r = send (request "pull_step" (Printf.sprintf {|{"binding":%s,"expected_step_seq":%d}|} bound14 n)) in
    require ("continuation receipt: " ^ json r) (member "kind" (member "result" r) = `String "receipt");
    let receipt = member "receipt" (member "result" r) in
    receipt, member "fact" (member "payload" receipt) in
  let one, first = pull 1 in
  require "M1: first continuation step starts at the restored mapped frontier"
    (member "parent" first = `String "rnode-cache-3" && member "command_start" first = `Int 0
     && member "command_end" first = `Int (String.length "exact I.\n"));
  require "only the suffix was executed" (String.trim (String.sub suffix 0 (int (member "command_end" first))) = "exact I.");
  ignore (ack bound14 1 one);
  (* 续接操作首步建立 doc 后，单 context 查找唯一指向恢复线。 *)
  require "S3: once a continuation holds a doc the context lookup is unique again"
    (match Registry.with_tables (fun () -> Registry.mainline_doc_holder ()) with
     | Some (key, _, _) -> key = "rline-cache" | None -> false);
  (* S3 回归面：返回的上下文操作必须是持 doc 的那个（续接操作，cursor 已过首步），不是
     线上登记更早、doc=None 的激活操作——否则 locate 会另建未执行的 doc 并报 cursor 0。 *)
  require "S3 regression: the context operation is the doc holder, not the earlier doc-less activation"
    (match Registry.with_tables (fun () -> Registry.mainline_doc_holder ()) with
     | Some (_, _, op) ->
         Stdlib.Option.is_some op.Registry.doc && op.Registry.cursor >= 1L
         && T.Id.get (T.op_binding_operation op.Registry.binding) = "op-14"
     | None -> false);
  let two, second = pull 2 in
  require "Qed. executed after the restored prefix"
    (String.trim (String.sub suffix (int (member "command_start" second))
                    (int (member "command_end" second) - int (member "command_start" second))) = "Qed.");
  ignore (ack bound14 2 two);
  let eof = send (request "pull_step" (Printf.sprintf {|{"binding":%s,"expected_step_seq":3}|} bound14)) in
  require ("expected EOF terminal: " ^ json eof)
    (member "kind" (member "result" eof) = `String "terminal" && member "kind" (member "terminal" (member "result" eof)) = `String "eof");
  let b14 = match T.native_request_view (decode (request "begin_line" (begin_args bound14))) with
    | T.BeginLineRequest (_, b, _, _, _, _) -> b | _ -> failwith "continuation binding" in
  let doc = proof_doc b14 in
  require "continuation doc holds only the two new nodes" (List.length doc.Fleche.Doc.nodes = 2);
  require "no prefix marker message was replayed"
    (List.for_all (fun (n : Fleche.Doc.Node.t) ->
         List.for_all (fun m -> not (contains (message_text m) marker)) (Fleche.Doc.Node.messages n)) doc.Fleche.Doc.nodes);
  let qed = Fleche.Doc.Node.state (List.nth doc.Fleche.Doc.nodes 1) in
  let token = Coq.Limits.create_atomic () in
  let checked = Coq.State.in_state ~token ~st:qed ~f:(fun () ->
      Coq.State.lemmas ~st:qed = None
      && match Nametab.locate (Libnames.qualid_of_string "ck_probe") with
         | Names.GlobRef.ConstRef c ->
             let cb = Environ.lookup_constant c (Global.env ()) in
             (match cb.Declarations.const_body with Declarations.OpaqueDef _ -> true | _ -> false)
         | _ -> false) () in
  (match checked.r with
   | Coq.Protect.R.Completed (Ok true) -> ()
   | _ -> failwith "Qed did not install the closed opaque theorem in the fresh kernel");
  require "no runtime loads during import or continuation" ((O.snapshot ()).events = observed.events);
  Printf.printf "fresh process %d: M1 continued from the mapped frontier after an unrelated scope close to Qed\n%!" (Unix.getpid ());
  (* —— M1：真释放——mapping 租约释放后关闭属主 scope ⇒ 恢复线与索引删除；同 id 必拒 —— *)
  require "mapping lease released" (release (transfer ~operation:8 mapping_ref) "discarded" {|{"status":"known","value":"probe-discard-mapping"}|});
  require "M1: owning scope closed" (ended_status (end_scope 15 "scope") = "closed");
  require "M1: the restored line and its history are released with the owning scope"
    (Stdlib.Option.is_none (Registry.with_tables (fun () -> Registry.find_line line))
     && Stdlib.Option.is_none (Registry.with_tables (fun () -> History.find ~line)));
  let digest16, bound16 = prepare ~source:"src-2" "begin_line" 16 begin_args in
  budget "begin_line" 16 digest16 "src-2" {|{"kind":"task"}|} na na;
  require "M1: begin_line on a released restored line id is refused, not a fresh line from init"
    (is_error "invalid_state" (send (request "begin_line" (begin_args bound16))));
  Printf.printf "fresh process %d: restored %d roots from disk (frontier at byte %d), refused 6 bad imports / 2 bad activations, continued exact I. and Qed. to EOF, kernel theorem verified; line released with its owner and same id refused\n%!"
    (Unix.getpid ()) (Array.length restored.Restore.nodes) frontier_end

(* S5 负例（独立进程）：bootstrap 根建边界 ⇒ 值 ≥ 3 = 当时的 Dynamic 上界；文档内容的
   Require Import Lia 加载 micromega 插件 ⇒ 落在边界之后（上界不变、计数增）；
   第二份新文档（doc_init 再跑）不重标。 *)
let root_boundary_child () =
  ignore (init ());
  let bound0 = O.root_loads_bound () in
  require "S5 child: root boundary recorded at the bootstrap root" (bound0 >= 3L);
  require "S5 child: root boundary equals the dynamic ordinal bound at that point"
    (O.dynamic_count () = Some bound0);
  let make raw name =
    let uri = Lang.LUri.of_string ("file:///tmp/ck_probe_" ^ name ^ ".v") |> Lang.LUri.File.of_uri |> get (name ^ " file URI") in
    let doc = Shell.make_doc ~token:(Coq.Limits.create_atomic ()) ~uri ~raw in
    (match doc.Fleche.Doc.completed with
     | Fleche.Doc.Completion.Failed _ -> failwith ("S5 child: " ^ name ^ " document creation failed")
     | _ -> ());
    doc
  in
  let _, outcome = Shell.step_doc_with_node ~token:(Coq.Limits.create_atomic ()) ~doc:(make "Require Import Lia.\n" "lia") ~cursor:0 in
  (match outcome with
   | `Step _ -> ()
   | _ -> failwith "S5 child: lia step outcome is not a step");
  let bound1 = O.root_loads_bound () and count1 = O.dynamic_count () in
  require "S5 child: document-triggered load is after the root boundary" (bound1 = bound0);
  require "S5 child: document-triggered load increased the dynamic count" (count1 > Some bound0);
  (* 同一事实的包名视图：根边界之后的步骤全是单包 findlib 步骤，包名末分量 = ring / zify / micromega_core / micromega，
     artifacts = 该包实际加载的文件（rocq90 含 serlib 伴随），ordinal 从初始化步骤数起续编。 *)
  let steps = match O.steps_after_root () with Some steps -> steps | None -> failwith "S5 child: post-root steps not identified" in
  (* 包名是 Declare ML Module 声明的名字（与交换机无关；serlib 伴随只是 artifacts 里的文件）。 *)
  let names = List.filter_map (function
      | T.FindlibPackages { packages = [package]; artifacts; _ } ->
          require "S5 child: package artifacts identified" (artifacts <> []);
          Some (package, List.length artifacts)
      | T.CoqInitModule _ -> failwith "S5 child: document-triggered load recorded as a bare module, not a package"
      | _ -> failwith "S5 child: multi-package step after the root boundary") steps in
  require ("S5 child: Lia's document-triggered packages in load order, got " ^ String.concat "," (List.map fst names))
    (List.map fst names = ["rocq-runtime.plugins.ring"; "rocq-runtime.plugins.zify";
                           "rocq-runtime.plugins.micromega_core"; "rocq-runtime.plugins.micromega"]);
  (* 每包至少一个文件，且至多「base + serlib 伴随」两个。 *)
  List.iter (fun (_, files) -> require "S5 child: 1 or 2 files per package" (files = 1 || files = 2)) names;
  (* ordinal 从「初始化 + 根步骤数」起续编且连续；根步骤数 ≥ 根集合文件数（每个包一步）。 *)
  let ordinals = List.map (function T.FindlibPackages { ordinal; _ } -> T.U.get ordinal | T.CoqInitModule { ordinal; _ } -> T.U.get ordinal) steps in
  let base = match ordinals with first :: _ -> first | [] -> failwith "S5 child: no post-root steps" in
  require "S5 child: post-root ordinals are consecutive and start after the root steps"
    (List.mapi (fun k o -> Int64.sub o base = Int64.of_int k) ordinals |> List.for_all Fun.id
     && base >= Int64.of_int (List.length names));
  (* NC01 新字段：root_loads = 边界；post_root_steps = 同一账的步骤（与 steps_after_root 逐项相等）。 *)
  let boot_binding = get "boot" (T.decode_native_boot_binding S.message_limits (boot ())) in
  let observed = match loaded ~boot:boot_binding () with Some o -> o | None -> failwith "S5 child: NC01 incomplete" in
  require "S5 child: NC01 root_loads is the recorded boundary" (T.U.get observed.lao_root_loads = bound0);
  require "S5 child: NC01 post_root_steps equal the ledger steps" (observed.lao_post_root_steps = steps);
  Printf.printf "fresh process %d: S5 post-init steps: %s\n%!" (Unix.getpid ())
    (String.concat "; " (List.map (fun (n, c) -> Printf.sprintf "%s (%d file(s))" n c) names));
  ignore (make "Lemma ck_second : True.\nProof.\nexact I.\nQed.\n" "second");
  require "S5 child: a later document does not re-mark the root boundary" (O.root_loads_bound () = bound0);
  Printf.printf "fresh process %d: S5 root boundary %Ld fixed at the bootstrap root; Require Import Lia loaded %Ld plugin(s) after it; a later document did not re-mark it\n"
    (Unix.getpid ()) bound0
    (match count1 with Some c -> Int64.sub c bound0 | None -> 0L)

let () =
  match Sys.argv with
  | [| _ |] -> run_parent ()
  | [| _; "--root-boundary-child" |] -> root_boundary_child ()
  | [| _; "--restore-child"; dir; mode |] -> restore_child dir mode
  | _ -> failwith "usage: checkpoint_probe [--restore-child <dir> <wrong-platform|happy> | --root-boundary-child]"

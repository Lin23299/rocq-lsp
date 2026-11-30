(* 用真实 v1 字节验证 NC04 的边界。测试向量只进入低层租约，不伪造兼容
   观察、真实控制许可或成功终态，也不调用 Store。 *)
module T = Ccv_protocol.Types
module S = Ccv_protocol.Strict_json
module F = Pet_native_support.Pet_checkpoint_format
module Shell = Petanque_shell.Shell
module Arena = Pet_native_support.Pet_checkpoint_arena
module Dispatch = Pet_native_support.Pet_checkpoint_dispatch
module Registry = Pet_native_support.Pet_registry
module J = Yojson.Safe

let get = function Ok v -> v | Error _ -> failwith "checkpoint format probe"
let require message ok = if not ok then failwith message
let id s = get (T.Id.make s)
let u n = get (T.U.make (Int64.of_int n))
let sha s = get (T.Digest.make (S.sha256 s))

let nc04 manifest_bytes bundle_bytes =
  let total = String.length manifest_bytes + String.length bundle_bytes in
  let boot = get (T.decode_native_boot_binding S.message_limits (Printf.sprintf
    {|{"instance":"instance","backend_epoch":1,"manager_epoch":1,"artifact":"probe","environment":"environment","clock_boot":"clock","platform":{"system":"Linux","architecture":"x86_64"},"channel_nonces":{"ordinary":"o","control":"c","source":"s","view":"v"},"ordinary_operation_capacity":8,"input_byte_quota":1048576,"view_byte_quota":%d}|} total)) in
  Dispatch.init ~boot;
  let rpc = ref 0 in
  let header epoch =
    incr rpc;
    Printf.sprintf {|{"version":1,"instance":"instance","backend_epoch":%d,"manager_epoch":1,"rpc_seq":%d}|} epoch !rpc in
  let digest = S.sha256 "test operation" in
  let budget ?output_deadline seq output =
    let deadline = Int64.add (Registry.now_us ()) 60_000_000L in
    let output_deadline = Stdlib.Option.value ~default:deadline output_deadline in
    let request = get (T.decode_native_request S.message_limits (Printf.sprintf
      {|{"method":"register_budget","header":%s,"args":{"budget":{"budget":"budget-%d","operation":"export-%d","operation_seq":%d,"scope":"scope","source":"src","environment":"environment","grant":"grant","grant_revision":1,"clock_boot":"clock","execution_deadline_us":%Ld,"recovery_deadline_us":%Ld,"output_deadline_us":%Ld,"output_bytes":%d,"purpose":{"kind":"checkpoint_control","control":"control","operation":"export","attempt":"attempt"},"checkpoint_limits":{"status":"known","value":{"bundle_bytes":4194304,"metadata_bytes":4096,"root_count":8}},"initial_request":{"method":"checkpoint_export","phase":{"status":"known","value":"encode"},"digest":%S}},"applied_grant":"grant"}}|}
      (header 1) seq seq seq deadline deadline output_deadline output digest)) in
    match T.native_request_view request with
    | T.RegisterBudgetRequest (_, b, _) -> b | _ -> failwith "budget fixture" in
  let parts seq =
    let item kind tag bytes : T.checkpoint_transfer * string =
      let artifact_id = id (Printf.sprintf "%s-%d" tag seq) in
      { ct_transfer = artifact_id; ct_operation = id (Printf.sprintf "export-%d" seq);
        ct_operation_seq = u seq; ct_control = id "control"; ct_attempt = id "attempt";
        ct_artifact = { artifact_id; artifact_kind = kind; artifact_bytes = u (String.length bytes);
                        artifact_digest = sha bytes } }, bytes in
    item T.CkManifest "manifest" manifest_bytes, item T.CkBundle "bundle" bundle_bytes in
  let open_pair ?output_deadline seq output =
    let manifest, bundle = parts seq in
    require "lease whole material digest" (Arena.matches_download_bytes manifest && Arena.matches_download_bytes bundle);
    Arena.with_lock (fun () -> Arena.open_export_locked ~boot ~budget:(budget ?output_deadline seq output) ~manifest ~bundle) in
  let rpc meth args epoch =
    let h = header epoch in
    let req = get (T.decode_checkpoint_blob_request S.message_limits (Printf.sprintf
      {|{"method":%S,"header":%s,"args":%s}|} meth h args)) in
    let reply = if meth = "checkpoint_blob_release" then Dispatch.serve_release req else Dispatch.serve_download req in
    let raw = get (T.encode_checkpoint_blob_reply S.message_limits reply) in
    ignore (get (T.decode_checkpoint_blob_reply S.message_limits raw));
    let j = J.from_string raw in
    let member = J.Util.member in
    let rh = member "header" j in
    List.iter (fun k -> require "reply must echo header" (member k rh = member k (J.from_string h)))
      ["instance"; "backend_epoch"; "manager_epoch"; "rpc_seq"; "version"];
    if member "kind" j = `String "protocol_error" then `Null else member "result" j in
  let idstr = T.Id.get in
  let pull ?(epoch = 1) ?(attempt = "attempt") (tr : T.checkpoint_transfer) seq offset credit =
    let r = tr.ct_artifact in
    let kind = if r.artifact_kind = T.CkBundle then "checkpoint_bundle" else "checkpoint_manifest" in
    rpc "checkpoint_blob_pull" (Printf.sprintf
      {|{"transfer":{"transfer":%S,"operation":%S,"operation_seq":%Ld,"control":"control","attempt":%S,"artifact":{"id":%S,"digest":%S,"bytes":%Ld,"kind":%S}},"expected_seq":%d,"offset":%d,"credit_bytes":%d}|}
      (idstr tr.ct_transfer) (idstr tr.ct_operation) (T.U.get tr.ct_operation_seq) attempt
      (idstr r.artifact_id) (T.Digest.get r.artifact_digest) (T.U.get r.artifact_bytes) kind seq offset credit) epoch in
  let ack ?(operation = "export-1") (tr : T.checkpoint_transfer) seq end_offset digest =
    rpc "checkpoint_blob_ack" (Printf.sprintf
      {|{"transfer":%S,"operation":%S,"seq":%d,"end_offset":%d,"digest":%S}|}
      (idstr tr.ct_transfer) operation seq end_offset digest) 1 in
  let release ?(operation = "export-1") (tr : T.checkpoint_transfer) reason record =
    rpc "checkpoint_blob_release" (Printf.sprintf
      {|{"transfer":%S,"operation":%S,"reason":%S,"durable_record":%s}|}
      (idstr tr.ct_transfer) operation reason record) 1 in
  let (manifest, _), (bundle, _) = parts 1 in
  let kind = function `Null -> `Null | j -> J.Util.member "kind" j in
  let held () = Arena.with_lock (fun () -> Arena.unreleased_downloads ~operation:(id "export-1")) in
  let unknown = {|{"status":"unknown"}|} in
  let decision = {|{"status":"known","value":"discard-test-vector"}|} in
  let seal_vector = {|{"status":"known","value":"seal-test-vector"}|} in
  require "per-op output must cover pair" (open_pair 1 (total - 1) = `Capacity);
  require "failed batch must not expose manifest" (pull manifest 1 0 8192 = `Null && held () = 0);
  require "atomically open pair" (open_pair 1 total = `Opened && held () = 2);
  require "reopen must not replace leases" (open_pair 1 total = `Conflict);
  require "shared checkpoint quota" (open_pair 2 total = `Capacity);
  require "wrong epoch" (pull ~epoch:2 bundle 1 0 8192 = `Null);
  require "wrong attempt" (pull ~attempt:"other" bundle 1 0 8192 = `Null);
  require "unreceived pair cannot be sealed" (release manifest "sealed" seal_vector = `Null);
  let receive (tr : T.checkpoint_transfer) expected =
    let out = Buffer.create (String.length expected) in
    let rec loop seq offset =
      let reply = pull tr seq offset 8192 in
      let field k = J.Util.member k reply in
      require "received a chunk" (kind reply = `String "checkpoint_blob_chunk");
      let block = Dispatch.base64_decode (J.Util.to_string (field "bytes")) in
      let stop = J.Util.to_int (field "end_offset") in
      require "bounded contiguous chunk" (String.length block > 0 && String.length block <= 8192
        && stop = offset + String.length block && field "seq" = `Int seq && field "offset" = `Int offset
        && field "transfer" = `String (idstr tr.ct_transfer));
      let hash = S.sha256 block in
      if seq = 1 then begin
        require "stable pull replay" (pull tr seq offset 8192 = reply);
        require "changed credit must fail" (pull tr seq offset 8191 = `Null);
        require "wrong operation ACK" (ack ~operation:"export-2" tr seq stop hash = `Null);
        require "wrong digest ACK" (ack tr seq stop digest = `Null)
      end;
      Buffer.add_string out block;
      let eof = J.Util.to_bool (field "end") in
      require "exact EOF" (eof = (stop = String.length expected));
      if eof then require "Driver full-object digest before last ACK"
          (sha (Buffer.contents out) = tr.ct_artifact.artifact_digest);
      let r = ack tr seq stop hash in
      require "correct ACK" (kind r = `String "checkpoint_blob_acked");
      if seq = 1 then begin
        require "exact duplicate ACK" (ack tr seq stop hash = r);
        require "different duplicate ACK" (ack tr seq stop digest = `Null)
      end;
      if not eof then loop (seq + 1) stop in
    loop 1 0;
    require "same immutable bytes" (Buffer.contents out = expected) in
  receive manifest manifest_bytes;
  receive bundle bundle_bytes;
  require "fully ACKed pair remains leased" (held () = 2 && open_pair 2 total = `Capacity);
  require "unknown durable decision cannot release" (release manifest "sealed" unknown = `Null && held () = 2);
  (* 测试只模拟明确放弃的 transport 分支，绝不声称已取得 PS27。 *)
  require "release drops bytes" (kind (release manifest "discarded" decision) = `String "checkpoint_blob_released");
  require "repeat release" (kind (release manifest "discarded" decision) = `String "checkpoint_blob_released");
  require "released lease remains retired" (kind (pull manifest 1 0 8192) = `String "checkpoint_blob_retired");
  require "wrong owner remains rejected after release" (pull ~attempt:"other" manifest 1 0 8192 = `Null);
  require "half release leaves other lease charged" (held () = 1 && open_pair 2 total = `Capacity);
  require "release bundle" (kind (release bundle "discarded" decision) = `String "checkpoint_blob_released");
  require "quota returned without reopening old pair" (held () = 0 && open_pair 1 total = `Conflict);
  let output_deadline = Int64.add (Registry.now_us ()) 500_000L in
  require "new pair can use returned quota" (open_pair ~output_deadline 2 total = `Opened);
  let (manifest2, _), (bundle2, _) = parts 2 in
  Unix.sleepf 0.55;
  require "output deadline stops new chunks" (pull bundle2 1 0 8192 = `Null);
  require "expiry retains both leases" (open_pair 3 total = `Capacity);
  require "recovery window permits known discard after output expiry"
    (kind (release ~operation:"export-2" manifest2 "discarded" decision) = `String "checkpoint_blob_released"
    && kind (release ~operation:"export-2" bundle2 "discarded" decision) = `String "checkpoint_blob_released");
  Printf.printf "NC04: independent same-operation streams of %d + %d bytes, exact replay and durable release gate verified\n"
    (String.length manifest_bytes) (String.length bundle_bytes)

let () =
  Pet_native_runtime.init_kernel ~roots:[Sys.getcwd ()];
  let token = Coq.Limits.create_atomic () in
  let uri = Lang.LUri.of_string "file:///tmp/checkpoint_format_probe.v" |> Lang.LUri.File.of_uri |> get in
  let raw = "Definition checkpoint_format_probe := 1." in
  let doc = Shell.make_doc ~token ~uri ~raw in
  let node = match Shell.step_doc_with_node ~token ~doc ~cursor:0 with
    | _, `Step (stop, n) when stop = String.length raw -> n
    | _ -> failwith "expected the real definition node" in
  let ast, symbol = match Fleche.Doc.Node.ast node with
    | Some { v; ast_info = Some (symbol :: _); _ } -> v, symbol
    | _ -> failwith "missing AST symbol" in
  let reference kind name : T.artifact_ref =
    { artifact_id = id name; artifact_kind = kind; artifact_digest = sha name;
      artifact_bytes = u (String.length name) } in
  let lineage = id "lineage" and source = id "src" and stop = u (String.length raw) in
  let value : T.checkpoint_coverage_manifest = {
    ccm_plan = reference T.CkPlan "plan"; ccm_group = id "group";
   ccm_export_operation = id "export-1"; ccm_instance = id "instance";
    ccm_backend_epoch = u 1; ccm_manager_epoch = u 1; ccm_environment = id "environment";
    ccm_compatibility = reference T.CkCompatibility "compatibility";
    ccm_requirements = reference T.CkRequirements "requirements";
    ccm_source_descriptors = [{ csi_source = source; csi_digest = sha raw; csi_bytes = stop }];
    ccm_nodes = [{ cnm_index = u 0; cnm_old_node = id "node"; cnm_parent = T.KNotApplicable;
                   cnm_source = source; cnm_start = u 0; cnm_end = stop; cnm_cursor = stop;
                   cnm_read_end = stop; cnm_saw_eof = false }];
    ccm_boundaries = [{ cbr_boundary = T.CbEntry lineage; cbr_node_index = u 0 }]
  } in
  let manifest_bytes = get (T.encode_checkpoint_coverage_manifest S.message_limits value) in
  let indices = [|0|] in
  let nodes : F.packed_node array = [|{ state = Fleche.Doc.Node.state node;
      ast = Some ast; loc = Coq.Ast.loc ast; meta_index = 0 }|] in
  let lines : F.packed_line array = [|{ lineage = "lineage"; target = "target";
      path_revision = 1L; boundary_node_indices = indices }|] in
  let docs : F.packed_doc array = [|{ logical_file = "checkpoint_format_probe.v";
      source_ids = [|"src"|]; node_indices = indices; aliases = [||];
      toc = [|{ source = "src"; name = Stdlib.Option.get symbol.name.v;
                kind = string_of_int symbol.kind; parent = None; node_index = 0;
                start = symbol.range.start.offset; end_ = symbol.range.end_.offset }|] }|] in
  let encode capacity should_stop = F.encode ~capacity ~should_stop ~manifest_bytes ~nodes ~lines ~docs in
  let bytes = encode 4_194_304L (fun () -> false) |> get |> Bytes.of_string in
  require "no trailing allocation bytes" (Marshal.total_size bytes 0 = Bytes.length bytes);
  (* 只读回本进程刚写的向量；写入模块不提供读入口。 *)
  let decoded : F.packed_graph = Marshal.from_bytes bytes 0 in
  require "v1 graph layout" (decoded.format_version = 1 && decoded.nodes.(0).meta_index = 0
      && decoded.nodes.(0).ast <> None && decoded.nodes.(0).loc <> None
      && decoded.docs.(0).toc.(0).name = "checkpoint_format_probe");
  require "embedded canonical bytes" (decoded.manifest_bytes = manifest_bytes
      && get (T.decode_checkpoint_coverage_manifest S.message_limits decoded.manifest_bytes) = value);
  require "shared indices survived the single Marshal"
    (decoded.lines.(0).boundary_node_indices == decoded.docs.(0).node_indices);
  (match encode 1L (fun () -> false) with
   | Error (F.Marshal_failed _) -> () | _ -> failwith "bounded writer accepted too small a buffer");
  let checks = ref 0 in
  require "late result was discarded" (encode 4_194_304L (fun () -> incr checks; !checks = 3) = Error F.Cutoff);
  Printf.printf "checkpoint format: v1 manifest bytes, sharing and bounds verified (%d bytes)\n" (Bytes.length bytes);
  nc04 manifest_bytes (Bytes.to_string bytes)

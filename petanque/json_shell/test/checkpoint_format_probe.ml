(* 单独验证 v1 写入布局。引用是 codec 测试向量，不登记预算、许可、制品
   或下载；没有通过 collect/encode 当作 Manager 认可的材料。 *)
module T = Ccv_protocol.Types
module S = Ccv_protocol.Strict_json
module F = Pet_native_support.Pet_checkpoint_format
module Shell = Petanque_shell.Shell

let get = function Ok v -> v | Error _ -> failwith "checkpoint format probe"
let require message ok = if not ok then failwith message
let id s = get (T.Id.make s)
let u n = get (T.U.make (Int64.of_int n))
let sha s = get (T.Digest.make (S.sha256 s))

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
    ccm_export_operation = id "export"; ccm_instance = id "instance";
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
  Printf.printf "checkpoint format: v1 manifest bytes, sharing and bounds verified (%d bytes)\n" (Bytes.length bytes)

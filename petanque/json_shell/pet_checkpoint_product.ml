(* NC02/03 的单线无别名材料生产器。依赖受信控制适配器，不从原生账本
   或历史 ArtifactRef 自证暂停、兼容性或持久化。 *)
module T = Ccv_protocol.Types
module S = Ccv_protocol.Strict_json
module E = Pet_checkpoint_export
module G = Pet_checkpoint_graph
module R = Pet_registry
open Pet_checkpoint_format

type covered_step = {
  boundary : T.checkpoint_boundary;
  node : T.Id.t;
  cursor : T.U.t;
  read_end : T.U.t;
  saw_eof : bool;
}
type history = { rows : covered_step list; target : T.Id.t; logical_file : string }
type error =
  | Bad_binding | Bad_material | Unsupported_coverage | Incompatible
  | Limit | Cutoff | Capture of E.failure | Marshal_failed of string
type material = { transfer : T.checkpoint_transfer; bytes : string }
type pair = { manifest : material; bundle : material;
              origin : T.native_boot_binding * T.native_budget * T.args_checkpoint_export_encode }

let matches_origin pair ~boot ~budget ~args =
  let b, native_budget, a = pair.origin in
  b = boot && T.budget_equal native_budget budget && a = args

let ( let* ) = Result.bind
let check b e = if b then Ok () else Error e
let as_error e = Result.map_error (fun _ -> e)
let u = T.U.get
let uint n = match T.U.make n with Ok v -> v | Error _ -> invalid_arg "checkpoint uint"
let size s = Int64.of_int (String.length s)
let digest raw = T.Digest.make (S.sha256 raw) |> as_error Bad_material
let exact kind (r : T.artifact_ref) raw =
  let* () = check (r.artifact_kind = kind && u r.artifact_bytes = size raw && size raw > 0L)
      Bad_material in
  let* d = digest raw in
  check (r.artifact_digest = d) Bad_material

let seal ~budget ~binding ~control ~attempt label artifact_kind bytes =
  let* artifact_digest = digest bytes in
  let* artifact_id = T.Id.make (Printf.sprintf "ck-%Ld-%s" (u (T.op_seq binding)) label)
    |> as_error Bad_binding in
  let transfer : T.checkpoint_transfer = {
    ct_transfer = artifact_id; ct_operation = T.op_binding_operation binding;
    ct_operation_seq = T.op_seq binding; ct_control = control; ct_attempt = attempt;
    ct_artifact = { artifact_id; artifact_digest; artifact_bytes = uint (size bytes); artifact_kind } } in
  let* () = match T.checkpoint_output_budget budget transfer with
    | Some (metadata, bundle) ->
        check (size bytes > 0L && size bytes <= u (if artifact_kind = T.CkBundle then bundle else metadata)) Limit
    | None -> Error Bad_binding in
  Ok { transfer; bytes }

type caps = { metadata : int64; bundle : int64; roots : int64; output : int64 }

let admit ~boot ~budget ~request ~matches ~control ~attempt =
  let* () = check (matches (T.native_request_view request)
                  && T.entry_uses_budget S.message_limits budget request
                  && T.budget_for_checkpoint_entry boot budget) Bad_binding in
  match T.checkpoint_budget_binding budget with
  | Some (c, a, m, b, r) when c = control && a = attempt ->
      Ok { metadata = u m; bundle = u b; roots = u r;
           output = min (u (T.boot_view_quota boot)) (u (T.budget_output_bytes budget)) }
  | _ -> Error Bad_binding

let check_sizes cap raws =
  let rec loop remaining = function
    | [] -> Ok remaining
    | raw :: rest when size raw <= remaining -> loop (Int64.sub remaining (size raw)) rest
    | _ -> Error Limit in
  loop cap raws

let stopped budget cancelled () =
  check (not (cancelled () || R.deadline_expired budget `Execution
                           || R.deadline_expired budget `Output)) Cutoff

let observe_current boot observe compatibility =
  match observe () with
  | Some (o : T.loaded_artifact_observation)
    when o.lao_complete && o.lao_instance_id = T.boot_instance boot
         && o.lao_backend_epoch = T.boot_backend_epoch boot
         && T.checkpoint_observation_matches compatibility o -> Ok o
  | _ -> Error Incompatible

let compatibility boot observe reference raw =
  let* () = exact T.CkCompatibility reference raw in
  let* c = T.decode_checkpoint_compatibility S.message_limits raw |> as_error Bad_material in
  let* o = observe_current boot observe c in
  Ok (c, o)

type captured = {
  path : T.checkpoint_path_snapshot;
  prefix : E.prefix;
  symbols : Lang.Ast.Info.t list option array;
  horizon : E.horizon;
  source : T.checkpoint_source_identity;
  nodes : T.checkpoint_node_meta list;
  boundaries : T.checkpoint_boundary_row list;
}

let all = List.fold_left (fun acc r -> match acc, r with
  | Ok acc, Ok v -> Ok (v :: acc) | (Error _ as e), _ -> e | _, (Error _ as e) -> e) (Ok [])
  |> fun f l -> Result.map List.rev (f l)

let capture ~boot ~binding ~group ~group_id ~history ~root_cap =
  let context, scope, env = T.op_binding_line_owner binding in
  let* () = check (group.T.cg_group_id = group_id && group.cg_context = context
    && group.cg_native_scope = scope && group.cg_environment = env
    && group.cg_instance = T.boot_instance boot && group.cg_backend_epoch = T.boot_backend_epoch boot)
      Bad_binding in
  let* (path, line, revision) = match group.cg_paths, group.cg_line_bindings with
    | [path], [line] ->
        let lineage, line, revision = T.checkpoint_line_identity line in
        if path.cps_lineage = lineage && path.cps_environment = env
           && path.cps_source = T.op_binding_source binding then Ok (path, line, revision)
        else Error Bad_binding
    | _ -> Error Unsupported_coverage in
  let* frontier = match history.rows with
    | { boundary = T.CbEntry entry; _ } :: _ when entry = path.cps_lineage ->
        (match List.rev history.rows with
         | r :: _ when r.boundary = path.cps_frontier -> Ok r.node
         | _ -> Error Unsupported_coverage)
    | _ -> Error Unsupported_coverage in
  let* () = check (List.map (fun r -> r.boundary) history.rows = path.cps_boundaries
      && match history.rows with { boundary = T.CbEntry _; _ } :: _ -> true | _ -> false)
      Unsupported_coverage in
  (* 仅支持入口之前没有实执行句子的已采用路径。无字节范围的 VM/bootstrap
     起点不冒充源节点：第一个实执行 Entry 是本投影的图根。 *)
  let* (prefix, symbols, horizon) = E.capture_with_symbols ~binding ~line ~revision:(u revision)
      ~frontier ~root_cap |> Result.map_error (fun e -> Capture e) in
  (* 零步 Entry（原起点：初始化根，无 AST / 命令跨度）与 n 个已 ACK 步是不同节点：
     行数 = 步数 + 1；Entry 的节点必须是该线已登记的根（capture_locked 已核）。 *)
  let* () = check (List.length history.rows = Array.length prefix.steps + 1) Unsupported_coverage in
  let source_id = path.cps_source in
  let* hash = T.Digest.make prefix.source_digest |> as_error Bad_material in
  let source : T.checkpoint_source_identity =
    { csi_source = source_id; csi_digest = hash; csi_bytes = uint (Int64.of_int prefix.source_bytes) } in
  let seen = Hashtbl.create 17 in
  let rec rows i nodes boundaries = function
    | [] -> Ok (List.rev nodes, List.rev boundaries)
    | row :: rest ->
        let valid_boundary = match i, row.boundary with
          | 0, T.CbEntry l -> l = path.cps_lineage
          | _, T.CbStep (l, _) -> i > 0 && l = path.cps_lineage
          | _ -> false in
        (* 行 0 = 零步 Entry：节点是该线已登记的根、cursor 0、无命令跨度（start=end=0）；
           行 i>0 = 第 i 个已 ACK 步。不齐的映射（Entry 指向实执行节点、步指向根或
           错位）一律拒，不静默接受。 *)
        let* node =
          if i = 0 then
            let* () = check (valid_boundary && not (Hashtbl.mem seen row.boundary)
              && T.Id.get row.node = prefix.root && u row.cursor = 0L
              && u row.read_end <= u source.csi_bytes && not row.saw_eof) Unsupported_coverage in
            Ok { T.cnm_index = uint 0L; cnm_old_node = row.node; cnm_parent = T.KNotApplicable;
                 cnm_source = source_id; cnm_start = uint 0L; cnm_end = uint 0L;
                 cnm_cursor = row.cursor; cnm_read_end = row.read_end; cnm_saw_eof = row.saw_eof }
          else
            let step = prefix.steps.(i - 1) in
            let* () = check (valid_boundary && not (Hashtbl.mem seen row.boundary)
              && T.Id.get row.node = step.node && step.node <> prefix.root
              && u row.cursor = step.stop
              && u row.read_end <= u source.csi_bytes && u row.cursor <= u row.read_end
              && (not row.saw_eof || row.read_end = row.cursor)) Unsupported_coverage in
            Ok { T.cnm_index = uint (Int64.of_int i); cnm_old_node = row.node;
                 cnm_parent = T.KKnown (uint (Int64.of_int (i - 1)));
                 cnm_source = source_id; cnm_start = uint step.start; cnm_end = uint step.stop;
                 cnm_cursor = row.cursor; cnm_read_end = row.read_end; cnm_saw_eof = row.saw_eof } in
        Hashtbl.add seen row.boundary ();
        let boundary : T.checkpoint_boundary_row = { cbr_boundary = row.boundary; cbr_node_index = node.T.cnm_index } in
        rows (i + 1) (node :: nodes) (boundary :: boundaries) rest in
  let* nodes, boundaries = rows 0 [] [] history.rows in
  Ok { path; prefix; symbols; horizon; source; nodes; boundaries }

let capture_for boot binding group group_id history caps =
  capture ~boot ~binding ~group ~group_id ~history ~root_cap:caps.roots

(* NC02 的 wire 路由派生：从 PS34 selection 的组与线绑定得到 history 行，并逐项核实
   ——不是按列表下标配对：
   - 组绑定本操作（group_id / native scope = B.scope / context / environment /
     instance / epoch），单路径、单线绑定；路径 lineage / source / environment 与
     线绑定、B.source 一致；
   - 路径首边界是 Entry、frontier 是最后一个边界、全部边界同 lineage；
   - 线表里该线是无组主线、版本 = 线绑定版本；从该线当前前沿逆行
     （capture_with_symbols）核每个节点的 ACK 序号 / parent / line / 执行操作 /
     源 / Journal 边，且节点数 = 边界数（选择恰好覆盖 Entry..当前前沿）；
   - 路径 source 就是执行源。
   任一不符 ⇒ 错误（调用方保留原状态、不猜）。行的 boundary 取自路径（CbStep 的
   逻辑 step id 不在 Pet 侧：M4 按 cnm_old_node 与自己的步记录核对），node /
   cursor 取自实际节点，read_end / saw_eof 取前沿 doc 的读域。wire 不携带逻辑文件
   与 target 名字：target / logical_file 取路径的 proof / source_anchor 身份
   （NR07 不消费这两个字段）。 *)
let history_of ~boot ~binding ~(group : T.checkpoint_group) ~group_id ~root_cap =
  let context, scope, env = T.op_binding_line_owner binding in
  let* () = check (group.T.cg_group_id = group_id && group.cg_context = context
    && group.cg_native_scope = scope && group.cg_environment = env
    && group.cg_instance = T.boot_instance boot && group.cg_backend_epoch = T.boot_backend_epoch boot)
    Bad_binding in
  match group.cg_paths, group.cg_line_bindings with
  | [path], [line_binding] ->
      let lineage, line, revision = T.checkpoint_line_identity line_binding in
      let* () = check (path.T.cps_lineage = lineage && path.cps_environment = env
        && path.cps_source = T.op_binding_source binding) Bad_binding in
      let* () = check (match path.cps_boundaries with
        | T.CbEntry l :: _ -> l = lineage | _ -> false) Unsupported_coverage in
      let* () = check ((match List.rev path.cps_boundaries with last :: _ -> last = path.cps_frontier | [] -> false)
        && List.for_all (function T.CbEntry l | T.CbStep (l, _) -> l = lineage) path.cps_boundaries)
        Unsupported_coverage in
      (* 所选前沿 = 该线当前已 ACK 前沿；线表版本 = 线绑定版本。 *)
      let* frontier =
        match R.with_tables (fun () -> R.find_line line) with
        | Some state when state.kind = R.Mainline && state.group = None
            && state.revision = T.U.get revision -> Ok state.frontier
        | _ -> Error Unsupported_coverage in
      let* prefix, _, horizon = E.capture_with_symbols ~binding ~line ~revision:(u revision)
          ~frontier ~root_cap |> Result.map_error (fun e -> Capture e) in
      (* 边界 = 零步 Entry + n 个已 ACK 步（合同：每 path 保 entry 至 frontier 的完整
         已采用序列）；Entry 对应该线已登记的根（原起点），不是第一个实执行节点。 *)
      let* () = check (Array.length prefix.steps + 1 = List.length path.cps_boundaries
        && prefix.source = T.Id.get path.cps_source) Unsupported_coverage in
      let* entry_node = T.Id.make prefix.root |> as_error Bad_material in
      let* rows =
        all (Ok { boundary = List.hd path.cps_boundaries; node = entry_node; cursor = uint 0L;
                  read_end = uint horizon.E.read_end; saw_eof = false }
             :: List.mapi (fun i boundary ->
                 let step = prefix.steps.(i) in
                 let* node = T.Id.make step.node |> as_error Bad_material in
                 Ok { boundary; node; cursor = uint step.stop;
                      read_end = uint horizon.E.read_end; saw_eof = horizon.E.saw_eof })
                 (List.tl path.cps_boundaries)) in
      Ok { rows; target = path.cps_proof; logical_file = T.Id.get path.cps_source_anchor }
  | _ -> Error Unsupported_coverage

let requirements_match (c : captured) (r : T.checkpoint_requirements) =
  r.cr_required_sources = [c.source.csi_source] && r.cr_source_descriptors = [c.source]
  && r.cr_alias_facts = [] && r.cr_nodes = c.nodes && r.cr_boundaries = c.boundaries

let collect ~boot ~budget ~request ~(args : T.args_checkpoint_export_collect)
    ~selection_bytes ~compatibility_bytes ~observe ~history ~cancelled =
  let binding = args.ec_binding in
  let* caps = admit ~boot ~budget ~request ~control:args.ec_control ~attempt:args.ec_attempt
      ~matches:(function T.CheckpointRequest (h, T.CollectCheckpoint a) ->
          T.header_matches_boot boot h && a = args | _ -> false) in
  let check_stop = stopped budget cancelled in
  let* () = check_stop () in
  let* remaining = check_sizes caps.metadata [selection_bytes; compatibility_bytes] in
  let* () = exact T.CkSelection args.selection selection_bytes in
  let* selection = T.decode_checkpoint_selection S.message_limits selection_bytes |> as_error Bad_material in
  let* group = match T.checkpoint_selected_group selection ~control:args.ec_control ~group:args.ec_group with
    | Some g -> Ok g | None -> Error Bad_binding in
  let* compat, observed = compatibility boot observe args.ec_compatibility compatibility_bytes in
  let* c = capture_for boot binding group args.ec_group history caps in
  let requirements : T.checkpoint_requirements = {
    cr_selection = args.selection; cr_group = args.ec_group;
    cr_collect_operation = T.op_binding_operation binding; cr_instance = T.boot_instance boot;
    cr_backend_epoch = T.boot_backend_epoch boot; cr_manager_epoch = T.boot_manager_epoch boot;
    cr_environment = group.cg_environment; cr_required_sources = [c.source.csi_source];
    cr_source_descriptors = [c.source]; cr_alias_facts = []; cr_nodes = c.nodes;
    cr_boundaries = c.boundaries } in
  let* () = G.validate_requirements requirements |> as_error Unsupported_coverage in
  let* raw = T.encode_checkpoint_requirements S.message_limits requirements |> as_error Bad_material in
  let* _ = check_sizes (min remaining caps.output) [raw] in
  let* material = seal ~budget ~binding ~control:args.ec_control ~attempt:args.ec_attempt
      "requirements" T.CkRequirements raw in
  let* current = observe_current boot observe compat in
  let* () = check (current = observed) Incompatible in
  let* () = check_stop () in
  Ok material

let doc_toc (c : captured) ~limit =
  let source = c.prefix.source and remaining = ref limit and index = ref 0 and result = ref [] in
  let rec emit node_index parent (info : Lang.Ast.Info.t) =
    let open Lang in
    let* parent = match info.name.v with
      | None -> Ok parent
      | Some name ->
          let start = info.range.start.offset and end_ = info.range.end_.offset in
          let cost = Int64.add 32L (size name) in
          let step = c.prefix.steps.(node_index - 1) in
          let parent_index, nested = match parent with
            | None -> None, true
            | Some (index, parent_start, parent_end) ->
                Some index, parent_start <= start && end_ <= parent_end in
          let* () = check (cost <= !remaining) Limit in
          let* () = check (Int64.of_int start >= step.start && start < end_
                           && Int64.of_int end_ <= step.stop && nested)
              Unsupported_coverage in
          remaining := Int64.sub !remaining cost;
          result := { source; name; kind = string_of_int info.kind; parent = parent_index;
                      node_index; start; end_ } :: !result;
          incr index;
          Ok (Some (!index - 1, start, end_)) in
    emit_all node_index parent (Stdlib.Option.value ~default:[] info.children)
  and emit_all i parent = function
    | [] -> Ok ()
    | x :: xs -> let* () = emit i parent x in emit_all i parent xs in
  (* 第 i 步的 AST 符号属于 manifest 节点 i+1（节点 0 是无 AST 的零步 Entry）。 *)
  let rec loop i =
    if i = Array.length c.symbols then Ok (Array.of_list (List.rev !result))
    else let* () = emit_all (i + 1) None (Stdlib.Option.value ~default:[] c.symbols.(i)) in loop (i + 1) in
  loop 0

let pack ~limit ~bundle_cap ~should_stop ~(history : history) ~captured:c manifest_bytes =
  let* () = check (bundle_cap > 0L && bundle_cap <= Int64.of_int Sys.max_string_length) Limit in
  let* () = check (size history.logical_file <= limit
      && List.for_all (fun part -> part <> "" && part <> "." && part <> ".."
           && not (String.contains part '\\' || String.contains part '\000'))
         (String.split_on_char '/' history.logical_file)) Unsupported_coverage in
  let* toc = doc_toc c ~limit:(Int64.sub limit (size history.logical_file)) in
  (* 节点 0 = 零步 Entry：初始化根状态，无 AST / loc；之后每个已 ACK 步一个节点。 *)
  let entry = { state = c.prefix.E.root_state; ast = None; loc = None; meta_index = 0 } in
  let nodes = Array.append [| entry |] (Array.mapi (fun i (s : E.packed_step) ->
      { state = s.state; ast = Some s.ast; loc = Coq.Ast.loc s.ast; meta_index = i + 1 }) c.prefix.steps) in
  let indices = Array.init (Array.length nodes) Fun.id in
  let lines = [|{ lineage = T.Id.get c.path.cps_lineage; target = T.Id.get history.target;
                 path_revision = u c.path.cps_path_revision; boundary_node_indices = indices }|] in
  let docs = [|{ logical_file = history.logical_file; source_ids = [|c.prefix.source|];
                node_indices = indices; toc; aliases = [||] }|] in
  Pet_checkpoint_format.encode ~capacity:bundle_cap ~should_stop ~manifest_bytes ~nodes ~lines ~docs
  |> Result.map_error (function
      | Pet_checkpoint_format.Limit -> Limit
      | Pet_checkpoint_format.Cutoff -> Cutoff
      | Pet_checkpoint_format.Marshal_failed reason -> Marshal_failed reason)

let encode ~boot ~budget ~request ~(args : T.args_checkpoint_export_encode)
    ~plan_bytes ~requirements_bytes ~compatibility_bytes ~observe ~history ~cancelled
    ~marshal_working_bytes =
  let binding = args.ee_binding in
  let* caps = admit ~boot ~budget ~request ~control:args.ee_control ~attempt:args.ee_attempt
      ~matches:(function T.CheckpointRequest (h, T.EncodeCheckpoint a) ->
          T.header_matches_boot boot h && a = args | _ -> false) in
  let check_stop = stopped budget cancelled in
  let* () = check_stop () in
  let* remaining = check_sizes caps.metadata [plan_bytes; requirements_bytes; compatibility_bytes] in
  let* () = exact T.CkPlan args.plan plan_bytes in
  let* () = exact T.CkRequirements args.requirements requirements_bytes in
  let* plan = T.decode_scope_checkpoint_plan S.message_limits plan_bytes |> as_error Bad_material in
  let* req = T.decode_checkpoint_requirements S.message_limits requirements_bytes |> as_error Bad_material in
  let* (control, group, selection, refs, sources) = match T.checkpoint_plan_group plan ~group:args.ee_group with
    | Some x -> Ok x | None -> Error Bad_binding in
  let* () = check (args.ee_control = control && req.cr_selection = selection
      && List.length (List.filter (( = ) args.requirements) refs) = 1
      && req.cr_group = group.cg_group_id && req.cr_instance = T.boot_instance boot
      && req.cr_backend_epoch = T.boot_backend_epoch boot && req.cr_manager_epoch = T.boot_manager_epoch boot
      && req.cr_environment = group.cg_environment && req.cr_collect_operation <> T.op_binding_operation binding)
      Bad_binding in
  let* compat, observed = compatibility boot observe args.ee_compatibility compatibility_bytes in
  let* c = capture_for boot binding group args.ee_group history caps in
  let* () = check (requirements_match c req && List.mem c.source.csi_source sources) Bad_material in
  let manifest : T.checkpoint_coverage_manifest = {
    ccm_plan = args.plan; ccm_group = args.ee_group; ccm_export_operation = T.op_binding_operation binding;
    ccm_instance = T.boot_instance boot; ccm_backend_epoch = T.boot_backend_epoch boot;
    ccm_manager_epoch = T.boot_manager_epoch boot; ccm_environment = group.cg_environment;
    ccm_compatibility = args.ee_compatibility; ccm_requirements = args.requirements;
    ccm_source_descriptors = [c.source]; ccm_nodes = c.nodes; ccm_boundaries = c.boundaries } in
  let* () = G.validate_manifest ~max_bytes:caps.metadata manifest |> as_error Bad_material in
  let* raw = T.encode_checkpoint_coverage_manifest S.message_limits manifest |> as_error Bad_material in
  let* _ = check_sizes remaining [raw] in
  let* output_remaining = check_sizes caps.output [raw] in
  (* 本地封存字符串会与目标缓冲同时存在。另需调用方按 ND04 独立承担
     Marshal 内部共享表、当前对象图与元数据的工作内存。 *)
  let bundle_cap = min (Int64.div marshal_working_bytes 2L) (min output_remaining caps.bundle) in
  let* bytes = pack ~limit:caps.metadata ~bundle_cap
      ~should_stop:(fun () -> Result.is_error (check_stop ())) ~history ~captured:c raw in
  let seal = seal ~budget ~binding ~control:args.ee_control ~attempt:args.ee_attempt in
  let* manifest = seal "manifest" T.CkManifest raw in
  let* bundle = seal "bundle" T.CkBundle bytes in
  let* current = observe_current boot observe compat in
  let* () = check (current = observed) Incompatible in
  let* () = check_stop () in
  Ok { manifest; bundle; origin = (boot, budget, args) }

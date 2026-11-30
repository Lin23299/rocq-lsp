(* NC06 内核环节 + NC07（native-driver §9.5）。只接受已经通过可信前置的 v1
   packed_graph：材料全长/摘要、compat 逐字段、manifest/requirements/plan 交叉
   引用由 dispatch 完成；format.decode 已核帧、版本与内嵌 manifest。
   职责：
   - 逐节点把包内对象与 manifest 元数据对账（meta_index、单链 parent、source
     属于 retained 集合、字节区间落在该源内且两端是 UTF-8 边界、AST 存在且
     位置落在区间内）；
   - NC07：对全部根做真实 unfreeze 与结构访问并回到 bootstrap，期间核加载
     ledger 与 Summary.dump 未变；
   - 分配新 node / line id，构造覆盖 manifest 全部边界的 CheckpointImportMap 与
     NR07 历史索引。map 里的 instance / epochs 是当前新实例（boot），包内旧身份
     只是导出来源。
   不承诺的事：不发布到 Registry（归 NC08）、不登记旧 locator、不构造 Fleche
   doc、不执行任何 tactic；不替 Manager 判停稳/隔离。本切片只接受单线、无别名、
   单文档、首节点即 Entry 的链状包。 *)
module T = Ccv_protocol.Types
module F = Pet_checkpoint_format
module G = Pet_checkpoint_graph
module H = Pet_checkpoint_history
module O = Pet_checkpoint_observe

type error =
  | Stopped                     (* 根之间核到取消 / 期限：本次不交付，实例保持隔离 *)
  | Graph of string             (* 包结构与 manifest 不一致 *)
  | Source of string            (* 节点引用的源不在 retained 集合 / 区间越界 *)
  | Root_access of int          (* NC07：第 i 个根无法作为当前 Rocq 状态访问 *)
  | Environment_changed of int  (* NC07：第 i 个根 unfreeze 期间加载 ledger / Summary 变化 *)
  | Limit                       (* 根数达到或超过预算 root_count *)
  | Unsupported of string       (* 多线 / 别名等本切片不接受的形状 *)

type restored = {
  map : T.checkpoint_import_map;
  nodes : (T.Id.t * Coq.State.t) array;   (* 按 meta index：新 node id → 真实 state *)
  frontier_node : T.Id.t;                 (* manifest 末边界对应的新 node id（NC08 发布为线前沿） *)
  frontier : Coq.State.t;                 (* 该节点的真实 state（NC08 发布为线前沿 state） *)
  index : H.index;
  line : T.Id.t;
}

let ( let* ) = Result.bind
let check ok error = if ok then Ok () else Error error
let uint value = match T.U.make value with Ok v -> v | Error _ -> invalid_arg "pet_checkpoint_restore"
let id value = match T.Id.make value with Ok v -> v | Error _ -> invalid_arg "pet_checkpoint_restore"

(* 真实 unfreeze 后访问 env / parsing / program / lemmas 与 goals 结构。
   in_state 并不自动恢复 current：调用方在之后以 bootstrap 再 in_state 一次。 *)
let access ~token st =
  let result = Coq.State.in_state ~token ~st ~f:(fun () ->
      ignore (Global.env ());
      ignore (Coq.State.parsing ~st);
      ignore (Coq.State.program ~st);
      match Coq.State.lemmas ~st with
      | None -> None
      | Some proof ->
          let goals = Coq.Goals.reify ~compact:false ~ppx:(fun _ _ _ -> ()) proof in
          Some (Coq.State.Proof.name proof, List.length goals.goals)) () in
  match result.r with
  | Coq.Protect.R.Completed (Ok proof) -> Ok proof
  | Coq.Protect.R.Completed (Error _) | Coq.Protect.R.Interrupted -> Error ()

(* 加载 ledger 事件数 + Summary.dump：unfreeze 若隐含新加载，两者之一必变。 *)
let environment_fingerprint () =
  (List.length (O.snapshot ()).events, Summary.dump ())

(* NC07 单根：unfreeze + 结构访问 ⇒ 回 bootstrap ⇒ 指纹与导入前基线相同。
   无论根访问成败都先回到 bootstrap 再报错；回不到 bootstrap 比根失败更严重，
   按环境变化处理。不打印整 term、不调用 tactic、不用 hash 替代访问。 *)
let probe_root ~token ~bootstrap ~baseline index st =
  let observed = access ~token st in
  match access ~token bootstrap with
  | Error () -> Error (Environment_changed index)
  | Ok _ ->
      (match observed with
       | Error () -> Error (Root_access index)
       | Ok _ -> check (environment_fingerprint () = baseline) (Environment_changed index))

(* 逐节点对账：meta_index、链式 parent、源、字节区间与边界、AST 位置。
   节点 0 是零步 Entry（原起点：parent not_applicable、无 AST / loc、字节区间
   start=end=0，不填假跨度）；节点 i>0 必须是带 AST 与实跨度、parent = i-1 的已 ACK 步。
   不齐的映射（Entry 带 AST、步没有 AST、parent 错位）一律拒。 *)
let check_nodes ~(graph : F.packed_graph) ~(metas : T.checkpoint_node_meta array)
    ~(sources : (T.checkpoint_source_identity * string) array) =
  let count = Array.length graph.F.nodes in
  let rec go i =
    if i = count then Ok ()
    else
      let node = graph.F.nodes.(i) and (meta : T.checkpoint_node_meta) = metas.(i) in
      let* () = check (node.F.meta_index = i) (Graph (Format.asprintf "nodes.%d meta_index 不一致" i)) in
      let* () = check (match meta.cnm_parent with
          | T.KNotApplicable -> i = 0
          | T.KKnown parent -> i > 0 && T.U.get parent = Int64.of_int (i - 1))
          (Graph (Format.asprintf "nodes.%d 不是单链 parent" i)) in
      let* descriptor, raw =
        match Array.find_opt (fun (d, _) -> d.T.csi_source = meta.cnm_source) sources with
        | Some found -> Ok found
        | None -> Error (Source (Format.asprintf "nodes.%d 的源不在 retained 集合" i)) in
      let size = String.length raw in
      let boundary k = k >= 0 && k <= size && (k = size || Char.code raw.[k] land 0xc0 <> 0x80) in
      let start = Int64.to_int (T.U.get meta.cnm_start) and stop = Int64.to_int (T.U.get meta.cnm_end) in
      let* () = check (Int64.of_int size = T.U.get descriptor.csi_bytes)
          (Source (Format.asprintf "nodes.%d 的源长度与描述符不符" i)) in
      let is_entry = i = 0 && meta.cnm_parent = T.KNotApplicable in
      let* () = check (boundary start && boundary stop
        && (start < stop || (is_entry && start = 0 && stop = 0))
        && Int64.of_int size >= T.U.get meta.cnm_read_end)
          (Source (Format.asprintf "nodes.%d 字节区间不在源内或不是 UTF-8 边界" i)) in
      (match node.ast, node.F.loc with
       | None, None when is_entry -> go (i + 1)
       | None, _ -> Error (Graph (Format.asprintf "nodes.%d 没有 AST（只有零步 Entry 可以没有）" i))
       | Some _, _ when is_entry -> Error (Graph "nodes.0 零步 Entry 不得带 AST")
       | Some ast, _ ->
           (match Coq.Ast.loc ast with
            | None -> Error (Graph (Format.asprintf "nodes.%d AST 没有位置" i))
            | Some loc ->
                let lines = (Fleche.Contents.make_raw ~raw).Fleche.Contents.lines in
                let range = Coq.Utils.to_range ~lines loc in
                let* () = check (range.Lang.Range.start.offset >= start && range.Lang.Range.end_.offset <= stop
                  && range.start.offset < range.end_.offset)
                    (Graph (Format.asprintf "nodes.%d AST 位置不在字节区间内" i)) in
                go (i + 1)))
  in
  go 0

let restore ~token ~bootstrap ~boot ~cache ~binding ~context ~group ~manifest_ref
    ~(manifest : T.checkpoint_coverage_manifest) ~(graph : F.packed_graph)
    ~(sources : (T.checkpoint_source_identity * string) list) ~root_cap ~should_stop =
  let count = Array.length graph.F.nodes in
  let* () = check (count > 0 && count = List.length manifest.ccm_nodes) (Graph "包内节点数与 manifest 不一致") in
  let* () = check (Int64.of_int count < root_cap) Limit in
  let* () = check (List.map fst sources = manifest.ccm_source_descriptors)
      (Source "retained 源描述符与 manifest 不一致") in
  let metas = Array.of_list manifest.ccm_nodes in
  let sources = Array.of_list sources in
  let* () = check (match graph.F.lines, graph.F.docs with
      | [| _ |], [| _ |] -> true | _ -> false) (Unsupported "本切片只接受单线单文档包") in
  let* () = check_nodes ~graph ~metas ~sources in
  (* NC07：全部根实际可访问才成立；任一失败整包不发布。基线在任何 unfreeze
     之前取。 *)
  let baseline = environment_fingerprint () in
  let rec probe_all i =
    if i = count then Ok ()
    else if should_stop () then Error Stopped
    else
      let* () = probe_root ~token ~bootstrap ~baseline i graph.F.nodes.(i).F.state in
      probe_all (i + 1) in
  let* () = probe_all 0 in
  let line = id (Format.asprintf "rline-%s" (T.Id.get cache)) in
  let new_nodes =
    Array.mapi (fun i _ -> id (Format.asprintf "rnode-%s-%d" (T.Id.get cache) i)) graph.F.nodes in
  let rows = List.map (fun (row : T.checkpoint_boundary_row) ->
    { T.mr_boundary = row.cbr_boundary;
      mr_new_node = new_nodes.(Int64.to_int (T.U.get row.cbr_node_index));
      mr_new_line = line; mr_new_line_revision = uint 0L;
      mr_new_context = context; mr_new_context_revision = uint 0L }) manifest.ccm_boundaries in
  let map : T.checkpoint_import_map = {
    cim_cache = cache; cim_group = group; cim_import_operation = T.op_binding_operation binding;
    cim_instance = T.boot_instance boot; cim_backend_epoch = T.boot_backend_epoch boot;
    cim_manager_epoch = T.boot_manager_epoch boot; cim_manifest = manifest_ref;
    cim_rows = rows; cim_validated_node_count = uint (Int64.of_int count) } in
  let* () = G.validate_import_map map |> Result.map_error (fun e -> Graph e) in
  let* index = H.build ~manifest ~graph ~new_nodes ~new_line:line
      ~source_bytes:(List.rev (Array.fold_left (fun acc (d, raw) -> (T.Id.get d.T.csi_source, raw) :: acc) [] sources))
      |> Result.map_error (function
        | H.Unsupported m -> Unsupported m | H.Inconsistent m -> Graph m) in
  let frontier = List.nth manifest.ccm_boundaries (List.length manifest.ccm_boundaries - 1) in
  let frontier_index = Int64.to_int (T.U.get frontier.cbr_node_index) in
  Ok { map; nodes = Array.mapi (fun i _ -> new_nodes.(i), graph.F.nodes.(i).F.state) graph.F.nodes;
       frontier_node = new_nodes.(frontier_index);
       frontier = graph.F.nodes.(frontier_index).F.state; index; line }

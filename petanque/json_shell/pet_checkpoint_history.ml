(* NR07 RestoredHistoryIndex（native-driver §9.5）。NC06 在导入时按已核的
   packed_docs / packed_lines / manifest 与本次新分配的 ID 构造；本模块代 Registry
   按新 native line id 持有，存续同 line owner，line 退役时一并删除。
   职责：把已封存路径的 CheckpointBoundary → 新 node 身份、(line, source,
   offset) → node 列表、typed toc、entry/frontier 与 retained source 描述符
   固化成只读索引。查询只映射身份/坐标，不重新解释前缀、不调用 Doc.check。
   不承诺的事：不承载 Flèche 原始诊断/性能缓存/完整 Doc 容器；NN01 等消费者
   对 Restored 历史的接线不在本模块。本切片只接受单线、无别名、单文档的包：
   其它形状返回 Unsupported，不猜测映射。 *)
module T = Ccv_protocol.Types
module F = Pet_checkpoint_format

type path = {
  logical_lineage : T.Id.t;
  imported_path_revision : int64;   (* 旧路径出处，不能与新 native revision 比较 *)
  entry : T.Id.t;                   (* 新 node id *)
  frontier : T.Id.t;                (* 新 node id *)
  boundaries : T.checkpoint_boundary list;
}

type index = {
  nodes : T.Id.t array;                                   (* 按 meta index 的新 node id *)
  path : path;
  by_boundary : (T.checkpoint_boundary, T.Id.t) Hashtbl.t;
  by_source_boundary : (T.Id.t * T.Id.t * int64, T.Id.t list) Hashtbl.t;
  toc : F.restored_toc_entry array;
  sources : T.checkpoint_source_identity list;            (* retained 不可变材料描述符 *)
  aliases : F.source_alias array;
}

type error =
  | Unsupported of string
  | Inconsistent of string

let ( let* ) = Result.bind
let check ok error = if ok then Ok () else Error error

let boundary_lineage = function T.CbEntry l -> l | T.CbStep (l, _) -> l

(* 纯构造。manifest / nodes / lines / docs 已由调用方核过字节与结构（Graph 三项
   校验 + NC07 全根访问）；new_nodes 是本次按 meta index 分配的新 node id，
   new_line 是 lineage 对应的新 native line id。任何不一致拒整索引。 *)
let build ~(manifest : T.checkpoint_coverage_manifest) ~(graph : F.packed_graph)
    ~new_nodes ~new_line ~source_bytes:(source_bytes : (string * string) list) =
  let count = Array.length graph.F.nodes in
  let* () = check (count = List.length manifest.ccm_nodes && Array.length new_nodes = count)
      (Inconsistent "节点数与 manifest 不一致") in
  (match graph.F.lines, graph.F.docs with
   | [| line |], [| doc |] ->
       let lineage = boundary_lineage (List.hd manifest.ccm_boundaries).cbr_boundary in
       let* () = check ((match T.Id.make line.F.lineage with Ok l -> l = lineage | Error _ -> false)
         && List.for_all (fun (row : T.checkpoint_boundary_row) ->
              boundary_lineage row.cbr_boundary = lineage) manifest.ccm_boundaries)
           (Unsupported "多 lineage 包") in
       let indices = Array.of_list (List.map (fun (row : T.checkpoint_boundary_row) ->
         Int64.to_int (T.U.get row.cbr_node_index)) manifest.ccm_boundaries) in
       let* () = check (line.F.boundary_node_indices = indices)
           (Inconsistent "packed_line 边界节点与 manifest 不一致") in
       let* () = check (doc.F.node_indices = Array.init count Fun.id)
           (Inconsistent "packed_doc 节点索引不完整") in
       let source_ids = List.map (fun (d : T.checkpoint_source_identity) -> T.Id.get d.csi_source)
           manifest.ccm_source_descriptors in
       let* () = check (List.sort compare (Array.to_list doc.F.source_ids) = List.sort compare source_ids
         && Array.length doc.F.aliases = 0 && Array.length graph.F.docs = 1)
           (Unsupported "源集合或别名与 manifest 不一致") in
       let* () = check (doc.F.logical_file <> "" && List.for_all (fun part ->
         part <> "" && part <> "." && part <> ".."
         && not (String.contains part '\\' || String.contains part '\000'))
           (String.split_on_char '/' doc.F.logical_file))
           (Inconsistent "逻辑文件名非法") in
       (* toc：node_index 有界；range 落在所属节点的 [start,end) 内且为源字节
          边界；parent 在本数组内、拓扑在前且范围包含。 *)
       let toc = doc.F.toc in
       let metas = Array.of_list manifest.ccm_nodes in
       let node_range i =
         let (meta : T.checkpoint_node_meta) = metas.(i) in
         Int64.to_int (T.U.get meta.cnm_start), Int64.to_int (T.U.get meta.cnm_end), meta.cnm_source in
       let rec toc_rows i =
         if i = Array.length toc then Ok ()
         else
           let entry = toc.(i) in
           let* () = check (entry.F.node_index >= 0 && entry.F.node_index < count && entry.name <> "")
               (Inconsistent "toc 节点引用越界") in
           let start, stop, source = node_range entry.F.node_index in
           let* () = check (entry.source = T.Id.get source && start <= entry.start && entry.start < entry.end_
             && entry.end_ <= stop)
               (Inconsistent "toc 区间不在所属节点内") in
           let* () =
             match List.assoc_opt entry.source source_bytes with
             | None -> Error (Inconsistent "toc 引用的源不在 retained 集合")
             | Some raw ->
                 let size = String.length raw in
                 let boundary k = k = size || Char.code raw.[k] land 0xc0 <> 0x80 in
                 check (boundary entry.end_ && entry.end_ <= size) (Inconsistent "toc 区间终点不是源字节边界") in
           (match entry.parent with
            | None -> toc_rows (i + 1)
            | Some parent ->
                let* () = check (parent >= 0 && parent < i) (Inconsistent "toc 父项不在本数组且在前") in
                let outer = toc.(parent) in
                let* () = check (outer.start <= entry.start && entry.end_ <= outer.end_)
                    (Inconsistent "toc 父项范围不包含子项") in
                toc_rows (i + 1)) in
       let* () = toc_rows 0 in
       let by_boundary = Hashtbl.create 16 in
       let* () = List.fold_left (fun acc (row : T.checkpoint_boundary_row) ->
         let* () = acc in
         let node = new_nodes.(Int64.to_int (T.U.get row.cbr_node_index)) in
         match Hashtbl.find_opt by_boundary row.cbr_boundary with
         | Some known when known = node -> Ok ()
         | Some _ -> Error (Inconsistent "同一边界映射到不同节点")
         | None -> Hashtbl.replace by_boundary row.cbr_boundary node; Ok ()) (Ok ()) manifest.ccm_boundaries in
       let by_source_boundary = Hashtbl.create 16 in
       List.iteri (fun i (meta : T.checkpoint_node_meta) ->
           let key = new_line, meta.cnm_source, T.U.get meta.cnm_start in
           Hashtbl.replace by_source_boundary key
             (new_nodes.(i) :: List.filter (fun n -> n <> new_nodes.(i))
                (Stdlib.Option.value ~default:[] (Hashtbl.find_opt by_source_boundary key))))
         manifest.ccm_nodes;
       let frontier = match List.rev manifest.ccm_boundaries with row :: _ -> row | [] -> assert false in
       let first = List.hd manifest.ccm_boundaries in
       let path = { logical_lineage = lineage; imported_path_revision = line.F.path_revision;
                    entry = new_nodes.(Int64.to_int (T.U.get first.cbr_node_index));
                    frontier = new_nodes.(Int64.to_int (T.U.get frontier.cbr_node_index));
                    boundaries = List.map (fun (row : T.checkpoint_boundary_row) -> row.cbr_boundary) manifest.ccm_boundaries } in
       Ok { nodes = new_nodes; path; by_boundary; by_source_boundary; toc; sources = manifest.ccm_source_descriptors;
            aliases = graph.F.docs.(0).aliases }
   | _ -> Error (Unsupported "本切片只接受单线单文档包"))

(* 按新 native line id 持有；须在 Registry 锁内访问。 *)
let table : (string, index) Hashtbl.t = Hashtbl.create 7
let init () = Hashtbl.reset table
let register ~line (index : index) = Hashtbl.replace table (T.Id.get line) index
let find ~line = Hashtbl.find_opt table (T.Id.get line)
let remove ~line = Hashtbl.remove table (T.Id.get line)

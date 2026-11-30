(* §9.2 私有 OCaml v1 布局。encode 只写一次整图，保跨根对象共享；
   decode 是 NC06 的唯一读入口：只做帧与结构检查（长度、total_size、版本、
   内嵌 manifest 与外层可信 manifest 逐字节相等），不做授权、预算、兼容性
   或摘要裁决——这些必须由调用方在调用 decode 之前以既有可信来源完成。
   不承诺的事：Marshal 不是不可信输入安全解析器；类型混淆无法在此拦截。
   只有经可信来源核过全长与摘要的原产物链才可调用 decode。 *)
type packed_node = { state : Coq.State.t; ast : Coq.Ast.t option;
                     loc : Loc.t option; meta_index : int }
type packed_line = { lineage : string; target : string; path_revision : int64;
                     boundary_node_indices : int array }
type source_alias = { source : string; ancestor_source : string;
                      unchanged_prefix_end : int; publication : string }
type restored_toc_entry = { source : string; name : string; kind : string;
                           parent : int option; node_index : int; start : int; end_ : int }
type packed_doc = { logical_file : string; source_ids : string array;
                    node_indices : int array; toc : restored_toc_entry array;
                    aliases : source_alias array }
type packed_graph = { format_version : int; manifest_bytes : string;
                      nodes : packed_node array; lines : packed_line array;
                      docs : packed_doc array }

type encode_error = Limit | Cutoff | Marshal_failed of string

let encode ~capacity ~should_stop ~manifest_bytes ~nodes ~lines ~docs =
  if should_stop () then Error Cutoff
  else if capacity <= 0L || capacity > Int64.of_int Sys.max_string_length then Error Limit
  else
    let buffer = Bytes.create (Int64.to_int capacity) in
    if should_stop () then Error Cutoff
    else
      let written =
        match Marshal.to_buffer buffer 0 (Bytes.length buffer)
            { format_version = 1; manifest_bytes; nodes; lines; docs } [] with
        | used -> Ok used
        | exception (Failure reason | Invalid_argument reason) -> Error (Marshal_failed reason) in
      if should_stop () then Error Cutoff
      else Result.map (Bytes.sub_string buffer 0) written

type decode_error =
  | Short                       (* 长度不足一个 Marshal 头，或 total_size 小于实收长度（截断） *)
  | Trailing of int             (* total_size 小于实收长度之后仍有尾随字节：参数为 total_size *)
  | Bad_version of int
  | Manifest_mismatch           (* 包内嵌 manifest 字节 ≠ 外层可信 manifest *)
  | Corrupt of string           (* 头部或对象无法被 Marshal 读取（异常文本） *)

(* NC06 解码。调用方在此之前已完成：可信 sealed record / ArtifactRef exact、
   全长与摘要核对、当前兼容性逐字段比较；manifest_bytes 必须是外层已核的可信
   manifest 原字节，而不是包内自述。顺序：长度 ≥ header_size → total_size 恰为
   完整长度（既不截断也无尾随）→ 单次 from_bytes → format_version = 1 →
   包内嵌 manifest 与外层可信 manifest 逐字节相等。 *)
let decode ~manifest_bytes (bytes : string) =
  let length = String.length bytes in
  if length < Marshal.header_size then Error Short
  else
    match Marshal.total_size (Bytes.unsafe_of_string bytes) 0 with
    | exception (Failure reason | Invalid_argument reason) -> Error (Corrupt reason)
    | total when total > length -> Error Short
    | total when total < length -> Error (Trailing total)
    | _ ->
        let graph =
          match Marshal.from_bytes (Bytes.unsafe_of_string bytes) 0 with
          | graph -> Ok (graph : packed_graph)
          | exception (Failure reason | Invalid_argument reason) -> Error (Corrupt reason) in
        match graph with
        | Error error -> Error error
        | Ok graph ->
            if graph.format_version <> 1 then Error (Bad_version graph.format_version)
            else if graph.manifest_bytes <> manifest_bytes then Error Manifest_mismatch
            else Ok graph

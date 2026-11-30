(* §9.2 私有 OCaml v1 布局。没有反序列化 API；调用方负责正式覆盖、
   兼容性、许可及额度。本模块只写一次整图，保跨根对象共享。 *)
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

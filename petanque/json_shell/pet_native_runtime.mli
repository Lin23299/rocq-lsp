module T = Ccv_protocol.Types

val main : unit -> unit

(* 定向探针复用生产初始化和请求处理；不新增 wire 入口。 *)
val init_kernel : roots:string list -> unit
val init_tables : boot:T.native_boot_binding -> unit
val source_handle : T.source_request -> T.native_source_reply
val step_reply : request:T.native_request -> T.native_request_view -> T.native_reply
val control_handle : T.control_request -> T.control_reply

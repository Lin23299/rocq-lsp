type error = Source_mismatch | Invalid_prefix | Root_limit | Root_access of int
           | Bootstrap_access | Invalid_suffix

type resumed = private {
  stop : int;
  doc : Fleche.Doc.t;
  proof : (string * int) option;
}

(* 仅供隔离、已按同配方初始化的私有 kernel 调用。对每个根做真实访问，
   然后以末根建立只含源后缀的文档；文档坐标从 0 起，stop 是原源偏移。
   失败的加载进程应丢弃。定向探针之外仍须正式兼容性、准入与材料核验。 *)
val prepare :
  token:Coq.Limits.Token.t -> bootstrap:Coq.State.t -> uri:Lang.LUri.File.t ->
  source:string -> raw:string -> root_cap:int -> Pet_checkpoint_export.prefix ->
  (resumed, error) result

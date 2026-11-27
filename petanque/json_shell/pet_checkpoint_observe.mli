type call = Coq_module of string | Findlib_file of string | Packages of string list
type event = { call : call; returned : bool }

type observation = {
  ocaml_version : string;
  word_size : int;
  big_endian : bool;
  backend : Sys.backend_type;
  os_type : string;
  executable : string;
  main_units : string list;
  public_dynamic_units : string list;
  events : event list;
  overflow : bool;
}

val load_module : string -> unit
val load_plugin : Mltop.PluginSpec.t -> unit

(* 只在 ordinary 串行点调用。局部观察不含已核载荷身份或兼容结论。 *)
val snapshot : unit -> observation

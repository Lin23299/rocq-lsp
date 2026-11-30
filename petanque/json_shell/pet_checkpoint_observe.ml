(* NC01 的原生观察输入。路径是交给 Dynlink 的实参，不是已验载荷身份；
   public units 也不能证明没有 private/旁路加载。此类型不进入 wire。 *)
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

(* 初始化和后续 eval 都在同一 ordinary 执行线程；不跨控制线程读写。
   只保留有界调用记录，不在加载热路径读取文件或改变加载失败语义。 *)
let events = ref []
let remaining = ref 4096
let overflow = ref false

let record call returned =
  if !remaining = 0 then overflow := true
  else begin
    decr remaining;
    events := { call; returned } :: !events
  end

let observe_call call f x =
  match f x with
  | () -> record call true
  | exception exn ->
      let bt = Printexc.get_raw_backtrace () in
      record call false;
      Printexc.raise_with_backtrace exn bt

let load_module path = observe_call (Coq_module path) Dynlink.loadfile path
let load_findlib_file path = observe_call (Findlib_file path) Dynlink.loadfile path

let load_packages packages =
  observe_call (Packages packages)
    (Fl_dynload.load_packages ~debug:false ~loadfile:load_findlib_file) packages

let load_plugin = Coq.Loader.plugin_handler (Some load_packages)

let snapshot () =
  { ocaml_version = Sys.ocaml_version; word_size = Sys.word_size;
    big_endian = Sys.big_endian; backend = Sys.backend_type;
    os_type = Sys.os_type; executable = Sys.executable_name;
    main_units = List.sort String.compare (Dynlink.main_program_units ());
    public_dynamic_units =
      List.sort String.compare (Dynlink.public_dynamically_loaded_units ());
    events = List.rev !events; overflow = !overflow }

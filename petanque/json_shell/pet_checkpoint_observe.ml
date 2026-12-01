(* NC01 的原生观察输入。路径是交给 Dynlink 的实参，不是已验载荷身份；
   public units 也不能证明没有 private/旁路加载。此类型不进入 wire。
   `loaded` 把同一 ledger 投影成 IR18 共享的 LoadedArtifactObservation：所有
   字段取自当前进程的真实运行时事实或 boot 绑定，没有任何回填的期待值；
   无法建立的字段（ledger 溢出、已加载文件不可读、init 未标记）⇒ None。
   不承诺的事：没有 U7 受管安装根身份——embedded 的 pet / rocq / ocaml_runtime
   三角色都指向当前进程实际可执行容器；安装与加载路径的授权归 IR20/IR21，
   本投影不替代它们。 *)
type call =
  | Coq_module of string
  | Findlib_file of string
  (* 一次 findlib 包加载：实际加载的包列表 + 触发它的 Declare ML Module 所声明的包名（经 hook 时有；
     Fl_dynload 直接调用时为 None）。声明名是 Coq Mltop 记账用的名字，也是预加载计划应带的名字。 *)
  | Packages of string list * string option
type event = { call : call; returned : bool; nested : int }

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
(* init_kernel 结束时的事件数：之前的事件是初始化步骤，之后的是运行期加载。 *)
let init_end = ref None

let record call returned ~nested =
  if !remaining = 0 then overflow := true
  else begin
    decr remaining;
    events := { call; returned; nested } :: !events
  end

(* 失败事实入账后按原 backtrace 重抛，不改变加载失败语义。 *)
let observing call f x =
  match f x with
  | () -> record call true ~nested:0
  | exception exn ->
      let bt = Printexc.get_raw_backtrace () in
      record call false ~nested:0;
      Printexc.raise_with_backtrace exn bt

let load_module path = observing (Coq_module path) Dynlink.loadfile path
let load_findlib_file path = observing (Findlib_file path) Dynlink.loadfile path

(* Packages 调用的子文件事件先于 Packages 事件本身入账；nested 记录本次调用
   实际产生的直接子事件数，供 initialization_steps 还原归属。 *)
let declared_pending = ref None

let load_packages packages =
  let before = List.length !events in
  let declared = !declared_pending in
  declared_pending := None;
  match Fl_dynload.load_packages ~debug:false ~loadfile:load_findlib_file packages with
  | () -> record (Packages (packages, declared)) true ~nested:(List.length !events - before)
  | exception exn ->
      let bt = Printexc.get_raw_backtrace () in
      record (Packages (packages, declared)) false ~nested:(List.length !events - before);
      Printexc.raise_with_backtrace exn bt

(* Coq 的 t.load_plugin（Declare ML Module 的入口）：先把声明的包名记下，再按 hook 的 serlib 映射加载。 *)
let load_plugin spec =
  declared_pending := Some (Mltop.PluginSpec.to_package spec);
  Coq.Loader.plugin_handler (Some load_packages) spec

(* init_kernel 在 Coq 初始化返回后调用一次。 *)
let mark_init_done () = init_end := Some (List.length !events)

(* 根边界（NC01 root_loads 的生产事实）：实例第一份文档的 doc_init 完成那一刻已完成的
   Dynamic 加载条目数，按 NC01 loads 的 ordinal 计——embedded 三项占 0..2、Dynamic 从 3
   起，所以有根时值 ≥ 3（3 = 有根但 doc_init 没有新增任何 Dynamic 加载）。None = 实例
   尚未建初始化根（NC01 写 0，与 3 区分）。只在建根点（Shell.make_doc 返回、completed 非
   Failed；此时 doc_init 已同步完成、正文 nodes=[] 一句未执行）调用；实例级只升一次，
   之后的文档、文档内容触发的 Declare ML Module 都不重标。与 dynamic_plugins 同一判据
   （成功的 Coq_module / Findlib_file 事件），但不读文件。 *)
let root_loads = ref None

let dynamic_count () =
  match !init_end with
  | None -> None
  | Some init_end ->
      let total = List.length !events in
      let rec go count = function
        | [] -> Some count
        | { call = Coq_module _; returned = true; _ } :: rest
        | { call = Findlib_file _; returned = true; _ } :: rest -> go (Int64.succ count) rest
        | _ :: rest -> go count rest
      in
      go 3L (List.filteri (fun index _ -> index < total - init_end) !events)

let mark_root_boundary () =
  if Stdlib.Option.is_none !root_loads then root_loads := dynamic_count ()

let root_loads_bound () = match !root_loads with Some count -> count | None -> 0L

let snapshot () =
  { ocaml_version = Sys.ocaml_version; word_size = Sys.word_size;
    big_endian = Sys.big_endian; backend = Sys.backend_type;
    os_type = Sys.os_type; executable = Sys.executable_name;
    main_units = List.sort String.compare (Dynlink.main_program_units ());
    public_dynamic_units =
      List.sort String.compare (Dynlink.public_dynamically_loaded_units ());
    events = List.rev !events; overflow = !overflow }

module T = Ccv_protocol.Types
module S = Ccv_protocol.Strict_json

let get = function Ok value -> value | Error _ -> invalid_arg "pet_checkpoint_observe"

(* 实际文件身份：sha256 + 长度（只在串行点读取；不存在/不可读 ⇒ None）。 *)
let file_identity path =
  match Unix.openfile path [Unix.O_RDONLY] 0 with
  | exception Unix.Unix_error _ -> None
  | fd ->
      Fun.protect ~finally:(fun () -> try Unix.close fd with _ -> ())
        (fun () ->
           let size = (Unix.fstat fd).Unix.st_size in
           if size < 0 || size > Sys.max_string_length then None
           else
             let buffer = Buffer.create 65536 in
             let chunk = Bytes.create 65536 in
             let rec loop () =
               match Unix.read fd chunk 0 (Bytes.length chunk) with
               | 0 -> ()
               | n -> Buffer.add_subbytes buffer chunk 0 n; loop ()
             in
             (match loop () with
              | () -> Some (S.sha256 (Buffer.contents buffer), Int64.of_int size)
              | exception Unix.Unix_error _ -> None))

(* 规范绝对路径（相对的 Sys.executable_name 按当前目录补全）。 *)
let canonical path =
  if Filename.is_relative path then Filename.concat (Sys.getcwd ()) path else path

let identity_of path =
  match file_identity path with
  | None -> None
  | Some (sha, size) ->
      (match T.Digest.make sha, T.U.make size with
       | Ok digest, Ok bytes ->
           Some { T.ai_logical_id = canonical path; ai_sha256 = digest; ai_size = bytes }
       | _ -> None)

(* 只取 init_end 之前的事件。Packages 的 artifacts 是其 nested 个紧邻在前的
   Findlib_file 子事件（按发生序）；Coq_module 是 module 步骤。失败的调用
   不是「成功可重放步骤」，不进入 initialization_steps。任何所需文件身份
   读不到 ⇒ 整个观测不完整（None）。 *)
let init_steps events =
  let events = Array.of_list events in
  let count = Array.length events in
  let rec go index ordinal acc =
    if index = count then Some (List.rev acc)
    else
      match events.(index) with
      | { call = Packages (loaded, declared); returned = true; nested; _ } ->
          let packages = match declared with Some declared -> [declared] | None -> loaded in
          let rec children k acc =
            if k < 0 then Some (List.rev acc)
            else
              match events.(index - 1 - k).call with
              | Findlib_file path ->
                  (match identity_of path with
                   | Some artifact -> children (k - 1) (artifact :: acc)
                   | None -> None)
              | _ -> None in
          (match children (nested - 1) [] with
           | None -> None
           | Some artifacts ->
               go (index + 1) (Int64.succ ordinal)
                 (T.FindlibPackages { ordinal = get (T.U.make ordinal); packages; artifacts } :: acc))
      | { call = Coq_module path; returned = true; _ } ->
          (match identity_of path with
           | None -> None
           | Some artifact ->
               go (index + 1) (Int64.succ ordinal) (T.CoqInitModule { ordinal = get (T.U.make ordinal); artifact } :: acc))
      | _ -> go (index + 1) ordinal acc
  in
  go 0 0L []

(* 根边界之后的加载步骤（与 NC01 initialization_steps 同形）：ledger 里 init_end 之后的事件先按根边界切开
   ——前 root_loads−3 个成功文件加载及其所属 Packages 事件是根集合（doc_init 复现，不重放）——余下的
   Packages / Coq_module 事件按 init_steps 的同一规则还原（Packages 事件的 nested 个紧邻子文件为其
   artifacts），ordinal 从「初始化步骤数 + 根步骤数」起续编。文档触发的 `Declare ML Module` 在这里以
   findlib 包名出现——预加载计划需要的正是包名（resolved 路径推不出包名）。只在 ordinary 串行点调用。 *)
let steps_after_root () =
  match !init_end with
  | None -> None
  | Some init_end ->
      let events = Array.of_list (snapshot ()).events in
      let total = Array.length events in
      let running = Array.to_list (Array.sub events init_end (total - init_end)) in
      let is_file = function
        | { call = Coq_module _; returned = true; _ } | { call = Findlib_file _; returned = true; _ } -> true
        | _ -> false in
      let root_count = Int64.to_int (Int64.sub (root_loads_bound ()) 3L) in
      (* 根集合 = 前 root_count 个文件加载 + 紧随其后的 Packages 事件（根加载在 make_doc 内原子完成，不跨边界）。 *)
      let rec split seen root = function
        | [] -> (List.rev root, [])
        | (({ call = Packages _; _ } as e) :: rest) when seen = root_count -> split seen (e :: root) rest
        | rest when seen = root_count -> (List.rev root, rest)
        | e :: rest -> split (if is_file e then seen + 1 else seen) (e :: root) rest in
      let root_events, document_events = split 0 [] running in
      let offset base steps = List.mapi (fun k step -> match step with
          | T.FindlibPackages s -> T.FindlibPackages { s with ordinal = get (T.U.make (Int64.of_int (base + k))) }
          | T.CoqInitModule s -> T.CoqInitModule { s with ordinal = get (T.U.make (Int64.of_int (base + k))) }) steps in
      match init_steps (Array.to_list (Array.sub events 0 init_end)), init_steps root_events, init_steps document_events with
      | Some init, Some root, Some document ->
          (* 已记录的根切不出根步骤：账与边界不一致 ⇒ 不完整。 *)
          if root_count > 0 && root = [] then None
          else Some (offset (List.length init + List.length root) document)
      | _ -> None

(* 运行期（init_end 之后）成功的文件加载都是动态插件：Coq_module（Dynlink.loadfile）
   与 Findlib_file（Fl_dynload 为包解析出的文件；Packages 事件本身不是加载）。任一
   已加载文件的身份读不到 ⇒ 观测不完整（None），消费者必须在解码前拒。 *)
let dynamic_plugins events =
  let rec go index loads = function
    | [] -> Some (index, List.rev loads)
    | { call = Coq_module path; returned = true; _ } :: rest
    | { call = Findlib_file path; returned = true; _ } :: rest ->
        (match identity_of path with
         | None -> None
         | Some artifact ->
             go (Int64.succ index)
               ({ T.la_ordinal = get (T.U.make index); la_role = T.LdPlugin; la_logical_name = path;
                  la_kind = T.LkDynamic; la_resolved_path = path; la_artifact = artifact } :: loads)
               rest)
    | _ :: rest -> go index loads rest
  in
  go 3L [] events

(* 只在 ordinary 串行点调用。platform 取 boot 绑定（ND01 同宿主 uname 的已核
   平台输入）；capabilities 由调用方给当前真正接线的处理器能力。 *)
let loaded ~boot ~capabilities () =
  let snapshot = snapshot () in
  match !init_end, snapshot.overflow with
  | None, _ | _, true -> None
  | Some init_end, false ->
      (* mode 只接受 Native / Bytecode；其它后端不判兼容。 *)
      let mode = match Sys.backend_type with Native -> Some T.LinkNative | Bytecode -> Some T.LinkBytecode | Other _ -> None in
      let executable = canonical Sys.executable_name in
      match mode with
      | None -> None
      | Some lao_mode -> match identity_of executable with
      | None -> None
      | Some artifact ->
          let events = Array.of_list snapshot.events in
          let init = Array.to_list (Array.sub events 0 init_end) in
          let running = Array.to_list (Array.sub events init_end (Array.length events - init_end)) in
          (match init_steps init, dynamic_plugins running with
           | Some steps, Some (revision, plugins) ->
             (* 括号不能省：不带括号时外层的 `| _ -> None` 会被吞进这个内层 match（Warning 8/11），
                (Some steps, None) 就从「观测不完整 ⇒ None」变成 Match_failure。 *)
             (match steps_after_root () with
             | None -> (* 账与根边界不一致 / 文件身份读不到：观测不完整，不是空列表。 *) None
             | Some post_root ->
               let system, architecture = T.boot_platform_fields boot in
                 let embedded ordinal role logical_name = {
                   T.la_ordinal = get (T.U.make ordinal); la_role = role; la_logical_name = logical_name;
                   la_kind = T.LkEmbedded; la_resolved_path = executable; la_artifact = artifact } in
                 (* 与 IR18 的规范序一致（先 name、再 tag_decimal 字串）：Pet 侧
                    checkpoint_observation_matches 对 summary_registrations 做精确相等比较，
                    IR18 投影会按此序排序，观测若用别的序就会把同一事实判成不兼容。 *)
                 let registrations =
                   List.sort (fun (tag_a, name_a) (tag_b, name_b) ->
                       if name_a <> name_b then compare name_a name_b
                       else compare (string_of_int tag_a) (string_of_int tag_b))
                     (Summary.dump ())
                   |> List.map (fun (tag, name) -> { T.sr_tag_decimal = string_of_int tag; sr_name = name }) in
                 Some { T.lao_instance_id = T.boot_instance boot;
                        lao_backend_epoch = T.boot_backend_epoch boot;
                        lao_load_revision = get (T.U.make revision); lao_complete = true;
                        lao_format_id = "ccv-rocq-state-graph";
                        lao_format_version = get (T.U.make 1L);
                        lao_ocaml_version = Sys.ocaml_version;
                        lao_word_size = if Sys.word_size = 64 then T.W64 else T.W32;
                        lao_endian = if Sys.big_endian then T.BigEndian else T.LittleEndian;
                        lao_mode;
                        lao_platform = { T.cp_system = system; cp_architecture = architecture };
                        lao_loads = embedded 0L T.LdPet ("pet:" ^ executable)
                                    :: embedded 1L T.LdRocq ("rocq:" ^ executable)
                                    :: embedded 2L T.LdOcamlRuntime
                                         ("ocaml-runtime:" ^ Sys.ocaml_version ^ ":" ^ executable)
                                    :: plugins;
                      lao_init_steps = steps; lao_summary_registrations = registrations;
                      lao_capabilities = List.sort String.compare capabilities;
                      (* NC01 合同修订：根边界（Dynamic ordinal 上界，建根时记下的事实）与根边界之后的
                         加载步骤（声明包名 + 实际文件；B 类不在其中）。 *)
                      lao_root_loads = get (T.U.make (root_loads_bound ()));
                      lao_post_root_steps = post_root })
           | _ -> None)

(* NC05a（native-driver §9.5）：按 IR21 计划执行尚未完成的初始化步骤。
   - 当前 ledger 的初始化步骤必须是计划的真实前缀（ordinal、包名、文件身份与顺序逐项
     一致）：不重复已加载的初始化，差异即拒；
   - 剩余步骤：每个 resolved 文件先核实际 sha256 / size；加载经同一 ledger（与
     Coq.Init 初始化相同的 checked_load 接缝）；加载后核实际产生的文件事件与计划
     exact（路径、顺序、返回成功）。
   任一不符 ⇒ Error。已加载部分不能卸载：调用方保持新实例隔离，不假回滚。
   不承诺：不核安装根 / 受管路径（归 IR20/IR21），不执行任何 proof source。 *)
let preload (plan : T.checkpoint_preload_plan) =
  match !init_end with
  | None -> Error "initialization was not marked"
  | Some init_end ->
      let steps = Array.of_list plan.T.cpp_steps in
      let step_at i = if i < Array.length steps then Some steps.(i) else None in
      let ledger = Array.of_list (snapshot ()).events in
      let resolved r = canonical r.T.rla_path, r.rla_artifact.T.ai_sha256, r.rla_artifact.ai_size in
      let identified a = canonical a.T.ai_logical_id, a.ai_sha256, a.ai_size in
      let prefix () =
        match init_steps (Array.to_list (Array.sub ledger 0 init_end)) with
        | None -> Error "current initialization is not fully identified"
        | Some current ->
            let mismatch = Error "current initialization is not a prefix of the sealed preload plan" in
            let rec go i = function
              | [] -> Ok i
              | (T.FindlibPackages s : T.runtime_init_step) :: rest ->
                  (match step_at i with
                   | Some (T.PreloadFindlib (ordinal, packages, files))
                     when ordinal = s.ordinal && packages = s.packages
                          && List.map identified s.artifacts = List.map resolved files -> go (i + 1) rest
                   | _ -> mismatch)
              | T.CoqInitModule s :: rest ->
                  (match step_at i with
                   | Some (T.PreloadModule (ordinal, file))
                     when ordinal = s.ordinal && identified s.artifact = resolved file -> go (i + 1) rest
                   | _ -> mismatch) in
            go 0 current in
      let verify r = match identity_of r.T.rla_path with
        | Some identity -> identity.T.ai_sha256 = r.rla_artifact.ai_sha256 && identity.ai_size = r.rla_artifact.ai_size
        | None -> false in
      (* 计划步骤的 ordinal 是观测里的步骤序号（A 段从 0 起；C 段从「初始化 + 根步骤数」起，B 不在计划里），
         所以只要求严格递增、且在已匹配的初始化前缀之后，不再要求等于计划下标。 *)
      let step_ordinal = function
        | T.PreloadModule (ordinal, _) | T.PreloadFindlib (ordinal, _, _) -> T.U.get ordinal in
      let ordinal_ok i ordinal =
        let previous = if i = 0 then -1L else step_ordinal steps.(i - 1) in
        T.U.get ordinal > previous in
      let rec run i =
        if i = Array.length steps then Ok ()
        else
          match steps.(i) with
          | T.PreloadModule (ordinal, file) ->
              if not (ordinal_ok i ordinal && verify file) then
                Error "preload module step does not match its resolved file"
              else begin
                load_module file.T.rla_path;
                match !events with
                | { call = Coq_module path; returned = true; _ } :: _ when path = file.rla_path -> run (i + 1)
                | _ -> Error "preload module load was not recorded as planned" end
          | T.PreloadFindlib (ordinal, packages, files) ->
              if not (ordinal_ok i ordinal && List.for_all verify files) then
                Error "preload package step does not match its resolved files"
              else begin
                let before = List.length !events in
                (* 单包步骤经 Coq 自己的 Mltop 记账加载（known_loaded_modules / findlib 已记录包），
                   与 Declare ML Module 走同一入口：恢复实例解冻封存状态时
                   Mltop.unfreeze_ml_modules 按状态里的 ML 模块表重触发加载，裸 Dynlink /
                   Fl_dynload 预加载的插件不在 Coq 的账里 ⇒ 解冻时二次 Dynlink 失败
                   （"already loaded"）。多包步骤保持初始化阶段的直接加载。 *)
                (match packages with
                 | [package] ->
                     (* = Mltop.load_ml_object（未导出）：经 hook 加载（与 Declare ML Module
                        同一入口，含 serlib 伴随包）后记入 known_loaded_modules。 *)
                     Coq.Loader.plugin_name_handler (Some load_packages) package;
                     Mltop.add_known_module package
                 | _ -> load_packages packages);
                let added = List.length !events - before in
                let expected = List.map (fun r -> r.T.rla_path) files in
                let got = List.filteri (fun k _ -> k < added) !events |> List.rev in
                (* 记录 = 计划里的文件按序全部成功 + 恰一个 Packages 事件（经 Coq 加载器时
                   hook 可能换成 serlib 包名，所以不核包名）。 *)
                let got_files = List.filter_map (fun e -> match e with { call = Findlib_file path; returned; _ } -> Some (path, returned) | _ -> None) got in
                let got_packages = List.filter_map (fun e -> match e with { call = Packages _; returned; _ } -> Some returned | _ -> None) got in
                if got_files = List.map (fun path -> path, true) expected && got_packages = [true]
                then run (i + 1)
                else Error "preload package load was not recorded as planned" end
      in
      let ( let* ) = Result.bind in
      let* start = prefix () in
      run start

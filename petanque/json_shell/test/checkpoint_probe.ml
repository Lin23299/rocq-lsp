(* 复用真实处理器和真实 Rocq 内核；仅 ACK 的 durable_record 由探针本地
   写入临时日志，不声称完成 Manager 持久化协议。 *)
module T = Ccv_protocol.Types
module S = Ccv_protocol.Strict_json
module R = Pet_native_runtime
module E = Pet_native_support.Pet_checkpoint_export
module O = Pet_native_support.Pet_checkpoint_observe
module A = Pet_native_support.Pet_checkpoint_dispatch
module Restore = Pet_native_support.Pet_checkpoint_restore
module Shell = Petanque_shell.Shell
module J = Yojson.Safe

let get label = function Ok x -> x | Error _ -> failwith label
let require msg cond = if not cond then failwith msg
let member = J.Util.member
let json = J.to_string
let str = J.Util.to_string
let int = J.Util.to_int
let id x = get "id" (T.Id.make x)
let na = {|{"status":"not_applicable"}|}
let seq = ref 0
let request meth args =
  incr seq;
  Printf.sprintf
    {|{"method":%S,"header":{"version":1,"instance":"probe","backend_epoch":1,"manager_epoch":1,"rpc_seq":%d},"args":%s}|}
    meth !seq args

let decode raw = get ("request: " ^ raw) (T.decode_native_request S.message_limits raw)
let send raw =
  let req = decode raw in
  get "reply encoding" (T.encode_native_reply S.message_limits (R.step_reply ~request:req (T.native_request_view req)))
  |> J.from_string
let result kind reply =
  let r = member "result" reply in
  require ("expected " ^ kind ^ ": " ^ json reply) (member "kind" r = `String kind);
  r

let binding op digest =
  Printf.sprintf {|{"operation_id":"op-%d","operation_seq":%d,"request_digest":%S,"context":"ctx","scope":"scope","source":"src","environment":"env","budget":"budget-%d"}|}
    op op digest op

let prepare meth op args =
  let raw = request meth (args (binding op (String.make 64 '0'))) in
  let digest = get "request digest" (T.native_operation_digest S.message_limits (decode raw)) in
  digest, binding op digest

let budget meth op digest purpose caps phase =
  let deadline = Int64.add (Pet_native_support.Pet_registry.now_us ()) 60_000_000L in
  request "register_budget" (Printf.sprintf
    {|{"budget":{"budget":"budget-%d","operation":"op-%d","operation_seq":%d,"scope":"scope","source":"src","environment":"env","grant":"grant","grant_revision":1,"clock_boot":"clock","execution_deadline_us":%Ld,"recovery_deadline_us":%Ld,"output_deadline_us":%Ld,"output_bytes":1048576,"purpose":%s,"checkpoint_limits":%s,"initial_request":{"method":%S,"phase":%s,"digest":%S}},"applied_grant":"grant"}|}
    op op op deadline deadline deadline purpose caps meth phase digest)
  |> send |> result "budget_registered" |> ignore

let boot = {|{"instance":"probe","backend_epoch":1,"manager_epoch":1,"artifact":"probe-artifact","environment":"env","clock_boot":"clock","platform":{"system":"Linux","architecture":"x86_64"},"channel_nonces":{"ordinary":"nonce-o","control":"nonce-c","source":"nonce-s","view":"nonce-v"},"ordinary_operation_capacity":8,"input_byte_quota":1048576,"view_byte_quota":1048576}|}

let source script digest =
  let send meth args =
    let raw = request meth args in
    let req = get raw (T.decode_source_request S.message_limits raw) in
    get "source reply" (T.encode_source_reply S.message_limits (R.source_handle req)) |> J.from_string
  in
  ignore (send "source_begin" (Printf.sprintf {|{"source":"src","size":%d,"digest":%S}|} (String.length script) digest));
  ignore (send "source_chunk" (Printf.sprintf {|{"source":"src","offset":0,"bytes":%S}|} (A.base64_encode script)));
  ignore (result "registered" (send "source_finish" {|{"source":"src"}|}))

let check_goal st =
  let token = Coq.Limits.create_atomic () in
  let goals = Coq.State.in_state ~token ~st ~f:(fun () ->
      let proof = match Coq.State.lemmas ~st with
        | Some p -> p | None -> failwith "proof stack missing" in
      require "proof name" (Coq.State.Proof.name proof = "ck_probe");
      let truth = match Nametab.locate (Libnames.qualid_of_string "True") with
        | Names.GlobRef.IndRef i -> Constr.mkIndU (i, UVars.Instance.empty)
        | _ -> failwith "True did not resolve to an inductive" in
      let goals = Coq.Goals.reify ~compact:false
          ~ppx:(fun _ sigma ty -> Constr.equal (EConstr.to_constr sigma ty) truth) proof in
      match goals.goals with [goal] -> goal.ty | _ -> false) () in
  match goals.r with
  | Coq.Protect.R.Completed (Ok true) -> ()
  | _ -> failwith "restored root did not expose the focused True goal"

let script = "Lemma ck_probe : True.\nProof.\nexact I.\nQed.\n"
let byte_cap = 4_194_304

let init () =
  R.init_kernel ~roots:[Sys.getcwd ()];
  R.init_tables ~boot:(get "boot" (T.decode_native_boot_binding S.message_limits boot));
  let uri = Lang.LUri.of_string "file:///tmp/ck_probe_bootstrap.v"
    |> Lang.LUri.File.of_uri |> get "bootstrap file URI" in
  let doc = Shell.make_doc ~token:(Coq.Limits.create_atomic ()) ~uri ~raw:"" in
  (match doc.completed with
   | Fleche.Doc.Completion.Failed _ -> failwith "checkpoint bootstrap failed"
   | _ -> ());
  uri, doc.root

let restore_child ic =
  let uri, bootstrap = init () in
  let observed = O.snapshot () in
  let bytes = input_binary_int ic in
  require "private frame length" (bytes >= Marshal.header_size && bytes <= byte_cap);
  let buf = Bytes.create bytes in
  really_input ic buf 0 bytes;
  (match input_char ic with _ -> failwith "trailing pipe data" | exception End_of_file -> ());
  require "complete private frame" (Marshal.total_size buf 0 = bytes);
  (* 只从 fork 前本探针创建的管道读一次。此检查是帧检查，不是 Marshal 安全解析器。 *)
  let tag, (prefix : E.prefix) = Marshal.from_bytes buf 0 in
  require "private frame tag" (tag = "pet-local-prefix");
  let token = Coq.Limits.Token.create () in
  let prepare raw root_cap = Restore.prepare ~token ~bootstrap ~uri ~source:"src" ~raw ~root_cap prefix in
  require "source digest mismatch" (prepare ("X" ^ String.sub script 1 (String.length script - 1)) 8 = Error Restore.Source_mismatch);
  require "restore root limit" (prepare script 2 = Error Restore.Root_limit);
  let resumed = get "child kernel restore" (prepare script 8) in
  let command_end = String.length "Lemma ck_probe : True.\nProof." in
  require "restored exact stop" (resumed.stop = command_end);
  require "restored frontier goal" (resumed.proof = Some ("ck_probe", 1));
  check_goal resumed.doc.root;
  let step doc cursor expected =
    let doc, result = Shell.step_doc_with_node ~token ~doc ~cursor in
    match result with
    | `Step (stop, node) ->
        let start = resumed.stop + cursor in
        require "only the expected suffix was executed"
          (String.trim (String.sub script start (resumed.stop + stop - start)) = expected);
        doc, stop, Fleche.Doc.Node.state node
    | _ -> failwith ("child did not execute " ^ expected) in
  let doc, cursor, _ = step resumed.doc 0 "exact I." in
  let doc, cursor, qed = step doc cursor "Qed." in
  let _, eof = Shell.step_doc_with_node ~token ~doc ~cursor in
  require "child reached EOF" (eof = `Eof);
  let checked = Coq.State.in_state ~token ~st:qed ~f:(fun () ->
      Coq.State.lemmas ~st:qed = None
      && match Nametab.locate (Libnames.qualid_of_string "ck_probe") with
         | Names.GlobRef.ConstRef c ->
             let cb = Environ.lookup_constant c (Global.env ()) in
             (match cb.Declarations.const_body with Declarations.OpaqueDef _ -> true | _ -> false)
         | _ -> false) () in
  (match checked.r with
   | Coq.Protect.R.Completed (Ok true) -> ()
   | _ -> failwith "Qed did not install the closed opaque theorem in the child kernel");
  require "no extra fixture loads during restore" (O.snapshot () = observed);
  Printf.printf "fresh child %d: restored goal at byte %d, executed exact I. and Qed., verified kernel theorem\n%!"
    (Unix.getpid ()) resumed.stop

let run_parent publish =
  ignore (init ());
  let observed = O.snapshot () in
  let source_digest = S.sha256 script in
  source script source_digest;
  let begin_args b = Printf.sprintf {|{"binding":%s,"line":"line","expected_revision":0,"edit":{"kind":"append"},"script_source":"src"}|} b in
  let digest, binding = prepare "begin_line" 1 begin_args in
  budget "begin_line" 1 digest {|{"kind":"task"}|} na na;
  let b = match T.native_request_view (decode (request "begin_line" (begin_args binding))) with
    | T.BeginLineRequest (_, b, _, _, _, _) -> b | _ -> failwith "begin binding" in
  ignore (send (request "begin_line" (begin_args binding)));
  let pull n =
    let r = send (request "pull_step" (Printf.sprintf {|{"binding":%s,"expected_step_seq":%d}|} binding n)) |> result "receipt" |> member "receipt" in
    r, member "fact" (member "payload" r)
  in
  let ack n receipt =
    let key = member "key" receipt in
    let path, oc = Filename.open_temp_file ~temp_dir:"." "checkpoint-ack-" ".json" in
    Fun.protect ~finally:(fun () -> close_out_noerr oc; Sys.remove path) (fun () ->
        output_string oc (json receipt); flush oc;
        Unix.fsync (Unix.descr_of_out_channel oc);
        let reply = send (request "ack_step" (Printf.sprintf {|{"binding":%s,"proof":{"receipt":%s,"durable_record":"record-%d"}}|} binding (json key) n)) in
        let ack = result "ack" reply |> member "ack" in
        require "ack key" (member "receipt" ack = key);
        require "ack sequence" (int (member "acked_through" ack) = n);
        Int64.of_int (int (member "line_revision" ack)))
  in
  let capture revision fact root_cap =
    E.capture ~binding:b ~line:(id "line") ~revision ~frontier:(id (str (member "node" fact))) ~root_cap in
  let one, first = pull 1 in
  require "pending frontier was collectable" (Result.is_error (capture 0L first 8L));
  ignore (ack 1 one);
  let two, second = pull 2 in
  let revision = ack 2 two in
  let p = get "ACKed capture" (capture revision second 8L) in
  require "source identity" (p.source = "src" && p.source_digest = source_digest && p.source_bytes = String.length script);
  require "two real steps" (Array.length p.steps = 2);
  Array.iteri (fun i (step : E.packed_step) ->
      let fact = if i = 0 then first else second in
      require "receipt node and parent" (step.node = str (member "node" fact) && step.parent = str (member "parent" fact));
      require "receipt offsets" (step.start = Int64.of_int (int (member "command_start" fact)) && step.stop = Int64.of_int (int (member "command_end" fact)));
      require "proof state and AST" (Coq.State.lemmas ~st:step.state <> None && Coq.Ast.loc step.ast <> None)) p.steps;
  require "unadorned initialization root" (p.root = p.steps.(0).parent && Coq.State.lemmas ~st:p.root_state = None);
  require "stale revision" (capture (Int64.pred revision) second 8L = Error E.Unavailable);
  require "root limit includes init" (capture revision second 2L = Error E.Limit);
  let encode ?(should_stop = fun () -> false) byte_cap =
    E.encode_prefix ~binding:b ~line:(id "line") ~revision ~frontier:(id p.steps.(1).node) ~root_cap:8L ~byte_cap ~should_stop in
  (match encode 1L with
   | Error (E.Marshal_failed "Marshal.to_buffer: buffer overflow") -> ()
   | _ -> failwith "one-byte buffer did not hit overflow");
  let round_trip = match encode (Int64.of_int byte_cap) with
   | Ok (buf, used) ->
       require "Marshal framing" (used = Marshal.total_size buf 0 && used <= Bytes.length buf);
       let tag, (restored : E.prefix) = Marshal.from_bytes buf 0 in
       require "round-trip state" (tag = "pet-local-prefix" && Array.length restored.steps = 2 && Coq.State.lemmas ~st:restored.steps.(1).state <> None);
       Printf.printf "ACKed prefix: two proof states, local Marshal %d bytes\n" used;
       require "no extra fixture loads before export" (O.snapshot () = observed);
       publish buf used;
       restored
   | Error (E.Marshal_failed ("output_value: functional value" as reason)) ->
       failwith ("fixture no longer exports: " ^ reason)
   | Error (E.Marshal_failed reason) -> failwith ("unexpected Marshal boundary: " ^ reason)
   | Error _ -> failwith "ACKed prefix never reached Marshal" in
  let checks = ref 0 in
  require "late cutoff" (encode ~should_stop:(fun () -> incr checks; !checks = 4) 4_194_304L = Error E.Cutoff);
  let three, _ = pull 3 in
  ignore (ack 3 three);
  let four, fact = pull 4 in
  let start = int (member "command_start" fact) and stop = int (member "command_end" fact) in
  require "hot parent reached Qed" (String.trim (String.sub script start (stop - start)) = "Qed.");
  ignore (ack 4 four);
  let obs = O.snapshot () in
  require "runtime observation" (obs.word_size = Sys.word_size && obs.ocaml_version = Sys.ocaml_version && obs.main_units <> [] && not obs.overflow);
  let missing, oc = Filename.open_temp_file ~temp_dir:"." "checkpoint-missing-" ".cmxs" in
  close_out oc;
  Sys.remove missing;
  (match O.load_module missing with
   | () -> failwith "unexpected successful load"
   | exception Dynlink.Error _ -> ());
  let after = O.snapshot () in
  require "real failed load is recorded"
    (after.events = obs.events @ [{ O.call = O.Coq_module missing; returned = false }]
     && after.public_dynamic_units = obs.public_dynamic_units);
  let public meth op operation phase args stage =
    let digest, b = prepare meth op args in
    let purpose = Printf.sprintf {|{"kind":"checkpoint_control","control":"ctrl","operation":%S,"attempt":"attempt"}|} operation in
    budget meth op digest purpose
      {|{"status":"known","value":{"bundle_bytes":4096,"metadata_bytes":4096,"root_count":8}}|} phase;
    let call () = send (request meth (args b)) |> result "aux_terminal" |> member "terminal" in
    let t = call () in
    let v = member "value" t in
    require (meth ^ " should publish only an unstarted error")
      (member "execution_extent" t = `String "not_started" && member "kind" v = `String "error"
       && member "stage" v = `String stage);
    require (meth ^ " terminal replay") (t = call ());
    member "key" t in
  let artifact kind =
    (* 负例仅引用不存在的制品，绝不借探针生成伪造恢复材料。 *)
    Printf.sprintf {|{"id":%S,"kind":%S,"digest":%S,"bytes":1}|} ("missing-" ^ kind) kind (S.sha256 "?") in
  let phase x = Printf.sprintf {|{"status":"known","value":%S}|} x in
  let args b = Printf.sprintf {|{"binding":%s,"control":"ctrl","attempt":"attempt","preload":%s}|} b na in
  ignore (public "checkpoint_observe" 2 "export" na args "checkpoint_validate");
  let args b = Printf.sprintf {|{"binding":%s,"control":"ctrl","attempt":"attempt","phase":"collect","selection":%s,"group":"group","compatibility":%s}|}
      b (artifact "checkpoint_selection") (artifact "checkpoint_compatibility") in
  ignore (public "checkpoint_export" 3 "export" (phase "collect") args "checkpoint_collect");
  let args b = Printf.sprintf {|{"binding":%s,"control":"ctrl","attempt":"attempt","phase":"encode","plan":%s,"requirements":%s,"group":"group","compatibility":%s}|}
      b (artifact "checkpoint_plan") (artifact "checkpoint_requirements") (artifact "checkpoint_compatibility") in
  ignore (public "checkpoint_export" 4 "export" (phase "encode") args "checkpoint_validate");
  let args b = Printf.sprintf {|{"binding":%s,"control":"ctrl","attempt":"attempt","cache":"cache","plan":%s,"group":"group","manifest":%s,"bundle":%s,"compatibility":%s}|}
      b (artifact "checkpoint_plan") (artifact "checkpoint_manifest") (artifact "checkpoint_bundle") (artifact "checkpoint_compatibility") in
  let import_key = json (public "checkpoint_import" 5 "import" na args "checkpoint_validate") in
  let args b = Printf.sprintf {|{"binding":%s,"import_receipt":%s,"activation":{"activation_id":"act","control_id":"ctrl","cache_id":"cache","import_operation":"op-5","import_receipt_key":%s,"instance":"probe","backend_epoch":1,"manager_epoch":1,"binding_revision":1},"mapping":%s}|}
      b import_key import_key (artifact "checkpoint_map") in
  ignore (public "checkpoint_activate" 6 "import" na args "checkpoint_activate");
  Array.iter (fun (step : E.packed_step) -> check_goal step.state) round_trip.steps;
  Printf.printf "checkpoint probe: local goals verified, separate hot parent %d ACKed through Qed.\n%!"
    (Unix.getpid ())

let () =
  (* 先 fork 再初始化 Rocq；子进程没有父进程热状态。没有通过 argv、环境变量、
     stdin、socket 监听或文件路径进入解码分支的入口。 *)
  let read_fd, write_fd = Unix.pipe ~cloexec:true () in
  match Unix.fork () with
  | 0 ->
      Unix.close write_fd;
      let ic = Unix.in_channel_of_descr read_fd in
      (match Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () -> restore_child ic) with
       | () -> Unix._exit 0
       | exception exn -> Printf.eprintf "checkpoint child: %s\n%!" (Printexc.to_string exn); Unix._exit 1)
  | pid ->
      Unix.close read_fd;
      (* 子进程若提前退出，让写入报错并走 waitpid 清理。 *)
      Sys.set_signal Sys.sigpipe Sys.Signal_ignore;
      let oc = Unix.out_channel_of_descr write_fd in
      let reaped = ref false in
      Fun.protect ~finally:(fun () ->
          close_out_noerr oc;
          if not !reaped then begin
            (try Unix.kill pid Sys.sigkill with Unix.Unix_error (Unix.ESRCH, _, _) -> ());
            ignore (Unix.waitpid [] pid)
          end) (fun () ->
          run_parent (fun buf used ->
              output_binary_int oc used;
              output oc buf 0 used;
              close_out oc;
              let _, status = Unix.waitpid [] pid in
              reaped := true;
              require "fresh restoration child failed" (status = Unix.WEXITED 0)))

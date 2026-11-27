(* 复用真实处理器和真实 Rocq 内核；仅 ACK 的 durable_record 由探针本地
   写入临时日志，不声称完成 Manager 持久化协议。 *)
module T = Ccv_protocol.Types
module S = Ccv_protocol.Strict_json
module R = Pet_native_runtime
module E = Pet_native_support.Pet_checkpoint_export
module O = Pet_native_support.Pet_checkpoint_observe
module A = Pet_native_support.Pet_checkpoint_dispatch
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
      let goals = Coq.Goals.reify ~compact:false ~ppx:(fun _ _ _ -> ()) proof in
      List.length goals.goals) () in
  match goals.r with
  | Coq.Protect.R.Completed (Ok 1) -> ()
  | _ -> failwith "restored root did not expose the focused goal"

let () =
  R.init_kernel ~roots:[Sys.getcwd ()];
  R.init_tables ~boot:(get "boot" (T.decode_native_boot_binding S.message_limits boot));
  let script = "Lemma ck_probe : True.\nProof.\nexact I.\nQed.\n" in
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
  let round_trip = match encode 4_194_304L with
   | Ok (buf, used) ->
       require "Marshal framing" (used = Marshal.total_size buf 0 && used <= Bytes.length buf);
       let tag, (restored : E.prefix) = Marshal.from_bytes buf 0 in
       require "round-trip state" (tag = "pet-local-prefix" && Array.length restored.steps = 2 && Coq.State.lemmas ~st:restored.steps.(1).state <> None);
       Printf.printf "ACKed prefix: two proof states, local Marshal %d bytes\n" used;
       Some restored
   | Error (E.Marshal_failed ("output_value: functional value" as reason)) ->
       Printf.printf "ACKed prefix: two proof states, precise Marshal boundary: %s\n" reason;
       None
   | Error (E.Marshal_failed reason) -> failwith ("unexpected Marshal boundary: " ^ reason)
   | Error _ -> failwith "ACKed prefix never reached Marshal" in
  let checks = ref 0 in
  require "late cutoff" (encode ~should_stop:(fun () -> incr checks; !checks = 4) 4_194_304L = Error E.Cutoff);
  let three, _ = pull 3 in
  ignore (ack 3 three);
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
  Stdlib.Option.iter (fun (restored : E.prefix) ->
      Array.iter (fun (step : E.packed_step) -> check_goal step.state) restored.steps;
      Printf.printf "local round trip: focused goal accessible in both deserialized proof states\n") round_trip;
  Printf.printf "checkpoint probe: pending rejected, ACK lineage and caps checked, hot line continued\n"

(* C4.1 真路径定向探针：经 Pet_source_sync.prepare_locked（真实 NN03 入口）
   走 retain/线表/alias 登记/图提交，断言 v2 文档端点、publication、context
   归属；另测同 pair 冲突在发布前拒绝。Store SQLite 提交/读回见 Rust 侧。 *)

module T = Ccv_protocol.Types
module S = Ccv_protocol.Strict_json
module R = Pet_native_support.Pet_registry
module Prefix = Pet_native_support.Pet_source_prefix
module Sync = Pet_native_support.Pet_source_sync

let fail fmt = Format.kasprintf (fun s -> prerr_endline s; exit 2) fmt
let id v = match T.Id.make v with Ok x -> x | Error _ -> fail "id %s" v
let u v = match T.U.make v with Ok x -> x | Error _ -> fail "u %Ld" v

let s1 = "Lemma t : True.\nProof.\n  idtac \"keep\".\n  exact I.\nQed.\n"
let s2 = "Lemma t : True.\nProof.\n  idtac \"keep2\".\n  exact I.\nQed.\n"

let header_json seq =
  Format.sprintf
    {|{"version":1,"instance":"inst-c4","backend_epoch":1,"manager_epoch":1,"rpc_seq":%Ld}|} seq

let boot_json =
  {|{"instance":"inst-c4","backend_epoch":1,"manager_epoch":1,"artifact":"artifact-c4","environment":"env-1","clock_boot":"boot-1","platform":{"system":"Linux","architecture":"x86_64"},"channel_nonces":{"ordinary":"nonce-o","control":"nonce-c","source":"nonce-s","view":"nonce-v"},"ordinary_operation_capacity":8,"input_byte_quota":1048576,"view_byte_quota":1048576}|}

let placeholder = String.make 64 '0'

let binding_json ~op ~seq ~context ~scope ~source ~budget =
  Format.sprintf
    {|{"operation_id":"%s","operation_seq":%Ld,"request_digest":"%s","context":"%s","scope":"%s","source":"%s","environment":"env-1","budget":"%s"}|}
    op seq placeholder context scope source budget

let begin_line_json ~rpc ~op ~seq ~context ~scope ~source ~line ~budget =
  Format.sprintf
    {|{"method":"begin_line","header":%s,"args":{"binding":%s,"line":"%s","expected_revision":0,"edit":{"kind":"append"},"script_source":"%s"}}|}
    (header_json rpc) (binding_json ~op ~seq ~context ~scope ~source ~budget)
    line source

let register_budget_json ~rpc ~budget ~op ~seq ~context ~scope ~source =
  let deadline = Int64.add 1_000_000L 60_000_000L in
  Format.sprintf
    {|{"method":"register_budget","header":%s,"args":{"budget":{"budget":"%s","operation":"%s","operation_seq":%Ld,"scope":"%s","source":"%s","environment":"env-1","grant":"grant-1","grant_revision":1,"clock_boot":"boot-1","execution_deadline_us":%Ld,"recovery_deadline_us":%Ld,"output_deadline_us":%Ld,"output_bytes":1048576,"purpose":{"kind":"task"},"checkpoint_limits":{"status":"not_applicable"},"initial_request":{"method":"sync_source","phase":{"status":"not_applicable"},"digest":"%s"}},"applied_grant":"grant-1"}}|}
    (header_json rpc) budget op seq scope source deadline
    (Int64.add deadline 60_000_000L) (Int64.add deadline 60_000_000L) placeholder

let sync_source_json ~rpc ~op ~seq ~context ~scope ~source_new ~old_source ~new_source
    ~publication ~expected_rev ~budget =
  Format.sprintf
    {|{"method":"sync_source","header":%s,"args":{"binding":%s,"context":"%s","expected_context":{"id":"%s","revision":%Ld},"old_source":"%s","new_source":"%s","publication":"%s"}}|}
    (header_json rpc)
    (binding_json ~op ~seq ~context ~scope ~source:source_new ~budget)
    context context expected_rev old_source new_source publication

let decode_request label json =
  match T.decode_native_request S.message_limits json with
  | Ok r -> r | Error _ -> fail "decode %s" label

let header_of = function
  | T.BeginLineRequest (h, _, _, _, _, _) -> h
  | T.SyncSourceRequest (h, _, _, _, _, _, _) -> h
  | T.RegisterBudgetRequest (h, _, _) -> h
  | _ -> fail "request header"

let begin_fields r =
  match T.native_request_view r with
  | T.BeginLineRequest (_, binding, line, rev, source, _) -> (binding, line, rev, source)
  | _ -> fail "begin_line view"

let sync_fields r =
  match T.native_request_view r with
  | T.SyncSourceRequest (_, binding, context, (expected_id, expected_rev), old_source, new_source, publication) ->
      if T.Id.get expected_id <> T.Id.get context then fail "expected_context id";
      (binding, context, old_source, expected_rev, new_source, publication)
  | _ -> fail "sync_source view"

let budget_of r =
  match T.native_request_view r with
  | T.RegisterBudgetRequest (_, budget, _) -> budget
  | _ -> fail "register_budget view"

let operation ~binding ~line ~source ~doc ~parent ~acked_through ~line_revision : R.operation =
  { binding; state = R.Ready; line; source; expected_revision = u 0L; cursor = 0L;
    parent; pending = None; terminal = None; aux = None; last_ack = None;
    acked_through; line_revision; doc; cancel_seq_seen = 0L; cancel_generation = 1L;
    stop_requested = false; token = None; interrupt_snapshot = None;
    terminal_receipt = None; root_state = None }

let reply_kind reply =
  let raw = match T.encode_native_reply S.message_limits reply with
    | Ok r -> r | Error _ -> fail "reply encode" in
  let json = Yojson.Safe.from_string raw in
  let open Yojson.Safe.Util in
  json |> member "kind" |> to_string

let reply_is_error reply = String.equal (reply_kind reply) "protocol_error"

let spool_doc ~operation =
  match Sync.spool_text ~operation with
  | None -> fail "no spool for operation %s" (T.Id.get operation)
  | Some raw -> Yojson.Safe.from_string raw

let member_int json key =
  let open Yojson.Safe.Util in
  json |> member key |> to_int

let member_str json key =
  let open Yojson.Safe.Util in
  json |> member key |> to_string

let text_of_fact json =
  let open Yojson.Safe.Util in
  match json |> member "status" |> to_string with
  | "known" -> json |> member "value" |> to_string
  | _ -> ""

(* 把 fixture doc 的节点按 d97ff62 的 node-<operation_seq>-<step_seq> 记入
   实际节点账本；返回最后节点 id，供线 frontier 使用。 *)
let seed_nodes ~op_seq ~line ~source ~doc =
  let last = ref None in
  List.iteri
    (fun index (node : Fleche.Doc.Node.t) ->
       let range = node.Fleche.Doc.Node.range in
       let node_id = id (Format.asprintf "node-%Ld-%d" op_seq (index + 1)) in
       R.remember_node ~line:(id line)
         ~start:(Int64.of_int range.start.offset)
         ~stop:(Int64.of_int range.end_.offset)
         ~node:node_id ~source:(id source);
       last := Some (T.Id.get node_id))
    doc.Fleche.Doc.nodes;
  !last

let setup_context ~boot ~token ~rpc ~op ~seq ~context ~scope ~line ~frontier
    ~old_source ~new_source ~publication ~expected_rev ~old_raw ~new_raw ~budget =
  let begin_r = decode_request "begin" (begin_line_json ~rpc ~op:(op ^ "-begin")
      ~seq:(Int64.pred seq) ~context ~scope ~source:old_source ~line ~budget) in
  let carrier_binding, _, _, _ = begin_fields begin_r in
  let sync_r = decode_request "sync" (sync_source_json ~rpc:(Int64.succ rpc) ~op ~seq ~context
      ~scope ~source_new:new_source ~old_source ~new_source ~publication ~expected_rev ~budget) in
  let sync_binding, context_id, old_id, expected, new_id, pub = sync_fields sync_r in
  if T.Id.get context_id <> context || T.Id.get old_id <> old_source
     || T.Id.get new_id <> new_source || T.Id.get pub <> publication
     || T.U.get expected <> expected_rev then fail "sync request roundtrip";
  let budget_r = decode_request "budget" (register_budget_json ~rpc:(Int64.succ (Int64.succ rpc))
      ~budget:(T.Id.get (T.op_binding_budget sync_binding)) ~op ~seq ~context ~scope
      ~source:new_source) in
  let budget = budget_of budget_r in
  let old_doc =
    let created = Petanque_shell.Shell.make_doc ~token
        ~uri:(match Lang.LUri.of_string "file:///tmp/ccv_c4_commit.v"
              |> Lang.LUri.File.of_uri with Ok x -> x | Error _ -> fail "uri")
        ~raw:old_raw in
    Fleche.Doc.check ~io:Prefix.silent_io ~token
      ~target:Fleche.Doc.Target.End ~doc:created ()
  in
  let frontier =
    match seed_nodes ~op_seq:(Int64.pred seq) ~line ~source:old_source ~doc:old_doc with
    | Some actual -> actual
    | None -> frontier
  in
  R.register_line (id line) ~revision:2L ~frontier:(id frontier) ~frontier_state:None
    ~group:None ~kind:R.Mainline;
  R.register_operation carrier_binding
    (operation ~binding:carrier_binding ~line:(id line) ~source:(id old_source)
       ~doc:(Some old_doc) ~parent:(id frontier)
       ~acked_through:(Int64.of_int (List.length old_doc.Fleche.Doc.nodes))
       ~line_revision:2L);
  R.register_operation sync_binding
    (operation ~binding:sync_binding ~line:(id line) ~source:(id new_source)
       ~doc:None ~parent:(id frontier) ~acked_through:0L ~line_revision:2L);
  R.add_source (T.Id.get (id old_source))
    { data = R.Sealed old_raw; expected_digest = S.sha256 old_raw;
      next_offset = Int64.of_int (String.length old_raw) };
  R.add_source (T.Id.get (id new_source))
    { data = R.Sealed new_raw; expected_digest = S.sha256 new_raw;
      next_offset = Int64.of_int (String.length new_raw) };
  (match R.add_budget budget with `Ok -> () | `Conflict -> fail "budget conflict");
  (sync_binding, u expected_rev)

(* 先取实际线表遍历序，再分配序号：无论桶顺序如何，都先遇到较晚的并列。 *)
let check_carrier_order seqs expected =
  R.init ();
  List.iter (fun key ->
      R.register_line (id key) ~revision:0L ~frontier:(id "root")
        ~frontier_state:None ~group:None ~kind:R.Mainline) ["a"; "b"; "c"];
  let keys = ref [] in
  R.iter_lines (fun key _ -> keys := key :: !keys);
  let keys = List.rev !keys in
  List.iter2 (fun line seq ->
      let r = decode_request "carrier" (begin_line_json ~rpc:1L ~op:line ~seq
          ~context:"carrier" ~scope:"scope" ~source:"src" ~line ~budget:"budget") in
      let binding, line, _, source = begin_fields r in
      R.register_operation binding (operation ~binding ~line ~source ~doc:None
          ~parent:(id "root") ~acked_through:0L ~line_revision:0L)) keys seqs;
  if Option.map fst (Sync.resolve_context (id "carrier")) <> Option.map (List.nth keys) expected
  then fail "carrier: expected the unique minimum, rejecting only a minimum tie"

let () =
  Coq.Limits.start ();
  let token = Coq.Limits.Token.create () in
  let ws = Filename.temp_file "ccv_c4_commit" "" in
  (try Sys.remove ws with _ -> ());
  (try Unix.mkdir ws 0o700 with _ -> ());
  Sys.chdir ws;
  (match Petanque_shell.Shell.init_agent ~token ~debug:false ~record_comments:false
           ~roots:[Sys.getcwd ()] with
   | Ok () -> () | Error e -> fail "init: %s" (Petanque.Agent.Error.to_string e.payload));
  R.init ();
  let boot = match T.decode_native_boot_binding S.message_limits boot_json with
    | Ok b -> b | Error _ -> fail "boot decode" in
  Sync.init ~boot;
  (* A/B 两 context：各自 line/op/source pair；公开线枚举必须按 context 过滤。 *)
  let a_sync, a_expected = setup_context ~boot ~token ~rpc:10L ~op:"op-sync-a" ~seq:2L
      ~context:"ctx-a" ~scope:"scope-a" ~line:"line-a" ~frontier:"node-a-4"
      ~old_source:"src-a1" ~new_source:"src-a2" ~publication:"pub-a"
      ~expected_rev:2L ~old_raw:s1 ~new_raw:s2 ~budget:"budget-a" in
  let b_sync, b_expected = setup_context ~boot ~token ~rpc:20L ~op:"op-sync-b" ~seq:2L
      ~context:"ctx-b" ~scope:"scope-b" ~line:"line-b" ~frontier:"node-b-4"
      ~old_source:"src-b1" ~new_source:"src-b2" ~publication:"pub-b"
      ~expected_rev:2L ~old_raw:s1 ~new_raw:s2 ~budget:"budget-b" in
  (* 冲突：A pair 已有异端点/异 publication，必须在图提交前拒绝。 *)
  Sync.remember_alias_locked ~source:(id "src-a2") ~ancestor:(id "src-a1")
    ~prefix_end:1L ~publication:(id "pub-other");
  let conflict_reply = Sync.prepare_locked ~header:(header_of (T.native_request_view (decode_request "h" (sync_source_json
        ~rpc:11L ~op:"op-sync-a" ~seq:2L ~context:"ctx-a" ~scope:"scope-a"
        ~source_new:"src-a2" ~old_source:"src-a1" ~new_source:"src-a2"
        ~publication:"pub-a" ~expected_rev:2L ~budget:"budget-a"))))
      ~binding:a_sync ~context:(id "ctx-a") ~expected_ctx:(id "ctx-a") ~expected_rev:a_expected
      ~old_source:(id "src-a1") ~new_source:(id "src-a2") ~publication:(id "pub-a") in
  if not (reply_is_error conflict_reply) then fail "conflict must reject before publish";
  if Sync.spool_text ~operation:(T.op_binding_operation a_sync) <> None then
    fail "conflict published a spool";
  Sync.init ~boot;
  let a_reply = Sync.prepare_locked ~header:(header_of (T.native_request_view (decode_request "h" (sync_source_json
        ~rpc:12L ~op:"op-sync-a" ~seq:2L ~context:"ctx-a" ~scope:"scope-a"
        ~source_new:"src-a2" ~old_source:"src-a1" ~new_source:"src-a2"
        ~publication:"pub-a" ~expected_rev:2L ~budget:"budget-a"))))
      ~binding:a_sync ~context:(id "ctx-a") ~expected_ctx:(id "ctx-a") ~expected_rev:a_expected
      ~old_source:(id "src-a1") ~new_source:(id "src-a2") ~publication:(id "pub-a") in
  if reply_is_error a_reply then fail "context A prepare failed";
  let a_doc = spool_doc ~operation:(T.op_binding_operation a_sync) in
  if member_int a_doc "schema_version" <> 2 then fail "A schema_version";
  if member_int a_doc "unchanged_prefix_end" <> 22 then fail "A prefix";
  if member_str a_doc "context" <> "ctx-a" then fail "A context";
  (match Yojson.Safe.Util.(a_doc |> member "lines" |> to_list) with
   | [line] ->
       if Yojson.Safe.Util.(line |> member "line" |> to_string) <> "line-a" then fail "A lines"
   | _ -> fail "A lines count");
  (match Sync.alias_of ~source:(id "src-a2") ~ancestor:(id "src-a1") with
   | Some a when a.alias_unchanged_prefix_end = 22L
                  && T.Id.get a.alias_publication = "pub-a" -> ()
   | _ -> fail "A alias");
  (* 与 Rust Store 测试串证：把真实 NN03 产出的文档原字节交出去。 *)
  (match Sys.getenv_opt "CCV_C4_DOC" with
   | None -> ()
   | Some path ->
       let raw = match Sync.spool_text ~operation:(T.op_binding_operation a_sync) with
         | Some raw -> raw | None -> fail "A spool for export" in
       let oc = open_out_bin path in
       Fun.protect ~finally:(fun () -> close_out_noerr oc)
         (fun () -> output_string oc raw));
  let b_reply = Sync.prepare_locked ~header:(header_of (T.native_request_view (decode_request "h" (sync_source_json
        ~rpc:21L ~op:"op-sync-b" ~seq:2L ~context:"ctx-b" ~scope:"scope-b"
        ~source_new:"src-b2" ~old_source:"src-b1" ~new_source:"src-b2"
        ~publication:"pub-b" ~expected_rev:2L ~budget:"budget-b"))))
      ~binding:b_sync ~context:(id "ctx-b") ~expected_ctx:(id "ctx-b") ~expected_rev:b_expected
      ~old_source:(id "src-b1") ~new_source:(id "src-b2") ~publication:(id "pub-b") in
  if reply_is_error b_reply then fail "context B prepare failed";
  let b_doc = spool_doc ~operation:(T.op_binding_operation b_sync) in
  if member_str b_doc "context" <> "ctx-b" then fail "B context";
  (match Yojson.Safe.Util.(b_doc |> member "lines" |> to_list) with
   | [line] ->
       if Yojson.Safe.Util.(line |> member "line" |> to_string) <> "line-b" then fail "B lines"
   | _ -> fail "B lines count");
  (* 结构键/冲突谓词：NUL 不碰撞，同键异内容显式冲突。 *)
  let nul_a_src, nul_a_anc = id "nul-a", id "nul-b\000c" in
  let nul_b_src, nul_b_anc = id "nul-a\000b", id "nul-c" in
  Sync.remember_alias_locked ~source:nul_a_src ~ancestor:nul_a_anc ~prefix_end:1L
    ~publication:(id "p1");
  Sync.remember_alias_locked ~source:nul_b_src ~ancestor:nul_b_anc ~prefix_end:2L
    ~publication:(id "p2");
  (match Sync.alias_of ~source:nul_a_src ~ancestor:nul_a_anc with
   | Some a when a.alias_unchanged_prefix_end = 1L -> ()
   | _ -> fail "NUL key A");
  (match Sync.alias_of ~source:nul_b_src ~ancestor:nul_b_anc with
   | Some a when a.alias_unchanged_prefix_end = 2L -> ()
   | _ -> fail "NUL key B");
  if not (Sync.alias_conflict_locked ~source:(id "src-a2") ~ancestor:(id "src-a1")
            ~prefix_end:22L ~publication:(id "pub-other")) then fail "publication conflict";
  if not (Sync.alias_conflict_locked ~source:(id "src-a2") ~ancestor:(id "src-a1")
            ~prefix_end:23L ~publication:(id "pub-a")) then fail "prefix conflict";
  if Sync.alias_conflict_locked ~source:(id "src-a2") ~ancestor:(id "src-a1")
       ~prefix_end:22L ~publication:(id "pub-a") then fail "same content not idempotent";
  (* 跨 operation 前缀：node-1-* 与 node-2-* 混在同一线账本；只按 stop 选
     最后一个实际节点，不能按 node-<line>-<k> 反推。 *)
  let records = [
    (0L, 10L, id "node-1-1", id "src-a1");
    (10L, 22L, id "node-1-2", id "src-a1");
    (22L, 30L, id "node-2-1", id "src-a1");
    (30L, 40L, id "node-2-2", id "src-a1");
    (0L, 15L, id "node-9-1", id "src-other");
  ] in
  (match Sync.select_last_retained ~source:(id "src-a1") ~prefix_end:22 records with
   | Some (_, stop, node) when stop = 22L && T.Id.get node = "node-1-2" -> ()
   | _ -> fail "cross-operation prefix 22");
  (match Sync.select_last_retained ~source:(id "src-a1") ~prefix_end:30 records with
   | Some (_, stop, node) when stop = 30L && T.Id.get node = "node-2-1" -> ()
   | _ -> fail "cross-operation prefix 30");
  check_carrier_order [2L; 2L; 1L] (Some 2);
  check_carrier_order [1L; 2L; 1L] None;
  print_endline "C4 commit probe passed"

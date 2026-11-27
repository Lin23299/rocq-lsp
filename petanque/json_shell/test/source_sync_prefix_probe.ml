(* C4.1 定向探针：真实 S1→S2 前缀 + v2 line_update 文档字段。
   不替代 NN03 全链；只核 Pet 真实 retain 结果与 wire 字段/alias 表。 *)

module T = Ccv_protocol.Types
module S = Ccv_protocol.Strict_json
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

let locate_json =
  Format.sprintf
    {|{"method":"locate_context","header":%s,"args":{"binding":{"operation_id":"op-locate-1","operation_seq":1,"request_digest":"%s","context":"ctx-1","scope":"scope-1","source":"src-s1","environment":"env-1","budget":"budget-1"},"file":"file-1","relative_file":"probe/cold.v","target":{"kind":"root"},"logical_target":"logical-1","lineage":{"status":"not_applicable"},"expected_context":{"status":"not_applicable"}}}|}
    (header_json 0L) placeholder

let () =
  Coq.Limits.start ();
  let token = Coq.Limits.Token.create () in
  let ws = Filename.temp_file "ccv_c4_prefix" "" in
  (try Sys.remove ws with _ -> ());
  (try Unix.mkdir ws 0o700 with _ -> ());
  Sys.chdir ws;
  (match Petanque_shell.Shell.init_agent ~token ~debug:false ~record_comments:false
           ~roots:[Sys.getcwd ()] with
   | Ok () -> ()
   | Error e -> fail "init: %s" (Petanque.Agent.Error.to_string e.payload));
  let uri =
    Lang.LUri.of_string "file:///tmp/ccv_c4_prefix.v"
    |> Lang.LUri.File.of_uri
    |> (function Ok x -> x | Error _ -> fail "uri")
  in
  let old_doc = Petanque_shell.Shell.make_doc ~token ~uri ~raw:s1 in
  let result =
    Prefix.retain ~token ~env:old_doc.Fleche.Doc.env ~uri:old_doc.Fleche.Doc.uri
      ~old_raw:s1 ~old_doc ~new_raw:s2
  in
  if result.prefix_end <> 22 then fail "prefix_end=%d" result.prefix_end;
  if result.kept <> 2 then fail "kept=%d" result.kept;
  let boot =
    match T.decode_native_boot_binding S.message_limits boot_json with
    | Ok b -> b | Error _ -> fail "boot decode"
  in
  let request =
    match T.decode_native_request S.message_limits locate_json with
    | Ok r -> r | Error _ -> fail "locate decode"
  in
  let binding =
    match T.native_request_view request with
    | T.LocateContextRequest (_, args) -> let b, _, _, _, _, _, _ = T.locate_fields args in b
    | _ -> fail "locate view"
  in
  let line =
    match T.make_native_line_change ~line:(id "line-1") ~before_revision:(u 1L)
            ~after_revision:(u 1L) ~frontier:(T.FKnown (id "node-1")) ~state:T.LineOpen with
    | Ok l -> l | Error _ -> fail "line"
  in
  let doc =
    match T.make_native_line_update_document ~boot ~binding ~context:(id "ctx-1")
            ~old_source:(id "src-s1") ~new_source:(id "src-s2")
            ~before_context_revision:(u 7L) ~after_context_revision:(u 8L)
            ~unchanged_prefix_end:(u (Int64.of_int result.prefix_end)) [line] with
    | Ok d -> d | Error _ -> fail "doc"
  in
  let raw =
    match T.encode_native_line_update_document S.message_limits doc with
    | Ok r -> r | Error _ -> fail "encode"
  in
  let json = Yojson.Safe.from_string raw in
  let open Yojson.Safe.Util in
  if json |> member "schema_version" |> to_int <> 2 then fail "schema_version";
  if json |> member "unchanged_prefix_end" |> to_int <> 22 then fail "unchanged_prefix_end";
  (match T.decode_native_line_update_document S.message_limits raw with
   | Ok d ->
       let raw2 = match T.encode_native_line_update_document S.message_limits d with
         | Ok r -> r | Error _ -> fail "re-encode" in
       if raw2 <> raw then fail "roundtrip"
   | Error _ -> fail "decode");
  Sync.init ~boot;
  Sync.remember_alias_locked ~source:(id "src-s2") ~ancestor:(id "src-s1")
    ~prefix_end:22L ~publication:(id "pub-1");
  (match Sync.alias_of ~source:(id "src-s2") ~ancestor:(id "src-s1") with
   | Some a ->
       if a.alias_unchanged_prefix_end <> 22L then fail "alias prefix";
       if T.Id.get a.alias_publication <> "pub-1" then fail "alias publication"
   | None -> fail "alias missing");
  print_endline "C4 prefix probe passed"

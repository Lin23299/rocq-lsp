(* 冷 Pet 定向探针（NN01 回归验证，rmcp-24 §7/§8）：
   无任何 BeginLine 的真实 pet_native.exe 上先 RegisterBudget + 上传 source，
   再发 LocateContext——修复前回 protocol_error invalid_input；修复后
   未到目标 ⇒ needs_prefix（Root ⇒ located；反斜杠路径 ⇒ invalid_input；
   同 file Id 异路径 ⇒ invalid_input）。
   帧与摘要用 ccv_protocol 自身的 typed 编解码，不手写第二份判定。 *)

module T = Ccv_protocol.Types
module S = Ccv_protocol.Strict_json

let fail fmt = Format.kasprintf (fun s -> prerr_endline s; exit 2) fmt

let contract_digest = Ccv_protocol.Compiled_protocol.contract_digest

(* —— 帧IO（4 字节大端长度 + JSON）—— *)
let write_frame fd raw =
  let len = String.length raw in
  if len <= 0 || len > 65536 then fail "probe: frame length %d" len;
  let b = Bytes.create 4 in
  Bytes.set b 0 (Char.chr ((len lsr 24) land 0xff));
  Bytes.set b 1 (Char.chr ((len lsr 16) land 0xff));
  Bytes.set b 2 (Char.chr ((len lsr 8) land 0xff));
  Bytes.set b 3 (Char.chr (len land 0xff));
  let rec all off buf n =
    if off >= n then ()
    else
      let w = Unix.write fd buf off (n - off) in
      if w = 0 then fail "probe: write zero" else all (off + w) buf n
  in
  all 0 b 4;
  let s = Bytes.of_string raw in
  all 0 s len

let read_frame fd =
  let b = Bytes.create 4 in
  let rec all off buf n =
    if off >= n then ()
    else
      let r = Unix.read fd buf off (n - off) in
      if r = 0 then fail "probe: eof" else all (off + r) buf n
  in
  all 0 b 4;
  let len =
    (Char.code (Bytes.get b 0) lsl 24) lor (Char.code (Bytes.get b 1) lsl 16)
    lor (Char.code (Bytes.get b 2) lsl 8) lor Char.code (Bytes.get b 3) in
  if len <= 0 || len > 65536 then fail "probe: bad frame length %d" len;
  let payload = Bytes.create len in
  all 0 payload len;
  Bytes.to_string payload

let fd_of_int (fd : int) : Unix.file_descr = Obj.magic fd

(* —— 消息构造 —— *)
let header_json seq =
  Format.sprintf
    {|{"version":1,"instance":"inst-cold","backend_epoch":1,"manager_epoch":1,"rpc_seq":%Ld}|}
    seq

let hello_json seq channel nonce =
  let caps =
    match channel with
    | "ordinary" ->
        "[\"checkpoint_observe_v1\",\"checkpoint_export_v1\",\"checkpoint_import_v1\",\"checkpoint_activate_v1\"]"
    | "control" -> "[]"
    | "source" -> "[\"checkpoint_blob_upload_v1\"]"
    | _ -> "[\"checkpoint_blob_download_v1\"]"
  in
  Format.sprintf
    {|{"kind":"hello","header":%s,"channel":"%s","nonce":"%s","compatibility":{"major":1,"contract_digest":"%s","capabilities":%s},"expected_artifact":"artifact-cold"}|}
    (header_json seq) channel nonce contract_digest caps

let boot_json =
  {|{"instance":"inst-cold","backend_epoch":1,"manager_epoch":1,"artifact":"artifact-cold","environment":"env-1","clock_boot":"boot-1","platform":{"system":"Linux","architecture":"x86_64"},"channel_nonces":{"ordinary":"nonce-o","control":"nonce-c","source":"nonce-s","view":"nonce-v"},"ordinary_operation_capacity":8,"input_byte_quota":1048576,"view_byte_quota":1048576}|}

(* 单调微秒（与 Pet 的 /proc/uptime 同域）。 *)
let now_us () =
  let ic = open_in "/proc/uptime" in
  Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () ->
      match input_line ic with
      | line ->
          let s = String.sub line 0 (String.index line ' ') in
          Int64.of_float (float_of_string s *. 1_000_000.0)
      | exception End_of_file -> fail "probe: no uptime")

(* 请求 digest：占位（64 个 0）解码出 typed 请求 → native_operation_digest
   （排 binding.request_digest）→ 回填真摘要重建 JSON 并复核自洽。 *)
let placeholder = String.make 64 '0'

let replace_first_sub hay needle replacement =
  let n = String.length needle and h = String.length hay in
  let rec go i =
    if i + n > h then None
    else if String.sub hay i n = needle then Some i
    else go (i + 1)
  in
  match go 0 with
  | None -> None
  | Some i ->
      Some
        (String.sub hay 0 i ^ replacement
        ^ String.sub hay (i + n) (h - i - n))

let request_with_digest json =
  let first = json in
  let request =
    match T.decode_native_request S.message_limits first with
    | Ok r -> r
    | Error _ -> fail "probe: placeholder request undecodable"
  in
  let digest =
    match T.native_operation_digest S.message_limits request with
    | Ok d -> d
    | Error _ -> fail "probe: digest failed"
  in
  let second =
    match replace_first_sub json placeholder digest with
    | Some s -> s
    | None -> fail "probe: placeholder not found"
  in
  (match T.decode_native_request S.message_limits second with
   | Ok request' ->
       (match T.native_operation_digest S.message_limits request' with
        | Ok d' when String.equal d' digest -> ()
        | _ -> fail "probe: digest not stable")
   | Error _ -> fail "probe: final request undecodable");
  second

(* locate 请求模板：digest 占位由调用方传入（64 个 0）。budget id 独立于
   operation_seq（被拒场景会复用 seq，预算仍须逐个新建，不能撞 id）。 *)
let locate_request_json rpc_seq op_seq budget_id relative_file target_json
    digest_arg =
  Format.sprintf
    {|{"method":"locate_context","header":%s,"args":{"binding":{"operation_id":"op-locate-%Ld","operation_seq":%Ld,"request_digest":"%s","context":"ctx-1","scope":"scope-1","source":"src-1","environment":"env-1","budget":"%s"},"file":"file-1","relative_file":"%s","target":%s,"logical_target":"logical-%Ld","lineage":{"status":"not_applicable"},"expected_context":{"status":"not_applicable"}}}|}
    (header_json rpc_seq) op_seq op_seq digest_arg budget_id relative_file
    target_json op_seq

let budget_request_json ?(source="src-1") ?(method_="locate_context") ?(output=0) rpc_seq op_seq budget_id digest =
  let deadline = Int64.add (now_us ()) 60_000_000L in
  Format.sprintf
    {|{"method":"register_budget","header":%s,"args":{"budget":{"budget":"%s","operation":"op-locate-%Ld","operation_seq":%Ld,"scope":"scope-1","source":"%s","environment":"env-1","grant":"grant-1","grant_revision":1,"clock_boot":"boot-1","execution_deadline_us":%Ld,"recovery_deadline_us":%Ld,"output_deadline_us":%Ld,"output_bytes":%d,"purpose":{"kind":"task"},"checkpoint_limits":{"status":"not_applicable"},"initial_request":{"method":"%s","phase":{"status":"not_applicable"},"digest":"%s"}},"applied_grant":"grant-1"}}|}
    (header_json rpc_seq) budget_id op_seq op_seq source
    deadline (Int64.add deadline 60_000_000L) (Int64.add deadline 60_000_000L) output method_ digest

(* base64（RFC4648 标准字母表，精确 padding）。 *)
let b64 text =
  let n = String.length text in
  let out = Buffer.create (4 * (n + 2) / 3) in
  let enc = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/" in
  for i = 0 to pred (n / 3) do
    let j = 3 * i in
    let v =
      Char.code text.[j] lsl 16 lor Char.code text.[j + 1] lsl 8
      lor Char.code text.[j + 2] in
    Buffer.add_char out enc.[v lsr 18 land 63];
    Buffer.add_char out enc.[v lsr 12 land 63];
    Buffer.add_char out enc.[v lsr 6 land 63];
    Buffer.add_char out enc.[v land 63]
  done;
  (match n mod 3 with
   | 1 ->
       let v = Char.code text.[n - 1] lsl 16 in
       Buffer.add_char out enc.[v lsr 18 land 63];
       Buffer.add_char out enc.[v lsr 12 land 63];
       Buffer.add_string out "=="
   | 2 ->
       let v = Char.code text.[n - 2] lsl 16 lor Char.code text.[n - 1] lsl 8 in
       Buffer.add_char out enc.[v lsr 18 land 63];
       Buffer.add_char out enc.[v lsr 12 land 63];
       Buffer.add_char out enc.[v lsr 6 land 63];
       Buffer.add_string out "="
   | _ -> ());
  Buffer.contents out

let contains_sub hay needle =
  let n = String.length needle and h = String.length hay in
  let rec go i =
    if i + n > h then false
    else if String.sub hay i n = needle then true
    else go (i + 1)
  in
  go 0

(* 两次 BeginLine 在不同脚本上执行，同线上各有一个 stop=20 的真实节点。
   NN03 必须保留旧源的节点而不是较新 ACK、同端点的续接节点。 *)
let check_sync ~upload ~send ~next_rpc =
  let open Yojson.Safe.Util in
  let message method_ rpc args = Format.sprintf {|{"method":"%s","header":%s,"args":{%s}}|}
      method_ (header_json rpc) args in
  let expect kind raw =
    let response = send raw in
    (match T.decode_native_reply S.message_limits response with
     | Ok _ -> () | Error _ -> fail "invalid native reply: %s" response);
    let reply = Yojson.Safe.from_string response in
    if kind = "invalid_input" then begin
      if member "kind" reply <> `String "protocol_error" ||
         (reply |> member "error" |> member "code") <> `String kind then
        fail "expected stale node rejection: %s" response;
      reply
    end else
    let result = member "result" reply in
    if result = `Null || member "kind" result <> `String kind then fail "expected %s: %s" kind response;
    result in
  let start seq source method_ fields kind =
    let budget = Format.sprintf "b-%Ld" seq in
    let binding = Format.sprintf {|{"operation_id":"op-locate-%Ld","operation_seq":%Ld,"request_digest":"%s","context":"ctx","scope":"scope-1","source":"%s","environment":"env-1","budget":"%s"}|}
        seq seq placeholder source budget in
    let budget_rpc = next_rpc () in
    let raw = request_with_digest (message method_ (next_rpc ()) (Format.sprintf {|"binding":%s,%s|} binding fields)) in
    let binding = Yojson.Safe.from_string raw |> member "args" |> member "binding" in
    let digest = binding |> member "request_digest" |> to_string in
    ignore (expect "budget_registered" (budget_request_json ~source ~method_ ~output:8192 budget_rpc seq budget digest));
    Yojson.Safe.to_string binding, expect kind raw in
  let begin_line seq source rev = fst (start seq source "begin_line" (Format.sprintf
      {|"line":"line","expected_revision":%d,"edit":{"kind":"append"},"script_source":"%s"|} rev source) "status") in
  let call binding method_ fields kind = expect kind (message method_ (next_rpc ())
      (Format.sprintf {|"binding":%s,%s|} binding fields)) in
  let pull binding n = call binding "pull_step" (Format.sprintf {|"expected_step_seq":%d|} n) in
  let step binding n rev =
    let receipt = pull binding n "receipt" |> member "receipt" in
    let key = member "key" receipt in
    let ack = call binding "ack_step" (Format.sprintf {|"proof":{"receipt":%s,"durable_record":"record-%d"}|}
        (Yojson.Safe.to_string key) rev) "ack" |> member "ack" in
    if member "line_revision" ack <> `Int rev then fail "ACK revision";
    receipt |> member "payload" |> member "fact" in
  upload "cont" "          Check foo.";
  upload "edited" "Definition foo := 1.\nDefinition bar := 3.\n";
  let a = begin_line 1L "src-1" 0 in
  let kept = step a 1 1 in
  let suffix = step a 2 2 in
  ignore (pull a 3 "terminal");
  let b = begin_line 2L "cont" 2 in
  let latest = step b 1 3 in
  ignore (pull b 2 "terminal");
  if member "command_end" kept <> `Int 20 || member "command_end" latest <> `Int 20
     || member "node" kept = member "node" latest then fail "distinct ACK nodes at same offset";
  let _, result = start 3L "edited" "sync_source"
      {|"context":"ctx","expected_context":{"id":"ctx","revision":3},"old_source":"src-1","new_source":"edited","publication":"pub"|} "aux_terminal" in
  let value = result |> member "terminal" |> member "value" in
  let boundary = value |> member "boundary" |> member "value" in
  if member "kind" value <> `String "source_synced"
     || (value |> member "last_valid" |> member "value") <> member "node" latest
     || member "entry_node" boundary <> member "node" kept
     || member "entry_offset" boundary <> `Int 20 then fail "wrong retained boundary: %s" (Yojson.Safe.to_string value);
  let inspect seq fact kind = ignore (start seq "edited" "inspect" (Format.sprintf
      {|"node":%s,"selector":{"kind":"toc"},"output_budget":"b-%Ld"|}
      (Yojson.Safe.to_string (member "node" fact)) seq) kind) in
  inspect 4L kept "aux_terminal";
  inspect 5L latest "invalid_input";
  inspect 6L suffix "invalid_input";
  print_endline "C4 native ACK/NN03 boundary and post-sync inspect passed"

let () =
  let sync = match Array.to_list Sys.argv with
    | [_; _; _] -> false
    | [_; _; _; "--sync"] -> true
    | _ -> fail "usage: cold_probe <pet_native.exe> <workspace_dir> [--sync]" in
  let exe = Sys.argv.(1) and ws = Sys.argv.(2) in
  (* 四通道是全双工流（子进程在同一 fd 上读写）：用 socketpair。 *)
  let pairs =
    Array.init 5 (fun _ ->
        Unix.socketpair Unix.PF_UNIX Unix.SOCK_STREAM 0) in
  let pid = Unix.fork () in
  if pid = 0 then begin
    for i = 0 to 4 do
      let (child_end, _) = pairs.(i) in
      Unix.dup2 child_end (fd_of_int (3 + i))
    done;
    Unix.chdir ws;
    let devnull = Unix.openfile "/dev/null" [ Unix.O_WRONLY ] 0 in
    Unix.dup2 devnull Unix.stdout;
    (* stderr 保留：诊断 init 失败。 *)
    Unix.execv exe [| exe |]
  end;
  let fds = Array.map (fun (_, parent_end) -> (parent_end, parent_end)) pairs in
  let ordinary_r, ordinary_w = fds.(1) in
  let source_r, source_w = fds.(3) in
  let boot_w = snd fds.(0) in
  write_frame boot_w boot_json;
  let handshake (r, w) channel nonce =
    write_frame w (hello_json 0L channel nonce);
    let ack = read_frame r in
    if String.length ack = 0 then fail "probe: empty hello ack"
  in
  handshake fds.(1) "ordinary" "nonce-o";
  handshake fds.(2) "control" "nonce-c";
  handshake fds.(3) "source" "nonce-s";
  handshake fds.(4) "view" "nonce-v";
  (* 源码上传（source 通道 rpc_seq 从 1 起，严格递增）。 *)
  let script = "Definition foo := 1.\nDefinition bar := 2.\n" in
  let source_seq = ref 0 in
  let source_send method' extra =
    incr source_seq;
    write_frame source_w
      (Format.sprintf {|{"method":"%s","header":%s,"args":%s}|} method'
         (header_json (Int64.of_int !source_seq)) extra);
    let _ = read_frame source_r in
    ()
  in
  let upload source text =
    source_send "source_begin" (Format.sprintf {|{"source":"%s","size":%d,"digest":"%s"}|} source (String.length text) (S.sha256 text));
    source_send "source_chunk" (Format.sprintf {|{"source":"%s","offset":0,"bytes":"%s"}|} source (b64 text));
    source_send "source_finish" (Format.sprintf {|{"source":"%s"}|} source) in
  upload "src-1" script;
  (* 定位场景：rpc_seq 与 operation_seq 独立计数；op seq 必须是 highest_seen+1。
     只有成功准入（needs_prefix/located）才推进 highest_seen；被拒场景不推进，
     下一个新操作仍用 highest_seen+1，否则只会命中 sequence_gap、测不到预期的
     拒绝分支（反斜杠路径 / 同 file Id 异路径）。 *)
  let rpc_seq = ref 0L and highest = ref 0L and budget_seq = ref 0 in
  let next_op () = Int64.succ !highest in
  let next_rpc () = rpc_seq := Int64.succ !rpc_seq; !rpc_seq in
  let next_budget () =
    incr budget_seq;
    Format.asprintf "budget-%d" !budget_seq
  in
  let failures = ref 0 in
  let scenario name relative_file target_json expected =
    let op = next_op () in
    let budget_id = next_budget () in
    let budget_rpc = next_rpc () in
    let locate_rpc = next_rpc () in
    let raw =
      locate_request_json locate_rpc op budget_id relative_file target_json
        placeholder in
    let raw = request_with_digest raw in
    let digest =
      match T.native_operation_digest S.message_limits
              (match T.decode_native_request S.message_limits raw with
               | Ok r -> r
               | Error _ -> fail "probe: scenario request undecodable") with
      | Ok d -> d
      | Error _ -> fail "probe: scenario digest failed"
    in
    write_frame ordinary_w (budget_request_json budget_rpc op budget_id digest);
    let budget_reply = read_frame ordinary_r in
    Printf.printf "    budget_reply: %.160s\n" budget_reply;
    write_frame ordinary_w raw;
    let reply = read_frame ordinary_r in
    Printf.printf "    raw_sent: %.160s\n" raw;
    (* native_reply 类型抽象：解码 Ok 保证结构合法；裁决按规范化 JSON 文本
       （kind 串只可能来自枚举封闭值，无对手可控歧义）。 *)
    (* 解码 Ok 保证结构合法（closed enum），错误与否按顶层 kind 文本判；
       拒绝场景还须 code=invalid_input，防止只命中 sequence_gap 等前置拒绝。 *)
    let decoded_ok =
      match T.decode_native_reply S.message_limits reply with
      | Ok _ -> true
      | Error _ -> false
    in
    let is_error =
      contains_sub (String.lowercase_ascii reply) "\"kind\":\"protocol_error\""
    in
    let lowered = String.lowercase_ascii reply in
    let kind =
      if is_error then "protocol_error"
      else if contains_sub lowered "needs_prefix" then "needs_prefix"
      else if contains_sub lowered "located" then "located"
      else if contains_sub lowered "protocol_error" then "protocol_error"
      else "other"
    in
    let expected = String.lowercase_ascii expected in
    let ok =
      decoded_ok
      && ((is_error && expected = "protocol_error"
           && contains_sub lowered "\"code\":\"invalid_input\"")
          || (not is_error && String.equal kind expected))
    in
    let verdict = kind in
    (* 与服务端 highest_seen 同步：只有非拒绝结果才推进（拒绝不改水位）。 *)
    if not is_error then highest := op;
    Printf.printf "[%s] %s (got %s)\n" (if ok then "PASS" else "FAIL") name verdict;
    Printf.printf "    reply: %s\n"
      (String.sub reply 0 (min 300 (String.length reply)));
    if not ok then incr failures
  in
  if sync then
    check_sync ~upload ~next_rpc ~send:(fun raw -> write_frame ordinary_w raw; read_frame ordinary_r)
  else begin
    scenario "cold-theorem-needs-prefix" "probe/cold.v"
      {|{"kind":"theorem","name":"baz"}|} "needs_prefix";
    scenario "cold-root-located" "probe/cold.v"
      {|{"kind":"root"}|} "located";
    (* 反斜杠路径：codec 接受、Pet 的 safe_relative_file 必须拒。 *)
    scenario "cold-backslash-path-rejected" {|probe\\evil.v|}
      {|{"kind":"end"}|} "protocol_error";
    (* 同 file Id 异路径：文件绑定必须拒。 *)
    scenario "cold-file-rebind-rejected" "probe/other.v"
      {|{"kind":"end"}|} "protocol_error"
  end;
  (try Unix.kill pid Sys.sigkill with _ -> ());
  (try ignore (Unix.waitpid [] pid) with _ -> ());
  if !failures > 0 then begin
    Printf.printf "cold probe: %d scenario(s) FAILED\n" !failures;
    exit 1
  end;
  if not sync then print_endline "cold probe: all scenarios passed"

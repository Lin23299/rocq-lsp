(* 私有内核环节：只接受已在同配方探针中解码的类型化 prefix。
   不解析字节，不登记旧 locator，也不向 Registry 发布线。 *)
module E = Pet_checkpoint_export
module Shell = Petanque_shell.Shell

type error = Source_mismatch | Invalid_prefix | Root_limit | Root_access of int
           | Bootstrap_access | Invalid_suffix

type resumed = {
  stop : int;
  doc : Fleche.Doc.t;
  proof : (string * int) option;
}

let ( let* ) = Result.bind
let check ok error = if ok then Ok () else Error error

let access ~token st =
  let result = Coq.State.in_state ~token ~st ~f:(fun () ->
      ignore (Global.env ());
      ignore (Coq.State.parsing ~st);
      ignore (Coq.State.program ~st);
      match Coq.State.lemmas ~st with
      | None -> None
      | Some proof ->
          let goals = Coq.Goals.reify ~compact:false ~ppx:(fun _ _ _ -> ()) proof in
          Some (Coq.State.Proof.name proof, List.length goals.goals)) () in
  match result.r with
  | Coq.Protect.R.Completed (Ok proof) -> Ok proof
  | Coq.Protect.R.Completed (Error _) | Coq.Protect.R.Interrupted -> Error ()

let prepare ~token ~bootstrap ~uri ~source ~raw ~root_cap (prefix : E.prefix) =
  let size = String.length raw and count = Array.length prefix.steps in
  let* () = check (count < root_cap) Root_limit in
  let* () = check (count > 0 && prefix.root <> "") Invalid_prefix in
  let* () = check (prefix.source = source && prefix.source_bytes = size
                   && prefix.source_digest = Ccv_protocol.Strict_json.sha256 raw)
      Source_mismatch in
  let utf8_boundary i = i = size || Char.code raw.[i] land 0xc0 <> 0x80 in
  let seen = Hashtbl.create count in
  Hashtbl.add seen prefix.root ();
  let rec validate i parent cursor =
    if i = count then Ok (Int64.to_int cursor)
    else
      let step = prefix.steps.(i) in
      let* () = check (step.parent = parent && step.node <> ""
          && not (Hashtbl.mem seen step.node) && step.start = cursor
          && step.start < step.stop && step.stop <= Int64.of_int size
          && utf8_boundary (Int64.to_int step.stop)) Invalid_prefix in
      Hashtbl.add seen step.node ();
      validate (i + 1) step.node step.stop in
  let* stop = validate 0 prefix.root 0L in
  let probe index st =
    let observed = access ~token st in
    (* in_state 并不自动恢复 current。失败也尝试回到 bootstrap；失败的
       私有实例不再使用，不能把这一步当成扩展加载的回滚。 *)
    match access ~token bootstrap, observed with
    | Error (), _ -> Error Bootstrap_access
    | Ok _, Error () -> Error (Root_access index)
    | Ok _, Ok proof -> Ok proof in
  let* _ = probe 0 prefix.root_state in
  let rec probe_steps i =
    let* proof = probe (i + 1) prefix.steps.(i).state in
    if i + 1 = count then Ok proof else probe_steps (i + 1) in
  let* proof = probe_steps 0 in
  let root = prefix.steps.(count - 1).state in
  let suffix = String.sub raw stop (size - stop) in
  let doc = Shell.make_doc_at ~uri ~raw:suffix ~root in
  let* () = check (doc.contents.raw = suffix && doc.contents.text = suffix
                   && doc.nodes = [] && doc.root == root) Invalid_suffix in
  Ok { stop; doc; proof }

(* checkpoint 材料与租约状态机（spec §3 / item 3 交付 A）。
    职责：集中保存 checkpoint 二进制材料的三类可变状态——
    - 上传 spool（source 通道）：transfer id（=artifact id）→ {staging bytes；
      next_offset；expected digest/bytes；begin 时的完整 transfer 身份}，
      begin/chunk/finish 的状态迁移在此完成：chunk 按 offset 顺序累加、
      finish 总量 + SHA-256（S.sha256）核对后按 artifact_id 封存进材料表；
    - 下载 spool（view 通道）：transfer id → 原身份、预算、封存字节和游标。
      Arena 核配对/额度/期限，dispatch 核通道身份并产生 wire 回复；
     - import arena：cache id → {材料集 artifact_id→(请求 Ref, bytes)；phase =
       Preparing|Prepared|Activated；group；import_binding；restored}。
       register_import_material 只按请求 Ref 收料并核 kind/digest/bytes；
       decode_import_metadata 解码 manifest / requirements（历史引用按三元组解析）
       并过 Pet_checkpoint_graph.validate_*；bundle 帧解码与 NC07 全根访问由
       dispatch 在本模块锁外调用 format / restore 完成；publish_import 只在 NC07
       全部通过后置 Prepared、保存新映射并开 mapping 下载租约；
       take_for_activation 供 activate 核对后置 Activated。
     不承诺的事：不解释 wire、不做预算/配对矩阵/期限裁决；不伪造材料——
     digest 不符即弃并释放输入配额；上传材料封存后本批无独立 release 通道，
     输入配额保持占用（真实材料仍在内存，与 source 封存同口径），只在所属
     scope Closed 时经 discard_operation 按属主操作回收并释放配额；下载材料
     的 release 是真实清理（释放字节、置 released，后续 pull 报 Retired）；
     空 map 或 Preparing 条目不能证明恢复，只有 NC07 全根可访问后的 Prepared
     条目才携带新映射。ordinary 导入路由在 Marshal 解码之前以既有可信来源核
     控制许可（预算 purpose 配对）、包身份（请求 Ref）、长度/摘要与实际兼容性。
     锁序约定：本模块锁 → Registry 锁（输入配额记账），禁止反序。 *)

module T = Ccv_protocol.Types
module S = Ccv_protocol.Strict_json
module Registry = Pet_registry
module Graph = Pet_checkpoint_graph

let get = function Ok value -> value | Error _ -> invalid_arg "pet_checkpoint_arena"
let uint value = get (T.U.make value)
let id_value value = get (T.Id.make value)

(* —— 上传 spool：transfer id（=artifact id）→ 暂存 —— *)
type upload_state = {
  mutable staging : bytes;
  mutable next_offset : int64;
  expected_digest : string;             (* 64 位小写 hex SHA-256 *)
  expected_bytes : int64;
  transfer : T.checkpoint_transfer;     (* begin 时的完整身份（resume 幂等核对） *)
}

(* —— 下载 spool：transfer id（=artifact id）→ 封存字节 —— *)
type download_state = {
  transfer : T.checkpoint_transfer;     (* 完整身份；boot 在通道入口钉住 *)
  budget : T.native_budget;
  mutable sealed : string;              (* release 后置空（真实清理） *)
  mutable offset : int64;               (* 已确认偏移 *)
  mutable seq : int64;                  (* 最后确认块 seq；0 = 从未确认 *)
  mutable pending : (int64 * int64 * string) option;  (* (credit, end_offset, SHA-256) *)
  mutable last_digest : string option;
  mutable release : (T.blob_release_reason * T.Id.t) option;
}

(* —— import arena —— *)
type import_phase = Preparing | Prepared | Activated

type import_entry = {
  mutable materials : (string, T.artifact_ref * string) Hashtbl.t;  (* cache 的材料集（artifact_id → 请求 Ref + 封存字节） *)
  mutable phase : import_phase;
  mutable group : T.Id.t option;        (* 导入记账组（ci_group），activate 取回 *)
  mutable import_binding : T.op_binding option;   (* 触发导入的操作 *)
  mutable restored : Pet_checkpoint_restore.restored option;   (* NC07 全根可访问后的新映射（Prepared 起） *)
  mutable mapping : T.artifact_ref option;   (* 已发布的 mapping ArtifactRef（activate 核对） *)
}

(* 上传封存材料：字节 + 完整 artifact_ref（begin 幂等核对身份用）+ 上传它的操作
   id（scope Closed 时按操作回收材料与输入配额）。 *)
type sealed_material = {
  bytes : string;
  artifact : T.artifact_ref;
  operation : T.Id.t;
  operation_seq : int64;                (* 上传它的 binding 的 operation_seq（与 id 一起标识属主） *)
}

let lock = Mutex.create ()

let uploads : (string, upload_state) Hashtbl.t = Hashtbl.create 7
let materials : (string, sealed_material) Hashtbl.t = Hashtbl.create 7
let downloads : (string, download_state) Hashtbl.t = Hashtbl.create 7
let download_reserved = ref 0L
let imports : (string, import_entry) Hashtbl.t = Hashtbl.create 7

let with_lock f =
  Mutex.lock lock;
  Fun.protect ~finally:(fun () -> Mutex.unlock lock) f

let init () =
  with_lock (fun () ->
      Hashtbl.reset uploads;
      Hashtbl.reset materials;
      Hashtbl.reset downloads;
      download_reserved := 0L;
      Hashtbl.reset imports)

(* 该操作名下未 release 的下载 spool 数（item 5 EndScope 借用枚举用；本模块锁内）。 *)
let unreleased_downloads ~operation =
  let count = ref 0 in
  Hashtbl.iter
    (fun _ (d : download_state) ->
       if d.release = None && d.transfer.ct_operation = operation then incr count)
    downloads;
  !count

(* artifact 身份比对（kind/digest/bytes；id 由表键钉住，不再比较）。 *)
let artifact_same (a : T.artifact_ref) (b : T.artifact_ref) =
  a.artifact_kind = b.artifact_kind
  && T.Digest.get a.artifact_digest = T.Digest.get b.artifact_digest
  && T.U.get a.artifact_bytes = T.U.get b.artifact_bytes

(* 输入配额记账走 Registry（锁序：本模块锁 → Registry 锁）。 *)
let reserve_input size =
  Registry.with_tables (fun () -> Registry.reserve_input size)

let release_input size =
  Registry.with_tables (fun () -> ignore (Registry.release_input size))

(* —— 上传迁移（判断与回复口径归 dispatch）—— *)

(* begin：已完整同身份封存 ⇒ `Registered（幂等）；同身份在途 ⇒ `Begun 当前
   next_offset（续传）；异身份占用 ⇒ `Rejected；新开须通过 cap 并占输入配额。 *)
let begin_upload (transfer : T.checkpoint_transfer) ~cap :
    [`Begun of int64 | `Registered of T.artifact_ref | `Rejected] =
  with_lock (fun () ->
      let key = T.Id.get transfer.ct_transfer
      and artifact = transfer.ct_artifact in
      let expected_bytes = T.U.get artifact.artifact_bytes in
      match Hashtbl.find_opt materials key with
      | Some sealed when artifact_same artifact sealed.artifact ->
          (* 已完整同身份封存：幂等回 Registered。 *)
          `Registered sealed.artifact
      | Some _ -> `Rejected
      | None -> (
          match Hashtbl.find_opt uploads key with
          | Some up when up.transfer = transfer -> `Begun up.next_offset
          | Some _ -> `Rejected
          | None ->
              if expected_bytes <= 0L
                 || Int64.compare expected_bytes cap > 0
                 || Int64.compare expected_bytes
                      (Int64.of_int Sys.max_string_length) > 0
              then `Rejected
              else if not (reserve_input expected_bytes) then `Rejected
              else begin
                Hashtbl.replace uploads key
                  { staging = Bytes.create (Int64.to_int expected_bytes);
                    next_offset = 0L;
                    expected_digest = T.Digest.get artifact.artifact_digest;
                    expected_bytes; transfer };
                `Begun 0L
              end))

(* chunk：operation 与 begin 一致、offset=next_offset、块 1..8192 且不越界
   ⇒ blit 并推进；返回 (offset, end_offset, 块 SHA-256)。 *)
let chunk_upload transfer_id operation offset chunk :
    [`Acked of int64 * int64 * string | `Rejected] =
  with_lock (fun () ->
      let length = String.length chunk in
      match Hashtbl.find_opt uploads (T.Id.get transfer_id) with
      | None -> `Rejected
      | Some up ->
          if T.Id.get up.transfer.ct_operation <> T.Id.get operation
             || offset <> up.next_offset
             || length < 1 || length > 8192
             || Int64.compare
                  (Int64.add offset (Int64.of_int length))
                  up.expected_bytes > 0
          then `Rejected
          else begin
            Bytes.blit_string chunk 0 up.staging (Int64.to_int offset) length;
            up.next_offset <- Int64.add offset (Int64.of_int length);
            `Acked (offset, up.next_offset, S.sha256 chunk)
          end)

(* finish：总量齐 + 全文 SHA-256 = expected ⇒ 按 artifact_id 封存进材料表；
   digest 不符 ⇒ 弃暂存并释放输入配额（不伪造、可重试）。 *)
let finish_upload transfer_id operation :
    [`Registered of T.artifact_ref | `Rejected] =
  with_lock (fun () ->
      match Hashtbl.find_opt uploads (T.Id.get transfer_id) with
      | None -> `Rejected
      | Some up ->
          if T.Id.get up.transfer.ct_operation <> T.Id.get operation
             || up.next_offset <> up.expected_bytes
          then `Rejected
          else begin
            (* 锁内核对：通过后 staging 不再有到可写缓冲的引用。 *)
            let raw = Bytes.unsafe_to_string up.staging in
            if S.sha256 raw <> up.expected_digest then begin
              Hashtbl.remove uploads (T.Id.get transfer_id);
              release_input up.expected_bytes;
              `Rejected
            end
            else begin
              Hashtbl.replace materials (T.Id.get transfer_id)
                { bytes = raw; artifact = up.transfer.ct_artifact;
                  operation = up.transfer.ct_operation;
                  operation_seq = T.U.get up.transfer.ct_operation_seq };
              Hashtbl.remove uploads (T.Id.get transfer_id);
              `Registered up.transfer.ct_artifact
            end
          end)

(* 导出 / 观测侧按请求 Ref 取材料原字节：上传封存表按 artifact_id 查，kind /
   digest / bytes 与请求 Ref 完全一致才给出；这是 ordinary 导出 / 观测路由的材料
   来源，与 import cache 的材料集无关。 *)
let material_bytes (ref : T.artifact_ref) : [`Ok of string | `Missing | `Inexact] =
  with_lock (fun () ->
      match Hashtbl.find_opt materials (T.Id.get ref.artifact_id) with
      | None -> `Missing
      | Some sealed ->
          if sealed.artifact.artifact_kind <> ref.artifact_kind
             || not (artifact_same sealed.artifact ref)
             || S.sha256 sealed.bytes <> T.Digest.get ref.artifact_digest then `Inexact
          else `Ok sealed.bytes)

(* 按属主操作真实回收全部材料（item 5 EndScope Closed 用；本模块锁内，输入配额
   经 Registry 锁——锁序 本模块锁 → Registry 锁，调用方不得持 Registry 锁）：
   该操作的在途上传暂存、封存材料、下载 spool 记录、import arena 条目一并删除，
   下载只删已释放墓碑；活动借用必须由 EndScope 在此前排空。
   并释放上传时占用的输入配额（封存后配额一直保持占用，这里是唯一释放路径；
   审核 12：reclaim=Known 发布时材料仍在内存）。返回删除的材料条数。 *)
let discard_operation ~operation =
  let op_key = T.Id.get operation in
  let dropped = ref 0 in
  let upload_keys =
    Hashtbl.fold
      (fun key (up : upload_state) acc ->
         if T.Id.get up.transfer.ct_operation = op_key then key :: acc else acc)
      uploads []
  in
  List.iter
    (fun key ->
       (match Hashtbl.find_opt uploads key with
        | Some up -> release_input up.expected_bytes
        | None -> ());
       Hashtbl.remove uploads key)
    upload_keys;
  let material_keys =
    Hashtbl.fold
      (fun key (sealed : sealed_material) acc ->
         if T.Id.get sealed.operation = op_key then key :: acc else acc)
      materials []
  in
  List.iter
    (fun key ->
       (match Hashtbl.find_opt materials key with
        | Some sealed ->
            release_input (T.U.get sealed.artifact.artifact_bytes);
            incr dropped
        | None -> ());
       Hashtbl.remove materials key)
    material_keys;
  let download_keys =
    Hashtbl.fold
      (fun key (d : download_state) acc ->
         if T.Id.get d.transfer.ct_operation = op_key && d.release <> None then key :: acc else acc)
      downloads []
  in
  List.iter (Hashtbl.remove downloads) download_keys;
  let import_keys =
    Hashtbl.fold
      (fun key (entry : import_entry) acc ->
         match entry.import_binding with
         | Some binding when T.Id.get (T.op_binding_operation binding) = op_key -> key :: acc
         | _ -> acc)
      imports []
  in
  List.iter (Hashtbl.remove imports) import_keys;
  !dropped

(* 登记前被拒的请求（dispatch 的 `Rejected_pre）只回收「它自己」上传的材料：属主
   (operation, operation_seq) 与被拒 binding 一致。请求 binding 的 (id, seq) 在 Rust
   侧由 W02 按请求分配、上传与消费它的请求同用一个 (id, seq)，所以同 (id, seq) 的
   上传（含请求未点名的）都属于这一请求；同 id 异 seq 的在途操作（已登记在 Registry、
   有自己的上传与 arena 条目）不受影响。下载 spool 与 import arena 条目只由登记后的
   run_* 产生、不属于被拒请求，这里不碰。调用方持本模块锁、不持 Registry 锁（配额经
   Registry 锁）。返回删除的材料条数。 *)
let discard_rejected ~operation ~seq =
  let owned op s = T.Id.get op = T.Id.get operation && s = seq in
  let dropped = ref 0 in
  let upload_keys =
    Hashtbl.fold
      (fun key (up : upload_state) acc ->
         if owned up.transfer.ct_operation (T.U.get up.transfer.ct_operation_seq) then key :: acc else acc)
      uploads []
  in
  List.iter
    (fun key ->
       (match Hashtbl.find_opt uploads key with
        | Some up -> release_input up.expected_bytes
        | None -> ());
       Hashtbl.remove uploads key)
    upload_keys;
  let material_keys =
    Hashtbl.fold
      (fun key (sealed : sealed_material) acc ->
         if owned sealed.operation sealed.operation_seq then key :: acc else acc)
      materials []
  in
  List.iter
    (fun key ->
       (match Hashtbl.find_opt materials key with
        | Some sealed ->
            release_input (T.U.get sealed.artifact.artifact_bytes);
            incr dropped
        | None -> ());
       Hashtbl.remove materials key)
    material_keys;
  !dropped

(* —— 下载迁移（原始预算与 lease 同寿命）—— *)

(* 在获取账本锁前核完整字节，避免大包哈希阻塞控制通道。 *)
let matches_download_bytes ((tr : T.checkpoint_transfer), bytes) =
  let r = tr.ct_artifact in
  Int64.of_int (String.length bytes) = T.U.get r.artifact_bytes
  && T.Digest.get r.artifact_digest = S.sha256 bytes
(* Arena 锁内，调用者已在锁外用 matches_download_bytes 核过全文摘要。整批先核，
   无部分登记：每个 transfer 的 kind 与原预算的输出矩阵配对、Ref 长度与实际
   字节一致、全部同属一个 operation；同一 operation 的租约只开一次；released
   墓碑保留到 scope 清理，防止重开。所有保留量计入 checkpoint 下载额度。 *)
let register_leases_locked ~boot ~budget leases =
  let first = fst (List.hd leases) in
  let operation = first.T.ct_operation in
  let cap = T.U.get (T.boot_view_quota boot) in
  let rec validate room = function
    | [] -> `Ready room
    | ((tr : T.checkpoint_transfer), bytes) :: rest ->
        let r = tr.ct_artifact in
        let n = Int64.of_int (String.length bytes) in
        let size_ok = match T.checkpoint_output_budget budget tr with
          | Some (metadata, bundle) ->
              n <= T.U.get (if r.artifact_kind = T.CkBundle then bundle else metadata)
          | None -> false in
        if not size_ok || n <= 0L || n <> T.U.get r.artifact_bytes then `Rejected
        else if n > room then `Capacity
        else validate (Int64.sub room n) rest in
  if T.U.get first.ct_operation_seq <= 0L || not (T.budget_for_checkpoint_entry boot budget)
     || List.exists (fun ((tr : T.checkpoint_transfer), _) -> T.Id.get tr.ct_operation <> T.Id.get operation) leases
  then `Rejected
  else if Registry.deadline_expired budget `Execution || Registry.deadline_expired budget `Output then `Rejected
  else if List.exists (fun ((tr : T.checkpoint_transfer), _) ->
      Hashtbl.mem downloads (T.Id.get tr.ct_transfer)) leases
      || Hashtbl.fold (fun _ d found -> found || d.transfer.ct_operation = operation) downloads false
  then `Conflict
  else
    let available = min (Int64.sub cap !download_reserved) (T.U.get (T.budget_output_bytes budget)) in
    match validate available leases with
    | (`Rejected | `Capacity) as failure -> failure
    | `Ready left ->
        if Registry.deadline_expired budget `Execution || Registry.deadline_expired budget `Output then `Rejected
        else begin
          List.iter (fun (transfer, sealed) ->
              Hashtbl.add downloads (T.Id.get transfer.T.ct_transfer)
                { transfer; budget; sealed; offset = 0L; seq = 0L;
                  pending = None; last_digest = None; release = None }) leases;
          download_reserved := Int64.add !download_reserved (Int64.sub available left);
          `Opened
        end

(* 导出成对租约（NC03 → NC04）：manifest + bundle 同属原 encode 操作。 *)
let open_export_locked ~boot ~budget ~manifest ~bundle =
  let pair = [manifest; bundle] in
  let first, _ = manifest and second, _ = bundle in
  let operation = first.T.ct_operation in
  if first.ct_artifact.artifact_kind <> T.CkManifest
     || second.ct_artifact.artifact_kind <> T.CkBundle
     || first.ct_transfer = second.ct_transfer || second.ct_operation <> operation
  then `Rejected
  else register_leases_locked ~boot ~budget pair

(* 单流输出租约：导入 mapping（NC06，绑定原 import 操作）或 collect 的
   requirements（NC02，绑定原 collect 操作）；kind 由调用方按方法矩阵指定。 *)
let open_single_locked ~boot ~budget ~kind ~lease =
  let (tr : T.checkpoint_transfer), _ = lease in
  if tr.ct_artifact.artifact_kind <> kind then `Rejected
  else register_leases_locked ~boot ~budget [lease]

(* pull：credit 1..8192、seq=last_ack+1（或重放 pending）、offset=已确认偏移；
   二进制材料不做 UTF-8 截断；end=到达总量。块 ≤8192。 *)
let pull_download (transfer : T.checkpoint_transfer) ~seq ~offset ~credit :
    [`Chunk of int64 * int64 * string * bool
    | `Retired of int64
    | `Rejected | `Absent] =
  with_lock (fun () ->
      match Hashtbl.find_opt downloads (T.Id.get transfer.ct_transfer) with
      | None -> `Absent
      | Some d ->
          let total = Int64.of_int (String.length d.sealed) in
          if transfer <> d.transfer || seq <= 0L || credit < 1L || credit > 8192L then `Rejected
          else if d.release <> None then `Retired d.offset
          else if Registry.deadline_expired d.budget `Output then `Rejected
          else if seq <= d.seq then `Retired d.offset
          else if seq <> Int64.succ d.seq then `Rejected
          else if offset <> d.offset then `Rejected
          else if offset >= total then `Retired d.offset
          else
            let chunk end_offset =
              String.sub d.sealed (Int64.to_int offset) (Int64.to_int (Int64.sub end_offset offset)) in
            match d.pending with
            | Some (pending_credit, pending_end, _) ->
                if pending_credit = credit then
                  `Chunk (offset, pending_end, chunk pending_end, pending_end = total)
                else `Rejected
            | None ->
                let want = Int64.min credit (Int64.sub total offset) in
                let end_offset = Int64.add offset want in
                let text = chunk end_offset in
                d.pending <- Some (credit, end_offset, S.sha256 text);
                `Chunk (offset, end_offset, text, end_offset = total))

(* ack：核对 pending 块的 seq/end_offset/块 SHA-256 ⇒ 推进游标；同 seq 同 end_offset
    的重发 ⇒ 幂等回 `Acked 不推进；更小 seq ⇒ `Retired。 *)
let ack_download transfer_id ~operation ~seq ~end_offset ~digest :
    [`Acked of int64 * int64 | `Retired of int64 | `Rejected | `Absent] =
  with_lock (fun () ->
      match Hashtbl.find_opt downloads (T.Id.get transfer_id) with
      | None -> `Absent
      | Some d ->
          if d.transfer.ct_operation <> operation || seq <= 0L then `Rejected
          else if d.release <> None then `Retired d.offset
          else if Registry.deadline_expired d.budget `Output then `Rejected
          else
            match d.pending with
            | Some (_, pending_end, pending_digest) when seq = Int64.succ d.seq ->
                if end_offset = pending_end && pending_digest = digest then begin
                  d.pending <- None;
                  d.offset <- pending_end;
                  d.seq <- seq;
                  d.last_digest <- Some digest;
                  `Acked (seq, pending_end)
                end
                else `Rejected
            | _ when seq = d.seq && end_offset = d.offset && d.last_digest = Some digest ->
                `Acked (seq, d.offset)
            | _ when seq < d.seq -> `Retired d.offset
            | _ -> `Rejected)

(* release：真实清理（释放封存字节、置 released；表项保留以对后续 pull/ack
   报 Retired）。重复 release 幂等回 `Released。 *)
let release_download transfer_id ~operation ~reason ~record :
    [`Released | `Rejected | `Absent] =
  with_lock (fun () ->
      match Hashtbl.find_opt downloads (T.Id.get transfer_id) with
      | None -> `Absent
      | Some d ->
          if d.transfer.ct_operation <> operation || Registry.deadline_expired d.budget `Recovery then `Rejected
          else match d.release with
          | Some known -> if known = (reason, record) then `Released else `Rejected
          | None ->
              (* sealed 是 Driver 已核 PS27 的引用。块 ACK 只是必要的接收进度，
                 永不替代该引用；配对对象若已 sealed，须引用同一记录。 *)
              let decision_ok = Hashtbl.fold (fun _ sibling ok ->
                  ok && (sibling.transfer.ct_operation <> operation ||
                    (match reason, sibling.release with
                     | T.SealedUp, None -> sibling.offset = T.U.get sibling.transfer.ct_artifact.artifact_bytes
                     | T.SealedUp, Some (T.SealedUp, known) -> known = record
                     | T.Discarded, None | T.Discarded, Some (T.Discarded, _) -> true
                     | _ -> false))) downloads true in
              if not decision_ok then `Rejected
              else begin
                download_reserved := Int64.sub !download_reserved (Int64.of_int (String.length d.sealed));
                d.sealed <- "";
                d.pending <- None;
                d.release <- Some (reason, record);
                `Released
              end)

(* —— import arena（NC06 材料 / NC08 取用）——
   材料只按请求 Ref 登记（kind / digest / bytes 来自可信 driver 请求，不从包内
   自述）；元数据解码与 Graph 校验在此（纯字节，不触碰 Rocq）；bundle 的帧解码
   与 NC07 全根访问归 dispatch 调用的 Pet_checkpoint_format / restore，不在本
   模块锁内执行；NC07 全部通过后才 publish_import。 *)

let import_entry_of cache_key =
  match Hashtbl.find_opt imports cache_key with
  | Some entry -> entry
  | None ->
      let entry =
        { materials = Hashtbl.create 8; phase = Preparing; group = None;
          import_binding = None; restored = None; mapping = None }
      in
      Hashtbl.add imports cache_key entry;
      entry

(* 按请求 Ref 把上传封存表里的材料登记进 cache 材料集：只接受 kind / digest /
   bytes 与请求 Ref 完全一致的上传；仅 Preparing 收料。 *)
let admit_material_locked entry (ref : T.artifact_ref) =
  if Hashtbl.mem entry.materials (T.Id.get ref.artifact_id) then `Ok
  else match Hashtbl.find_opt materials (T.Id.get ref.artifact_id) with
    | None -> `Missing
    | Some sealed ->
        if sealed.artifact.artifact_kind <> ref.artifact_kind
           || not (artifact_same sealed.artifact ref) then `Conflict
        else if entry.phase <> Preparing then `Conflict
        else begin
          Hashtbl.replace entry.materials (T.Id.get ref.artifact_id) (ref, sealed.bytes);
          `Ok
        end

(* 请求 Ref → 原字节；再核实际字节长度与全文摘要与 Ref 一致。 *)
let import_bytes_locked entry (ref : T.artifact_ref) =
  match admit_material_locked entry ref with
  | `Missing -> `Missing
  | `Conflict -> `Inexact
  | `Ok ->
      let _, bytes = Hashtbl.find entry.materials (T.Id.get ref.artifact_id) in
      if Int64.of_int (String.length bytes) <> T.U.get ref.artifact_bytes
         || S.sha256 bytes <> T.Digest.get ref.artifact_digest then `Inexact
      else `Ok bytes

let import_bytes ~cache (ref : T.artifact_ref) : [`Ok of string | `Missing | `Inexact] =
  with_lock (fun () ->
      (* 首个材料到达时才建 Preparing 条目；其它阶段不收料。 *)
      match Hashtbl.find_opt imports (T.Id.get cache) with
      | Some entry when entry.phase <> Preparing -> `Inexact
      | _ -> import_bytes_locked (import_entry_of (T.Id.get cache)) ref)

(* 把可信请求材料（如 plan 引用的 requirements）按 Ref 登记进 cache，供之后按
   三元组解析历史引用。 *)
let admit_material ~cache (ref : T.artifact_ref) : [`Ok | `Missing | `Conflict] =
  with_lock (fun () ->
      let entry = import_entry_of (T.Id.get cache) in
      admit_material_locked entry ref)

(* 已封存内容里嵌入的历史引用（manifest.ccm_requirements、plan.scp_selection /
   scp_requirements）不按 id 解析：在本 cache 已登记的材料里按 (kind, digest,
   bytes) 三元组解析到当前请求传入的唯一材料；零个或多个都拒。 *)
let resolve_import_material_locked entry ~kind ~digest ~bytes =
  Hashtbl.fold
    (fun _ ((material, _) as found : T.artifact_ref * string) acc ->
       if material.artifact_kind = kind && T.Digest.get material.artifact_digest = digest
          && T.U.get material.artifact_bytes = bytes then found :: acc else acc)
    entry.materials []
  |> function
    | [ one ] -> `Resolved one
    | [] -> `Unresolved
    | _ -> `Ambiguous

let ( let* ) = Result.bind

type decoded_import = {
  di_manifest : T.checkpoint_coverage_manifest;
  di_requirements : T.checkpoint_requirements;
  di_requirements_ref : T.artifact_ref;   (* 解析到的当前请求 Ref（不是包内历史 id） *)
  di_requirements_bytes : string;
}

(* 元数据解码 + Graph 校验（不解码 bundle）。manifest_bytes 是请求 Ref 的原字节；
   requirements 由 manifest 的历史引用按三元组解析。 *)
let decode_import_metadata_locked entry ~manifest_cap (manifest_ref : T.artifact_ref) manifest_bytes =
  let decode_with decode label bytes =
    match decode S.message_limits bytes with
    | Error _ -> Error (`Decode label)
    | Ok value -> Ok value in
  let check_graph = function Ok () -> Ok () | Error message -> Error (`Validate message) in
  match
    let* () =
      if manifest_ref.artifact_kind <> T.CkManifest then Error (`Decode "manifest kind")
      else Ok () in
    let* manifest = decode_with T.decode_checkpoint_coverage_manifest "manifest 反序列化失败" manifest_bytes in
    let historical = manifest.ccm_requirements in
    let* requirements_ref, requirements_bytes =
      match resolve_import_material_locked entry ~kind:T.CkRequirements
              ~digest:(T.Digest.get historical.artifact_digest)
              ~bytes:(T.U.get historical.artifact_bytes) with
      | `Resolved (ref, bytes) -> Ok (ref, bytes)
      | `Unresolved -> Error (`Decode "requirements 材料未在本 cache 登记")
      | `Ambiguous -> Error (`Decode "requirements 历史引用歧义") in
    let* requirements = decode_with T.decode_checkpoint_requirements "requirements 反序列化失败" requirements_bytes in
    let* () = check_graph (Graph.validate_requirements requirements) in
    let* () = check_graph (Graph.validate_manifest ~max_bytes:manifest_cap manifest) in
    Ok { di_manifest = manifest; di_requirements = requirements; di_requirements_ref = requirements_ref;
         di_requirements_bytes = requirements_bytes }
  with
  | Ok decoded -> `Decoded decoded
  | Error failure -> failure

type metadata_failure = [ `Missing of string | `Decode of string | `Validate of string ]

let decode_import_metadata ~cache ~manifest_cap (manifest_ref : T.artifact_ref) =
  with_lock (fun () ->
      match Hashtbl.find_opt imports (T.Id.get cache) with
      | None -> `Missing "cache 没有任何已登记材料"
      | Some entry ->
          (match import_bytes_locked entry manifest_ref with
           | `Ok manifest_bytes -> decode_import_metadata_locked entry ~manifest_cap manifest_ref manifest_bytes
           | `Missing -> `Missing "manifest 材料未在本 cache 登记"
           | `Inexact -> `Decode "manifest 实际字节与请求 Ref 不一致"))

(* 实例内是否已有任何导入 arena（Preparing / Prepared / Activated）。 *)
let import_arena_count () = with_lock (fun () -> Hashtbl.length imports)

(* 导入失败的本地清理（NC09 的一部分）：只删本次 cache 的 Preparing 条目；已
   Prepared / Activated 的条目不由此删。已上传材料仍在上传封存表，随属主操作在
   EndScope Closed 时回收（既有口径）。 *)
let fail_import ~cache =
  with_lock (fun () ->
      match Hashtbl.find_opt imports (T.Id.get cache) with
      | Some entry when entry.phase = Preparing -> Hashtbl.remove imports (T.Id.get cache)
      | _ -> ())

(* NC07 全部通过后的发布：phase=Prepared，保存新映射，开 mapping 下载租约。
   Arena 锁内完成；终态由 dispatch 随后在 Registry 锁内写入。 *)
let publish_import ~boot ~budget ~cache ~binding ~group ~restored =
  with_lock (fun () ->
      let entry = import_entry_of (T.Id.get cache) in
      if entry.phase <> Preparing then Error `Conflict
      else
        match T.checkpoint_budget_binding budget with
        | None -> Error `Rejected
        | Some (control, attempt, _, _, _) ->
            let map_bytes =
              match T.encode_checkpoint_import_map S.message_limits restored.Pet_checkpoint_restore.map with
              | Ok bytes -> bytes
              | Error _ -> "" in
            if map_bytes = "" then Error `Rejected
            else
              let mapping_ref : T.artifact_ref =
                { artifact_id = id_value (Format.asprintf "map-%s-%s" (T.Id.get cache)
                                     (T.Id.get (T.op_binding_operation binding)));
                  artifact_digest = get (T.Digest.make (S.sha256 map_bytes));
                  artifact_bytes = uint (Int64.of_int (String.length map_bytes));
                  artifact_kind = T.CkMap } in
              let transfer : T.checkpoint_transfer =
                { ct_transfer = mapping_ref.artifact_id;
                  ct_operation = T.op_binding_operation binding;
                  ct_operation_seq = T.op_seq binding; ct_control = control; ct_attempt = attempt;
                  ct_artifact = mapping_ref } in
              match open_single_locked ~boot ~budget ~kind:T.CkMap ~lease:(transfer, map_bytes) with
              | `Opened ->
                  entry.phase <- Prepared;
                  entry.group <- Some group;
                  entry.import_binding <- Some binding;
                  entry.restored <- Some restored;
                  entry.mapping <- Some mapping_ref;
                  (* 恢复线 id 自此预留：激活前线表里没有它、真释放后线表里也没有它，
                     两种情况 BeginLine 都不得把它当新线。 *)
                  Registry.with_tables (fun () ->
                      Registry.reserve_restored_line restored.Pet_checkpoint_restore.line);
                  Ok (transfer, map_bytes)
              | (`Conflict | `Rejected | `Capacity) as failure -> Error failure)

(* take_for_activation：仅 Prepared 的 cache 可被激活（核对归 dispatch；
   通过后 dispatch 调 mark_activated 置 Activated）。 *)
let take_for_activation cache : import_entry option =
  with_lock (fun () ->
      match Hashtbl.find_opt imports (T.Id.get cache) with
      | Some ({ phase = Prepared; _ } as entry) -> Some entry
      | _ -> None)

let mark_activated cache =
  with_lock (fun () ->
      match Hashtbl.find_opt imports (T.Id.get cache) with
      | Some entry -> entry.phase <- Activated
      | None -> ())

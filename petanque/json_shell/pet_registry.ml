(* 共享运行态注册表（spec §1，item 1 接线基础）。
   职责：集中保存 Pet 进程内的可变运行态——source 材料、budget 登记、
   操作表（含主线 doc 持有）、操作序号水位（highest_seen）与退役水位
   （retired_through）、输入配额记账，以及单调微秒时钟。
   不承诺的事：本模块不做任何协议裁决（拒绝/未知口径由各公共入口负责），
   也不解释 wire 语义；find/register 类函数须在 with_tables 临界区内调用，
   沿用基线锁纪律。 *)

module T = Ccv_protocol.Types

type source_data = Staging of bytes | Sealed of string

(* 基线原样：data 封存后由 Staging 迁移到 Sealed。 *)
type source = {
  mutable data : source_data;
  expected_digest : string;
  mutable next_offset : int64;
}

type op_state = Ready | Executing | WaitAck | TerminalState | Retiring

type operation = {
  binding : T.op_binding;
  mutable state : op_state;
  mutable pending : T.receipt option;       (* WAIT_ACK 未确认步 *)
  mutable terminal : T.terminal_record option;
  mutable aux : T.aux_terminal option;       (* 六方法 aux 终态；重读返回原事实 *)
  mutable last_ack : T.ack_status option;
  mutable acked_through : int64;
  mutable line : T.Id.t;
  mutable line_revision : int64;
  mutable cursor : int64;
  mutable parent : T.Id.t;
  mutable source : T.Id.t;
  mutable doc : Fleche.Doc.t option;         (* 主线/上下文持有 *)
  expected_revision : T.U.t;                 (* 基线保留：BeginLine 期望线版本 *)
  (* 中断/取消账本（spec §1.2；interrupt_snapshot 与代际递增在块 E 接线） *)
  mutable cancel_seq_seen : int64;           (* 已见最大取消序号 *)
  mutable cancel_generation : int64;         (* token 代际：初次 1，恢复成功后 +1 *)
  mutable stop_requested : bool;
  mutable token : Coq.Limits.Token.t option; (* 当前/最近一次执行的 token（原子） *)
  mutable interrupt_snapshot : Fleche.Doc.t option; (* 中断父快照，SettleInterrupt 用 *)
  (* Closed/Selected 的直答回执：terminal_record 在协议里抽象、取不回 receipt，
     而 Rust 直答只认 NativeResult::Receipt（status 仍报 Terminal→Known(record)）。
     两处同一次构造（make_ended_closed / make_selected_*），重入原样重放。 *)
  mutable terminal_receipt : T.receipt option;
  (* 本操作执行栈的起点状态：新线（前沿为 root）⇒ None（doc 从 workspace init
     起算）；同线续接 / fork 探索线 ⇒ 线前沿节点的真实 state（BeginLine 时从线表
     取定；pull 建 doc 时以此为 root，新脚本 cursor 从 0 开始）。 *)
  mutable root_state : Coq.State.t option;
}

(* 线注册表（spec §1.1）：BeginLine 建主线，fork 建探索线，select 迁移 frontier。 *)
type line_kind = Mainline | Exploration

type line_state = {
  mutable revision : int64;
  mutable frontier : T.Id.t;
  (* 前沿节点的真实 state（每个成功步进后同步；fork 时子线继承父线）。None ⇒
     前沿是 root（从未成功步进）。续接 / fork 的新操作以此为执行栈起点，使
     「parent = 前沿节点」的回执与实际执行起点一致。 *)
  mutable frontier_state : Coq.State.t option;
  mutable group : (T.Id.t * int64) option;
  kind : line_kind;
}

let sources : (string, source) Hashtbl.t = Hashtbl.create 17
let budgets : (string, T.native_budget) Hashtbl.t = Hashtbl.create 17
let lines : (string, line_state) Hashtbl.t = Hashtbl.create 17

let tables = Mutex.create ()

(* 沿用基线：所有共享表访问都包在 with_tables 内。 *)
let with_tables f = Mutex.lock tables; Fun.protect ~finally:(fun () -> Mutex.unlock tables) f

let highest_seen = ref 0L
let retired_through = ref 0L

let operations : (T.op_binding * operation) list ref = ref []

(* 输入配额：boot 时设置上限，source 上传占用/释放。 *)
let input_quota = ref 0L
let input_reserved = ref 0L

(* NN01 文件绑定（rmcp-24 §7）：file Id → 首次绑定的 relative_file；
   同 ID 异路径不重新定位（须在 with_tables 内调用）。 *)
let file_bindings : (string, string) Hashtbl.t = Hashtbl.create 7

(* 冷定位建立的是 context 第一版，line 则从零开始。前缀 ACK 只推进线。 *)
let cold_contexts : (string, unit) Hashtbl.t = Hashtbl.create 7
let theorem_prefixes : (string, string * T.Id.t * T.Id.t) Hashtbl.t = Hashtbl.create 7
let consumed_spans : (string, T.Id.t * int64 * int64) Hashtbl.t = Hashtbl.create 7
(* 只索引原操作及字节位置，不在索引中额外保活 doc/state。 *)
let step_nodes : (string, T.op_binding * int64 * int64) Hashtbl.t = Hashtbl.create 17
let root_nodes : (string, T.Id.t) Hashtbl.t = Hashtbl.create 7
(* 已执行步的实际节点账本：line -> (start, stop, node, source)（新→旧）。
   跨 operation 只追加；source 用来区分源代际，避免前缀跨代错取节点。
   调用方须在 with_tables 临界区内读写（pet_native 记、source_sync 快照读）。 *)
let node_records : (string, (int64 * int64 * T.Id.t * T.Id.t) list) Hashtbl.t =
  Hashtbl.create 17
let remember_node ~line ~start ~stop ~node ~source =
  let key = T.Id.get line in
  let previous = (match Hashtbl.find_opt node_records key with Some xs -> xs | None -> []) in
  Hashtbl.replace node_records key ((start, stop, node, source) :: previous)
let line_nodes key =
  (match Hashtbl.find_opt node_records key with Some xs -> xs | None -> [])
(* 源同步回卷后丢弃该线在该源上越过保留前缀的旧节点记录，避免下一次
   前缀选择从已废弃的分支取“更晚”的实际节点。 *)
let drop_nodes_after ~line ~source ~limit =
  let key = T.Id.get line in
  let kept =
    List.filter
      (fun (_, stop, node, src) ->
         (* 退役线上只有旧源已证前缀保留借用资格。续接脚本的局部
            offset 即使相同也不是该源的前缀；同时撤销 Query/Inspect 索引。 *)
         let retain = T.Id.get src = T.Id.get source && Int64.compare stop limit <= 0 in
         if not retain then Hashtbl.remove step_nodes (T.Id.get node);
         retain)
      ((match Hashtbl.find_opt node_records key with Some xs -> xs | None -> []))
  in
  Hashtbl.replace node_records key kept
(* 恢复线 id 预留表：import 发布（Prepared）即预留；线被真释放后条目保留为墓碑。
   BeginLine 对预留 / 墓碑 id 不得走「新线」分支——否则同 id 会静默从 init 建一条
   新线，而调用方以为在恢复前沿上续证。 *)
let reserved_lines : (string, unit) Hashtbl.t = Hashtbl.create 7
(* 实例毒化：NC07 回不到 bootstrap 等使当前 Rocq 状态不可信的失败后置位；此后拒新
   工作，只允许对既有操作查态 / 结束 / 落定。隔离与核停由 M2 决定，这里只保证不
   在不可信状态上继续执行。 *)
let poisoned = ref false
let seed_cold_context context = Hashtbl.replace cold_contexts (T.Id.get context) ()
let initial_context_revision context ~line_revision =
  if Hashtbl.mem cold_contexts (T.Id.get context) then 1L else line_revision

let bind_file file_id relative_file =
  let key = T.Id.get file_id in
  match Hashtbl.find_opt file_bindings key with
  | Some bound ->
      if String.equal bound relative_file then `Ok else `Conflict
  | None ->
      Hashtbl.add file_bindings key relative_file;
      `Ok

let init () =
  Hashtbl.reset sources;
  Hashtbl.reset budgets;
  Hashtbl.reset lines;
  Hashtbl.reset file_bindings;
  Hashtbl.reset cold_contexts;
  Hashtbl.reset theorem_prefixes;
  Hashtbl.reset consumed_spans;
  Hashtbl.reset step_nodes; Hashtbl.reset root_nodes;
  Hashtbl.reset node_records;
  Hashtbl.reset reserved_lines; poisoned := false;
  operations := [];
  highest_seen := 0L;
  retired_through := 0L;
  input_reserved := 0L

(* 以下三个操作表函数须在 with_tables 临界区内调用。 *)
let find_operation binding =
  List.find_opt (fun (known, _) -> T.op_binding_equal known binding) !operations
  |> Option.map snd

let register_operation binding operation =
  operations := (binding, operation) :: !operations

let iter_operations f = List.iter (fun (_, operation) -> f operation) !operations

(* 真实删除（item 5：scope Closed 时删除该 scope 名下的操作/线；调用方负责先排空
   借用并保共享 context 的他人引用）。须在 with_tables 内调用。 *)
let remove_operation binding =
  Hashtbl.filter_map_inplace (fun _ ((b,_,_) as data) -> if T.op_binding_equal b binding then None else Some data) step_nodes;
  operations :=
    List.filter (fun (known, _) -> not (T.op_binding_equal known binding)) !operations

let remove_line line_id =
  Hashtbl.filter_map_inplace (fun _ line -> if line = line_id then None else Some line) root_nodes;
  Hashtbl.remove lines (T.Id.get line_id)

(* 控制通道按操作 id 查找（ReadControl/RequestCancel 只带 id）。 *)
let find_operation_by_id operation_id =
  List.find_opt
    (fun (known, _) ->
      T.Id.get (T.op_binding_operation known) = T.Id.get operation_id)
    !operations
  |> Option.map snd

let reserve_restored_line line_id = Hashtbl.replace reserved_lines (T.Id.get line_id) ()
let restored_line_reserved line_id = Hashtbl.mem reserved_lines (T.Id.get line_id)
let poison () = poisoned := true
let is_poisoned () = !poisoned

(* 线表（须在 with_tables 内调用）。 *)
let register_line line_id ~revision ~frontier ~frontier_state ~group ~kind =
  (match kind,frontier_state with Mainline,None -> Hashtbl.replace root_nodes (T.Id.get frontier) line_id | _ -> ());
  Hashtbl.replace lines (T.Id.get line_id)
    { revision; frontier; frontier_state; group; kind }

let find_line line_id = Hashtbl.find_opt lines (T.Id.get line_id)

let iter_lines f =
  Hashtbl.iter (fun key state -> f key state) lines

(* 单实例单 context 近似的唯一查找（须在 with_tables 内）：候选 = 有操作持有 doc 的
   Mainline 线。恢复线在续接操作建立 doc 之前没有 doc 持有者，不是候选；候选数 ≠ 1
   ⇒ None（歧义不任选）。返回该线上**最早登记且持有 doc** 的操作（迭代新→旧，取最后
   命中；只看 doc <> None 的操作）。线上登记更早但不持 doc 的操作（如引用恢复线的
   激活操作：doc=None、cursor=0）不能当上下文操作——否则 locate 会为它按原脚本另建
   一份未执行的 doc 并报 cursor 0，sync 会把恢复线当成「主线未执行」。 *)
let mainline_doc_holder () =
  let candidates = ref [] in
  iter_lines (fun key state ->
      if state.kind = Mainline then begin
        let holder = ref false in
        iter_operations (fun op -> if T.Id.get op.line = key && op.doc <> None then holder := true);
        if !holder then candidates := (key, state) :: !candidates
      end);
  match !candidates with
  | [(key, state)] ->
      let earliest = ref None in
      iter_operations (fun op ->
          if T.Id.get op.line = key && op.doc <> None then earliest := Some op);
      (match !earliest with Some op -> Some (key, state, op) | None -> None)
  | _ -> None


(* budget 存完整 T.native_budget：同内容（budget_equal）幂等，异内容冲突。 *)
let add_budget (budget : T.native_budget) =
  match Hashtbl.find_opt budgets (T.Id.get (T.budget_id budget)) with
  | Some known when T.budget_equal known budget -> `Ok
  | Some _ -> `Conflict
  | None ->
      Hashtbl.add budgets (T.Id.get (T.budget_id budget)) budget;
      `Ok

let find_budget budget_id = Hashtbl.find_opt budgets (T.Id.get budget_id)

(* budget 迭代（须在 with_tables 内调用）：checkpoint transfer 按配对矩阵
   反查所属预算用（transfer 不带 budget id，只能按 operation/control/attempt/
   seq 逐预算配对）。 *)
let iter_budgets f = Hashtbl.iter (fun _ budget -> f budget) budgets

(* 任一已登记预算的环境 id（任务预算共享 boot 环境；供环境刷新模块解析初始身份）。
   须在 with_tables 内调用。 *)
let any_budget_environment () =
  let found = ref None in
  Hashtbl.iter
    (fun _ (budget : T.native_budget) ->
      if !found = None then
        found := Some (snd (T.budget_source_environment budget)))
    budgets;
  !found

(* 以下 source 表函数须在 with_tables 临界区内调用。 *)
let find_source key = Hashtbl.find_opt sources key
let add_source key source = Hashtbl.add sources key source
let remove_source key = Hashtbl.remove sources key

let source_bytes source_id =
  match Hashtbl.find_opt sources (T.Id.get source_id) with
  | Some { data = Sealed raw; _ } -> Some raw
  | _ -> None

(* 单调时钟：选择读 /proc/uptime——本 switch 的 OCaml 4.14.2 unix 库没有
   Unix.clock_gettime/CLOCK_MONOTONIC（已实测），而 /proc/uptime 同样以 boot
   起算秒（保留两位小数），与 Rust 端 CLOCK_MONOTONIC 同域，µs = 秒*1_000_000。
   仅当读取失败（非 Linux / proc 不可用）才退回「墙钟+单调下界」：该回退域
   与单调域不一致，只可做进程内相对期限判断，不得与 Rust 端 deadline 比对。 *)
let wall_floor = ref 0L

let fallback_us () =
  let wall = Int64.of_float (Unix.gettimeofday () *. 1_000_000.0) in
  if Int64.compare wall !wall_floor > 0 then begin
    wall_floor := wall;
    wall
  end else !wall_floor

let now_us () =
  let uptime () =
    let ic = open_in "/proc/uptime" in
    Fun.protect
      ~finally:(fun () -> close_in_noerr ic)
      (fun () ->
        match input_line ic with
        | line ->
            let seconds =
              match String.index_opt line ' ' with
              | Some space -> String.sub line 0 space
              | None -> line
            in
            Option.map
              (fun s -> Int64.of_float (s *. 1_000_000.0))
              (float_of_string_opt seconds)
        | exception End_of_file -> None)
  in
  match (try uptime () with Sys_error _ | End_of_file -> None) with
  | Some us -> us
  | None -> fallback_us ()

(* 预算期限：deadline 为绝对微秒，过期即真（>=）。 *)
let deadline_expired (budget : T.native_budget) = function
  | `Execution -> now_us () >= T.U.get (T.budget_execution_deadline budget)
  | `Recovery -> now_us () >= T.U.get (T.budget_recovery_deadline budget)
  | `Output -> now_us () >= T.U.get (T.budget_output_deadline budget)

let set_input_quota quota = input_quota := quota

(* 输入配额记账：占用成功返回 true；越界（或非法）不变更并返回 false。 *)
let reserve_input size =
  if size < 0L
     || Int64.compare size (Int64.sub !input_quota !input_reserved) > 0
  then false
  else begin
    input_reserved := Int64.add !input_reserved size;
    true
  end

let release_input size =
  (* 下界保护：多次释放不回退到负数。 *)
  if Int64.compare !input_reserved size < 0 then input_reserved := 0L
  else input_reserved := Int64.sub !input_reserved size;
  true

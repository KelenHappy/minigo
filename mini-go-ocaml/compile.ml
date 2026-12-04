(** Code generation for Mini Go programs *)

open Format
open Ast
open Tast
open X86_64

let debug = ref false

let iter f = List.fold_left (fun code x -> code ++ f x) nop
let iter2 f = List.fold_left2 (fun code x y -> code ++ f x y) nop

let new_label =
  let r = ref 0 in fun () -> incr r; "L_" ^ string_of_int !r

let fn_label name = "_mg_" ^ name

type cg_ctx = {
  alloc_str : string -> label;
  l_fmt_int : label;
  l_fmt_str : label;
  l_fmt_ptr : label;
  l_str_true : label;
  l_str_false : label;
  l_str_nil : label;
  l_str_space : label;
  l_str_empty : label;
  epilogue : label;
}

(** Stack slot of a variable, relative to %rbp.
    v_ofs = -1 means "not allocated" (Typing.new_var default); locals start at -8. *)
let var_loc v =
  if v.v_ofs = -1 then
    failwith ("internal error: variable " ^ v.v_name ^ " has no stack slot");
  ind ~ofs:v.v_ofs rbp

(** Give every variable introduced by a TEvars in [body] its own 8-byte slot
    below %rbp. Returns the frame size in bytes (rounded up to 16). *)
let alloc_locals body =
  let next = ref 0 in
  let rec walk e =
    match e.expr_desc with
    | TEvars vl ->
        List.iter (fun v -> next := !next - 8; v.v_ofs <- !next) vl
    | TEskip | TEconstant _ | TEnil | TEnew _ | TEident _ -> ()
    | TEbinop (_, e1, e2) | TEfor (e1, e2) -> walk e1; walk e2
    | TEunop (_, e1) | TEdot (e1, _) | TEincdec (e1, _) -> walk e1
    | TEif (e1, e2, e3) -> walk e1; walk e2; walk e3
    | TEcall (_, el) | TEreturn el | TEblock el | TEprint el -> List.iter walk el
    | TEassign (l1, l2) -> List.iter walk l1; List.iter walk l2
  in
  walk body;
  let size = - !next in
  (size + 15) land (lnot 15)

(** Offset of parameter [i] (0-based) among [n] parameters, relative to %rbp.
    The caller pushes arguments left to right, so above the saved %rbp (0) and
    the return address (8) we find the last argument at 16, ..., the first one
    at 16 + 8 * (n - 1). *)
let param_ofs n i = 16 + 8 * (n - 1 - i)

let rec compile_expr ctx e =
  match e.expr_desc with
  | TEskip ->
      nop
  | TEnil ->
      xorq (reg rax) (reg rax)
  | TEconstant (Cbool true) ->
      movq (imm 1) (reg rax)
  | TEconstant (Cbool false) ->
      xorq (reg rax) (reg rax)
  | TEconstant (Cint n) ->
      movabsq (imm64 n) rax
  | TEconstant (Cstring s) ->
      let lbl = ctx.alloc_str s in
      movq (ilab lbl) (reg rax)
  | TEunop (Uneg, e1) ->
      compile_expr ctx e1 ++
      negq (reg rax)
  | TEunop (Unot, e1) ->
      compile_expr ctx e1 ++
      xorq (imm 1) (reg rax)
  | TEbinop (op, e1, e2) ->
      compile_binop ctx op e1 e2
  | TEblock el ->
      iter (compile_expr ctx) el
  | TEreturn [] ->
      jmp ctx.epilogue
  | TEprint el ->
      compile_print ctx el
  | TEident v ->
      movq (var_loc v) (reg rax)
  | TEvars vl ->
      (* Go zero value: 0 / false / nil / "" (structs never live on the stack after Rewrite).
         The zero string must be a valid pointer to "", not NULL, for printf and strcmp. *)
      iter (fun v ->
        match v.v_typ with
        | Tstring -> movq (ilab ctx.l_str_empty) (var_loc v)
        | _ -> movq (imm 0) (var_loc v)) vl
  | TEassign ([ { expr_desc = TEident v; _ } ], [ e1 ]) when v.v_name = "_" ->
      compile_expr ctx e1
  | TEassign ([ { expr_desc = TEident v; _ } ], [ e1 ]) ->
      compile_expr ctx e1 ++
      movq (reg rax) (var_loc v)
  | TEassign ([ _ ], [ _ ]) ->
      failwith "TODO: assignment to *e / e.f not yet implemented in compile.ml"
  | TEassign _ ->
      assert false (* Rewrite leaves only single assignments *)
  | TEincdec ({ expr_desc = TEident v; _ }, op) ->
      (match op with
       | Inc -> incq (var_loc v)
       | Dec -> decq (var_loc v))
  | TEincdec _ ->
      failwith "TODO: ++/-- on *e / e.f not yet implemented in compile.ml"
  | TEif (cond, b1, b2) ->
      let l_else = new_label () in
      let l_end = new_label () in
      compile_expr ctx cond ++
      testq (reg rax) (reg rax) ++
      jz l_else ++
      compile_expr ctx b1 ++
      jmp l_end ++
      label l_else ++
      compile_expr ctx b2 ++
      label l_end
  | TEfor (cond, body) ->
      (* test at the bottom: one conditional jump per iteration *)
      let l_body = new_label () in
      let l_cond = new_label () in
      jmp l_cond ++
      label l_body ++
      compile_expr ctx body ++
      label l_cond ++
      compile_expr ctx cond ++
      testq (reg rax) (reg rax) ++
      jnz l_body
  | TEcall (f, args) ->
      (* Arguments are evaluated left to right (Go semantics) and pushed in that
         order, so the last argument ends up closest to the return address; see
         [param_ofs] for the matching callee side. *)
      let n = List.length args in
      iter (fun a -> compile_expr ctx a ++ pushq (reg rax)) args ++
      call (fn_label f.fn_name) ++
      (if n > 0 then addq (imm (8 * n)) (reg rsp) else nop)
  | TEreturn [ e1 ] ->
      compile_expr ctx e1 ++
      jmp ctx.epilogue
  | TEreturn _ ->
      assert false (* Rewrite turns multiple returns into *r = e; return *)
  | TEunop ((Uamp | Ustar), _)
  | TEnew _
  | TEdot _ ->
      failwith "TODO: construct not yet implemented in compile.ml"

and compile_cmp_setcc = function
  | Blt -> setl (reg al)
  | Ble -> setle (reg al)
  | Bgt -> setg (reg al)
  | Bge -> setge (reg al)
  | Beq -> sete (reg al)
  | Bne -> setne (reg al)
  | _ -> assert false

and compile_binop ctx op e1 e2 =
  match op with
  | Band ->
      let l_end = new_label () in
      compile_expr ctx e1 ++
      testq (reg rax) (reg rax) ++
      jz l_end ++
      compile_expr ctx e2 ++
      label l_end
  | Bor ->
      let l_end = new_label () in
      compile_expr ctx e1 ++
      testq (reg rax) (reg rax) ++
      jnz l_end ++
      compile_expr ctx e2 ++
      label l_end
  | _ ->
      let eval_operands =
        compile_expr ctx e1 ++
        pushq (reg rax) ++
        compile_expr ctx e2 ++
        movq (reg rax) (reg rcx) ++
        popq rax
      in
      let op_code =
        match op, e1.expr_typ with
        | Badd, _ -> addq (reg rcx) (reg rax)
        | Bsub, _ -> subq (reg rcx) (reg rax)
        | Bmul, _ -> imulq (reg rcx) (reg rax)
        | Bdiv, _ -> cqto ++ idivq (reg rcx)
        | Bmod, _ -> cqto ++ idivq (reg rcx) ++ movq (reg rdx) (reg rax)
        | (Beq | Bne), Tstring ->
            movq (reg rax) (reg rdi) ++
            movq (reg rcx) (reg rsi) ++
            call "strcmp_" ++
            testl (reg eax) (reg eax) ++
            compile_cmp_setcc op ++
            movzbq (reg al) rax
        | (Beq | Bne | Blt | Ble | Bgt | Bge), _ ->
            cmpq (reg rcx) (reg rax) ++
            compile_cmp_setcc op ++
            movzbq (reg al) rax
        | (Band | Bor), _ -> assert false
      in
      eval_operands ++ op_code

and compile_print_one ctx ofs = function
  | Tint ->
      movq (ind ~ofs rsp) (reg rsi) ++
      movq (ilab ctx.l_fmt_int) (reg rdi) ++
      xorq (reg rax) (reg rax) ++
      call "printf_"
  | Tstring ->
      movq (ind ~ofs rsp) (reg rsi) ++
      movq (ilab ctx.l_fmt_str) (reg rdi) ++
      xorq (reg rax) (reg rax) ++
      call "printf_"
  | Tbool ->
      movq (ind ~ofs rsp) (reg rax) ++
      testq (reg rax) (reg rax) ++
      movq (ilab ctx.l_str_true) (reg rsi) ++
      movq (ilab ctx.l_str_false) (reg rdx) ++
      cmovz (reg rdx) (reg rsi) ++
      movq (ilab ctx.l_fmt_str) (reg rdi) ++
      xorq (reg rax) (reg rax) ++
      call "printf_"
  | Tnil ->
      movq (ilab ctx.l_str_nil) (reg rsi) ++
      movq (ilab ctx.l_fmt_str) (reg rdi) ++
      xorq (reg rax) (reg rax) ++
      call "printf_"
  | Tptr _ ->
      let l_nil = new_label () in
      let l_done = new_label () in
      movq (ind ~ofs rsp) (reg rax) ++
      testq (reg rax) (reg rax) ++
      jz l_nil ++
      movq (reg rax) (reg rsi) ++
      movq (ilab ctx.l_fmt_ptr) (reg rdi) ++
      xorq (reg rax) (reg rax) ++
      call "printf_" ++
      jmp l_done ++
      label l_nil ++
      movq (ilab ctx.l_str_nil) (reg rsi) ++
      movq (ilab ctx.l_fmt_str) (reg rdi) ++
      xorq (reg rax) (reg rax) ++
      call "printf_" ++
      label l_done
  | Tstruct _ | Tmany _ ->
      assert false

and compile_print ctx = function
  | [] -> nop
  | el ->
      let n = List.length el in
      let eval_code =
        iter (fun e -> compile_expr ctx e ++ pushq (reg rax)) el
      in
      let rec emit_prints idx prev_opt = function
        | [] -> nop
        | e :: rest ->
            let sep =
              match prev_opt with
              | Some prev when prev.expr_typ <> Tstring && e.expr_typ <> Tstring ->
                  movq (ilab ctx.l_str_space) (reg rsi) ++
                  movq (ilab ctx.l_fmt_str) (reg rdi) ++
                  xorq (reg rax) (reg rax) ++
                  call "printf_"
              | _ -> nop
            in
            let ofs = 8 * (n - 1 - idx) in
            sep ++
            compile_print_one ctx ofs e.expr_typ ++
            emit_prints (idx + 1) (Some e) rest
      in
      eval_code ++
      emit_prints 0 None el ++
      addq (imm (8 * n)) (reg rsp)

let compile_decl alloc_str = function
  | TDstruct _ -> nop
  | TDfunction (f, body) ->
      let epilogue = new_label () in
      let ctx = {
        alloc_str;
        l_fmt_int = alloc_str "%lld";
        l_fmt_str = alloc_str "%s";
        l_fmt_ptr = alloc_str "0x%lx";
        l_str_true = alloc_str "true";
        l_str_false = alloc_str "false";
        l_str_nil = alloc_str "<nil>";
        l_str_space = alloc_str " ";
        l_str_empty = alloc_str "";
        epilogue;
      } in
      let n = List.length f.fn_params in
      List.iteri (fun i v -> v.v_ofs <- param_ofs n i) f.fn_params;
      let frame_size = alloc_locals body in
      label (fn_label f.fn_name) ++
      pushq (reg rbp) ++
      movq (reg rsp) (reg rbp) ++
      (if frame_size > 0 then subq (imm frame_size) (reg rsp) else nop) ++
      compile_expr ctx body ++
      label epilogue ++
      movq (reg rbp) (reg rsp) ++
      popq rbp ++
      ret

let file ?debug:(b=false) (dl: Tast.tfile): X86_64.program =
  debug := b;
  let strings = Hashtbl.create 32 in
  let data_acc = ref nop in
  let alloc_str s =
    match Hashtbl.find_opt strings s with
    | Some lbl -> lbl
    | None ->
        let lbl = new_label () in
        Hashtbl.add strings s lbl;
        data_acc := !data_acc ++ label lbl ++ string s;
        lbl
  in
  let funs_code = iter (compile_decl alloc_str) dl in
  { text =
      globl "main" ++ label "main" ++
      call (fn_label "main") ++
      xorq (reg rax) (reg rax) ++
      ret ++
      funs_code ++
      aligned_call_wrapper ~f:"malloc" ~newf:"malloc_" ++
      aligned_call_wrapper ~f:"calloc" ~newf:"calloc_" ++
      aligned_call_wrapper ~f:"printf" ~newf:"printf_" ++
      aligned_call_wrapper ~f:"strcmp" ~newf:"strcmp_";
    data = !data_acc;
  }

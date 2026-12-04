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
  epilogue : label;
}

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
  | TEunop ((Uamp | Ustar), _)
  | TEnew _
  | TEcall _
  | TEident _
  | TEdot _
  | TEassign _
  | TEvars _
  | TEif _
  | TEreturn _
  | TEfor _
  | TEincdec _ ->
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
        epilogue;
      } in
      label (fn_label f.fn_name) ++
      pushq (reg rbp) ++
      movq (reg rsp) (reg rbp) ++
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

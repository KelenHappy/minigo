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
  l_nil_deref : label;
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

let is_struct = function Tstruct _ -> true | _ -> false

(** Does evaluating the l-value [e] call a function? *)
let rec has_call e =
  match e.expr_desc with
  | TEident _ | TEconstant _ | TEnil | TEnew _ -> false
  | TEunop (_, e1) | TEdot (e1, _) -> has_call e1
  | TEbinop (_, e1, e2) -> has_call e1 || has_call e2
  | _ -> true

let l_nil_deref = "_mg_nil_deref"
let l_div_zero = "_mg_div_zero"

(** Runtime error handler at label [lbl]: message on stderr, exit status 2
    (as Go's panic). exit() flushes what was already printed on stdout. *)
let runtime_error alloc_str lbl what =
  let msg = alloc_str ("panic: runtime error: " ^ what ^ "\n") in
  label lbl ++
  andq (imm (-16)) (reg rsp) ++
  movq (lab "stderr") (reg rdi) ++
  movq (ilab msg) (reg rsi) ++
  xorq (reg rax) (reg rax) ++
  call "fprintf" ++
  movq (imm 2) (reg rdi) ++
  call "exit"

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
  | TEassign ([ lv ], [ _ ]) when is_struct lv.expr_typ ->
      (* spec Sec. 3: programs assigning structures are not tested (and
         Rewrite already rejects them) *)
      failwith "TODO: struct assignment is not supported"
  | TEassign ([ lv ], [ e1 ]) when has_call lv ->
      (* *e = e1 / e.f = e1 where the left side calls a function: Go runs
         the calls in lexical order, so the left side comes first
         (e.g. get(o).a = val() calls get before val) *)
      compile_addr ctx lv ++
      pushq (reg rax) ++
      compile_expr ctx e1 ++
      popq rcx ++
      movq (reg rax) (ind rcx)
  | TEassign ([ lv ], [ e1 ]) ->
      (* otherwise Go (gc) evaluates the right side first, then the
         dereferences of the left side: p.x = val() with p == nil prints
         what val prints before panicking, and p.x = change(&p) writes
         through the new value of p *)
      compile_expr ctx e1 ++
      pushq (reg rax) ++
      compile_addr ctx lv ++
      popq rcx ++
      movq (reg rcx) (ind rax)
  | TEassign _ ->
      assert false (* Rewrite leaves only single assignments *)
  | TEincdec ({ expr_desc = TEident v; _ }, op) ->
      (match op with
       | Inc -> incq (var_loc v)
       | Dec -> decq (var_loc v))
  | TEincdec (lv, op) ->
      compile_addr ctx lv ++
      (match op with
       | Inc -> incq (ind rax)
       | Dec -> decq (ind rax))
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
  | TEunop (Uamp, lv) ->
      compile_addr ctx lv
  | (TEunop (Ustar, _) | TEdot _) when is_struct e.expr_typ ->
      (* a struct value is represented by its address (structs are never
         copied, passed or returned by value after Rewrite) *)
      compile_addr ctx e
  | TEunop (Ustar, _) | TEdot _ ->
      compile_addr ctx e ++
      movq (ind rax) (reg rax)
  | TEnew ty ->
      compile_new ctx ty

(** Put the address of the l-value [e] in %rax. Every dereferenced pointer is
    checked against nil, which jumps to the runtime-error handler. *)
and compile_addr ctx e =
  match e.expr_desc with
  | TEident v ->
      leaq (var_loc v) rax
  | TEunop (Ustar, e1) ->
      compile_expr ctx e1 ++
      nil_check ctx
  | TEdot (e1, f) ->
      (match e1.expr_typ with
       | Tptr _ -> compile_expr ctx e1 ++ nil_check ctx
       | Tstruct _ -> compile_addr ctx e1
       | _ -> assert false) ++
      (if f.f_ofs <> 0 then addq (imm f.f_ofs) (reg rax) else nop)
  | _ ->
      assert false (* typing only accepts the forms above as l-values *)

and nil_check ctx =
  testq (reg rax) (reg rax) ++
  jz ctx.l_nil_deref

(** new(ty): zero-initialised heap block (calloc), whose string slots
    (including those of nested structures) are then set to "". *)
and compile_new ctx ty =
  let size = match ty with Tstruct s -> max s.s_size 8 | _ -> 8 in
  movq (imm 1) (reg rdi) ++
  movq (imm size) (reg rsi) ++
  call "calloc_" ++
  iter (fun ofs -> movq (ilab ctx.l_str_empty) (ind ~ofs rax))
    (string_slots 0 ty)

and string_slots base = function
  | Tstring -> [ base ]
  | Tstruct s ->
      List.concat_map (fun f -> string_slots (base + f.f_ofs) f.f_typ) s.s_list
  | _ -> []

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
        | (Bdiv | Bmod), _ ->
            (* x / 0 panics; x / -1 is done by hand since idivq traps on
               min_int / -1, whereas Go defines it as min_int (and % as 0) *)
            let l_idiv = new_label () in
            let l_end = new_label () in
            testq (reg rcx) (reg rcx) ++
            jz l_div_zero ++
            cmpq (imm (-1)) (reg rcx) ++
            jne l_idiv ++
            (if op = Bdiv then negq (reg rax) else xorq (reg rax) (reg rax)) ++
            jmp l_end ++
            label l_idiv ++
            cqto ++
            idivq (reg rcx) ++
            (if op = Bmod then movq (reg rdx) (reg rax) else nop) ++
            label l_end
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

(** printf(fmt, %rsi) *)
and printf_rsi fmt =
  movq (ilab fmt) (reg rdi) ++
  xorq (reg rax) (reg rax) ++
  call "printf_"

and print_lit ctx str =
  movq (ilab (ctx.alloc_str str)) (reg rsi) ++
  printf_rsi ctx.l_fmt_str

(** Print a value of type [ty] the way Go's fmt.Print (%v) does. [load] is code
    that puts the value in %rax (for a structure: its address); it may be run
    several times since printf clobbers the caller-saved registers. [top] is
    false inside a structure, where Go prints pointers to structures as
    addresses instead of &{...}. *)
and print_value ctx ~top load ty =
  match ty with
  | Tint ->
      load ++ movq (reg rax) (reg rsi) ++ printf_rsi ctx.l_fmt_int
  | Tstring ->
      load ++ movq (reg rax) (reg rsi) ++ printf_rsi ctx.l_fmt_str
  | Tbool ->
      load ++
      testq (reg rax) (reg rax) ++
      movq (ilab ctx.l_str_true) (reg rsi) ++
      movq (ilab ctx.l_str_false) (reg rdx) ++
      cmovz (reg rdx) (reg rsi) ++
      printf_rsi ctx.l_fmt_str
  | Tnil ->
      print_lit ctx "<nil>"
  | Tptr pty ->
      let l_nil = new_label () in
      let l_done = new_label () in
      let non_nil =
        match pty with
        | Tstruct _ when top -> print_lit ctx "&" ++ print_value ctx ~top:false load pty
        | _ -> movq (reg rax) (reg rsi) ++ printf_rsi ctx.l_fmt_ptr
      in
      load ++
      testq (reg rax) (reg rax) ++
      jz l_nil ++
      non_nil ++
      jmp l_done ++
      label l_nil ++
      print_lit ctx "<nil>" ++
      label l_done
  | Tstruct s ->
      (* {f1 f2 ...}: fields always separated by one space *)
      let field i f =
        let load_f =
          match f.f_typ with
          | Tstruct _ -> load ++ (if f.f_ofs <> 0 then addq (imm f.f_ofs) (reg rax) else nop)
          | _ -> load ++ movq (ind ~ofs:f.f_ofs rax) (reg rax)
        in
        (if i > 0 then print_lit ctx " " else nop) ++
        print_value ctx ~top:false load_f f.f_typ
      in
      print_lit ctx "{" ++
      iter (fun x -> x) (List.mapi field s.s_list) ++
      print_lit ctx "}"
  | Tmany _ ->
      assert false

and compile_print ctx = function
  | [] -> nop
  | [ { expr_desc = TEblock [ ({ expr_desc = TEvars vl; _ } as decl); call ];
        expr_typ = Tmany _ } ] ->
      (* fmt.Print(f(...)) with f returning n >= 2 values: Rewrite turns the
         argument into { var v1,...,vn; f(..., &v1,...,&vn) }; run it, then
         print v1,...,vn *)
      compile_expr ctx decl ++
      compile_expr ctx call ++
      compile_print ctx
        (List.map (fun v -> { expr_desc = TEident v; expr_typ = v.v_typ }) vl)
  | el ->
      let n = List.length el in
      let eval_code =
        iter (fun e -> compile_expr ctx e ++ pushq (reg rax)) el
      in
      let is_str e = match e.expr_typ with Tstring -> true | _ -> false in
      let rec emit_prints idx prev_opt = function
        | [] -> nop
        | e :: rest ->
            (* Go adds a space between operands when neither is a string *)
            let sep =
              match prev_opt with
              | Some prev when not (is_str prev) && not (is_str e) ->
                  movq (ilab ctx.l_str_space) (reg rsi) ++
                  printf_rsi ctx.l_fmt_str
              | _ -> nop
            in
            let ofs = 8 * (n - 1 - idx) in
            sep ++
            print_value ctx ~top:true (movq (ind ~ofs rsp) (reg rax)) e.expr_typ ++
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
        l_nil_deref;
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

(** .string directive readable by GNU as. X86_64.string uses OCaml's %S,
    whose \ddd escapes are decimal while as reads them as octal, which
    garbles every non-ASCII byte (e.g. UTF-8 text). *)
let gas_string s =
  let b = Buffer.create (String.length s + 16) in
  String.iter (fun c ->
    match c with
    | '"' -> Buffer.add_string b "\\\""
    | '\\' -> Buffer.add_string b "\\\\"
    | '\n' -> Buffer.add_string b "\\n"
    | '\t' -> Buffer.add_string b "\\t"
    | ' ' .. '~' -> Buffer.add_char b c
    | _ -> Buffer.add_string b (Printf.sprintf "\\%03o" (Char.code c))
  ) s;
  inline (Printf.sprintf "\t.string \"%s\"\n" (Buffer.contents b))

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
        data_acc := !data_acc ++ label lbl ++ gas_string s;
        lbl
  in
  let funs_code = iter (compile_decl alloc_str) dl in
  (* must run before !data_acc is read below *)
  let handler_code =
    runtime_error alloc_str l_nil_deref
      "invalid memory address or nil pointer dereference" ++
    runtime_error alloc_str l_div_zero "integer divide by zero" in
  { text =
      globl "main" ++ label "main" ++
      call (fn_label "main") ++
      xorq (reg rax) (reg rax) ++
      ret ++
      funs_code ++
      handler_code ++
      aligned_call_wrapper ~f:"malloc" ~newf:"malloc_" ++
      aligned_call_wrapper ~f:"calloc" ~newf:"calloc_" ++
      aligned_call_wrapper ~f:"printf" ~newf:"printf_" ++
      aligned_call_wrapper ~f:"strcmp" ~newf:"strcmp_";
    data = !data_acc;
  }

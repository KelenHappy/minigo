(** Static type checking of Mini Go programs *)

open Format
open Lib
open Ast
open Tast

let debug = ref false

let dummy_loc = Lexing.dummy_pos, Lexing.dummy_pos

exception Error of Ast.location * string

(** use this function to report errors; it is a printf-like function, eg.

    errorm ~loc "bad arity %d for function %s" n f

*)
let errorm ?(loc=dummy_loc) f =
  Format.kasprintf (fun s -> raise (Error (loc, s))) ("@[" ^^ f ^^ "@]")

(** use this function to create variable, so that they all have a
    unique id if field `v_id` *)
let new_var : string -> Ast.location -> typ -> var =
  let id = ref 0 in
  fun x loc ty ->
    incr id;
    { v_name = x; v_id = !id; v_loc = loc; v_typ = ty;
      v_used = false; v_addr = false; v_ofs= -1 }

let mk_expr d ty = { expr_desc = d; expr_typ = ty }
let tvoid = Tmany []

let rec same_typ t1 t2 =
  match t1, t2 with
  | Tint, Tint | Tbool, Tbool | Tstring, Tstring -> true
  | Tstruct s1, Tstruct s2 -> s1.s_name = s2.s_name
  | Tptr a, Tptr b -> same_typ a b
  | _ -> false

let compatible_eq t1 t2 =
  match t1, t2 with
  | Tnil, Tnil -> false
  | Tnil, Tptr _ | Tptr _, Tnil -> true
  | _ -> same_typ t1 t2

type env = {
  structs      : (string, structure) Hashtbl.t;
  funcs        : (string, function_) Hashtbl.t;
  vars         : var M.t;
  block_vars   : S.t;
  block_locals : var list ref;
  ret_typ      : typ list;
  used_fmt     : Ast.location option ref;
}

let type_of_ptyp structs =
  let rec aux = function
    | PTident { id = "int"; _ } -> Tint
    | PTident { id = "bool"; _ } -> Tbool
    | PTident { id = "string"; _ } -> Tstring
    | PTident { id; loc } ->
        (try Tstruct (Hashtbl.find structs id)
         with Not_found -> errorm ~loc "undefined type %s" id)
    | PTptr pty -> Tptr (aux pty)
  in
  aux

let rec typ_size = function
  | Tint | Tbool | Tstring | Tptr _ | Tnil -> 8
  | Tstruct s -> s.s_size
  | Tmany _ -> assert false

let compatible_val expected actual =
  match expected, actual with
  | Tptr _, Tnil -> true
  | _ -> same_typ expected actual

let typ_of_ret_list = function
  | [t] -> t
  | tyl -> Tmany tyl

let rec mark_addr e =
  match e.expr_desc with
  | TEident v -> v.v_addr <- true
  | TEdot (e1, _) ->
      (match e1.expr_typ with
       | Tstruct _ -> mark_addr e1
       | _ -> ())
  | _ -> ()

(** Go's "terminating statement", checked on the parsed body so that the
    condition-less loop [for { ... }] can be told apart from [for true { ... }]:
    the parser desugars the former with a [true] whose location is that of the
    whole [for] statement, whereas an explicit condition starts after [for].
    Mini Go has no [break], so every condition-less loop is terminating.
    A block terminates iff its last statement does (empty statements are
    already dropped by the parser). *)
let rec terminating (s : Ast.pexpr) =
  match s.pexpr_desc with
  | PEreturn _ -> true
  | PEblock bl ->
      (match List.rev bl with
       | last :: _ -> terminating last
       | [] -> false)
  | PEif (_, b1, b2) -> terminating b1 && terminating b2
  | PEfor ({ pexpr_desc = PEconstant (Cbool true); pexpr_loc = (start, _) }, _) ->
      start.pos_cnum = (fst s.pexpr_loc).pos_cnum
  | _ -> false

(** Check for direct/indirect recursive value structs and compute sizes/offsets. *)
let check_and_layout_structs struct_list =
  let state = Hashtbl.create 16 in
  let rec check_acyclic (s, loc) =
    match Hashtbl.find_opt state s.s_name with
    | Some `Visited -> ()
    | Some `Visiting ->
        errorm ~loc "invalid recursive type %s" s.s_name
    | None ->
        Hashtbl.add state s.s_name `Visiting;
        let ofs = ref 0 in
        List.iter (fun f ->
          (match f.f_typ with
           | Tstruct s' -> check_acyclic (s', loc)
           | _ -> ());
          f.f_ofs <- !ofs;
          ofs := !ofs + typ_size f.f_typ
        ) s.s_list;
        s.s_size <- !ofs;
        Hashtbl.replace state s.s_name `Visited
  in
  List.iter check_acyclic struct_list

let rec type_expr_lval env pe : Tast.expr * bool =
  let loc = pe.pexpr_loc in
  match pe.pexpr_desc with
  | PEskip ->
      mk_expr TEskip tvoid, false
  | PEnil ->
      mk_expr TEnil Tnil, false
  | PEconstant (Cbool _ as c) ->
      mk_expr (TEconstant c) Tbool, false
  | PEconstant (Cstring _ as c) ->
      mk_expr (TEconstant c) Tstring, false
  | PEconstant (Cint n) ->
      if n = Int64.min_int then
        errorm ~loc "integer literal out of range";
      mk_expr (TEconstant (Cint n)) Tint, false
  | PEunop (Uneg, { pexpr_desc = PEconstant (Cint n); _ }) ->
      mk_expr (TEconstant (Cint (Int64.neg n))) Tint, false
  | PEunop (Uneg, e1) ->
      let e1' = type_value env e1 in
      if e1'.expr_typ <> Tint then
        errorm ~loc "expected int for unary '-'";
      mk_expr (TEunop (Uneg, e1')) Tint, false
  | PEunop (Unot, e1) ->
      let e1' = type_value env e1 in
      if e1'.expr_typ <> Tbool then
        errorm ~loc "expected bool for unary '!'";
      mk_expr (TEunop (Unot, e1')) Tbool, false
  | PEunop (Ustar, e1) ->
      let e1' = type_value env e1 in
      (match e1'.expr_typ with
       | Tptr ty -> mk_expr (TEunop (Ustar, e1')) ty, true
       | Tnil -> errorm ~loc "cannot dereference nil"
       | _ -> errorm ~loc "cannot dereference non-pointer type")
  | PEunop (Uamp, e1) ->
      let e1' = type_lvalue env e1 in
      mark_addr e1';
      mk_expr (TEunop (Uamp, e1')) (Tptr e1'.expr_typ), false
  | PEident { id = "_"; loc = id_loc } ->
      errorm ~loc:id_loc "cannot use _ as value"
  | PEident { id; loc = id_loc } ->
      let v =
        try M.find id env.vars
        with Not_found -> errorm ~loc:id_loc "undefined variable %s" id
      in
      v.v_used <- true;
      mk_expr (TEident v) v.v_typ, true
  | PEdot (e1, fid) ->
      if fid.id = "_" then
        errorm ~loc:fid.loc "cannot access blank field _";
      let e1', is_lval1 = type_expr_lval env e1 in
      let lookup_field s =
        try Hashtbl.find s.s_fields fid.id
        with Not_found -> errorm ~loc:fid.loc "undefined field %s in struct %s" fid.id s.s_name
      in
      (match e1'.expr_typ with
       | Tstruct s ->
           let f = lookup_field s in
           mk_expr (TEdot (e1', f)) f.f_typ, is_lval1
       | Tptr (Tstruct s) ->
           let f = lookup_field s in
           mk_expr (TEdot (e1', f)) f.f_typ, true
       | Tnil ->
           errorm ~loc "cannot access field %s of nil" fid.id
       | Tmany _ ->
           errorm ~loc:e1.pexpr_loc "expression does not produce a value"
       | _ ->
           errorm ~loc:fid.loc "cannot access field %s on non-struct type" fid.id)
  | PEbinop (op, e1, e2) ->
      let e1' = type_value env e1 in
      let e2' = type_value env e2 in
      let ty =
        match op with
        | Badd | Bsub | Bmul | Bdiv | Bmod ->
            if e1'.expr_typ <> Tint || e2'.expr_typ <> Tint then
              errorm ~loc "expected int operands for arithmetic operator";
            Tint
        | Blt | Ble | Bgt | Bge ->
            if e1'.expr_typ <> Tint || e2'.expr_typ <> Tint then
              errorm ~loc "expected int operands for comparison operator";
            Tbool
        | Beq | Bne ->
            if not (compatible_eq e1'.expr_typ e2'.expr_typ) then
              errorm ~loc "incompatible operands for equality comparison";
            Tbool
        | Band | Bor ->
            if e1'.expr_typ <> Tbool || e2'.expr_typ <> Tbool then
              errorm ~loc "expected bool operands for logical operator";
            Tbool
      in
      mk_expr (TEbinop (op, e1', e2')) ty, false
  | PEcall ({ id = "fmt.Print"; _ }, args) ->
      if !(env.used_fmt) = None then env.used_fmt := Some loc;
      let args' =
        match args with
        | [ ({ pexpr_desc = PEcall (fid, fargs); pexpr_loc = floc } as arg) ]
          when fid.id <> "fmt.Print" && (fid.id <> "new" || Hashtbl.mem env.funcs "new") ->
            let call_e, ret_typs = type_call env floc fid fargs in
            if ret_typs = [] then
              errorm ~loc:arg.pexpr_loc "expression does not produce a value";
            [call_e]
        | _ ->
            List.map (type_value env) args
      in
      mk_expr (TEprint args') tvoid, false
  | PEcall ({ id = "new"; _ }, args) when not (Hashtbl.mem env.funcs "new") ->
      (match args with
       | [ { pexpr_desc = PEident s_id; _ } ] ->
           if s_id.id = "_" then
             errorm ~loc:s_id.loc "undefined type _";
           let s =
             try Hashtbl.find env.structs s_id.id
             with Not_found -> errorm ~loc:s_id.loc "undefined type %s" s_id.id
           in
           mk_expr (TEnew (Tstruct s)) (Tptr (Tstruct s)), false
       | [ arg ] ->
           errorm ~loc:arg.pexpr_loc "new expects a structure type name"
       | _ ->
           errorm ~loc "bad arity for new")
  | PEcall (fid, args) ->
      let call_e, _ = type_call env loc fid args in
      call_e, false
  | PEblock stmts ->
      let block_env = {
        env with
        block_vars = S.empty;
        block_locals = ref [];
      } in
      let stmts' = type_block_stmts block_env stmts in
      mk_expr (TEblock stmts') tvoid, false
  | PEif (cond, b1, b2) ->
      let cond' = type_value env cond in
      if cond'.expr_typ <> Tbool then
        errorm ~loc:cond.pexpr_loc "expected bool condition in if";
      let b1' = type_stmt env b1 in
      let b2' = type_stmt env b2 in
      mk_expr (TEif (cond', b1', b2')) tvoid, false
  | PEfor (cond, b) ->
      let cond' = type_value env cond in
      if cond'.expr_typ <> Tbool then
        errorm ~loc:cond.pexpr_loc "expected bool condition in for";
      let b' = type_stmt env b in
      mk_expr (TEfor (cond', b')) tvoid, false
  | PEincdec (e1, op) ->
      let e1' = type_lvalue env e1 in
      if e1'.expr_typ <> Tint then
        errorm ~loc "expected int l-value for ++/--";
      mk_expr (TEincdec (e1', op)) tvoid, false
  | PEassign (lhs_list, rhs_list) ->
      type_assign env loc lhs_list rhs_list, false
  | PEreturn exprs ->
      let m = List.length env.ret_typ in
      let exprs' =
        match exprs with
        | [] ->
            if m <> 0 then errorm ~loc "not enough return arguments";
            []
        | [ { pexpr_desc = PEcall (fid, fargs); pexpr_loc = floc } ]
          when m >= 2 && fid.id <> "fmt.Print" && (fid.id <> "new" || Hashtbl.mem env.funcs "new") ->
            let call_e, ret_typs = type_call env floc fid fargs in
            if List.length ret_typs <> m then
              errorm ~loc "wrong number of return values";
            List.iter2 (fun expected actual ->
              if not (compatible_val expected actual) then
                errorm ~loc "incompatible return type"
            ) env.ret_typ ret_typs;
            [call_e]
        | _ ->
            let n = List.length exprs in
            if n < m then errorm ~loc "not enough return arguments";
            if n > m then errorm ~loc "too many return arguments";
            let vals = List.map (type_value env) exprs in
            List.iter2 (fun expected e' ->
              if not (compatible_val expected e'.expr_typ) then
                errorm ~loc "incompatible return type"
            ) env.ret_typ vals;
            vals
      in
      mk_expr (TEreturn exprs') tvoid, false
  | PEvars _ ->
      errorm ~loc "variable declaration outside block"

and type_value env pe =
  let e, _ = type_expr_lval env pe in
  (match e.expr_typ with
   | Tmany _ -> errorm ~loc:pe.pexpr_loc "expression does not produce a value"
   | _ -> ());
  e

and type_lvalue env pe =
  let e, is_lval = type_expr_lval env pe in
  (match e.expr_typ with
   | Tmany _ -> errorm ~loc:pe.pexpr_loc "expression does not produce a value"
   | _ -> ());
  if not is_lval then
    errorm ~loc:pe.pexpr_loc "expression is not an l-value";
  e

and type_call env loc fid args =
  if fid.id = "_" then
    errorm ~loc:fid.loc "undefined function _";
  let fn =
    try Hashtbl.find env.funcs fid.id
    with Not_found -> errorm ~loc:fid.loc "undefined function %s" fid.id
  in
  let param_typs = List.map (fun v -> v.v_typ) fn.fn_params in
  let n_params = List.length param_typs in
  let args' =
    match args with
    | [ { pexpr_desc = PEcall (gid, gargs); pexpr_loc = gloc } ]
      when n_params >= 2 && gid.id <> "fmt.Print" && (gid.id <> "new" || Hashtbl.mem env.funcs "new") ->
        let g_call, g_ret_typs = type_call env gloc gid gargs in
        if List.length g_ret_typs <> n_params then
          errorm ~loc "bad arity for function %s" fn.fn_name;
        List.iter2 (fun expected actual ->
          if not (compatible_val expected actual) then
            errorm ~loc "incompatible argument type in call to %s" fn.fn_name
        ) param_typs g_ret_typs;
        [g_call]
    | _ ->
        if List.length args <> n_params then
          errorm ~loc "bad arity for function %s" fn.fn_name;
        let vals = List.map (type_value env) args in
        List.iter2 (fun expected e' ->
          if not (compatible_val expected e'.expr_typ) then
            errorm ~loc "incompatible argument type in call to %s" fn.fn_name
        ) param_typs vals;
        vals
  in
  mk_expr (TEcall (fn, args')) (typ_of_ret_list fn.fn_typ), fn.fn_typ

and type_assign_target env lv expected_opt =
  let loc = lv.pexpr_loc in
  match lv.pexpr_desc with
  | PEident { id = "_"; loc = id_loc } ->
      let ty =
        match expected_opt with
        | Some Tnil -> errorm ~loc "use of untyped nil in assignment to _"
        | Some ty -> ty
        | None -> assert false
      in
      let blank = new_var "_" id_loc ty in
      blank.v_used <- true;
      mk_expr (TEident blank) ty
  | PEident { id; loc = id_loc } ->
      let v =
        try M.find id env.vars
        with Not_found -> errorm ~loc:id_loc "undefined variable %s" id
      in
      mk_expr (TEident v) v.v_typ
  | _ ->
      type_lvalue env lv

and type_assign env loc lhs_list rhs_list =
  let n = List.length lhs_list in
  match rhs_list with
  | [ { pexpr_desc = PEcall (fid, fargs); pexpr_loc = floc } ]
    when n >= 2 && fid.id <> "fmt.Print" && (fid.id <> "new" || Hashtbl.mem env.funcs "new") ->
      let call_e, ret_typs = type_call env floc fid fargs in
      if List.length ret_typs <> n then
        errorm ~loc "assignment mismatch";
      let lhs' = List.map2 (fun lv rt ->
        let lv' = type_assign_target env lv (Some rt) in
        if not (compatible_val lv'.expr_typ rt) then
          errorm ~loc:lv.pexpr_loc "incompatible type in assignment";
        lv'
      ) lhs_list ret_typs in
      mk_expr (TEassign (lhs', [call_e])) tvoid
  | _ ->
      if List.length rhs_list <> n then
        errorm ~loc "assignment mismatch";
      let rhs' = List.map (type_value env) rhs_list in
      let lhs' = List.map2 (fun lv e' ->
        let lv' = type_assign_target env lv (Some e'.expr_typ) in
        if not (compatible_val lv'.expr_typ e'.expr_typ) then
          errorm ~loc:lv.pexpr_loc "incompatible type in assignment";
        lv'
      ) lhs_list rhs' in
      mk_expr (TEassign (lhs', rhs')) tvoid

and type_stmt env pe =
  let loc = pe.pexpr_loc in
  match pe.pexpr_desc with
  | PEskip | PEassign _ | PEif _ | PEreturn _ | PEblock _ | PEfor _ | PEincdec _ ->
      let e, _ = type_expr_lval env pe in
      e
  | PEcall ({ id = "new"; _ }, _) when not (Hashtbl.mem env.funcs "new") ->
      errorm ~loc "expression evaluated but not used"
  | PEcall _ ->
      let e, _ = type_expr_lval env pe in
      e
  | PEvars _ ->
      errorm ~loc "variable declaration outside block"
  | _ ->
      ignore (type_value env pe);
      errorm ~loc "expression evaluated but not used"

and type_block_stmts env stmts =
  let rec loop env acc = function
    | [] -> List.rev acc
    | { pexpr_desc = PEvars (ids, ty_opt, exprs); pexpr_loc = loc } :: rest ->
        let block_vars = ref env.block_vars in
        List.iter (fun id ->
          if id.id <> "_" then begin
            if S.mem id.id !block_vars then
              errorm ~loc:id.loc "redeclared variable %s in this block" id.id;
            block_vars := S.add id.id !block_vars
          end
        ) ids;
        let n = List.length ids in
        let vars, assign_opt =
          match ty_opt, exprs with
          | None, [] ->
              errorm ~loc "missing type or initializer in var declaration"
          | Some pty, [] ->
              let ty = type_of_ptyp env.structs pty in
              List.map (fun id -> new_var id.id id.loc ty) ids, None
          | Some pty, [ { pexpr_desc = PEcall (fid, fargs); pexpr_loc = floc } ]
            when n >= 2 && fid.id <> "fmt.Print" && (fid.id <> "new" || Hashtbl.mem env.funcs "new") ->
              let ty = type_of_ptyp env.structs pty in
              let call_e, ret_typs = type_call env floc fid fargs in
              if List.length ret_typs <> n then
                errorm ~loc "assignment mismatch";
              List.iter (fun rt ->
                if not (compatible_val ty rt) then
                  errorm ~loc "incompatible type in variable declaration"
              ) ret_typs;
              let vs = List.map (fun id -> new_var id.id id.loc ty) ids in
              vs, Some (mk_expr (TEassign (List.map (fun v -> mk_expr (TEident v) ty) vs, [call_e])) tvoid)
          | Some pty, _ ->
              let ty = type_of_ptyp env.structs pty in
              if List.length exprs <> n then
                errorm ~loc "assignment mismatch";
              let vals = List.map (type_value env) exprs in
              List.iter (fun e' ->
                if not (compatible_val ty e'.expr_typ) then
                  errorm ~loc "incompatible type in variable declaration"
              ) vals;
              let vs = List.map (fun id -> new_var id.id id.loc ty) ids in
              vs, Some (mk_expr (TEassign (List.map (fun v -> mk_expr (TEident v) ty) vs, vals)) tvoid)
          | None, [ { pexpr_desc = PEcall (fid, fargs); pexpr_loc = floc } ]
            when n >= 2 && fid.id <> "fmt.Print" && (fid.id <> "new" || Hashtbl.mem env.funcs "new") ->
              let call_e, ret_typs = type_call env floc fid fargs in
              if List.length ret_typs <> n then
                errorm ~loc "assignment mismatch";
              let vs = List.map2 (fun id rt -> new_var id.id id.loc rt) ids ret_typs in
              let lhs = List.map (fun v -> mk_expr (TEident v) v.v_typ) vs in
              vs, Some (mk_expr (TEassign (lhs, [call_e])) tvoid)
          | None, _ ->
              if List.length exprs <> n then
                errorm ~loc "assignment mismatch";
              let vals = List.map (type_value env) exprs in
              List.iter (fun e' ->
                if e'.expr_typ = Tnil then
                  errorm ~loc "use of untyped nil"
              ) vals;
              let vs = List.map2 (fun id e' -> new_var id.id id.loc e'.expr_typ) ids vals in
              let lhs = List.map (fun v -> mk_expr (TEident v) v.v_typ) vs in
              vs, Some (mk_expr (TEassign (lhs, vals)) tvoid)
        in
        let new_vars_map =
          List.fold_left (fun m v ->
            if v.v_name = "_" then m
            else begin
              env.block_locals := v :: !(env.block_locals);
              M.add v.v_name v m
            end
          ) env.vars vars
        in
        let env' = { env with vars = new_vars_map; block_vars = !block_vars } in
        (* Emit one TEvars per variable so Rewrite can handle per-var v_addr independently *)
        let decl_stmts = List.rev_map (fun v -> mk_expr (TEvars [v]) tvoid) vars in
        let acc =
          match assign_opt with
          | None -> decl_stmts @ acc
          | Some a -> a :: (decl_stmts @ acc)
        in
        loop env' acc rest
    | s :: rest ->
        let s' = type_stmt env s in
        loop env (s' :: acc) rest
  in
  let res = loop env [] stmts in
  List.iter (fun v ->
    if not v.v_used then
      errorm ~loc:v.v_loc "unused variable %s" v.v_name
  ) !(env.block_locals);
  res

let file ~debug:b (imp, dl : Ast.pfile) : Tast.tfile =
  debug := b;
  let structs = Hashtbl.create 16 in
  let funcs = Hashtbl.create 16 in
  let used_fmt = ref None in

  (* Pass 1: collect all structure names *)
  let pstructs = ref [] in
  List.iter (function
    | PDstruct ps ->
        let name = ps.ps_name.id in
        if name <> "_" then begin
          if Hashtbl.mem structs name then
            errorm ~loc:ps.ps_name.loc "redeclared structure %s" name;
          let s = {
            s_name = name;
            s_fields = Hashtbl.create 8;
            s_list = [];
            s_size = 0;
          } in
          Hashtbl.add structs name s;
          pstructs := (s, ps) :: !pstructs
        end else begin
          let s = {
            s_name = name;
            s_fields = Hashtbl.create 8;
            s_list = [];
            s_size = 0;
          } in
          pstructs := (s, ps) :: !pstructs
        end
    | PDfunction _ -> ()
  ) dl;

  (* Pass 2a: collect all function signatures *)
  let pfuncs = ref [] in
  List.iter (function
    | PDfunction pf ->
        let name = pf.pf_name.id in
        if name <> "_" && Hashtbl.mem funcs name then
          errorm ~loc:pf.pf_name.loc "redeclared function %s" name;
        let seen = ref S.empty in
        let params = List.map (fun (id, pty) ->
          if id.id <> "_" then begin
            if S.mem id.id !seen then
              errorm ~loc:id.loc "duplicate parameter name %s" id.id;
            seen := S.add id.id !seen
          end;
          let ty = type_of_ptyp structs pty in
          new_var id.id id.loc ty
        ) pf.pf_params in
        let ret_typs = List.map (type_of_ptyp structs) pf.pf_typ in
        let fn = {
          fn_name = name;
          fn_params = params;
          fn_typ = ret_typs;
        } in
        if name <> "_" then Hashtbl.add funcs name fn;
        pfuncs := (fn, pf) :: !pfuncs
    | PDstruct _ -> ()
  ) dl;

  (* Pass 2b: populate structure fields *)
  let struct_list = List.rev_map (fun (s, ps) ->
    let seen = ref S.empty in
    let fields = List.map (fun (id, pty) ->
      if id.id <> "_" then begin
        if S.mem id.id !seen then
          errorm ~loc:id.loc "duplicate field name %s" id.id;
        seen := S.add id.id !seen
      end;
      let ty = type_of_ptyp structs pty in
      let f = { f_name = id.id; f_typ = ty; f_ofs = 0 } in
      if id.id <> "_" then Hashtbl.add s.s_fields id.id f;
      f
    ) ps.ps_fields in
    s.s_list <- fields;
    (s, ps.ps_name.loc)
  ) !pstructs in

  (* Pass 3b: check recursive structures and compute layout *)
  check_and_layout_structs struct_list;

  (* Check main signature *)
  (match Hashtbl.find_opt funcs "main" with
   | None ->
       errorm "function main is undeclared in package main"
   | Some fn ->
       if fn.fn_params <> [] || fn.fn_typ <> [] then
         let _, main_pf = List.find (fun (f, _) -> f.fn_name = "main") !pfuncs in
         errorm ~loc:main_pf.pf_name.loc "func main must have no arguments and no return values");

  (* Pass 3a: check function bodies *)
  let tfuncs = List.rev_map (fun (fn, pf) ->
    let vars, block_vars = List.fold_left (fun (m, bv) v ->
      if v.v_name = "_" then (m, bv)
      else (M.add v.v_name v m, S.add v.v_name bv)
    ) (M.empty, S.empty) fn.fn_params in
    let env = {
      structs;
      funcs;
      vars;
      block_vars;
      block_locals = ref [];
      ret_typ = fn.fn_typ;
      used_fmt;
    } in
    let body =
      match pf.pf_body.pexpr_desc with
      | PEblock stmts ->
          let stmts' = type_block_stmts env stmts in
          mk_expr (TEblock stmts') tvoid
      | _ -> assert false
    in
    if fn.fn_typ <> [] && not (terminating pf.pf_body) then
      errorm ~loc:pf.pf_name.loc "missing return at end of function %s" fn.fn_name;
    TDfunction (fn, body)
  ) !pfuncs in

  (* Check import "fmt" consistency *)
  (match imp, !used_fmt with
   | true, None -> errorm "imported and not used: \"fmt\""
   | false, Some loc -> errorm ~loc "undefined: fmt"
   | _ -> ());

  let tstructs = List.map (fun (s, _) -> TDstruct s) struct_list in
  tstructs @ tfuncs

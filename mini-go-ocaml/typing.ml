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
  structs : (string, structure) Hashtbl.t;
  funcs   : (string, function_) Hashtbl.t;
  vars    : var M.t;
  ret_typ : typ list;
  used_fmt : Ast.location option ref;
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

(** Check for direct/indirect recursive value structs and compute sizes/offsets. *)
let check_and_layout_structs struct_list =
  let state = Hashtbl.create 16 in
  let rec check_acyclic s =
    match Hashtbl.find_opt state s.s_name with
    | Some `Visited -> ()
    | Some `Visiting ->
        errorm "invalid recursive type %s" s.s_name
    | None ->
        Hashtbl.add state s.s_name `Visiting;
        let ofs = ref 0 in
        List.iter (fun f ->
          (match f.f_typ with
           | Tstruct s' -> check_acyclic s'
           | _ -> ());
          f.f_ofs <- !ofs;
          ofs := !ofs + typ_size f.f_typ
        ) s.s_list;
        s.s_size <- !ofs;
        Hashtbl.replace state s.s_name `Visited
  in
  List.iter check_acyclic struct_list

let rec type_expr env pe =
  let loc = pe.pexpr_loc in
  match pe.pexpr_desc with
  | PEskip ->
      mk_expr TEskip tvoid
  | PEnil ->
      mk_expr TEnil Tnil
  | PEconstant (Cbool _ as c) ->
      mk_expr (TEconstant c) Tbool
  | PEconstant (Cstring _ as c) ->
      mk_expr (TEconstant c) Tstring
  | PEconstant (Cint n) ->
      if n = Int64.min_int then
        errorm ~loc "integer literal out of range";
      mk_expr (TEconstant (Cint n)) Tint
  | PEunop (Uneg, { pexpr_desc = PEconstant (Cint n); _ }) ->
      mk_expr (TEconstant (Cint (Int64.neg n))) Tint
  | PEunop (Uneg, e1) ->
      let e1' = type_value env e1 in
      if e1'.expr_typ <> Tint then
        errorm ~loc "expected int for unary '-'";
      mk_expr (TEunop (Uneg, e1')) Tint
  | PEunop (Unot, e1) ->
      let e1' = type_value env e1 in
      if e1'.expr_typ <> Tbool then
        errorm ~loc "expected bool for unary '!'";
      mk_expr (TEunop (Unot, e1')) Tbool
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
      mk_expr (TEbinop (op, e1', e2')) ty
  | PEcall ({ id = "fmt.Print"; _ }, args) ->
      if !(env.used_fmt) = None then env.used_fmt := Some loc;
      let args' = List.map (type_value env) args in
      mk_expr (TEprint args') tvoid
  | PEblock stmts ->
      let stmts' = List.map (type_stmt env) stmts in
      mk_expr (TEblock stmts') tvoid
  | PEreturn [] ->
      if env.ret_typ <> [] then
        errorm ~loc "not enough return arguments";
      mk_expr (TEreturn []) tvoid
  | PEreturn (_ :: _) when env.ret_typ = [] ->
      errorm ~loc "too many return arguments"
  | PEreturn _
  | PEunop ((Uamp | Ustar), _)
  | PEcall _
  | PEident _
  | PEdot _
  | PEassign _
  | PEvars _
  | PEif _
  | PEfor _
  | PEincdec _ ->
      failwith "TODO: construct not yet implemented in typing.ml"

and type_value env pe =
  let e = type_expr env pe in
  (match e.expr_typ with
   | Tmany _ -> errorm ~loc:pe.pexpr_loc "expression does not produce a value"
   | _ -> ());
  e

and type_stmt env pe =
  type_expr env pe

let file ~debug:b (imp, dl : Ast.pfile) : Tast.tfile =
  debug := b;
  let structs = Hashtbl.create 16 in
  let funcs = Hashtbl.create 16 in
  let func_locs = Hashtbl.create 16 in
  let used_fmt = ref None in

  (* Pass 1: collect all structure names *)
  let pstructs = ref [] in
  List.iter (function
    | PDstruct ps ->
        let name = ps.ps_name.id in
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
    | PDfunction _ -> ()
  ) dl;

  (* Pass 2a: collect all function signatures *)
  let pfuncs = ref [] in
  List.iter (function
    | PDfunction pf ->
        let name = pf.pf_name.id in
        if Hashtbl.mem funcs name then
          errorm ~loc:pf.pf_name.loc "redeclared function %s" name;
        let seen = ref S.empty in
        let params = List.map (fun (id, pty) ->
          if S.mem id.id !seen then
            errorm ~loc:id.loc "duplicate parameter name %s" id.id;
          seen := S.add id.id !seen;
          let ty = type_of_ptyp structs pty in
          new_var id.id id.loc ty
        ) pf.pf_params in
        let ret_typs = List.map (type_of_ptyp structs) pf.pf_typ in
        let fn = {
          fn_name = name;
          fn_params = params;
          fn_typ = ret_typs;
        } in
        Hashtbl.add funcs name fn;
        Hashtbl.add func_locs name pf.pf_name.loc;
        pfuncs := (fn, pf) :: !pfuncs
    | PDstruct _ -> ()
  ) dl;

  (* Pass 2b: populate structure fields *)
  let struct_list = List.rev_map (fun (s, ps) ->
    let seen = ref S.empty in
    let fields = List.map (fun (id, pty) ->
      if S.mem id.id !seen then
        errorm ~loc:id.loc "duplicate field name %s" id.id;
      seen := S.add id.id !seen;
      let ty = type_of_ptyp structs pty in
      let f = { f_name = id.id; f_typ = ty; f_ofs = 0 } in
      Hashtbl.add s.s_fields id.id f;
      f
    ) ps.ps_fields in
    s.s_list <- fields;
    s
  ) !pstructs in

  (* Pass 3b: check recursive structures and compute layout *)
  check_and_layout_structs struct_list;

  (* Check main signature *)
  (match Hashtbl.find_opt funcs "main" with
   | None ->
       errorm "function main is undeclared in package main"
   | Some fn ->
       if fn.fn_params <> [] || fn.fn_typ <> [] then
         let loc = Hashtbl.find func_locs "main" in
         errorm ~loc "func main must have no arguments and no return values");

  (* Pass 3a: check function bodies *)
  let tfuncs = List.rev_map (fun (fn, pf) ->
    if fn.fn_typ <> [] then
      failwith "TODO: functions with return values not yet implemented in typing.ml";
    let vars = List.fold_left (fun acc v -> M.add v.v_name v acc) M.empty fn.fn_params in
    let env = {
      structs;
      funcs;
      vars;
      ret_typ = fn.fn_typ;
      used_fmt;
    } in
    let body = type_stmt env pf.pf_body in
    TDfunction (fn, body)
  ) !pfuncs in

  (* Check import "fmt" consistency *)
  (match imp, !used_fmt with
   | true, None -> errorm "imported and not used: \"fmt\""
   | false, Some loc -> errorm ~loc "undefined: fmt"
   | _ -> ());

  let tstructs = List.map (fun s -> TDstruct s) struct_list in
  tstructs @ tfuncs

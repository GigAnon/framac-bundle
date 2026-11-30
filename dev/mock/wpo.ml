(* MOCK fixture: excerpt of Frama-C 33.0 src/plugins/wp/wpo.ml (LGPL 2.1),
   unpatched; lib/patch_sources.py backports ec749a964f into resolve *)

let get_results g =
  let system = SYSTEM.get () in
  try Results.list @@ WPOmap.find g system.results
  with Not_found -> []

let get_prover_results g =
  List.filter (fun (p,_) -> not @@ Prover.is_tactical p) @@ get_results g

let is_trivial g =
  VC_Annot.is_trivial g.po_formula

let reduce g =
  let pid = g.po_pid in
  WpContext.on_context (get_context g) (VC_Annot.resolve ~pid) g.po_formula

let resolve g =
  is_trivial g ||
  let valid = reduce g in
  if valid then
    let result = VCS.result ~solver:(qed_time g) VCS.Valid in
    ( set_result g Prover.Qed result ; true )
  else false


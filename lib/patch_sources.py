#!/usr/bin/env python3
"""
patch_sources.py FRAMA_C_SOURCE_TREE

Small, checked changes to the Frama-C sources that the statically linked
bundle carries (test branch: 33.0-1.1 + WP backport only).  Idempotent: an already patched file is reported and left alone.
Prints one line per file; the last line is "patched: N" (N files changed by
this run), so the build knows whether Frama-C must be rebuilt.  Exits 1 if a
file it knows about no longer has the expected text.

src/plugins/wp/wpo.ml (33.0) / plugins/wp/src/wpo.ml (34)
    Backport of upstream commit ec749a964f ("[wp] make sure that results are
    registered during resolve", in 34.0-beta).  In 33.0, Wpo.resolve starts
    with "is_trivial g ||", so a goal that is already trivial never gets its
    Qed result recorded: a proof script / tactic whose sub-goal reduces to
    "true" ends up [Unsuccess] (Qed n-1/n).  A tree that already has the
    upstream fix is reported and left alone.
"""
import os
import sys

MARK = "(* fcai: patched by framac-bundle lib/patch_sources.py *)"

WPO_OLD = ["let resolve g =", "  is_trivial g ||"]
WPO_NEW = """let resolve g =
  """ + MARK + """
  (* backport of Frama-C commit ec749a964f (34.0-beta): register the Qed
     result even for a trivial goal, else proof scripts are incomplete; skip
     only when a valid Qed or CFG result already exists (Qed would override
     CFG results) *)
  List.exists
    (fun (p, v) -> (p = Prover.CFG || p = Prover.Qed) && VCS.is_valid v)
    (get_results g)
  ||"""
WPO_UPSTREAM = "(p = Prover.CFG || p = Qed) && VCS.is_valid v"


def patch_wpo(tree):
    cands = [os.path.join(tree, "src", "plugins", "wp", "wpo.ml"),
             os.path.join(tree, "plugins", "wp", "src", "wpo.ml")]
    found = [c for c in cands if os.path.exists(c)]
    if not found:
        print("wp/wpo.ml: absent, nothing to do")
        return 0
    path = found[0]
    rel = os.path.relpath(path, tree)
    with open(path, encoding="utf-8") as f:
        text = f.read()
    if MARK in text:
        print("%s: already patched" % rel)
        return 0
    if WPO_UPSTREAM in text:
        print("%s: upstream fix ec749a964f already present, nothing to do" % rel)
        return 0
    lines = text.split("\n")
    hits = [i for i in range(len(lines) - 1)
            if lines[i].rstrip() == WPO_OLD[0] and lines[i + 1].rstrip() == WPO_OLD[1]]
    if len(hits) != 1:
        sys.exit("%s: expected exactly one '%s' / '%s'; found %d -- Frama-C changed, "
                 "update lib/patch_sources.py" % (rel, WPO_OLD[0], WPO_OLD[1].strip(), len(hits)))
    lines[hits[0]:hits[0] + 2] = [WPO_NEW]
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))
    print("%s: patched (backport of ec749a964f: Qed results registered in resolve)" % rel)
    return 1


def main():
    if len(sys.argv) != 2 or sys.argv[1] in ("-h", "--help"):
        print(__doc__.strip())
        return 0 if len(sys.argv) == 2 else 2
    n = patch_wpo(sys.argv[1])
    print("patched: %d" % n)
    return 0


if __name__ == "__main__":
    sys.exit(main())

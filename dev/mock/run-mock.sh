#!/usr/bin/env bash
# run-mock.sh -- exercise the whole bundle pipeline WITHOUT building Frama-C.
#
# The real build needs opam.ocaml.org / frama-c.com and ~1 h.  This harness
# fakes only the network-bound steps (opam, the Frama-C build, Why3 CLI,
# Alt-Ergo, the Ivette Electron app) with small mocks that reproduce the
# behaviours observed on the real build (see CLAUDE.md, "real-build facts"),
# then runs the REAL build.sh from step 5 on: prover downloads (GitHub), AppDir
# assembly, bundled gcc preprocessor, bundle_libs.py, relocation check, Why3
# config template, self-test (run-tests.sh), appimagetool, delivery archive.
# Finally it untars the delivery archive elsewhere and runs run-tests.sh on
# the AppImage, like on the offline target.
#
#   dev/mock/run-mock.sh [WORKDIR]        (default: <repo>/_mock)
#   IVETTE_MOCK=bad  -> an Ivette that never starts frama-c (tests the
#                       "only Ivette checks failed" path)
#
# Needs: bash, gcc, python3, curl, unzip, file, objdump, strace (optional),
# xvfb-run (optional), FUSE (optional).  patchelf is fetched if missing.
set -euo pipefail
REPO=$(cd "$(dirname "$(readlink -f "$0")")/../.." && pwd)
MOCKSRC="$REPO/dev/mock"
W=$(readlink -f "${1:-$REPO/_mock}")
R="$W/root"                      # BUILD_ROOT of the mocked build
mkdir -p "$W"

# --- patchelf ---------------------------------------------------------------
if ! command -v patchelf >/dev/null; then
    if [ ! -x "$W/patchelf/bin/patchelf" ]; then
        mkdir -p "$W/patchelf"
        curl -fsSL https://github.com/NixOS/patchelf/releases/download/0.18.0/patchelf-0.18.0-x86_64.tar.gz \
            | tar xz -C "$W/patchelf"
    fi
    export PATH="$W/patchelf/bin:$PATH"
fi

# --- fake opam + stamps: build.sh skips steps 0-4 -----------------------------
mkdir -p "$R/bin" "$R/stamps" "$R/src/frama-c-33.0" "$W/mockbin"
for s in system-packages opam-init opam-switch opam-deps framac-source framac-build framac-static; do
    touch "$R/stamps/$s"
done
# the switch was "built" with the default compiler configuration
echo "ocaml=4.14.2 flambda=0 o3=0" > "$R/stamps/ocaml-conf"
# Frama-C was "built" with the default optional dependencies (opam-optdeps
# itself still runs: install + findlib check through the mock ocamlfind)
echo "zmq apron" > "$R/stamps/optdeps-conf"
echo "LGPL (mock)" > "$R/src/frama-c-33.0/LICENSE"
# wp/wpo.ml as the real build leaves it: backport of ec749a964f applied by
# lib/patch_sources.py; the stage below is "built" from this tree, so its
# frama-c replays WP scripts correctly iff the tree is patched
mkdir -p "$R/src/frama-c-33.0/src/plugins/wp"
cp "$MOCKSRC/wpo.ml" "$R/src/frama-c-33.0/src/plugins/wp/"
python3 -I -B "$REPO/lib/patch_sources.py" "$R/src/frama-c-33.0" | grep -q '^patched: 1$' \
    || { echo "MOCK FAIL: patch_sources.py did not patch the wpo.ml fixture"; exit 1; }
cat > "$R/bin/opam" <<EOF
#!/bin/bash
# mock opam: 'opam exec ... -- CMD' runs CMD with the mock tools first in PATH
if [ "\$1" = exec ]; then shift; while [ "\$1" != "--" ]; do shift; done; shift
    PATH="$W/mockbin:\$PATH" exec "\$@"; fi
if [ "\$1" = var ]; then case " \$* " in *" share "*) echo "$R/opam/fcai/share";; *) echo /nonexistent;; esac; exit 0; fi
if [ "\$1" = list ]; then echo "mock"; exit 0; fi
if [ "\$1" = source ]; then pkg=""; dir=""
    while [ \$# -gt 0 ]; do case "\$1" in --dir) dir=\$2; shift;; why3.*) pkg=\$1;; esac; shift; done
    case "\$pkg" in why3.*) mkdir -p "\$dir"; cp -a "$MOCKSRC/why3-src/." "\$dir/"; cp "$MOCKSRC/why3.in" "\$dir/why3.in"; exit 0;; esac
fi
echo "mock opam: \$*" >&2
EOF
chmod +x "$R/bin/opam"

# --- fake stage (what 'dune install --relocatable' produced) -------------------
STAGE="$R/stage"
rm -rf "$STAGE"; mkdir -p "$STAGE/bin" "$STAGE/share/frama-c/share/libc" \
    "$STAGE/share/frama-c/share/machdeps" "$STAGE/lib/frama-c/plugins"
WPO_FIXED=0; grep -q 'fcai: patched by framac-bundle' "$R/src/frama-c-33.0/src/plugins/wp/wpo.ml" && WPO_FIXED=1
sed -e "s|@STAGE@|$STAGE|g" -e "s|@WPO_FIXED@|$WPO_FIXED|g" "$MOCKSRC/frama-c-static.in" > "$STAGE/bin/frama-c-static"
chmod +x "$STAGE/bin/frama-c-static"
for h in stdio.h string.h stdint.h limits.h stdlib.h; do
    echo "/* mock $h */ int printf(const char*, ...); unsigned long strlen(const char*); char* strcpy(char*,const char*); typedef int int32_t;" \
        > "$STAGE/share/frama-c/share/libc/$h"
done

install -m 755 "$MOCKSRC/frama-c-script" "$STAGE/bin/frama-c-script"
# help texts in Frama-C's format (-plugins is the real 33.0 list), for the
# completion generator
mkdir -p "$STAGE/share/frama-c/mock-help"; cp "$MOCKSRC"/help/*.txt "$STAGE/share/frama-c/mock-help/"
# the real 33.0 frama-c-script runs $(frama-c -print-lib-path)/analysis-scripts/*.py
install -D -m 755 "$MOCKSRC/find_fun.py" "$STAGE/lib/frama-c/lib/analysis-scripts/find_fun.py"
install -D -m 755 "$MOCKSRC/make_machdep.py" "$STAGE/lib/frama-c/lib/make_machdep/make_machdep.py"

# --- fake Why3 CLI / data / libdir, fake alt-ergo ------------------------------
W3L="$R/opam/fcai/lib/why3"   # like the real /fcai-build/opam/fcai/lib/why3: under BUILD_ROOTS
rm -rf "$W/why3lib"; mkdir -p "$W/why3data/drivers" "$W3L/commands" "$W3L/plugins"
# the CLI's sub-commands / parsers are .cmxs dynlinked from libdir
for c in config prove replay session; do echo "mock cmxs (opam build)" > "$W3L/commands/why3$c.cmxs"; done
echo "mock cmxs (opam build)" > "$W3L/plugins/tptp.cmxs"
echo "(* mock driver *)" > "$W/why3data/drivers/z3.drv"
# why3server: an ELF depending on libraries laid out like ubuntu:20.04's
# libmpc.so.3 (old binutils: 2 MiB p_align, no separate-code), with an
# absolute RUNPATH into the build root.  Real failure: patchelf 0.18 adding a
# RUNPATH to such a library -> glibc 2.31: "ELF load command address/offset
# not properly aligned".  bundle_libs.py must leave them aligned and loadable.
OLD="$R/oldlibs"; rm -rf "$OLD"; mkdir -p "$OLD"
OLDLD="-Wl,-z,max-page-size=0x200000 -Wl,-z,noseparate-code"
printf 'int fcai_old2(void){ return 41; }\n' > "$OLD/old2.c"
printf 'int fcai_old2(void);\nint fcai_old(void){ return fcai_old2() + 1; }\n' > "$OLD/old.c"
printf '#include <stdio.h>\nint fcai_old(void);\nint main(void){ if (fcai_old() != 42) return 1; puts("why3server-ok"); return 0; }\n' > "$OLD/server.c"
# shellcheck disable=SC2086
gcc -shared -fPIC -O2 $OLDLD -o "$OLD/libfcaiold2.so.1" -Wl,-soname,libfcaiold2.so.1 "$OLD/old2.c"
# shellcheck disable=SC2086
gcc -shared -fPIC -O2 $OLDLD -o "$OLD/libfcaiold.so.1" -Wl,-soname,libfcaiold.so.1 "$OLD/old.c" \
    "$OLD/libfcaiold2.so.1" -Wl,--enable-new-dtags,-rpath,"$OLD"
gcc -O2 -o "$W3L/why3server" "$OLD/server.c" "$OLD/libfcaiold.so.1" -Wl,--enable-new-dtags,-rpath,"$OLD"
"$W3L/why3server" | grep -q why3server-ok || { echo "mock why3server does not run"; exit 1; }
sed -e "s|@WHY3LIB@|$W3L|" -e "s|@WHY3DATA@|$W/why3data|" -e "s|@RELOC@|no|" "$MOCKSRC/why3.in" > "$W/mockbin/why3"
rm -f "$R/stamps/why3-reloc"   # always exercise the relocatable why3 build
chmod +x "$W/mockbin/why3"
install -m 755 "$MOCKSRC/alt-ergo" "$W/mockbin/alt-ergo"
# flambda compiler: -config and the -O3 probe (inlining reports per round)
install -m 755 "$MOCKSRC/ocamlopt" "$W/mockbin/ocamlopt"
# findlib: the optional dependencies are "installed"
printf '#!/bin/sh\n[ "$1" = query ] && case "$2" in zmq|apron) echo "%s/opam/fcai/lib/$2"; exit 0;; esac\nexit 1\n' "$R" > "$W/mockbin/ocamlfind"
chmod +x "$W/mockbin/ocamlfind"
# like opam's apron: C libraries in <switch>/share/apron/lib, which no
# RUNPATH or system path points to (bundle_libs --search must find them).
# why3cpulimit stands for the executable that needs them; it is also built
# with -g, so the strip step has debug info and symbols to remove.
APL="$R/opam/fcai/share/apron/lib"; mkdir -p "$APL"
printf 'int fcai_apron(void){ return 7; }\n' > "$W/apron.c"
gcc -shared -fPIC -O2 -o "$APL/libfcaiapron.so" -Wl,-soname,libfcaiapron.so "$W/apron.c"
printf 'int fcai_apron(void);\nint main(void){ return fcai_apron() == 7 ? 0 : 1; }\n' > "$W/dbg.c"
gcc -g -O0 -o "$W3L/why3cpulimit" "$W/dbg.c" -L"$APL" -lfcaiapron
# frama-c -server-zmq: a real libzmq REP server (the system libzmq.so.5,
# linked by path: no headers needed), bundled with its libzmq
ZMQLIB=$(ldconfig -p 2>/dev/null | awk '/libzmq\.so\.5 /{print $NF; exit}')
[ -n "$ZMQLIB" ] || { echo "the mock needs the system libzmq.so.5 (apt install libzmq5)"; exit 1; }
gcc -O2 -o "$W3L/fcai-mock-zmq-server" "$MOCKSRC/mock-zmq-server.c" "$ZMQLIB"

# --- fake Ivette (an ELF that starts 'frama-c -server-socket' from PATH) ------
IV="$W/ivette-src/dist/linux-unpacked"
rm -rf "$W/ivette-src"; mkdir -p "$IV/resources"
if [ "${IVETTE_MOCK:-}" = bad ]; then
    printf '#include <unistd.h>\nint main(void){sleep(200);return 0;}\n' > "$W/bad-ivette.c"
    gcc -O2 -o "$IV/ivette" "$W/bad-ivette.c"
else
    gcc -O2 -o "$IV/ivette" "$MOCKSRC/mock-ivette.c"
fi
cp /bin/true "$IV/chrome-sandbox"; echo MIT > "$IV/LICENSE.electron.txt"
# an asar like Ivette's, with source maps (build.sh removes them)
python3 "$MOCKSRC/make_asar.py" "$IV/resources/app.asar"

# --- gen_static_exe.py: optional plug-ins like eva.apron ----------------------
# (plugin (name eva.apron)) in src/plugins/eva/src/dune: whether dune writes
# it as a sub-package of plugins/eva/META or as its own plugins/eva.apron/META,
# its library must be linked (all 'requires' of every plug-in META are taken)
GS="$W/genstatic"; rm -rf "$GS"
P="$GS/_build/install/default/lib/frama-c/plugins"; mkdir -p "$P/eva" "$P/eva.apron" "$P/wp"
printf 'requires = "frama-c-eva.core"\npackage "apron" (\n  requires = "frama-c-eva.apron.core"\n)\n' > "$P/eva/META"
printf 'requires = "frama-c-eva.numerors.core"\n' > "$P/eva.apron/META"
printf 'requires = "frama-c-wp.core"\n' > "$P/wp/META"
libs=$(cd "$REPO/lib" && python3 -I -B -c 'import sys; sys.path.insert(0, "."); import gen_static_exe as g; print(" ".join(g.discover_plugins(sys.argv[1], [])[1]))' "$GS")
for l in frama-c-eva.core frama-c-eva.apron.core frama-c-eva.numerors.core frama-c-wp.core; do
    case " $libs " in *" $l "*) ;; *) echo "MOCK FAIL: gen_static_exe misses $l (got: $libs)"; exit 1;; esac
done
echo "ok    gen_static_exe: plug-in sub-packages (eva.apron) are linked"
# --- patch_sources.py: wpo.ml backport applied once, left alone when upstream
# already has the fix (34.0-beta layout), refused on an unknown resolve
PSX="$W/patchwpo"; rm -rf "$PSX"; mkdir -p "$PSX/src/plugins/wp" "$PSX/t34/plugins/wp/src" "$PSX/bad/src/plugins/wp"
cp "$MOCKSRC/wpo.ml" "$PSX/src/plugins/wp/"
python3 -I -B "$REPO/lib/patch_sources.py" "$PSX" | grep -q '^patched: 1$' \
    && python3 -I -B "$REPO/lib/patch_sources.py" "$PSX" | grep -q '^patched: 0$' \
    && grep -q 'p = Prover.CFG || p = Prover.Qed' "$PSX/src/plugins/wp/wpo.ml" \
    && ! grep -q '^  is_trivial g ||' "$PSX/src/plugins/wp/wpo.ml" \
    || { echo "MOCK FAIL: patch_sources.py: wpo.ml backport not applied or not idempotent"; exit 1; }
sed 's/^  is_trivial g ||$/  List.exists\n    (fun (p, v) -> (p = Prover.CFG || p = Qed) \&\& VCS.is_valid v)\n    (get_results g)\n  ||/' \
    "$MOCKSRC/wpo.ml" > "$PSX/t34/plugins/wp/src/wpo.ml"
python3 -I -B "$REPO/lib/patch_sources.py" "$PSX/t34" | grep -q 'upstream fix ec749a964f already present' \
    && ! grep -q 'fcai: patched' "$PSX/t34/plugins/wp/src/wpo.ml" \
    || { echo "MOCK FAIL: patch_sources.py touched a wpo.ml that already has the upstream fix"; exit 1; }
sed '/^  is_trivial g ||$/d' "$MOCKSRC/wpo.ml" > "$PSX/bad/src/plugins/wp/wpo.ml"
python3 -I -B "$REPO/lib/patch_sources.py" "$PSX/bad" >/dev/null 2>&1 \
    && { echo "MOCK FAIL: patch_sources.py accepted a wpo.ml whose resolve it does not recognise"; exit 1; }
echo "ok    patch_sources.py: wpo.ml backport (ec749a964f) applied once, skipped on 34, strict"
# the wp-script test (tests/wp_script, run as run-tests.sh does it): an
# unfixed frama-c (as built from a tree without the backport) gives 0 / 2
for fx in 0 1; do
    X="$PSX/fc$fx"; mkdir -p "$X/bin" "$X/loc/share/machdeps" "$X/run"
    sed -e "s|@STAGE@|stage|g" -e "s|@WPO_FIXED@|$fx|g" "$MOCKSRC/frama-c-static.in" > "$X/bin/frama-c"; chmod +x "$X/bin/frama-c"
    cp -r "$REPO/delivery/tests/wp_script/." "$X/run/"
    (cd "$X/run" && DUNE_DIR_LOCATIONS="frama-c:share:$X/loc" "$X/bin/frama-c" -wp -wp-par 1 -wp-prover qed,script \
        -wp-session modmask.session modmask.i) > "$X/out.txt" 2>&1
    got=$(grep -E 'Proved goals:' "$X/out.txt" | tail -n1 | sed -E 's/.*Proved goals: *([0-9]+) *\/ *([0-9]+).*/\1 \2/')
    want="0 2"; [ $fx = 1 ] && want="2 2"
    [ "$got" = "$want" ] || { echo "MOCK FAIL: wp-script with WPO_FIXED=$fx: '$got', expected '$want' ($X/out.txt)"; exit 1; }
done
echo "ok    wp-script: unfixed Wpo.resolve gives 0/2 (as real 33.0), backported 2/2"

# --- the real build.sh, from step 5 on ---------------------------------------
rm -rf "$W/dist" "${XDG_RUNTIME_DIR:-/tmp}/fcai-$(id -u)" "/tmp/fcai-$(id -u)"
echo "==> build.sh (mocked Frama-C), log: $W/build.out"
rc=0
# the mock bundles this machine's gcc: allow this machine's glibc
HOST_GLIBC=$(getconf GNU_LIBC_VERSION | sed 's/^glibc //')
(cd "$W" && BUILD_ROOT="$R" OUT_DIR="$W/dist" IVETTE_PREBUILT="$W/ivette-src" EXTRA_PLUGINS= \
    GLIBC_MAX="$HOST_GLIBC" bash "$REPO/build.sh") > "$W/build.out" 2>&1 || rc=$?
grep -E '^(PASS|FAIL|WARN|SKIP|INFO) |ERROR|WARNING' "$W/build.out" | sort -u || true
[ $rc = 0 ] || { echo "build.sh FAILED (rc=$rc), see $W/build.out"; exit $rc; }

# --- size reductions and flambda (build.sh, 2026-10-09) -----------------------
mfail() { echo "MOCK FAIL: $*"; exit 1; }
ASAR="$R/AppDir/usr/lib/ivette/resources/app.asar"
python3 -I - "$ASAR" <<'PY' || mfail "app.asar after pruning (see above)"
import json, struct, sys
f = open(sys.argv[1], "rb"); h = f.read(16)
hdr = json.loads(f.read(struct.unpack("<I", h[12:16])[0]))
paths = []
def w(n, p=""):
    for k, v in n.get("files", {}).items():
        w(v, p + k + "/") if "files" in v else paths.append(p + k)
w(hdr)
maps = [p for p in paths if p.endswith(".map")]
need = {"package.json", "out/main/index.js", "out/renderer/assets/index.js", "node_modules/lodash/lodash.js"}
if maps or not need <= set(paths):
    sys.exit("maps left: %s; missing: %s" % (maps, need - set(paths)))
PY
python3 -I "$REPO/lib/asar_prune.py" "$ASAR" --check-only >/dev/null || mfail "app.asar integrity after pruning"
echo "ok    Ivette app.asar: source maps removed, remaining files verified"
CPL="$R/AppDir/usr/lib/why3/why3cpulimit"
readelf -S "$CPL" | grep -qE '\.symtab|\.debug_' && mfail "why3cpulimit not stripped"
readelf -d "$CPL" | grep -q 'RPATH' || mfail "why3cpulimit: no RPATH after strip + bundle_libs"
grep -q 'stripped [0-9]* files' "$R/logs/strip.txt" || mfail "no strip summary"
[ -f "$R/AppDir/usr/lib/libfcaiapron.so" ] && env -i "$CPL" \
    || mfail "the library from <switch>/share/apron/lib was not bundled, or why3cpulimit does not run"
echo "ok    bundle_libs --search: a library from <switch>/share/apron/lib bundled and loaded"
[ -f "$R/AppDir/usr/lib/libzmq.so.5" ] || mfail "libzmq.so.5 not bundled"
grep -q '^OPTIONAL_DEPS=zmq apron$' "$R/AppDir/usr/share/fcai/build-info" || mfail "build-info: OPTIONAL_DEPS"
echo "ok    stripped: $(tail -n1 "$R/logs/strip.txt")"
grep -q '^OCAML_VERSION=4.14.2$' "$R/AppDir/usr/share/fcai/build-info" \
    || mfail "build-info: OCAML_VERSION is not plain '4.14.2' (flambda is off by default)"
[ ! -e "$R/logs/o3-probe.txt" ] || mfail "-O3 probe ran although flambda is off"
echo "ok    default compiler: plain 4.14.2, no OCAMLPARAM (recorded in build-info)"
[ "$("$R/AppDir/AppRun" --fcai-version)" = 33.0-1.1-wp ] || mfail "--fcai-version is not 33.0-1.1-wp"
ls "$W/dist"/frama-c-33.0-1.1-wp-offline-x86_64.tar >/dev/null 2>&1 \
    && tar -tf "$W/dist"/frama-c-33.0-1.1-wp-offline-x86_64.tar | grep -q 'Frama-C-33.0-1.1-wp-x86_64.AppImage$' \
    || mfail "delivery names do not carry the bundle version 33.0-1.1-wp"
grep -qE '^BUNDLE_COMMIT=[0-9a-f]{7,}(-dirty)?$' "$R/AppDir/usr/share/fcai/build-info" || mfail "build-info: BUNDLE_COMMIT is not a commit"
echo "ok    bundle version 33.0-1.1-wp: --fcai-version, tar and AppImage names, BUNDLE_COMMIT"

# --- the delivery archive, as on the offline target ----------------------------
T="$W/target"; rm -rf "$T"; mkdir -p "$T/home"
tar -C "$T" -xf "$W/dist"/frama-c-*-offline-x86_64.tar
echo "==> run-tests.sh on the delivered AppImage, log: $T/out.txt"
rc=0
(cd "$T" && env -i HOME="$T/home" PATH=/usr/local/bin:/usr/bin:/bin ${DISPLAY:+DISPLAY=$DISPLAY} \
    bash "$T"/frama-c-*-offline-x86_64/run-tests.sh) > "$T/out.txt" 2>&1 || rc=$?
echo "PASS: $(grep -c '^PASS' "$T/out.txt")"
grep -E '^(FAIL|WARN|SKIP) ' "$T/out.txt" | sort -u || true
[ $rc = 0 ] || exit $rc

# --- the ZeroMQ test client loads the bundled libzmq by path ------------------
# real failure (v33.0-1.1-rc1, agent workspace): ctypes.CDLL(<bundle>/usr/lib/
# libzmq.so.5) -> "libpgm-5.2.so.0: cannot open shared object file": bundled
# libraries have no search path of their own, and the host had no libpgm.  The
# mock's libzmq finds all its dependencies on this host, so reproduce with
# libfcaiold.so.1, whose dependency libfcaiold2.so.1 exists only in the bundle.
mfail() { echo "MOCK FAIL: $*"; exit 1; }
LO="$R/AppDir/usr/lib/libfcaiold.so.1"
python3 -I -c 'import ctypes,sys; ctypes.CDLL(sys.argv[1])' "$LO" 2>/dev/null \
    && mfail "plain ctypes.CDLL loaded $LO: the scenario does not reproduce the real failure"
python3 -I "$REPO/delivery/tests/zmq_client.py" --load-only "$LO" >/dev/null \
    || mfail "zmq_client.py cannot load a bundled library whose dependency is only in the bundle"
echo "ok    zmq_client.py loads bundled libraries whose dependencies exist only in the bundle"

# --- glibc too old on the target (real: bundle built on ubuntu:22.04 = glibc
#     2.35, run on RHEL 9 = glibc 2.34 -> "GLIBC_2.35 not found") -------------
# simulated with FCAI_HOST_GLIBC=2.17: AppRun, run-tests.sh and install.sh must
# all refuse with a clear message
echo "==> glibc-too-old scenarios (FCAI_HOST_GLIBC=2.17)"
G="$W/glibc"; rm -rf "$G"; mkdir -p "$G/home"
D=$(echo "$T"/frama-c-*-offline-x86_64)
(cd "$G" && "$D"/*.AppImage --appimage-extract >/dev/null 2>&1)
gfail() { echo "MOCK FAIL: $*"; exit 1; }
out=$(env -i HOME="$G/home" PATH=/usr/bin:/bin FCAI_HOST_GLIBC=2.17 "$G/squashfs-root/AppRun" frama-c -version 2>&1) \
    && gfail "AppRun ran with an older host glibc: $out"
case "$out" in *"has glibc 2.17, but this bundle needs glibc >="*) echo "ok    AppRun refuses: ${out%%$'\n'*}" ;;
    *) gfail "AppRun message: $out" ;; esac
env -i HOME="$G/home" PATH=/usr/bin:/bin FCAI_HOST_GLIBC=2.17 FCAI_SKIP_GLIBC_CHECK=1 \
    "$G/squashfs-root/AppRun" frama-c -version >/dev/null 2>&1 || gfail "FCAI_SKIP_GLIBC_CHECK=1 not honoured"
echo "ok    FCAI_SKIP_GLIBC_CHECK=1 bypasses the check"
rc=0; (cd "$G" && env -i HOME="$G/home" PATH=/usr/bin:/bin FCAI_HOST_GLIBC=2.17 \
    bash "$D/run-tests.sh") > "$G/tests.out" 2>&1 || rc=$?
[ $rc != 0 ] && grep -q '^FAIL  glibc .*host glibc 2.17 <' "$G/tests.out" && ! grep -q -- '-version' "$G/tests.out" \
    && ls "$G"/fcai-test-report-*.txt >/dev/null 2>&1 \
    || gfail "run-tests.sh did not stop on glibc (rc=$rc, $G/tests.out)"
echo "ok    run-tests.sh: $(grep '^FAIL  glibc' "$G/tests.out" | head -n1 | cut -c1-90)... (stopped, report written)"
rc=0; out=$(env -i HOME="$G/home" PATH=/usr/bin:/bin FCAI_HOST_GLIBC=2.17 sh "$D/install.sh" --dir "$G/inst" 2>&1) || rc=$?
[ $rc != 0 ] && [ ! -e "$G/inst" ] && case "$out" in *"needs glibc >="*) true ;; *) false ;; esac \
    || gfail "install.sh did not refuse (rc=$rc): $out"
echo "ok    install.sh refuses"

# --- build side: a bundled ELF needing glibc > GLIBC_MAX must stop the build --
echo "==> build with GLIBC_MAX=2.17 (must fail, listing the offending files)"
rc=0
(cd "$W" && BUILD_ROOT="$R" OUT_DIR="$G/dist" IVETTE_PREBUILT="$W/ivette-src" EXTRA_PLUGINS= \
    GLIBC_MAX=2.17 SKIP_SELFTEST=1 bash "$REPO/build.sh") > "$G/build.out" 2>&1 || rc=$?
[ $rc != 0 ] && grep -q 'GLIBC_REQUIRED=.* > GLIBC_MAX=2.17' "$G/build.out" && [ -s "$G/dist/logs/glibc-too-new.txt" ] \
    || gfail "build did not stop on GLIBC_MAX (rc=$rc, $G/build.out)"
echo "ok    build stops: $(grep -o 'GLIBC_REQUIRED=[0-9.]* > GLIBC_MAX=2.17' "$G/build.out" | head -n1), files: $(tr -d ' ' < "$G/dist/logs/glibc-too-new.txt" | tr '\n' ' ')"
echo "glibc scenarios: all ok"

# --- install.sh writes nothing in the installer's home; another user then
#     enables completion with setup_completion.sh (owner: install user is root)
echo "==> install.sh + setup_completion.sh by another user"
I="$W/inst"; rm -rf "$I"; mkdir -p "$I/root-home" "$I/user-home"
env -i HOME="$I/root-home" PATH=/usr/bin:/bin sh "$D/install.sh" --extract --dir "$I/opt" --bin "$I/bin" > "$I/install.out" 2>&1 \
    || gfail "install.sh failed ($I/install.out)"
[ -z "$(find "$I/root-home" -mindepth 1 | head -n1)" ] || gfail "install.sh wrote into the installer's HOME: $(find "$I/root-home" -mindepth 1 | head -n3)"
[ -x "$I/bin/setup_completion.sh" ] && [ -f "$I/opt/frama-c-completion.bash" ] || gfail "setup_completion.sh / completion file not installed"
env -i HOME="$I/user-home" PATH="$I/bin:/usr/bin:/bin" setup_completion.sh > "$I/setup.out" 2>&1 || gfail "setup_completion.sh failed ($I/setup.out)"
cdir="$I/user-home/.local/share/bash-completion/completions"
[ "$(readlink "$cdir/frama-c")" = "$I/opt/frama-c-completion.bash" ] && [ -L "$cdir/ivette" ] && [ -L "$cdir/frama-c-script" ] \
    || gfail "per-user completion links missing ($I/setup.out)"
got=$(env -i HOME="$I/user-home" PATH="$I/bin:/usr/bin:/bin" bash -c '. ~/.local/share/bash-completion/completions/frama-c
    COMP_WORDS=(frama-c -wp-r); COMP_CWORD=1; _fcai_frama_c; echo "${COMPREPLY[@]}"')
case " $got " in *" -wp-rte "*) ;; *) gfail "completion via the user's link: '$got'" ;; esac
env -i HOME="$I/user-home" PATH="$I/bin:/usr/bin:/bin" setup_completion.sh --uninstall > "$I/unsetup.out" 2>&1
[ ! -e "$cdir/frama-c" ] && [ ! -L "$cdir/ivette" ] && ! grep -q 'setup_completion.sh' "$I/user-home/.bashrc" 2>/dev/null \
    || gfail "setup_completion.sh --uninstall left files ($I/unsetup.out)"
echo "ok    install.sh leaves HOME alone; setup_completion.sh per user: install, complete, uninstall"

# --- host python3 too old (real: focal 3.8, RHEL 9 3.9; the helpers need 3.10)
# frama-c-script must use the BUNDLED python: the host python3 stub reports
# 3.8 and fails if it is asked to run a script
echo "==> frama-c-script with a host python3 that is 3.8 and must not be used"
PY="$W/py38"; rm -rf "$PY"; mkdir -p "$PY"
REALPY=$(command -v python3)
cat > "$PY/python3" <<EOS
#!/bin/sh
if [ "\$1" = -c ]; then shift; c=\$1; shift; exec "$REALPY" -c "import sys; sys.version_info=(3,8,10); \$c" "\$@"; fi
echo "host python3 used: \$*" >&2; exit 99
EOS
chmod +x "$PY/python3"
rc=0; (cd "$G" && env -i HOME="$G/home" PATH="$PY:/usr/bin:/bin" bash "$D/run-tests.sh" --quick) > "$G/py38.out" 2>&1 || rc=$?
grep -q '^PASS  [a-z]*-script .*python: bundled' "$G/py38.out" && ! grep -qE '^(FAIL|WARN)  [a-z]*-script' "$G/py38.out" \
    || gfail "frama-c-script did not run on the bundled python ($G/py38.out)"
echo "ok    $(grep -m1 '^PASS  [a-z]*-script' "$G/py38.out")"

# --- compiler configuration change invalidates the OCaml build steps ----------
# a volume built before flambda became the default has no stamps/ocaml-conf:
# the switch, opam packages, Frama-C and why3 must be rebuilt; the sources and
# downloads are kept.  STOP_AFTER=ocaml-conf stops build.sh right after the check.
echo "==> compiler configuration change"
# real case (2026-10-09): the owner's volume holds the failed flambda -O3
# switch, and the default is plain again
X="$W/conf"; rm -rf "$X"; mkdir -p "$X/bin" "$X/src/frama-c-33.0/_build"
cp -a "$R/stamps" "$X/stamps"; cp "$R/bin/opam" "$X/bin/opam"
echo "ocaml=4.14.2 flambda=1 o3=1" > "$X/stamps/ocaml-conf"
(cd "$W" && BUILD_ROOT="$X" OUT_DIR="$X/dist" STOP_AFTER=ocaml-conf bash "$REPO/build.sh") > "$X/out.txt" 2>&1 \
    || { echo "MOCK FAIL: build.sh STOP_AFTER=ocaml-conf failed ($X/out.txt)"; exit 1; }
for st in opam-switch opam-deps framac-build framac-static; do
    [ ! -e "$X/stamps/$st" ] || { echo "MOCK FAIL: stamp $st kept after a compiler change"; exit 1; }
done
[ -e "$X/stamps/framac-source" ] && [ ! -e "$X/src/frama-c-33.0/_build" ] && grep -q 'compiler configuration changed' "$X/out.txt" \
    || { echo "MOCK FAIL: compiler change handling ($X/out.txt)"; exit 1; }
cp -a "$R/stamps/." "$X/stamps/"
(cd "$W" && BUILD_ROOT="$X" OUT_DIR="$X/dist" STOP_AFTER=ocaml-conf bash "$REPO/build.sh") > "$X/out2.txt" 2>&1
[ -e "$X/stamps/opam-switch" ] && [ -e "$X/stamps/framac-static" ] \
    || { echo "MOCK FAIL: stamps removed although the compiler configuration is unchanged"; exit 1; }
echo "ok    compiler change (flambda -O3 -> plain) invalidates switch/deps/Frama-C/why3; unchanged keeps them"
# the opt-in path: OCAML_FLAMBDA=1 exports OCAMLPARAM and the probe must see
# the 3 flambda rounds (mock ocamlopt behaves like the real one)
echo "ocaml=4.14.2 flambda=1 o3=1" > "$X/stamps/ocaml-conf"
(cd "$W" && BUILD_ROOT="$X" OUT_DIR="$X/dist" OCAML_FLAMBDA=1 STOP_AFTER=o3-probe bash "$REPO/build.sh") > "$X/out3.txt" 2>&1 \
    && grep -q 'flambda -O3: probe ran 3 rounds' "$X/out3.txt" \
    || { echo "MOCK FAIL: OCAML_FLAMBDA=1 -O3 probe ($X/out3.txt)"; exit 1; }
echo "ok    OCAML_FLAMBDA=1 (opt-in): OCAMLPARAM=_,O3=1 honoured by the compiler probe"

# --- optional dependencies (zmq apron) added to a volume built without them ---
# real case: the owner's volume from 33.0-1.0 has no stamps/optdeps-conf, and
# its Frama-C was built without zmq/apron: Frama-C must be rebuilt
echo "==> optional dependencies change"
X="$W/optdeps"; rm -rf "$X"; mkdir -p "$X/bin" "$X/src/frama-c-33.0/_build"
cp -a "$R/stamps" "$X/stamps"; cp "$R/bin/opam" "$X/bin/opam"; rm -f "$X/stamps/optdeps-conf"
(cd "$W" && BUILD_ROOT="$X" OUT_DIR="$X/dist" STOP_AFTER=optdeps-conf bash "$REPO/build.sh") > "$X/out.txt" 2>&1 \
    || { echo "MOCK FAIL: build.sh STOP_AFTER=optdeps-conf failed ($X/out.txt)"; exit 1; }
[ ! -e "$X/stamps/framac-build" ] && [ ! -e "$X/stamps/framac-static" ] && [ ! -e "$X/src/frama-c-33.0/_build" ] \
    && [ -e "$X/stamps/opam-deps" ] && grep -q 'optional dependencies changed' "$X/out.txt" \
    || { echo "MOCK FAIL: optional-dependency change handling ($X/out.txt)"; exit 1; }
rc=0; (cd "$W" && BUILD_ROOT="$X" OUT_DIR="$X/dist" OPTIONAL_DEPS="zmq bogus" STOP_AFTER=optdeps-conf bash "$REPO/build.sh") > "$X/out2.txt" 2>&1 || rc=$?
[ $rc != 0 ] && grep -q "OPTIONAL_DEPS: unknown 'bogus'" "$X/out2.txt" \
    || { echo "MOCK FAIL: an unknown optional dependency was accepted ($X/out2.txt)"; exit 1; }
echo "ok    optional dependencies: added to an old volume -> Frama-C rebuilt (deps kept); unknown name refused"

# --- a volume last built by 33.0-1.2 (frama-c.analysis-scripts linked into the
# static frama-c): this branch relinks it without; an unpatched wpo.ml gets
# the backport and forces the Frama-C rebuild
echo "==> volume from a newer bundle"
X="$W/newer"; rm -rf "$X"; mkdir -p "$X/bin"
cp -a "$R/stamps" "$X/stamps"; cp "$R/bin/opam" "$X/bin/opam"
cp -a "$R/src" "$X/src"; rm -rf "$X/src/frama-c-33.0/_build"   # the tree as built (wpo.ml patched, MetAcsl vendored)
mkdir -p "$X/src/frama-c-33.0/src/init/boot/fcai_static"
echo '(executable (name empty_file) (libraries frama-c.kernel frama-c.analysis-scripts frama-c.boot))' \
    > "$X/src/frama-c-33.0/src/init/boot/fcai_static/dune"
(cd "$W" && BUILD_ROOT="$X" OUT_DIR="$X/dist" EXTRA_PLUGINS= STOP_AFTER=source-patches bash "$REPO/build.sh") > "$X/out.txt" 2>&1 \
    || { echo "MOCK FAIL: build.sh STOP_AFTER=source-patches failed ($X/out.txt)"; exit 1; }
[ -e "$X/stamps/framac-build" ] && [ ! -e "$X/stamps/framac-static" ] && grep -q 'relinking without it' "$X/out.txt" \
    && grep -q 'wpo.ml: already patched' "$X/out.txt" \
    || { echo "MOCK FAIL: newer-volume relink / already patched wpo.ml ($X/out.txt)"; exit 1; }
cp -a "$R/stamps/." "$X/stamps/"; rm -f "$X/src/frama-c-33.0/src/init/boot/fcai_static/dune"
cp "$MOCKSRC/wpo.ml" "$X/src/frama-c-33.0/src/plugins/wp/"
(cd "$W" && BUILD_ROOT="$X" OUT_DIR="$X/dist" EXTRA_PLUGINS= STOP_AFTER=source-patches bash "$REPO/build.sh") > "$X/out2.txt" 2>&1 \
    || { echo "MOCK FAIL: build.sh STOP_AFTER=source-patches failed ($X/out2.txt)"; exit 1; }
[ ! -e "$X/stamps/framac-build" ] && [ ! -e "$X/stamps/framac-static" ] && grep -q '^patched: 1$' "$X/out2.txt" \
    || { echo "MOCK FAIL: an unpatched wpo.ml did not force the Frama-C rebuild ($X/out2.txt)"; exit 1; }
echo "ok    source patches: wpo.ml backport forces a rebuild; a 1.2 static link (analysis-scripts) is relinked"


#!/usr/bin/env bash
#
# mayhem/build.sh — build this repo's fuzz harness(es). EDIT per repo.
#
# Runs inside the commit image (mayhem/Dockerfile) as `mayhem` in /mayhem. The base image
# (ghcr.io/savantenvs/base) already exports the build contract — use these, don't redefine:
#   CC, CXX             stock clang / clang++
#   LIB_FUZZING_ENGINE  -fsanitize=fuzzer   (link into each harness that has a LLVMFuzzer entry)
#   SANITIZER_FLAGS     -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer
#                       (ASan + UBSan, both set to HALT — so Mayhem catches memory AND UB defects)
#   DEBUG_FLAGS         -g -gdwarf-3   (DWARF debug info — always on for fuzz/standalone builds,
#                       independent of the sanitizer off-switch; DWARF version must be < 4)
#   RUST_DEBUG_FLAGS    -C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3
#                       (thread through RUSTFLAGS on every cargo-fuzz build)
#   GO_DEBUG_FLAGS      -gcflags=all=-N -l
#                       (thread through go build / go-fuzz-build so the linked ELF keeps symbols)
#   SRC                 /mayhem (the repo source)
#
# Contract: build EVERYTHING here — one runnable binary per fuzz harness, AND the project's test
# suite (so mayhem/test.sh only has to RUN it, never compile). Keep it ADDITIVE (build upstream as
# upstream documents; don't edit upstream files). IMPORTANT: build the PROJECT ITSELF with
# $SANITIZER_FLAGS and $DEBUG_FLAGS (not just the harness) so the fuzzed code is instrumented
# AND carries DWARF < 4 symbols — otherwise ASan/UBSan only see the harness, not the library
# you're trying to find bugs in, and backtraces won't resolve project source lines. Build the TEST
# suite with the project's NORMAL flags (a clean, independent build) so test.sh stays an honest
# functional oracle and won't false-fail on benign UB. Leave the test binary/runner where test.sh
# expects it.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' (empty) — it must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

# Build knobs come from the ENVIRONMENT (overridable), with sane defaults — no if-statements,
# just parameter-expansion fallbacks. Default sanitizers are the base's ASan+UBSan (halting); override
# per build via the Dockerfile's `--build-arg SANITIZER_FLAGS="..."`.
# NB: SANITIZER_FLAGS uses `=` (no colon) on purpose — `=` only fills when the var is UNSET, so an
# explicit EMPTY value (`--build-arg SANITIZER_FLAGS=`) is honored and builds with NO sanitizers
# (useful when you want the program's natural crash / full backtrace, not an ASan report). The other
# knobs use `:=` (default on empty too). MAYHEM_JOBS sets build parallelism (falls back to nproc).
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
# DEBUG_FLAGS carries DWARF debug info INDEPENDENTLY of the sanitizer off-switch (so an empty
# SANITIZER_FLAGS still yields DWARF symbols). DWARF MUST be < 4 (Mayhem triage can't read >=4); clang-19's
# plain `-g` emits DWARF-5, so `-gdwarf-3` is explicit. Apply $DEBUG_FLAGS to the fuzz/harness/standalone
# builds (NOT the test/oracle build). Rust/Go carry the same intent via their language flags below.
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${RUST_DEBUG_FLAGS:=-C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3}"
: "${GO_DEBUG_FLAGS:=-gcflags=all=-N -l}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
# COVERAGE_FLAGS: empty by default → no effect on the normal oracle build. Set it via the Dockerfile's
# `--build-arg COVERAGE_FLAGS="-fprofile-instr-generate -fcoverage-mapping"` to instrument the TEST
# build for source-coverage measurement (how much of the project the test suite actually exercises —
# a quality signal for the oracle; complements the anti-reward-hack sabotage check). APPEND it to the
# test build's compile+link flags in step 3 (NOT the fuzz build); after `test.sh` runs, merge with
# `llvm-profdata` and report with `llvm-cov`. Empty value is honored (`=`, not `:=`).
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS RUST_DEBUG_FLAGS GO_DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"

# Dear ImGui (the external/imgui submodule) is pinned in the image at /opt/toolchains/deps (Dockerfile).
: "${IMGUI_SRC:=/opt/toolchains/deps/imgui-b916186e66aa3c02b72c6ca17455516512ed8049/src}"
[ -f "$IMGUI_SRC/imgui.cpp" ] || { echo "ImGui sources missing at $IMGUI_SRC" >&2; exit 1; }

# Headless (Null backends), no FreeType (it would be downloaded), no demos: nothing is fetched.
COMMON_CMAKE=(-DHELLOIMGUI_HEADLESS=ON -DHELLOIMGUI_USE_FREETYPE=OFF -DHELLOIMGUI_BUILD_DEMOS=OFF
              -DHELLOIMGUI_IMGUI_SOURCE_DIR="$IMGUI_SRC" -DFETCHCONTENT_FULLY_DISCONNECTED=ON)

# 1) The library (hello_imgui + its bundled imgui, stb, imgui_kit, imgui_touch), instrumented:
#    sanitizers + SanCov (fuzzer-no-link) + DWARF 3. CMAKE_BUILD_TYPE=None is explicit on purpose:
#    with no build type, upstream's cmake/StandardProjectSettings.cmake forces RelWithDebInfo, which
#    adds -DNDEBUG and compiles out IM_ASSERT, STBI_ASSERT and HIMG_ERROR's IM_ASSERT(false). None adds
#    no flags of its own (no -DNDEBUG), so the asserts stay live; -O1 is ours.
FUZZ_FLAGS="$SANITIZER_FLAGS -fsanitize=fuzzer-no-link $DEBUG_FLAGS -O1"
cmake -S . -B build-fuzz -G Ninja "${COMMON_CMAKE[@]}" -DHELLOIMGUI_BUILD_TESTS=OFF -DCMAKE_BUILD_TYPE=None \
      -DCMAKE_C_FLAGS="$FUZZ_FLAGS" -DCMAKE_CXX_FLAGS="$FUZZ_FLAGS"
cmake --build build-fuzz -j"$MAYHEM_JOBS" --target hello_imgui

L=build-fuzz/src/hello_imgui
LIBS=("$L/libhello_imgui.a")
for lib in stb_hello_imgui imgui_kit imgui_touch imgui; do
  f=$(find build-fuzz -name "lib${lib}.a" | head -1)
  [ -n "$f" ] || { echo "lib${lib}.a not built" >&2; exit 1; }
  LIBS+=("$f")
done
INC=(-Isrc -I"$IMGUI_SRC" -I"$IMGUI_SRC/backends" -Iexternal/imgui_touch -Iexternal/imgui_kit
     -Iexternal/nlohmann_json -Iexternal/stb_hello_imgui)

# 2) Harnesses: a libFuzzer binary and a -standalone reproducer each.
mkdir -p build-fuzz/obj
$CXX $SANITIZER_FLAGS $DEBUG_FLAGS -c mayhem/lsan_off.cc -o build-fuzz/obj/lsan_off.o
$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o build-fuzz/obj/standalone_main.o
# the Null backend Run uses (upstream's tests link it the same way)
$CXX -std=c++17 $FUZZ_FLAGS "${INC[@]}" -c "$IMGUI_SRC/backends/imgui_impl_null.cpp" -o build-fuzz/obj/imgui_impl_null.o

build_harness() {  # <name> <source> [extra flags...]
  local name="$1" src="$2"; shift 2
  $CXX -std=c++17 $FUZZ_FLAGS "${INC[@]}" "$@" -c "$src" -o "build-fuzz/obj/$name.o"
  $CXX $SANITIZER_FLAGS $DEBUG_FLAGS $LIB_FUZZING_ENGINE "build-fuzz/obj/$name.o" \
      build-fuzz/obj/imgui_impl_null.o build-fuzz/obj/lsan_off.o "${LIBS[@]}" -ldl -lpthread -lm -o "/mayhem/$name"
  $CXX $SANITIZER_FLAGS $DEBUG_FLAGS "build-fuzz/obj/$name.o" build-fuzz/obj/standalone_main.o \
      build-fuzz/obj/imgui_impl_null.o build-fuzz/obj/lsan_off.o "${LIBS[@]}" -ldl -lpthread -lm -o "/mayhem/$name-standalone"
}
build_harness fuzz_settings_ini   mayhem/harnesses/fuzz_run_ini.cpp
build_harness fuzz_cwd_ini        mayhem/harnesses/fuzz_run_ini.cpp -DFUZZ_CWD_INI
build_harness fuzz_image_decode   mayhem/harnesses/fuzz_image_decode.cpp
build_harness fuzz_inputtext_json mayhem/harnesses/fuzz_inputtext_json.cpp

# 3) Upstream's own test suite (doctest: ini settings, themes, callbacks, idling), normal flags.
cmake -S . -B build-tests -G Ninja "${COMMON_CMAKE[@]}" -DHELLOIMGUI_BUILD_TESTS=ON -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_C_FLAGS="$COVERAGE_FLAGS" -DCMAKE_CXX_FLAGS="$COVERAGE_FLAGS"
cmake --build build-tests -j"$MAYHEM_JOBS" --target hello_imgui_tests

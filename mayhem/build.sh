#!/usr/bin/env bash
#
# mayhem/build.sh — build samtools for fuzzing (sanitized + SanCov) and for its own test suite
# (normal flags). Runs as `mayhem` in /mayhem; re-runnable and offline: htslib comes from the
# in-image /opt/toolchains/deps/htslib-<ver> prefix built by mayhem/Dockerfile.
#
# Layout (both dirs are gitignored by mayhem/.gitignore, so `git clean -ffdX` removes them):
#   mayhem/build-fuzz/  copy of the source tree, built with $SANITIZER_FLAGS -fsanitize=fuzzer-no-link
#                       -> samtools, misc/ace2sam (Mayhem file-input targets), libst.a for the harness
#   mayhem/build-test/  copy of the source tree, built with upstream's normal flags -> test/test.pl oracle
set -euo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
: "${SRC:=/mayhem}"
: "${HTSLIB_PREFIX:=/opt/toolchains/deps/htslib-1.25}"
export SANITIZER_FLAGS DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"
HTS_LIBS="-lz -lbz2 -llzma -lpthread -lm"
M="$SRC/mayhem"

# Copy the committed upstream sources into a build dir (no .git, no mayhem/). tar keeps mtimes,
# so a re-run after a source edit only rebuilds what changed.
sync_tree() {
  mkdir -p "$1"
  tar -C "$SRC" --exclude=./.git --exclude=./mayhem -cf - . | tar -C "$1" -xf -
}

configure_tree() {  # <dir> <CFLAGS> <LDFLAGS> <extra LIBS>
  ( cd "$1"
    autoheader
    autoconf -Wno-syntax
    ./configure --with-htslib="$HTSLIB_PREFIX" --without-curses \
        CC="$CC" CFLAGS="$2" LDFLAGS="$3" LIBS="$4 $HTS_LIBS" \
        CPPFLAGS="-I$HTSLIB_PREFIX/include" >/dev/null )
}

# 1) Fuzz build: the whole project with ASan+UBSan (halting), SanCov and DWARF 3. LeakSanitizer is
#    turned off at build time by linking mayhem/lsan_off.o into every binary (SPEC §6.2 item 15).
FZ="$M/build-fuzz"
sync_tree "$FZ"
FUZZ_CFLAGS="$SANITIZER_FLAGS -fsanitize=fuzzer-no-link $DEBUG_FLAGS -O1"
$CXX $SANITIZER_FLAGS $DEBUG_FLAGS -c "$M/lsan_off.cc" -o "$FZ/lsan_off.o"
configure_tree "$FZ" "$FUZZ_CFLAGS" "$SANITIZER_FLAGS -fsanitize=fuzzer-no-link $DEBUG_FLAGS" "$FZ/lsan_off.o"
# The bundled lz4 (used by tmp_file.c for markdup's spill files) does `NULL + 0` on its first call,
# which UBSan's pointer-overflow check halts on for EVERY markdup input. Relax only that one check, only
# on lz4/lz4.o (docs/rules/c.md); ASan and the rest of UBSan stay on and halting there too.
make -C "$FZ" lz4/lz4.o CFLAGS="$FUZZ_CFLAGS -fno-sanitize=pointer-overflow"
make -C "$FZ" -j"$MAYHEM_JOBS" samtools libst.a misc/ace2sam

# Fixed side inputs for the targets that need a second file (reference, BED, read-group list).
AUX="$FZ/aux"
mkdir -p "$AUX"
cp "$M/aux/rg.txt" "$M/aux/primers.bed" "$AUX/"
cp "$SRC/test/dat/mpileup.ref.fa" "$AUX/ref.fa"
"$FZ/samtools" faidx "$AUX/ref.fa"
# Indexed BAM for `samtools bedcov <fuzzed BED> fixed.bam`.
"$FZ/samtools" sort -O bam -o "$AUX/fixed.bam" "$SRC/test/dat/mpileup.1.sam" 2>/dev/null
"$FZ/samtools" index "$AUX/fixed.bam"

# 2) libFuzzer harness ported from the legacy integration (print_error), plus its standalone
#    reproducer.
$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o "$FZ/standalone_main.o"
HARN_INC="-I$FZ -I$HTSLIB_PREFIX/include"
HARN_LIBS="$FZ/libst.a $HTSLIB_PREFIX/lib/libhts.a $HTS_LIBS"
$CXX $SANITIZER_FLAGS $DEBUG_FLAGS $LIB_FUZZING_ENGINE $HARN_INC "$M/fuzz_print_error.cpp" \
    "$FZ/lsan_off.o" $HARN_LIBS -o "$M/fuzz_print_error"
$CXX $SANITIZER_FLAGS $DEBUG_FLAGS $HARN_INC "$M/fuzz_print_error.cpp" "$FZ/standalone_main.o" \
    "$FZ/lsan_off.o" $HARN_LIBS -o "$M/fuzz_print_error-standalone"

# 3) Test build with upstream's normal flags (no sanitizers, no -gdwarf-3) for mayhem/test.sh.
TS="$M/build-test"
sync_tree "$TS"
configure_tree "$TS" "-g -O2 $COVERAGE_FLAGS" "$COVERAGE_FLAGS" ""
make -C "$TS" -j"$MAYHEM_JOBS" samtools

echo "build.sh: OK"

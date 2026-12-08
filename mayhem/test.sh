#!/usr/bin/env bash
#
# mayhem/test.sh — RUN this repo's OWN functional test suite (already built by mayhem/build.sh).
# exit 0 = pass. EDIT per repo. PATCH-grade oracle: after an agent patches the source, the grader
# rebuilds (build.sh) then runs this. DELETE this file if the repo has no meaningful tests.
#
# IMPORTANT:
#  * Must assert BEHAVIOR/OUTPUT, not just exit status. The oracle has to check asserted values /
#    golden-output diffs / known-answer results — so a PATCH that "fixes" a bug by making the program
#    exit(0) (or any no-op) FAILS here. Running inputs and checking only "exit 0 / didn't crash" is
#    NOT a functional test (it's trivially reward-hackable) — use the project's real assertion suite.
#  * Do NOT build here — mayhem/build.sh already compiled the test suite (with the project's normal
#    flags). This script only RUNS the pre-built tests and reports counts. If the test runner is
#    missing, that's a build.sh bug — fail loudly rather than silently rebuilding.
#  * REQUIRED OUTPUT — a CTRF (https://ctrf.io) summary so Mayhem/the PATCH grader reads the counts:
#      - writes a CTRF JSON report to ${CTRF_REPORT:-$SRC/ctrf-report.json}, and
#      - prints a one-line `CTRF {...}` marker to stdout (same JSON, compact).
#    Only `results.summary` (with tests/passed/failed/pending/skipped/other) is required.
#    Use the emit_ctrf helper below; it computes tests = passed+failed+skipped and sets the exit
#    code (0 iff failed==0). Map your framework's output to passed/failed/skipped.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"   # build parallelism; env-overridable, falls back to nproc (use -j"$MAYHEM_JOBS")
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
# Writes a CTRF report (file + stdout `CTRF {...}` marker) and returns non-zero iff failed>0.
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

# Upstream's own regression suite: test/test.pl drives every samtools subcommand over the committed
# fixtures in test/ and compares the output against golden files (passed()/failed() per case).
# It runs against the normally-built mayhem/build-test/samtools (built by build.sh, not here).
TS="$SRC/mayhem/build-test"
: "${HTSLIB_PREFIX:=/opt/toolchains/deps/htslib-1.25}"
if [ ! -x "$TS/samtools" ] || [ ! -x "$TS/test/test.pl" ]; then
  echo "test.sh: $TS/samtools missing — run mayhem/build.sh first" >&2
  emit_ctrf "samtools-test.pl" 0 1 0
  exit 1
fi
log="$(mktemp)"
( cd "$TS" && REF_PATH=: perl test/test.pl --exec bgzip="$HTSLIB_PREFIX/bin/bgzip" ) >"$log" 2>&1
rc=$?
tail -n 12 "$log"
passed=$(sed -n 's/^ *passed *\.\. *\([0-9][0-9]*\)$/\1/p' "$log" | tail -1)
failed=$(sed -n 's/^ *failed *\.\. *\([0-9][0-9]*\)$/\1/p' "$log" | tail -1)
xfail=$(sed -n 's/^ *expected failure *\.\. *\([0-9][0-9]*\)$/\1/p' "$log" | tail -1)
xpass=$(sed -n 's/^ *unexpected pass *\.\. *\([0-9][0-9]*\)$/\1/p' "$log" | tail -1)
rm -f "$log"
# No summary (e.g. the binary was neutered and the script died) or too few cases ran: fail loudly.
if [ -z "$passed" ] || [ -z "$failed" ] || [ "$passed" -lt 900 ]; then
  echo "test.sh: test.pl produced no usable summary (rc=$rc, passed='${passed:-}')" >&2
  emit_ctrf "samtools-test.pl" "${passed:-0}" $(( ${failed:-0} + 1 )) 0
  exit 1
fi
[ "$rc" -eq 0 ] || failed=$(( failed > 0 ? failed : 1 ))
emit_ctrf "samtools-test.pl" "$passed" $(( failed + ${xpass:-0} )) "${xfail:-0}"

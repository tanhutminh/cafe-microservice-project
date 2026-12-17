#!/usr/bin/env bash
set -euo pipefail
unset CDPATH
helpers=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test-helpers.sh

work=""
cleanup() {
  rm -rf -- "$work"
}
trap cleanup EXIT
work=$(mktemp -d)

pass=0
fail=0

expect_suite() {
  local desc=$1 want_code=$2 want_out=$3 code=0
  {
    printf 'set -euo pipefail\nsource %q\n' "$helpers"
    cat
  } > "$work/suite.sh"
  printf '%s\n' "$want_out" > "$work/want"
  bash "$work/suite.sh" > "$work/out" 2> "$work/err" || code=$?
  if [ "$code" -eq "$want_code" ] && cmp -s "$work/want" "$work/out" && [ ! -s "$work/err" ]; then
    echo "ok - $desc"
    pass=$((pass + 1))
  else
    echo "FAIL - $desc"
    echo "    exit code: $code, expected: $want_code"
    diff "$work/want" "$work/out" | sed 's/^/    /' || true
    sed 's/^/    stderr: /' "$work/err"
    fail=$((fail + 1))
  fi
}

expect_suite "a suite whose checks all pass exits 0 and runs no diagnostic" 0 'ok - first
ok - second

2 passed, 0 failed' << 'EOS'
trap 'report_early_end "$?"' EXIT
check "first" true
check "second" true echo "this must not run"
finish
EOS

expect_suite "a failed check prints its diagnostic, stdout and stderr, indented under its FAIL line" 1 'ok - first
FAIL - second
    to stdout
    to stderr
ok - third

2 passed, 1 failed' << 'EOS'
diagnose() {
  echo "to stdout"
  echo "to stderr" >&2
}
check "first" true
check "second" false diagnose
check "third" true
finish
EOS

expect_suite "a failed last check, without a diagnostic, makes the suite exit 1" 1 'ok - first
FAIL - second

1 passed, 1 failed' << 'EOS'
check "first" true
check "second" false
finish
EOS

expect_suite "any result other than true counts as a failure" 1 'FAIL - empty
FAIL - yes

0 passed, 2 failed' << 'EOS'
check "empty" ""
check "yes" yes
finish
EOS

expect_suite "a diagnostic that fails, exits, prints nothing or lacks a final newline doesn't end the suite" 1 'FAIL - fails
    before
    after
FAIL - exits
    before
FAIL - prints nothing
FAIL - lacks a final newline
    no newline
ok - last

1 passed, 4 failed' << 'EOS'
fails() {
  echo before
  false
  echo after
  return 3
}
exits() {
  echo before
  exit 3
}
check "fails" false fails
check "exits" false exits
check "prints nothing" false true
check "lacks a final newline" false printf 'no newline'
check "last" true
finish
EOS

expect_suite "a diagnostic that reads stdin leaves the caller's input alone" 1 'FAIL - item 1
FAIL - item 2

0 passed, 2 failed' << 'EOS'
while read -r item; do
  check "item $item" false cat
done <<< $'1\n2'
finish
EOS

expect_suite "show labels every line, and prints the label and the text as they are" 0 'got: one
got: two
50%s: \n 100%
empty: ' << 'EOS'
show got $'one\ntwo'
show '50%s' '\n 100%'
show empty ""
EOS

expect_suite "show_diff prints what differs, or says that nothing does" 0 'same: as expected
--- expected calls
+++ actual calls
@@ -1,2 +1,2 @@
 one
-two
+three' << 'EOS'
show_diff same one one
show_diff calls $'one\ntwo' $'one\nthree'
EOS

expect_suite "a suite that ends early says so and keeps its exit code" 7 'ok - first
FAIL - second
ABORT - the suite ended before its summary, after 1 passed, 1 failed' << 'EOS'
trap 'report_early_end "$?"' EXIT
check "first" true
check "second" false
exit 7
EOS

expect_suite "a suite that ends early with exit code 0 exits 1 instead" 1 'ok - first
ABORT - the suite ended before its summary, after 1 passed, 0 failed' << 'EOS'
trap 'report_early_end "$?"' EXIT
check "first" true
exit 0
EOS

expect_suite "a suite that reaches its summary reports no early end" 1 'FAIL - first

0 passed, 1 failed' << 'EOS'
trap 'report_early_end "$?"' EXIT
check "first" false
finish
EOS

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]

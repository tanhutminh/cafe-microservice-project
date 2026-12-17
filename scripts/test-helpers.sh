#!/usr/bin/env bash

pass=0
fail=0
finished=false

# Counts and prints a result; on failure, runs the given command, if any, and indents its output.
check() {
  local desc=$1 ok=$2
  shift 2
  if [ "$ok" = "true" ]; then
    echo "ok - $desc"
    pass=$((pass + 1))
  else
    echo "FAIL - $desc"
    fail=$((fail + 1))
    if [ "$#" -gt 0 ]; then
      "$@" < /dev/null 2>&1 | awk '{ print "    " $0 }' || true
    fi
  fi
}

# Prints every line of the second argument, prefixed with the first argument and a colon.
show() {
  local line
  while IFS= read -r line; do
    printf '%s: %s\n' "$1" "$line"
  done <<< "$2"
}

# Prints a diff of the expected and the actual text, or says that they match.
show_diff() {
  if diff -u --label "expected $1" --label "actual $1" <(echo "$2") <(echo "$3"); then
    echo "$1: as expected"
  fi
}

# Marks the suite as finished, prints the totals, and returns non-zero if any check failed.
finish() {
  finished=true
  echo
  echo "$pass passed, $fail failed"
  [ "$fail" -eq 0 ]
}

# Unless finish has run, prints an ABORT line with the counts and turns exit code 0 into 1.
report_early_end() {
  [ "$finished" != true ] || return 0
  echo "ABORT - the suite ended before its summary, after $pass passed, $fail failed"
  [ "$1" -ne 0 ] || exit 1
}

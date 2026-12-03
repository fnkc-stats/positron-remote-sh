#!/usr/bin/env bats
# server/lib/core.sh on_exit: the one EXIT trap, shared by libraries and scripts.

setup() {
  load '../helpers/common'
  setup_fakes logger
  fake_reply -- logger
  SCRIPT="$BATS_TEST_TMPDIR/script.sh"
  OUT="$BATS_TEST_TMPDIR/out"
  export OUT
}

# script <body>: a small script that sources core.sh, then runs <body>.
script() {
  printf '#!/usr/bin/env bash\nsource %q\n%s\n' "$FNKC_LIB/core.sh" "$1" >"$SCRIPT"
  chmod +x "$SCRIPT"
}

@test "on_exit: every handler runs, last registered first, and the exit status stays" {
  script 'a() { echo "a $ON_EXIT_STATUS" >>"$OUT"; }
b() { echo "b $ON_EXIT_STATUS" >>"$OUT"; }
on_exit a
on_exit b
exit 3'
  run "$SCRIPT"
  assert_status 3
  [[ "$(cat -- "$OUT")" == $'b 3\na 3' ]]
}

@test "on_exit: a failing or dying handler does not skip the others or change the status" {
  script 'a() { echo a >>"$OUT"; }
fails() { false; echo "not reached" >>"$OUT"; }
dies() { die "handler broke"; }
on_exit a
on_exit fails
on_exit dies
echo body'
  FNKC_LOG=stderr run "$SCRIPT"
  assert_status 0
  assert_output_contains 'handler broke'
  [[ "$(cat -- "$OUT")" == a ]]
}

@test "on_exit: a die in the script still runs the handlers with its status" {
  script 'a() { echo "a $ON_EXIT_STATUS" >>"$OUT"; }
on_exit a
die_status 7 stop'
  FNKC_LOG=stderr run "$SCRIPT"
  assert_status 7
  [[ "$(cat -- "$OUT")" == 'a 7' ]]
}

@test "on_exit: a handler registered twice runs once" {
  script 'a() { echo a >>"$OUT"; }
on_exit a
on_exit a'
  run "$SCRIPT"
  assert_status 0
  [[ "$(cat -- "$OUT")" == a ]]
}

@test "on_exit: a subshell's handlers run at its exit only, never the parent's twice" {
  script 'parent() { echo parent >>"$OUT"; }
child() { echo child >>"$OUT"; }
on_exit parent
( on_exit child; exit 4 ) || echo "sub $?" >>"$OUT"
x="$(echo inner)"
echo "$x" >>"$OUT"'
  run "$SCRIPT"
  assert_status 0
  [[ "$(cat -- "$OUT")" == $'child\nsub 4\ninner\nparent' ]]
}

@test "on_exit: a signal turned into exit runs the handlers" {
  script 'a() { echo "a $ON_EXIT_STATUS" >>"$OUT"; }
on_exit a
trap "exit 143" TERM
kill -TERM "$$"
echo "not reached" >>"$OUT"'
  run "$SCRIPT"
  assert_status 143
  [[ "$(cat -- "$OUT")" == 'a 143' ]]
}

@test "on_exit: an unknown function is refused" {
  script 'on_exit no_such_function; echo "not reached"'
  FNKC_LOG=stderr run "$SCRIPT"
  assert_status 1
  assert_output_contains "on_exit: no function 'no_such_function'"
  [[ "$output" != *"not reached"* ]]
}

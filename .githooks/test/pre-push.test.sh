#!/usr/bin/env bash
set -euo pipefail

git_env=$(git rev-parse --local-env-vars) || exit 1
# shellcheck disable=SC2086
unset $git_env
unset GIT_TEMPLATE_DIR CDPATH
test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$test_dir/../.." && pwd)
hook=$repo/.githooks/pre-push

# shellcheck source=scripts/test-helpers.sh
source "$repo/scripts/test-helpers.sh"

work=""
cleanup() {
  local code=$?
  rm -rf -- "$work" || true
  report_early_end "$code"
}
trap cleanup EXIT
work=$(mktemp -d)
fakes=$work/fakes
export FAKE_STATE=$work/state
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null

mkdir "$fakes"
cat > "$fakes/mvn" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "${PWD##*/}" "$@" > "$FAKE_STATE/mvn"
exit "${FAKE_MVN:-0}"
EOF
cat > "$fakes/npm" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "${PWD##*/}" "$@" > "$FAKE_STATE/npm"
exit "${FAKE_NPM:-0}"
EOF
chmod +x "$fakes/mvn" "$fakes/npm"
export PATH="$fakes:$PATH"
for tool in mvn npm; do
  resolved=$(type -P "$tool") || resolved=""
  if [ "$resolved" != "$fakes/$tool" ]; then
    echo "ABORT - fake $tool does not shadow the real one (resolved: ${resolved:-nothing})" >&2
    exit 1
  fi
done

show_mode() {
  show "git ls-files" "${index_entry:-nothing}"
  show stderr "$(cat "$work/err")"
}
index_entry=$(cd "$repo" && git ls-files -s .githooks/pre-push 2> "$work/err") || true
[ "${index_entry%% *}" = "100755" ] && executable=true || executable=false
check "git records pre-push as executable (100755), so Git runs it on Linux and macOS" "$executable" show_mode

remote=$work/remote.git
git init -q --bare "$remote"
git init -q "$work/repo"
cd "$work/repo"
git config user.name pre-push-test
git config user.email pre-push-test@localhost
mkdir .githooks backend frontend
cp "$hook" .githooks/
echo one > file.txt
git add .
git commit -q -m fixture
git config core.hooksPath .githooks

branch=""

push() {
  branch=$1
  rm -rf "$FAKE_STATE"
  mkdir "$FAKE_STATE"
  code=0
  out=$(git push "$remote" "HEAD:refs/heads/$branch" < /dev/null 2>&1) || code=$?
}

calls() {
  cat "$FAKE_STATE/$1" 2> /dev/null || echo "not called"
}

show_push() {
  show "expected" "$*"
  show "exit code" "$code"
  show "branches on the remote" "$(git -C "$remote" branch --list)"
  show output "$out"
}

expect() {
  local desc=$1 result=$2 ok=true pushed=false text
  shift 2
  if git -C "$remote" show-ref --verify --quiet "refs/heads/$branch"; then
    pushed=true
  fi
  if [ "$result" = passed ]; then
    [ "$code" -eq 0 ] && [ "$pushed" = true ] || ok=false
  else
    [ "$code" -ne 0 ] && [ "$pushed" = false ] || ok=false
  fi
  for text in "$@"; do
    case "$text" in
      !*) [[ $out != *"${text#!}"* ]] || ok=false ;;
      *) [[ $out == *"$text"* ]] || ok=false ;;
    esac
  done
  check "$desc" "$ok" show_push "$result" "$@"
}

expect_suites_ran() {
  local desc=$1 want got ok=true
  want=$(printf '%s\n' backend -q test frontend run test:coverage --silent)
  got=$(calls mvn; calls npm)
  [ "$got" = "$want" ] || ok=false
  check "$desc" "$ok" show_diff "calls of mvn and npm" "$want" "$got"
}

backend_failed="backend tests FAILED"
frontend_failed="frontend tests FAILED"
aborted="Push aborted"

push both-pass
expect "a push goes through when both suites pass" passed "!FAILED" "!$aborted"
expect_suites_ran "the hook runs the backend and the frontend suite"

FAKE_MVN=1 push backend-fails
expect "a backend test failure blocks the push" blocked "$backend_failed" "!$frontend_failed" "$aborted" "commit any code changes"
expect_suites_ran "the frontend suite still runs after a backend failure"

FAKE_NPM=1 push frontend-fails
expect "a frontend test failure blocks the push" blocked "!$backend_failed" "$frontend_failed" "$aborted" "commit any code changes"

FAKE_MVN=1 FAKE_NPM=1 push both-fail
expect "failures in both suites are both reported" blocked "$backend_failed" "$frontend_failed" "$aborted" "commit any code changes"

cd "$work"
finish

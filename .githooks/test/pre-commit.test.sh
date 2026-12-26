#!/usr/bin/env bash
set -euo pipefail

git_env=$(git rev-parse --local-env-vars) || exit 1
# shellcheck disable=SC2086
unset $git_env
unset GIT_TEMPLATE_DIR CDPATH MSYS_NO_PATHCONV
test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$test_dir/../.." && pwd)
hook=$repo/.githooks/pre-commit
workflow=.github/workflows/backend-ci.yml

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
marker=SECRET-MARKER

image_re='ghcr\.io/gitleaks/gitleaks:[^@[:space:]]+@sha256:[0-9a-f]{64}'
image=$(grep -oE "$image_re" "$repo/$workflow" || true)
if [ "$(grep -c . <<< "$image")" -ne 1 ]; then
  echo "ABORT - expected exactly 1 gitleaks image in $workflow" >&2
  exit 1
fi

mkdir "$fakes"
cat > "$fakes/docker" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "MSYS_NO_PATHCONV=${MSYS_NO_PATHCONV:-}" "$@" > "$FAKE_STATE/docker"
if [ -n "${FAKE_DOCKER:-}" ]; then
  echo "fake docker: failed" >&2
  exit "$FAKE_DOCKER"
fi
unset $(git rev-parse --local-env-vars)
mount=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -v) mount=$2; shift ;;
    -e) export "${2?}"; shift ;;
  esac
  shift
done
cd "${mount%:/repo:ro}"
added=$(git diff --cached -U0 | grep '^+' || true)
if [[ $added == *SECRET-MARKER* ]]; then
  echo "fake gitleaks: leaks found"
  exit 2
fi
EOF
cat > "$fakes/mvn" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "${PWD##*/}" "$@" > "$FAKE_STATE/mvn"
exit "${FAKE_MVN:-0}"
EOF
chmod +x "$fakes/docker" "$fakes/mvn"
export PATH="$fakes:$PATH"
for tool in docker mvn; do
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
index_entry=$(cd "$repo" && git ls-files -s .githooks/pre-commit 2> "$work/err") || true
[ "${index_entry%% *}" = "100755" ] && executable=true || executable=false
check "git records pre-commit as executable (100755), so Git runs it on Linux and macOS" "$executable" show_mode

pristine=$work/pristine
mkdir -p "$pristine/.githooks" "$pristine/.github/workflows" "$pristine/backend" \
  "$pristine/frontend/src" "$pristine/frontend/node_modules/.bin"
cp "$hook" "$pristine/.githooks/"
cp "$repo/$workflow" "$pristine/$workflow"
cat > "$pristine/frontend/node_modules/.bin/prettier" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FAKE_STATE/prettier"
exit "${FAKE_PRETTIER:-0}"
EOF
chmod +x "$pristine/frontend/node_modules/.bin/prettier"
echo node_modules > "$pristine/.gitignore"
echo one > "$pristine/file.txt"
echo one > "$pristine/backend/other.txt"
echo one > "$pristine/frontend/src/unstaged.ts"
echo "$marker" > "$pristine/old-secret.txt"
git -C "$pristine" init -q
git -C "$pristine" config user.name pre-commit-test
git -C "$pristine" config user.email pre-commit-test@localhost
git -C "$pristine" add .
git -C "$pristine" commit -q -m fixture
git -C "$pristine" config core.hooksPath .githooks

cases=0
dir=""

fresh() {
  cases=$((cases + 1))
  dir=$work/case-$cases
  cp -R "$pristine" "$dir"
  cd "$dir"
}

commit() {
  rm -rf "$FAKE_STATE"
  mkdir "$FAKE_STATE"
  head_before=$(git rev-parse HEAD)
  code=0
  out=$(git commit -m case "$@" < /dev/null 2>&1) || code=$?
  head_after=$(git rev-parse HEAD)
}

calls() {
  cat "$FAKE_STATE/$1" 2> /dev/null || echo "not called"
}

show_commit() {
  show "expected" "$*"
  show "exit code" "$code"
  show output "$out"
}

expect() {
  local desc=$1 result=$2 ok=true text
  shift 2
  if [ "$result" = passed ]; then
    [ "$code" -eq 0 ] && [ "$head_before" != "$head_after" ] || ok=false
  else
    [ "$code" -ne 0 ] && [ "$head_before" = "$head_after" ] || ok=false
  fi
  for text in "$@"; do
    case "$text" in
      !*) [[ $out != *"${text#!}"* ]] || ok=false ;;
      *) [[ $out == *"$text"* ]] || ok=false ;;
    esac
  done
  check "$desc" "$ok" show_commit "$result" "$@"
}

expect_calls() {
  local desc=$1 name=$2 want=$3 got ok=true
  got=$(calls "$name")
  [ "$got" = "$want" ] || ok=false
  check "$desc" "$ok" show_diff "calls of $name" "$want" "$got"
}

secret="FOUND A POSSIBLE SECRET"
not_run="COULD NOT RUN"
bypass="git commit --no-verify"
backend_failed="backend formatting check FAILED"
frontend_failed="frontend formatting check FAILED"

fresh
echo two >> file.txt
git add file.txt
commit
expect "a clean change is committed" passed "!aborted" "!FAILED"
root=$(git rev-parse --show-toplevel)
expect_calls "gitleaks scans the staged changes with the workflow's image" docker \
  "$(printf '%s\n' MSYS_NO_PATHCONV=1 run --rm -v "$root:/repo:ro" -w /repo \
    -e GIT_INDEX_FILE=.git/index \
    -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=color.diff -e GIT_CONFIG_VALUE_0=false "$image" \
    git --pre-commit --staged --redact --verbose --no-banner --exit-code 2)"
expect_calls "Spotless checks the backend" mvn "$(printf '%s\n' backend -q spotless:check)"
expect_calls "Prettier does not run without a staged frontend file" prettier "not called"

fresh
echo "$marker" >> file.txt
git add file.txt
commit
expect "a staged secret blocks the commit, without a bypass hint" blocked "$secret" "!$not_run" "!$bypass"

fresh
echo "$marker" >> file.txt
commit -a
expect "a secret blocks git commit -a" blocked "$secret" "!$bypass"

fresh
echo "$marker" >> file.txt
commit file.txt
expect "a secret blocks git commit <path>" blocked "$secret" "!$bypass"

fresh
echo "$marker" >> file.txt
cd backend
commit -a
expect "a secret blocks a commit from a subdirectory" blocked "$secret" "!$bypass"

fresh
echo "$marker" >> file.txt
echo two >> backend/other.txt
git add backend/other.txt
commit
expect "a secret that is not staged does not block the commit" passed "!$secret"

fresh
git rm -q old-secret.txt
commit
expect "removing a secret does not block the commit" passed "!$secret"

fresh
cp .git/index ../outside-index
echo two >> file.txt
GIT_INDEX_FILE=../outside-index commit -a
expect "an index outside the checkout blocks the commit" blocked \
  "can't read the index" "$not_run" "$bypass" "!$secret"
expect_calls "gitleaks does not run with an index outside the checkout" docker "not called"

fresh
git worktree add -q -b linked "$dir-linked"
cd "$dir-linked"
echo two >> file.txt
commit -a
expect "a commit in a linked worktree is blocked" blocked \
  "can't read the index" "separate clone" "$not_run" "$bypass" "!$secret"

for status in 1 125; do
  fresh
  echo two >> file.txt
  FAKE_DOCKER=$status commit -a
  expect "a commit is blocked when docker exits with $status" blocked "$not_run" "$bypass" "!$secret"
done

fresh
grep -vE "$image_re" "$pristine/$workflow" > "$workflow"
commit -a
expect "a commit is blocked when the workflow has no gitleaks image" blocked \
  "expected exactly one gitleaks image" "$not_run" "$bypass"
expect_calls "gitleaks does not run without an image" docker "not called"

fresh
echo "# $image" >> "$workflow"
commit -a
expect "a commit is blocked when the workflow has two gitleaks images" blocked \
  "expected exactly one gitleaks image" "$not_run" "$bypass"

fresh
echo two >> file.txt
FAKE_MVN=1 commit -a
expect "a Spotless failure blocks the commit" blocked \
  "$backend_failed" "git add" "$bypass" "!$frontend_failed" "!$secret" "!$not_run"

fresh
echo "$marker" >> file.txt
FAKE_MVN=1 commit -a
expect "a secret and a Spotless failure are both reported, without a bypass hint" blocked \
  "$secret" "$backend_failed" "!$bypass"

fresh
for file in a.ts b.html c.scss d.md untracked.ts; do
  echo one > "frontend/src/$file"
done
echo two > frontend/src/unstaged.ts
echo one > frontend/outside.ts
git add frontend/outside.ts frontend/src/a.ts frontend/src/b.html frontend/src/c.scss frontend/src/d.md
FAKE_PRETTIER=1 commit
expect "a Prettier failure blocks the commit" blocked \
  "$frontend_failed" "git add" "$bypass" "!$backend_failed" "!$secret" "!$not_run"
expect_calls "Prettier checks only the staged .ts, .html and .scss files under frontend/src/" prettier \
  "$(printf '%s\n' --check src/a.ts src/b.html src/c.scss)"
commit
expect "the same files are committed when Prettier passes" passed "!FAILED"
echo two >> frontend/src/a.ts
git add frontend/src/a.ts
git rm -q frontend/src/b.html
git mv frontend/src/c.scss frontend/src/e.scss
commit
expect "modified, deleted and renamed files are committed" passed "!FAILED"
expect_calls "Prettier checks modified and renamed files, not deleted ones" prettier \
  "$(printf '%s\n' --check src/a.ts src/e.scss)"

fresh
rm frontend/node_modules/.bin/prettier
echo one > frontend/src/a.ts
git add frontend/src/a.ts
commit
expect "a missing Prettier blocks the commit and points to npm install" blocked \
  "$frontend_failed" "npm install" "$bypass" "!$backend_failed" "!$secret"

cd "$work"
finish

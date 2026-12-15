#!/usr/bin/env bash
# Tests for docker/postgres-init/init-db.sh. With a fake psql, the suite checks the script's guards
# and its psql calls. In throwaway containers of docker-compose.yml's Postgres image, it checks the
# roles and databases the script creates.
# Needs Docker. Run directly: `bash docker/test/init-db.test.sh`.
set -euo pipefail

git_env=$(git rev-parse --local-env-vars) || exit 1
# shellcheck disable=SC2086
unset $git_env
export MSYS_NO_PATHCONV=1
unset CDPATH
test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$test_dir/../.." && pwd)
init_dir=$repo/docker/postgres-init
script=$init_dir/init-db.sh
compose=$repo/docker-compose.yml

pass=0
fail=0

check() {
  local desc=$1 ok=$2
  if [ "$ok" = "true" ]; then
    echo "ok - $desc"
    pass=$((pass + 1))
  else
    echo "FAIL - $desc"
    fail=$((fail + 1))
  fi
}

work=""
containers=()
cleanup() {
  if [ "${#containers[@]}" -gt 0 ]; then
    docker rm -f -v "${containers[@]}" > /dev/null 2>&1 || true
  fi
  rm -rf -- "$work"
}
trap cleanup EXIT
work=$(mktemp -d)
fakes=$work/fakes
state=$work/state
mkdir "$fakes"

if ! docker info > /dev/null 2>&1; then
  echo "ABORT - docker is not available" >&2
  exit 1
fi

e_acute=$'\303\251'
if [ "$(LC_ALL=C.UTF-8 bash -c 'v=$1; echo "${#v}"' _ "$e_acute")" != 1 ]; then
  echo "ABORT - bash does not count characters under LC_ALL=C.UTF-8" >&2
  exit 1
fi

image_re='^ *image: (postgres:[^[:space:]]+@sha256:[0-9a-f]{64})$'
image_lines=$(grep -cE "$image_re" "$compose" || true)
if [ "$image_lines" -ne 1 ]; then
  echo "ABORT - expected exactly 1 postgres image line in $compose, found $image_lines" >&2
  exit 1
fi
image=$(sed -nE "s/$image_re/\1/p" "$compose")

hc_re='^ *test: \["CMD-SHELL", "(psql .*)"\]$'
healthcheck_lines=$(grep -cE "$hc_re" "$compose" || true)
if [ "$healthcheck_lines" -ne 1 ]; then
  echo "ABORT - expected exactly 1 postgres healthcheck line in $compose, found $healthcheck_lines" >&2
  exit 1
fi
healthcheck=$(sed -nE "s/$hc_re/\1/p" "$compose" | sed -e 's/\\"/"/g' -e 's/\$\$/$/g')

cat > "$fakes/psql" << 'EOF'
#!/usr/bin/env bash
{ printf '%s|' "$#" "$@"; echo; } >> "$FAKE_STATE/psql-calls"
printf '%s\n' "${password-UNSET}" >> "$FAKE_STATE/psql-passwords"
cat > /dev/null
EOF
chmod +x "$fakes/psql"

resolved=$(PATH="$fakes:$PATH" type -P psql) || resolved=""
if [ "$resolved" != "$fakes/psql" ]; then
  echo "ABORT - fake psql does not shadow the real one (resolved: ${resolved:-nothing})" >&2
  exit 1
fi

mode=$(cd "$repo" && git ls-files -s docker/postgres-init/init-db.sh | cut -d' ' -f1)
[ "$mode" = "100755" ] && executable=true || executable=false
check "git records init-db.sh as executable (100755), so the image runs it rather than sourcing it" "$executable"

services=(AUTH MENU ORDER INVENTORY REPORT)
dbs=(auth_db menu_db order_db inventory_db report_db)
guarded=()
for service in "${services[@]}"; do
  guarded+=("${service}_SERVICE_DB_USERNAME" "${service}_SERVICE_DB_PASSWORD")
done

run_guard_case() {
  rm -rf -- "$state"
  mkdir "$state"
  : > "$state/psql-calls"
  : > "$state/psql-passwords"
  rc=0
  env -i PATH="$fakes:$PATH" FAKE_STATE="$state" "$@" bash "$script" > /dev/null 2> "$work/err" || rc=$?
}

all_set=(POSTGRES_USER=postgres)
for service in "${services[@]}"; do
  lower=${service,,}
  all_set+=("${service}_SERVICE_DB_USERNAME=${lower}_user" "${service}_SERVICE_DB_PASSWORD=${lower}_pw")
done

run_guard_case "${all_set[@]}"
expected_calls=""
expected_passwords=""
for i in "${!services[@]}"; do
  lower=${services[i],,}
  expected_calls+="8|-v|ON_ERROR_STOP=1|--username|postgres|-v|db=${dbs[i]}|-v|role=${lower}_user|"$'\n'
  expected_passwords+="${lower}_pw"$'\n'
done
[ "$rc" -eq 0 ] && [ "$(cat "$state/psql-calls")"$'\n' = "$expected_calls" ] \
  && all_set_calls=true || all_set_calls=false
check "with every variable set, psql runs once per service, with its database and role as psql variables" "$all_set_calls"

[ "$(cat "$state/psql-passwords")"$'\n' = "$expected_passwords" ] && password_env=true || password_env=false
check "each password reaches psql through its environment, not its arguments" "$password_env"

for var in "${guarded[@]}"; do
  for how in unset empty; do
    args=()
    for kv in "${all_set[@]}"; do
      [ "${kv%%=*}" = "$var" ] || args+=("$kv")
    done
    [ "$how" = "empty" ] && args+=("$var=")
    run_guard_case "${args[@]}"
    [ "$rc" -ne 0 ] && grep -qF "$var: must be set to a non-empty value in .env" "$work/err" \
      && [ ! -s "$state/psql-calls" ] && guarded_ok=true || guarded_ok=false
    check "$var $how: the script exits non-zero naming it, before running psql" "$guarded_ok"
  done
done

too_long="must be at most 63 bytes long in .env"
reserved="must not start with pg_ or be public or none in .env"

run_username_case() {
  local var=$1 value=$2 kv args=(LC_ALL=C.UTF-8)
  for kv in "${all_set[@]}"; do
    [ "${kv%%=*}" = "$var" ] || args+=("$kv")
  done
  args+=("$var=$value")
  run_guard_case "${args[@]}"
}

refused() {
  [ "$rc" -ne 0 ] && grep -qF "$1: $2" "$work/err" && [ ! -s "$state/psql-calls" ]
}

accepted() {
  [ "$rc" -eq 0 ] && [ "$(wc -l < "$state/psql-calls")" -eq 5 ]
}

a54=$(printf 'a%.0s' {1..54})
a61=$(printf 'a%.0s' {1..61})
a62=$(printf 'a%.0s' {1..62})
a63=$(printf 'a%.0s' {1..63})
a64=$(printf 'a%.0s' {1..64})

for service in "${services[@]}"; do
  var=${service}_SERVICE_DB_USERNAME
  run_username_case "$var" "$a64"
  refused "$var" "$too_long" && ok=true || ok=false
  check "$var of 64 bytes: the script exits non-zero naming it, before running psql" "$ok"
done

run_username_case AUTH_SERVICE_DB_USERNAME "$a63"
accepted && ok=true || ok=false
check "a username of 63 bytes is accepted" "$ok"

run_username_case AUTH_SERVICE_DB_USERNAME "$a62$e_acute"
refused AUTH_SERVICE_DB_USERNAME "$too_long" && ok=true || ok=false
check "a username of 63 characters but 64 bytes is refused, since the script counts bytes" "$ok"

run_username_case AUTH_SERVICE_DB_USERNAME "$a61$e_acute"
accepted && ok=true || ok=false
check "a username of 63 bytes ending in a 2-byte character is accepted" "$ok"

for service in "${services[@]}"; do
  var=${service}_SERVICE_DB_USERNAME
  for value in pg_ pg_x public none; do
    run_username_case "$var" "$value"
    refused "$var" "$reserved" && ok=true || ok=false
    check "$var=$value: the script exits non-zero naming it, before running psql" "$ok"
  done
done

for value in PG_x pgx xpg_ NONE nonex publicx; do
  run_username_case AUTH_SERVICE_DB_USERNAME "$value"
  accepted && ok=true || ok=false
  check "username $value is accepted: Postgres reserves only lower-case pg_..., public and none" "$ok"
done

declare -A base_env=(
  [POSTGRES_USER]=postgres
  [POSTGRES_PASSWORD]=superpw
  [AUTH_SERVICE_DB_USERNAME]=Auth
  [AUTH_SERVICE_DB_PASSWORD]="it's a \$HOME \`x\` \\ s3cr3t"
  [MENU_SERVICE_DB_USERNAME]=menu-svc
  [MENU_SERVICE_DB_PASSWORD]='menu"s3cr3t'
  [ORDER_SERVICE_DB_USERNAME]=order
  [ORDER_SERVICE_DB_PASSWORD]='order s3cr3t'
  [INVENTORY_SERVICE_DB_USERNAME]="inv svc$a54$e_acute"
  [INVENTORY_SERVICE_DB_PASSWORD]="inv's3cr3t"
  [REPORT_SERVICE_DB_USERNAME]='Rep"ort'
  [REPORT_SERVICE_DB_PASSWORD]='report\s3cr3t'
)

start_container() {
  local name=$1 key kv
  shift
  local -A vars=()
  for key in "${!base_env[@]}"; do
    vars[$key]=${base_env[$key]}
  done
  for kv in "$@"; do
    vars[${kv%%=*}]=${kv#*=}
  done
  local env_args=() e_args=()
  for key in "${!vars[@]}"; do
    env_args+=("$key=${vars[$key]}")
    e_args+=(-e "$key")
  done
  containers+=("$name")
  env "${env_args[@]}" docker create --pull missing --name "$name" --tmpfs /var/lib/postgresql \
    "${e_args[@]}" "$image" > /dev/null
  tar -C "$init_dir" --mode=755 --owner=0 --group=0 -cf - init-db.sh \
    | docker cp - "$name:/docker-entrypoint-initdb.d"
  docker start "$name" > /dev/null
}

running() {
  [ "$(docker inspect -f '{{.State.Running}}' "$1")" = "true" ]
}

ready() {
  docker exec "$1" sh -c "$healthcheck" > /dev/null 2>&1
}

wait_ready() {
  while :; do
    ready "$1" && return 0
    running "$1" || return 1
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 1
  done
}

wait_stopped() {
  while :; do
    if ! running "$1"; then
      exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$1")
      return 0
    fi
    ready "$1" && { exit_code=""; return 1; }
    [ "$SECONDS" -lt "$deadline" ] || { exit_code=""; return 1; }
    sleep 1
  done
}

login() {
  rc=0
  out=$(PGUSER=$2 PGPASSWORD=$3 PGDATABASE=$4 SQL=$5 \
    docker exec -e PGUSER -e PGPASSWORD -e PGDATABASE -e SQL "$1" \
    sh -c 'set -- $(hostname -i); psql -h "$1" -Atc "$SQL"' 2>&1) || rc=$?
}

password_logged() {
  grep -qF s3cr3t <<< "$(docker logs "$1" 2>&1)"
}

log_has() {
  for _ in 1 2 3 4 5; do
    grep -qF "$2" <<< "$(docker logs "$1" 2>&1)" && return 0
    sleep 1
  done
  return 1
}

show_log() {
  echo "--- last 40 lines of $1's log:" >&2
  docker logs --tail 40 "$1" >&2 || true
}

show_got() {
  local lines
  mapfile -t lines <<< "$1"
  printf '    got: %s\n' "${lines[@]}" >&2
}

prefix=init-db-test-$$
odd=$prefix-odd
duplicate=$prefix-duplicate
superuser=$prefix-superuser
start_container "$odd"
start_container "$duplicate" "ORDER_SERVICE_DB_USERNAME=${base_env[MENU_SERVICE_DB_USERNAME]}"
start_container "$superuser" "REPORT_SERVICE_DB_USERNAME=${base_env[POSTGRES_USER]}"
deadline=$((SECONDS + 60))

wait_ready "$odd" && odd_ready=true || odd_ready=false
[ "$odd_ready" = true ] || show_log "$odd"
check "odd names and passwords: the script runs to the end and the compose healthcheck query passes" "$odd_ready"

logins_ok=true
for i in "${!services[@]}"; do
  user=${base_env[${services[i]}_SERVICE_DB_USERNAME]}
  login "$odd" "$user" "${base_env[${services[i]}_SERVICE_DB_PASSWORD]}" "${dbs[i]}" "SELECT current_user"
  [ "$rc" -eq 0 ] && [ "$out" = "$user" ] || { logins_ok=false; show_got "$user (exit $rc): $out"; }
done
check "each role logs in to its database with its name and password exactly as written" "$logins_ok"

owners_expected=""
for i in "${!services[@]}"; do
  owners_expected+="${dbs[i]}|${base_env[${services[i]}_SERVICE_DB_USERNAME]}"$'\n'
done
owners=$(docker exec "$odd" psql -U "${base_env[POSTGRES_USER]}" -d postgres -Atc \
  "SELECT datname || '|' || pg_get_userbyid(datdba) FROM pg_database WHERE datname LIKE '%\_db' ORDER BY oid" 2>&1) || true
[ "$owners"$'\n' = "$owners_expected" ] && owners_ok=true || owners_ok=false
[ "$owners_ok" = true ] || show_got "$owners"
check "each database is owned by its role" "$owners_ok"

login "$odd" Auth wrong auth_db "SELECT 1"
[ "$rc" -ne 0 ] && grep -qF 'password authentication failed for user "Auth"' <<< "$out" \
  && wrong_password_refused=true || wrong_password_refused=false
[ "$wrong_password_refused" = true ] || show_got "$out"
check "a wrong password is refused" "$wrong_password_refused"

login "$odd" auth "${base_env[AUTH_SERVICE_DB_PASSWORD]}" auth_db "SELECT 1"
[ "$rc" -ne 0 ] && grep -qF 'password authentication failed for user "auth"' <<< "$out" \
  && log_has "$odd" 'Role "auth" does not exist.' \
  && lowercase_refused=true || lowercase_refused=false
[ "$lowercase_refused" = true ] || { show_got "$out"; show_log "$odd"; }
check "the lower-cased name of a mixed-case role is a different, missing role" "$lowercase_refused"

login "$odd" menu-svc "${base_env[MENU_SERVICE_DB_PASSWORD]}" auth_db "SELECT 1"
[ "$rc" -ne 0 ] && grep -qF 'User does not have CONNECT privilege' <<< "$out" \
  && cross_db_refused=true || cross_db_refused=false
[ "$cross_db_refused" = true ] || show_got "$out"
check "a service's role can't connect to another service's database" "$cross_db_refused"

login "$odd" 'Rep"ort' "${base_env[REPORT_SERVICE_DB_PASSWORD]}" report_db \
  "CREATE TABLE init_db_test (id int); SELECT 'created'"
[ "$rc" -eq 0 ] && [ "$out" = "$(printf 'CREATE TABLE\ncreated')" ] \
  && owner_creates=true || owner_creates=false
[ "$owner_creates" = true ] || show_got "$out"
check "a role can create a table in its own database, as its Flyway migrations do" "$owner_creates"

! password_logged "$odd" && odd_quiet=true || odd_quiet=false
check "odd names and passwords: no service password appears in the container's log" "$odd_quiet"

wait_stopped "$duplicate" && [ "$exit_code" != "0" ] \
  && log_has "$duplicate" 'role "menu-svc" already exists' \
  && duplicate_fails=true || duplicate_fails=false
[ "$duplicate_fails" = true ] || { show_got "exit code: ${exit_code:-none}"; show_log "$duplicate"; }
check "two services with the same username: the script fails with \"already exists\"" "$duplicate_fails"

! password_logged "$duplicate" && duplicate_quiet=true || duplicate_quiet=false
check "two services with the same username: no service password appears in the container's log" "$duplicate_quiet"

wait_stopped "$superuser" && [ "$exit_code" != "0" ] \
  && log_has "$superuser" 'role "postgres" already exists' \
  && superuser_fails=true || superuser_fails=false
[ "$superuser_fails" = true ] || { show_got "exit code: ${exit_code:-none}"; show_log "$superuser"; }
check "a service username equal to DB_USERNAME: the script fails with \"already exists\"" "$superuser_fails"

! password_logged "$superuser" && superuser_quiet=true || superuser_quiet=false
check "a service username equal to DB_USERNAME: no service password appears in the container's log" "$superuser_quiet"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]

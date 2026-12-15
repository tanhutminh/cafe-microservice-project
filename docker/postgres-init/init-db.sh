#!/bin/bash
set -e

: "${AUTH_SERVICE_DB_USERNAME:?must be set to a non-empty value in .env}"
: "${AUTH_SERVICE_DB_PASSWORD:?must be set to a non-empty value in .env}"
: "${MENU_SERVICE_DB_USERNAME:?must be set to a non-empty value in .env}"
: "${MENU_SERVICE_DB_PASSWORD:?must be set to a non-empty value in .env}"
: "${ORDER_SERVICE_DB_USERNAME:?must be set to a non-empty value in .env}"
: "${ORDER_SERVICE_DB_PASSWORD:?must be set to a non-empty value in .env}"
: "${INVENTORY_SERVICE_DB_USERNAME:?must be set to a non-empty value in .env}"
: "${INVENTORY_SERVICE_DB_PASSWORD:?must be set to a non-empty value in .env}"
: "${REPORT_SERVICE_DB_USERNAME:?must be set to a non-empty value in .env}"
: "${REPORT_SERVICE_DB_PASSWORD:?must be set to a non-empty value in .env}"

check_username() {
  local name=$1 value=${!1} LC_ALL=C
  if [ "${#value}" -gt 63 ]; then
    echo "$name: must be at most 63 bytes long in .env" >&2
    exit 1
  fi
  case $value in
    pg_* | public | none)
      echo "$name: must not start with pg_ or be public or none in .env" >&2
      exit 1
      ;;
  esac
}

for service in AUTH MENU ORDER INVENTORY REPORT; do
  check_username "${service}_SERVICE_DB_USERNAME"
done

# Each service gets its own login role that owns its own database and, apart
# from the bootstrap superuser, is the only role allowed to connect to it.
# Postgres itself then refuses a service's role a connection to another
# service's database ("permission denied for database"), so Database per
# Service doesn't rest on convention alone. CREATE DATABASE ... OWNER makes the
# role the owner of the public schema too (Postgres 15+'s pg_database_owner),
# so each service's own Flyway migrations can create their tables in it.
create_service_db() {
  local db="$1"
  local role="$2"
  local password="$3"
  # Quoting the heredoc's delimiter ('EOSQL') stops the shell from expanding anything in it.
  # psql fills in each value and quotes it. :"db" and :"role" become quoted identifiers, which
  # keep their case and may hold any character, up to 63 bytes. :'password' becomes a string
  # literal. The password reaches psql through its environment, not its command line. Any user on
  # the Docker host can read a process's command line, with ps for example. Only the process's own
  # user and root can read its environment. log_min_error_statement keeps a failed statement, and
  # the password in it, out of the server log.
  password="$password" psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" -v db="$db" -v role="$role" <<-'EOSQL'
    \getenv password password
    SET log_min_error_statement = panic;
    CREATE ROLE :"role" LOGIN PASSWORD :'password';
    CREATE DATABASE :"db" OWNER :"role";
    REVOKE CONNECT ON DATABASE :"db" FROM PUBLIC;
    GRANT CONNECT ON DATABASE :"db" TO :"role";
EOSQL
}

# report_db has to stay the last database this script creates: the postgres healthcheck in
# docker-compose.yml connects to it to tell that the script ran to the end.
create_service_db auth_db "$AUTH_SERVICE_DB_USERNAME" "$AUTH_SERVICE_DB_PASSWORD"
create_service_db menu_db "$MENU_SERVICE_DB_USERNAME" "$MENU_SERVICE_DB_PASSWORD"
create_service_db order_db "$ORDER_SERVICE_DB_USERNAME" "$ORDER_SERVICE_DB_PASSWORD"
create_service_db inventory_db "$INVENTORY_SERVICE_DB_USERNAME" "$INVENTORY_SERVICE_DB_PASSWORD"
create_service_db report_db "$REPORT_SERVICE_DB_USERNAME" "$REPORT_SERVICE_DB_PASSWORD"

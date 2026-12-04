#!/usr/bin/env bash
# Create a PostgreSQL user, database and shadow database for a project.
#   sudo bash pg-create.sh                       (asks for everything, prints the URLs)
#   sudo bash pg-create.sh /path/to/project/.env (reads DATABASE_*, writes the URLs back)
# Existing databases are only dropped if you type "confirm".
set -euo pipefail
umask 077
die() { echo "ERROR: $*" >&2; exit 1; }
HERE=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
ENV_FILE=$HERE/.env
[ "$(id -u)" -eq 0 ] || die "run with sudo"
PROJECT_ENV=${1:-}

# Read one KEY=value from .env without executing the file (we run as root).
env_get() {
    local line value=
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%$'\r'}
        [[ $line =~ ^[[:space:]]*(export[[:space:]]+)?$1[[:space:]]*=[[:space:]]*(.*)$ ]] || continue
        value=${BASH_REMATCH[2]}
        value=${value%"${value##*[![:space:]]}"}
        if [[ $value == \"*\" || $value == \'*\' ]]; then value=${value:1:${#value}-2}; fi
    done <"$ENV_FILE"
    printf '%s' "$value"
}

# Run a PostgreSQL tool on the host, or inside a Docker container.
CONTAINER= DBUSER=
pg() {
    if [ -z "$CONTAINER" ]; then
        (cd / && runuser -u postgres -- "$@")
        return
    fi
    local tool=$1; shift
    if [ "$tool" = pg_restore ]; then
        docker exec -i "$CONTAINER" "$tool" -U "$DBUSER" "$@"
    else
        # No -i: it would swallow the keys typed into this script.
        docker exec "$CONTAINER" "$tool" -U "$DBUSER" "$@" </dev/null
    fi
}

# Use PG_DOCKER_CONTAINER from .env, or find the container if the host has no PostgreSQL.
detect_target() {
    if [ -f "$ENV_FILE" ]; then
        CONTAINER=$(env_get PG_DOCKER_CONTAINER)
        DBUSER=$(env_get PG_USER)
    fi
    if [ -z "$CONTAINER" ]; then
        id -u postgres >/dev/null 2>&1 && return 0
        command -v docker >/dev/null || die "no local 'postgres' user and no docker found"
        local found
        found=$(docker ps --format '{{.Names}} {{.Image}}' | awk '$2 ~ /(^|\/)postgres(:|@|$)/ {print $1}')
        [ -n "$found" ] || die "no PostgreSQL container found; set PG_DOCKER_CONTAINER in $ENV_FILE"
        [[ $found != *$'\n'* ]] || die "several PostgreSQL containers; set PG_DOCKER_CONTAINER in $ENV_FILE to one of: ${found//$'\n'/ }"
        CONTAINER=$found
    fi
    [ -n "$DBUSER" ] || DBUSER=$(docker exec "$CONTAINER" printenv POSTGRES_USER </dev/null) || DBUSER=postgres
    echo "Using Docker container: $CONTAINER (user $DBUSER)"
}

# Value from the project .env if present, otherwise ask.
field() {
    local key=$1 label=$2 default=${3:-} value=
    if [ -n "$PROJECT_ENV" ] && [ -f "$PROJECT_ENV" ]; then value=$(ENV_FILE=$PROJECT_ENV env_get "$key"); fi
    if [ -z "$value" ]; then
        read -rp "$label${default:+ [$default]}: " value || true
        value=${value:-$default}
    fi
    printf '%s' "$value"
}

read_settings() {
    [ -z "$PROJECT_ENV" ] || [ -d "$(dirname -- "$PROJECT_ENV")" ] || die "no such folder for $PROJECT_ENV"
    DB=$(field DATABASE_NAME "Database name")
    USERNAME=$(field DATABASE_USERNAME "Username" "$DB")
    HOST=$(field DATABASE_HOST "Host used in the URL" 127.0.0.1)
    PORT=$(field DATABASE_PORT "Port" 5432)
    [[ $DB =~ ^[A-Za-z_][A-Za-z0-9_]{0,55}$ ]] || die "database name: letters, digits and _ only"
    [[ $USERNAME =~ ^[A-Za-z_][A-Za-z0-9_]{0,31}$ ]] || die "username: letters, digits and _ only (max 32)"
    [[ $PORT =~ ^[0-9]+$ ]] || die "port must be a number"
    SHADOW=${DB}_shadow
    PASSWORD=
    if [ -n "$PROJECT_ENV" ] && [ -f "$PROJECT_ENV" ]; then PASSWORD=$(ENV_FILE=$PROJECT_ENV env_get DATABASE_PASSWORD); fi
    if [ -z "$PASSWORD" ]; then
        read -rsp "Password (empty = generate one): " PASSWORD || true; echo
    fi
    GENERATED=
    if [ -z "$PASSWORD" ]; then
        PASSWORD=$(python3 -I -c 'import secrets;print(secrets.token_urlsafe(24))'); GENERATED=1
    fi
}

confirm_recreate() {
    local answer=
    echo "Database '$1' already exists."
    read -rp "Type confirm to DROP it and lose all its data, anything else keeps it: " answer || true
    [ "$answer" = confirm ]
}

# Print the URLs, or write them into the project .env.
finish() {
    DB=$DB SHADOW=$SHADOW U=$USERNAME P=$PASSWORD H=$HOST PORT=$PORT SCHEME=postgresql QUERY='?schema=public' \
        python3 -I - "$PROJECT_ENV" <<'PY'
import os, re, sys
from urllib.parse import quote
e = os.environ
def url(db):
    return f'{e["SCHEME"]}://{e["U"]}:{quote(e["P"], safe="")}@{e["H"]}:{e["PORT"]}/{db}{e["QUERY"]}'
values = {
    "DATABASE_HOST": e["H"], "DATABASE_PORT": e["PORT"], "DATABASE_NAME": e["DB"],
    "DATABASE_USERNAME": e["U"], "DATABASE_PASSWORD": e["P"],
    "DATABASE_URL": f'"{url(e["DB"])}"', "SHADOW_DATABASE_URL": f'"{url(e["SHADOW"])}"',
}
path = sys.argv[1]
if not path:
    for k, v in values.items():
        print(f"{k}={v}")
    sys.exit()
text = open(path).read() if os.path.exists(path) else ""
for k, v in values.items():
    if k == "DATABASE_PASSWORD" and re.search(r"^DATABASE_PASSWORD=.+$", text, re.M):
        continue  # keep the line exactly as the user wrote it
    line = f"{k}={v}"
    text, n = re.subn(rf"^{k}=.*$", lambda m: line, text, count=1, flags=re.M)
    if not n:
        text += ("" if not text or text.endswith("\n") else "\n") + line + "\n"
with open(path, "w") as f:
    f.write(text)
print("Written to", path)
PY
    # A newly created .env would otherwise belong to root.
    [ -z "$PROJECT_ENV" ] || [ -z "${SUDO_USER:-}" ] || [ "$(stat -c %U "$PROJECT_ENV")" != root ] ||
        chown "$SUDO_USER:" "$PROJECT_ENV" 2>/dev/null || true
}

# SQL goes through stdin so the password never shows in the process list.
run_sql() {
    local db=${1:-postgres}
    if [ -z "$CONTAINER" ]; then
        (cd / && runuser -u postgres -- psql -XqAt -v ON_ERROR_STOP=1 -d "$db" -f -)
    else
        docker exec -i "$CONTAINER" psql -U "$DBUSER" -XqAt -v ON_ERROR_STOP=1 -d "$db" -f -
    fi
}
query() { printf '%s\n' "$1" | run_sql "${2:-postgres}"; }
db_exists() { [ -n "$(query "SELECT 1 FROM pg_database WHERE datname = '$1';")" ]; }

grant_all() {
    query "GRANT ALL PRIVILEGES ON DATABASE \"$1\" TO \"$USERNAME\";"
    query "GRANT ALL ON SCHEMA public TO \"$USERNAME\";
GRANT ALL ON ALL TABLES IN SCHEMA public TO \"$USERNAME\";
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO \"$USERNAME\";
GRANT ALL ON ALL FUNCTIONS IN SCHEMA public TO \"$USERNAME\";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO \"$USERNAME\";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO \"$USERNAME\";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO \"$USERNAME\";" "$1"
}

ensure_user() {
    if [ -n "$(query "SELECT 1 FROM pg_roles WHERE rolname = '$USERNAME';")" ]; then
        [ -z "$GENERATED" ] || die "user '$USERNAME' exists; enter its current password"
        if [ -z "$CONTAINER" ]; then
            PGPASSWORD=$PASSWORD psql -XqAt -h "$HOST" -p "$PORT" -U "$USERNAME" -d postgres -c 'SELECT 1' >/dev/null ||
                die "wrong password for existing user '$USERNAME'"
        else
            echo "User '$USERNAME' exists; its password is NOT changed or verified (Docker)."
        fi
    else
        query "CREATE ROLE \"$USERNAME\" LOGIN PASSWORD '${PASSWORD//\'/\'\'}';"
        echo "Created user: $USERNAME"
    fi
}

ensure_db() {
    if db_exists "$1"; then
        if confirm_recreate "$1"; then
            query "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$1' AND pid <> pg_backend_pid();" >/dev/null
            query "DROP DATABASE \"$1\";"
        else
            echo "Keeping '$1' and refreshing privileges."
            grant_all "$1"; return
        fi
    fi
    query "CREATE DATABASE \"$1\" OWNER \"$USERNAME\";"
    grant_all "$1"
    echo "Created database: $1"
}

detect_target
read_settings
case $DB in postgres|template0|template1) die "'$DB' is a system database" ;; esac
case $USERNAME in postgres|"${DBUSER:-postgres}") die "'$USERNAME' is an admin account" ;; esac
ensure_user
ensure_db "$DB"
ensure_db "$SHADOW"
finish

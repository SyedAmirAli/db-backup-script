#!/usr/bin/env bash
# Create a MySQL user, database and shadow database for a project.
#   sudo bash mysql-create.sh                       (asks for everything, prints the URLs)
#   sudo bash mysql-create.sh /path/to/project/.env (reads DATABASE_*, writes the URLs back)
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
    PORT=$(field DATABASE_PORT "Port" 3306)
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
    DB=$DB SHADOW=$SHADOW U=$USERNAME P=$PASSWORD H=$HOST PORT=$PORT SCHEME=mysql QUERY='' \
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
query() { printf '%s\n' "$1" | mysql --batch --skip-column-names; }
db_exists() { [ -n "$(query "SELECT 1 FROM information_schema.schemata WHERE schema_name = '$1';")" ]; }

ensure_user() {
    local esc=${PASSWORD//\\/\\\\} h
    esc=${esc//\'/\\\'}
    if [ -n "$(query "SELECT 1 FROM mysql.user WHERE user = '$USERNAME' LIMIT 1;")" ]; then
        [ -z "$GENERATED" ] || die "user '$USERNAME' exists; enter its current password"
        MYSQL_PWD=$PASSWORD mysql --protocol=TCP -h "$HOST" -P "$PORT" -u "$USERNAME" -e 'SELECT 1' >/dev/null ||
            die "wrong password for existing user '$USERNAME'"
    else
        for h in localhost 127.0.0.1; do
            query "CREATE USER '$USERNAME'@'$h' IDENTIFIED BY '$esc';"
        done
        echo "Created user: $USERNAME (local connections only)"
    fi
}

grant_all() {
    local pattern=${1//_/\\_} hosts h
    hosts=$(query "SELECT host FROM mysql.user WHERE user = '$USERNAME';")
    while IFS= read -r h; do
        [ -n "$h" ] || continue
        query "GRANT ALL PRIVILEGES ON \`$pattern\`.* TO '$USERNAME'@'$h';"
    done <<<"$hosts"
}

ensure_db() {
    if db_exists "$1"; then
        if confirm_recreate "$1"; then
            query "DROP DATABASE \`$1\`;"
        else
            echo "Keeping '$1' and refreshing privileges."
            grant_all "$1"; return
        fi
    fi
    query "CREATE DATABASE \`$1\` CHARACTER SET utf8mb4;"
    grant_all "$1"
    echo "Created database: $1"
}

read_settings
case ${DB,,} in mysql|sys|information_schema|performance_schema) die "'$DB' is a system database" ;; esac
case ${USERNAME,,} in root|debian_sys_maint) die "'$USERNAME' is an admin account" ;; esac
ensure_user
ensure_db "$DB"
ensure_db "$SHADOW"
finish

#!/usr/bin/env bash
# MySQL backup / recovery with a zip + manifest.
#   sudo bash mysql-backup.sh                  (pick databases from a menu)
#   sudo bash mysql-backup.sh list
#   sudo bash mysql-backup.sh backup  [output_dir]
#   sudo bash mysql-backup.sh restore <backup.zip>
#   sudo bash mysql-backup.sh upload  <backup.zip>   (settings in .env beside this script)
set -euo pipefail
umask 077
die() { echo "ERROR: $*" >&2; exit 1; }
ENV_FILE=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/.env
[ "$(id -u)" -eq 0 ] || die "run with sudo"

# root logs in through the local socket, so no MySQL password is needed.
sql() { mysql --batch --skip-column-names --raw -e "$1"; }
db_size() {
    local q=${1//\\/\\\\}
    q=${q//\'/\'\'}
    sql "SELECT CONCAT(ROUND(COALESCE(SUM(data_length+index_length),0)/1048576,1),' MB') FROM information_schema.tables WHERE table_schema='$q'"
}

load_dbs() {
    local out
    out=$(sql "SHOW DATABASES") || die "cannot reach MySQL"
    ALL_DBS=(); DBS=()
    mapfile -t ALL_DBS <<<"$out"
    local d
    for d in "${ALL_DBS[@]}"; do
        case $d in information_schema|performance_schema|mysql|sys) ;; *) DBS+=("$d") ;; esac
    done
    ((${#DBS[@]})) || die "no user databases found"
}

list_dbs() {
    load_dbs
    echo "Available databases:"
    local i size
    for i in "${!DBS[@]}"; do
        size=$(db_size "${DBS[$i]}")
        printf '  %2d) %-30s %s\n' $((i + 1)) "${DBS[$i]}" "$size"
    done
}

# Checkbox menu on the terminal: fills SELECTED from DBS.
select_dbs() {
    [ -t 0 ] || die "run this in an interactive terminal"
    local cur=0 top=0 n=${#DBS[@]} rows i key rest mark ptr drawn=0 msg=
    local -a on=()
    rows=$(( $(tput lines 2>/dev/null || echo 24) - 6 ))
    ((rows > n)) && rows=$n
    ((rows < 1)) && rows=1
    echo "UP/DOWN move, SPACE select, a = all/none, ENTER submit, q quit"
    printf '\e[?25l'; trap 'printf "\e[?25h"' EXIT
    while true; do
        ((cur < top)) && top=$cur
        ((cur >= top + rows)) && top=$((cur - rows + 1))
        ((drawn)) && printf '\e[%dA' $((rows + 1))
        for ((i = top; i < top + rows; i++)); do
            mark=' '; ptr=' '
            [ -n "${on[i]:-}" ] && mark=x
            ((i == cur)) && ptr='>'
            printf '\r\e[K%s [%s] %-30s %s\n' "$ptr" "$mark" "${DBS[i]}" "${SIZES[i]}"
        done
        printf '\r\e[K%d of %d selected %s\n' "${#on[@]}" "$n" "$msg"
        drawn=1; msg=
        IFS= read -rsn1 key || die "input closed"
        if [ "$key" = $'\e' ]; then
            rest=; read -rsn2 -t 0.5 rest || true
            key+=$rest
        fi
        case $key in
            $'\e[A'|$'\eOA'|k) cur=$(( (cur - 1 + n) % n )) ;;
            $'\e[B'|$'\eOB'|j) cur=$(( (cur + 1) % n )) ;;
            ' ') if [ -n "${on[cur]:-}" ]; then unset 'on[cur]'; else on[cur]=1; fi ;;
            a) if ((${#on[@]} == n)); then on=(); else for ((i = 0; i < n; i++)); do on[i]=1; done; fi ;;
            '') ((${#on[@]})) && break; msg="- select at least one with SPACE" ;;
            q) echo "Cancelled."; exit 0 ;;
        esac
    done
    printf '\e[?25h'; trap - EXIT
    SELECTED=()
    for i in "${!on[@]}"; do SELECTED+=("${DBS[i]}"); done
}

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

# Upload one file to R2/S3 with curl. Keys go through stdin, not the process list.
upload() {
    local file=${1:-} endpoint region bucket key secret prefix object url code body
    [ -f "$file" ] || die "usage: upload <backup.zip>"
    [ -f "$ENV_FILE" ] || die "missing $ENV_FILE"
    endpoint=$(env_get BUCKET_DEFAULT_URL); region=$(env_get BUCKET_REGION)
    bucket=$(env_get BUCKET_NAME); prefix=$(env_get BUCKET_PARENT_FOLDER)
    key=$(env_get BUCKET_ACCESS_KEY_ID); secret=$(env_get BUCKET_SECRET_ACCESS_KEY)
    [ -n "$endpoint" ] && [ -n "$bucket" ] && [ -n "$key" ] && [ -n "$secret" ] ||
        die "fill in BUCKET_DEFAULT_URL, BUCKET_NAME and both keys in $ENV_FILE"
    region=${region:-auto}; endpoint=${endpoint%/}; prefix=${prefix#/}; prefix=${prefix%/}
    object=${prefix:+$prefix/}$(basename -- "$file")
    [[ $object =~ ^[A-Za-z0-9_./-]+$ ]] || die "prefix and file name may only use letters, digits, _ . / -"
    url=$endpoint/$bucket/$object

    echo "Uploading to $bucket/$object ..."
    body=$(mktemp)
    code=$(printf 'user = "%s:%s"\n' "$key" "$secret" |
        curl -sS -K - --aws-sigv4 "aws:amz:$region:s3" \
            -H 'x-amz-content-sha256: UNSIGNED-PAYLOAD' \
            --upload-file "$file" -o "$body" -w '%{http_code}' "$url") || code=${code:-000}
    if [ "$code" = 200 ]; then
        rm -f "$body"; echo "Uploaded: $bucket/$object"
    else
        head -c 600 "$body" >&2; echo >&2; rm -f "$body"
        die "upload failed (HTTP $code). Local file is kept: $file"
    fi
}

backup() {
    local outdir=${1:-} home db password=
    if [ -f "$ENV_FILE" ]; then
        # BCAKUP_ is the spelling used in .env; the corrected one works too.
        [ -n "$outdir" ] || outdir=$(env_get BCAKUP_DEFAULT_PATH)
        [ -n "$outdir" ] || outdir=$(env_get BACKUP_DEFAULT_PATH)
        password=$(env_get BACKUP_ZIP_DEFAULT_PASSWORD)
    fi
    [ -z "$password" ] || command -v 7z >/dev/null || die "7z is needed for password zips: apt install p7zip-full"
    load_dbs
    SIZES=()
    for db in "${DBS[@]}"; do
        SIZES+=("$(db_size "$db")")
    done
    select_dbs
    echo "Ready to back up: ${SELECTED[*]}"
    if [ -z "$outdir" ]; then
        read -erp "Folder to save in [$PWD]: " outdir
    fi
    outdir=${outdir:-$PWD}
    if [[ $outdir == "~" || $outdir == "~/"* ]]; then
        home=$(getent passwd "${SUDO_USER:-root}" | cut -d: -f6)
        outdir=$home${outdir:1}
    fi
    if [ ! -d "$outdir" ]; then
        mkdir -p -- "$outdir" || die "cannot create $outdir"
        [ -n "${SUDO_USER:-}" ] && chown "$SUDO_USER:" "$outdir" 2>/dev/null || true
    fi
    outdir=$(cd -- "$outdir" && pwd)

    TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
    local file base n
    local -A used=([users.sql]=1)
    : >"$TMP/index"
    for db in "${SELECTED[@]}"; do
        # File named after the database; unsafe characters become "_".
        base=${db//[^A-Za-z0-9_.-]/_}
        [[ $base == .* ]] && base=_${base#.}
        file=$base.sql; n=1
        while [ -n "${used[${file,,}]:-}" ]; do n=$((n + 1)); file=${base}_$n.sql; done
        used[${file,,}]=1
        echo "Dumping $db ..."
        mysqldump --single-transaction --routines --triggers --events --hex-blob \
            --no-tablespaces -- "$db" >"$TMP/$file"
        printf '%s\0%s\0' "$db" "$file" >>"$TMP/index"
    done
    echo "Dumping users and grants ..."
    local account accounts
    accounts=$(sql "SELECT CONCAT(QUOTE(user),'@',QUOTE(host)) FROM mysql.user WHERE user NOT IN ('root','debian-sys-maint') AND user NOT LIKE 'mysql.%'")
    : >"$TMP/users.sql"
    while IFS= read -r account; do
        [ -n "$account" ] || continue
        mysql --batch --skip-column-names --raw --init-command="SET SESSION print_identified_with_as_hex=1" \
            -e "SHOW CREATE USER $account; SHOW GRANTS FOR $account" | sed 's/$/;/' >>"$TMP/users.sql"
    done <<<"$accounts"

    local zip="$outdir/mybackup_$(date +%Y%m%d_%H%M%S).zip"
    python3 -I - "$TMP" "$TMP/plain.zip" "$(sql 'SELECT VERSION()')" <<'PY'
import datetime, hashlib, json, os, sys, zipfile
tmp, out, version = sys.argv[1:]
def info(name):
    h = hashlib.sha256()
    with open(os.path.join(tmp, name), "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return {"file": name, "bytes": os.path.getsize(os.path.join(tmp, name)), "sha256": h.hexdigest()}
parts = open(os.path.join(tmp, "index"), "rb").read().decode().split("\0")[:-1]
manifest = {
    "created": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
    "server_version": version,
    "databases": [{"name": n, **info(f)} for n, f in zip(parts[::2], parts[1::2])],
    "users": info("users.sql"),
}
with open(os.path.join(tmp, "manifest.json"), "w") as f:
    json.dump(manifest, f, indent=2)
with zipfile.ZipFile(out, "x", zipfile.ZIP_DEFLATED) as z:
    for name in ["manifest.json"] + [i["file"] for i in manifest["databases"] + [manifest["users"]]]:
        z.write(os.path.join(tmp, name), name)
PY
    [ ! -e "$zip" ] || die "$zip already exists"
    if [ -n "$password" ]; then
        # AES-256. The password goes through stdin, not the process list.
        local members
        mapfile -t members < <(python3 -I -c 'import sys,zipfile;print("\n".join(zipfile.ZipFile(sys.argv[1]).namelist()))' "$TMP/plain.zip")
        rm "$TMP/plain.zip"
        printf '%s\n%s\n' "$password" "$password" |
            (cd "$TMP" && 7z a -tzip -mem=AES256 -p -bso0 -bsp0 enc.zip "${members[@]}") >/dev/null ||
            die "encryption failed"
        cp -- "$TMP/enc.zip" "$zip"
        echo "Zip is password protected (AES-256)."
    else
        cp -- "$TMP/plain.zip" "$zip"
        echo "No password set: zip is NOT encrypted."
    fi
    # Hand the file to the person who ran sudo (may fail on shared folders).
    [ -n "${SUDO_USER:-}" ] && chown "$SUDO_USER:" "$zip" 2>/dev/null || true
    echo "Backup written: $zip"
    local answer=
    read -rp "Upload to cloud storage (R2/S3)? [y/N]: " answer || true
    if [[ $answer == [yY]* ]]; then upload "$zip"; fi
}

restore() {
    local zip=${1:-}
    [ -f "$zip" ] || die "usage: restore <backup.zip>"
    TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
    local src=$zip password=
    if python3 -I -c 'import sys,zipfile;sys.exit(0 if any(i.flag_bits & 1 for i in zipfile.ZipFile(sys.argv[1]).infolist()) else 1)' "$zip"; then
        command -v 7z >/dev/null || die "7z is needed: apt install p7zip-full"
        [ -f "$ENV_FILE" ] && password=$(env_get BACKUP_ZIP_DEFAULT_PASSWORD)
        [ -n "$password" ] || { read -rsp "Zip password: " password; echo; }
        src=$TMP/x; mkdir "$src"
        # "e" drops directory parts, so nothing can be written outside $src.
        printf '%s\n' "$password" | 7z e -bso0 -bsp0 -o"$src" -- "$(readlink -f -- "$zip")" >/dev/null ||
            die "cannot decrypt (wrong password?)"
    fi
    # Verify every checksum; extract only the expected file names.
    python3 -I - "$src" "$TMP" <<'PY'
import contextlib, hashlib, json, os, re, sys, zipfile
src, tmp = sys.argv[1:]
class Folder:  # decrypted files, read like a zip
    def open(self, name): return open(os.path.join(src, name), "rb")
    def read(self, name):
        with self.open(name) as f: return f.read()
with (contextlib.nullcontext(Folder()) if os.path.isdir(src) else zipfile.ZipFile(src)) as z:
    m = json.loads(z.read("manifest.json"))
    print("Backup from", m["created"], "- server", m["server_version"])
    with open(os.path.join(tmp, "index"), "wb") as index:
        for item in m["databases"] + [m["users"]]:
            name = item["file"]
            if not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9_.-]*\.sql|users\.sql", name):
                sys.exit("unexpected file in manifest: " + name)
            h = hashlib.sha256()
            with z.open(name) as r, open(os.path.join(tmp, name), "wb") as w:
                for chunk in iter(lambda: r.read(1 << 20), b""):
                    h.update(chunk); w.write(chunk)
            if h.hexdigest() != item["sha256"]:
                sys.exit("checksum mismatch: " + name)
            if "name" in item:
                index.write(f'{item["name"]}\0{name}\0'.encode())
PY
    local parts names=() files=() i n target
    mapfile -d '' -t parts <"$TMP/index"
    for ((i = 0; i < ${#parts[@]}; i += 2)); do
        names+=("${parts[i]}"); files+=("${parts[i + 1]}")
    done
    echo "Checksums OK. Databases in this backup:"
    for i in "${!names[@]}"; do printf '  %2d) %s\n' $((i + 1)) "${names[$i]}"; done
    read -rp "Number to restore: " n
    [[ $n =~ ^[1-9][0-9]*$ ]] && ((n <= ${#names[@]})) || die "invalid choice"
    i=$((n - 1))

    # Default name must pass the check below, whatever the original is called.
    local def=${names[$i]//[^A-Za-z0-9_-]/_}
    [[ $def =~ ^[A-Za-z_] ]] || def=db_$def
    def=${def:0:54}_restored
    read -rp "Restore into NEW database [$def]: " target
    target=${target:-$def}
    [[ $target =~ ^[A-Za-z_][A-Za-z0-9_-]{0,62}$ ]] || die "use letters, digits, _ or -"
    load_dbs
    for n in "${ALL_DBS[@]}"; do
        [ "${n,,}" != "${target,,}" ] || die "'$target' already exists; this script never overwrites"
    done

    sql "CREATE DATABASE \`$target\`"
    # --one-database skips statements aimed at other databases.
    if mysql --one-database "$target" <"$TMP/${files[$i]}"; then
        echo "Restored into: $target"
    else
        die "restore failed; '$target' is incomplete. If users are missing, load users.sql from the zip first."
    fi
}

case ${1:-backup} in
    list) list_dbs ;;
    backup) backup "${2:-}" ;;
    restore) restore "${2:-}" ;;
    upload) upload "${2:-}" ;;
    *) echo "usage: sudo bash $0 [list | backup [dir] | restore <zip> | upload <zip>]"; exit 1 ;;
esac

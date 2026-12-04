# db-backup-script

Two small Bash scripts to back up and restore **PostgreSQL** and **MySQL** on a Linux server.

- Pick databases from a checkbox menu
- One zip per run, with a `manifest.json` and SHA-256 checksums
- Optional AES-256 zip password
- Optional upload to Cloudflare R2 or S3-compatible storage
- Restore always goes into a **new** database; nothing is overwritten

## Requirements

Developed on Linux Mint 22.3 (Ubuntu 24.04 base). Run with `sudo`.

| Needed for | Tools |
|---|---|
| Both | `bash`, `python3` |
| PostgreSQL | `psql`, `pg_dump`, `pg_dumpall`, `pg_restore`, `createdb`; a local `postgres` system user |
| MySQL | `mysql`, `mysqldump` 8.0; root login through the local socket |
| Zip password | `7z` (`sudo apt install p7zip-full`) |
| Upload | `curl` with `--aws-sigv4` (tested with 8.5) |

Both scripts connect to a server on the same machine only.

`pg-backup.sh` also works with **PostgreSQL in Docker**: if the host has no `postgres` user and exactly one container
runs the official `postgres` image, it is used automatically. Otherwise set `PG_DOCKER_CONTAINER` (and optionally
`PG_USER`) in `.env`. The PostgreSQL tools then come from the container. `mysql-backup.sh` does not support Docker yet.

## Setup

```bash
git clone https://github.com/SyedAmirAli/db-backup-script.git
cd db-backup-script
cp .env.example .env
chmod 600 .env
nano .env
```

Because the scripts run as root, keep them in a folder that other users cannot write to.

`.env` is read as plain `KEY=value` lines; it is never executed.

| Key | Meaning |
|---|---|
| `BACKUP_DEFAULT_PATH` | Where to save zips. `.` is the current folder; empty asks each time |
| `BACKUP_ZIP_DEFAULT_PASSWORD` | Zip password; empty leaves the zip unencrypted |
| `BUCKET_NAME` | Bucket to upload to |
| `BUCKET_DEFAULT_URL` | S3 API endpoint |
| `BUCKET_ACCESS_KEY_ID`, `BUCKET_SECRET_ACCESS_KEY` | S3 credentials |
| `BUCKET_PARENT_FOLDER` | Folder inside the bucket (optional) |
| `BUCKET_REGION` | Defaults to `auto` (R2) |

## Usage

Use `pg-backup.sh` for PostgreSQL or `mysql-backup.sh` for MySQL. The commands are the same.

```bash
sudo bash pg-backup.sh                      # menu: choose and back up
sudo bash pg-backup.sh list                 # list databases and sizes
sudo bash pg-backup.sh backup /path/to/dir  # menu, save to this folder
sudo bash pg-backup.sh restore FILE.zip     # restore one database
sudo bash pg-backup.sh upload FILE.zip      # upload or retry an upload
```

Menu keys: **Up/Down** move, **Space** select, **a** all/none, **Enter** submit, **q** quit.

After a backup the script asks whether to upload it. The local zip is kept either way.

## Create a database for a project

`pg-create.sh` and `mysql-create.sh` create a user, a database and a `<name>_shadow` database
(for example for `prisma migrate dev`).

```bash
sudo bash pg-create.sh                        # asks for everything and prints the URLs
sudo bash pg-create.sh /path/to/project/.env  # reads and writes that file
```

With a project `.env`, the keys `DATABASE_NAME`, `DATABASE_USERNAME`, `DATABASE_PASSWORD`, `DATABASE_HOST` and
`DATABASE_PORT` are used if present and asked for otherwise. The script writes them back with `DATABASE_URL` and
`SHADOW_DATABASE_URL`. This is the project's `.env`, not the one used for backups.

- An empty password generates a random one, stored in the project `.env` or printed once.
- An existing database is dropped only if you type `confirm`.
- An existing user's password is never changed. It is verified, except for PostgreSQL in Docker.
- MySQL users are created for local connections only.
- A database server that logs all statements will also log the new password.

## What is in the zip

| | PostgreSQL | MySQL |
|---|---|---|
| File name | `pgbackup_DATE_TIME.zip` | `mybackup_DATE_TIME.zip` |
| Per database | `<name>.dump` (custom format) | `<name>.sql` |
| Accounts | `globals.sql` (roles) | `users.sql` (users and grants) |
| Index | `manifest.json` | `manifest.json` |

Characters other than letters, digits, `_ . -` become `_` in file names. The manifest keeps the original names.

## Restore

Choose a database from the zip and a new name (default `<name>_restored`). Checksums are verified first.
Accounts are **not** restored automatically; on a new server load `globals.sql` or `users.sql` yourself first.

## Cloudflare R2

1. Create a bucket and leave public access **off**.
2. R2 > API Tokens > create a token with **Object Read & Write**, limited to that bucket.
3. Put the access key, secret and endpoint in `.env`.
4. Recommended: add a bucket lock rule so backups cannot be deleted or overwritten for a set period.

## Security and limits

- Zips contain your data and account password hashes. Set a password and keep the bucket private.
- File names inside an encrypted zip, including database names, remain visible.
- Store the zip password somewhere safe; without it a backup cannot be opened.
- Windows Explorer generally cannot extract AES zips; use 7-Zip.
- Restore only zips you trust: restoring runs SQL with database admin rights.
- Upload is a single request, so about 5 GB per file at most.
- MySQL: the consistent snapshot covers InnoDB tables only; check restored views, triggers and routines for references to the old database name.
- Databases are dumped one after another, not at a single shared point in time.

## Status

An early, small project. It has been checked with stand-in database commands and a local mock of the upload API.
Test a real backup **and** restore on your own setup before relying on it.

## License

[MIT](LICENSE)

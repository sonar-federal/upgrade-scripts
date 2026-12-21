#!/usr/bin/env bash
# Restores the SonarQube database from a backup file made by backup-mssql.sh. Use it as RESTORE_CMD in
# sonar-upgrade.conf, or replace it with your own restore procedure. The database is put in
# single-user mode for the restore and always returned to multi-user mode.
#
#   DB_HOST=db.example.com DB_USER=backup_user SQLCMDPASSWORD=... BACKUP_FILE=/var/opt/mssql/backup/sonarqube-pre-9.9.9.104369-20261212T220922Z.bak ./restore-mssql.sh
#
# Settings (environment variables, defaults in brackets): the same as backup-mssql.sh, plus
#   BACKUP_FILE                          full path of the backup on the SQL Server machine (set by sonar-rollback.sh)
# The login needs the right to restore over the existing database.
set -euo pipefail

db_host="${DB_HOST:-localhost}"
db_name="${DB_NAME:-sonarqube}"
sqlcmd="${SQLCMD:-/opt/mssql-tools18/bin/sqlcmd}"
sqlcmd_opts="-b ${SQLCMD_OPTS:-}"
: "${DB_USER:?set DB_USER}"
: "${SQLCMDPASSWORD:?set SQLCMDPASSWORD}"
file="${BACKUP_FILE:?set BACKUP_FILE}"
[[ "$file" =~ ^[A-Za-z0-9._/:\\-]+\.bak$ ]] || { echo "BACKUP_FILE must be a plain path ending in .bak: $file" >&2; exit 1; }
[[ "$db_name" =~ ^[A-Za-z0-9_]+$ ]] || { echo "DB_NAME must be letters, digits and underscores: $db_name" >&2; exit 1; }
test -x "$sqlcmd" || { echo "sqlcmd not found: $sqlcmd (set SQLCMD)" >&2; exit 1; }
export SQLCMDPASSWORD

run() { # run <statement> [extra sqlcmd options]
  local statement=$1; shift
  # -d master: the restore must not run from a session inside the database it replaces.
  # shellcheck disable=SC2086
  "$sqlcmd" -S "$db_host" -U "$DB_USER" -d master $sqlcmd_opts "$@" -Q "$statement"
}

echo "restore: $file"
# If the restore fails the database must not be left in single-user mode.
trap 'run "ALTER DATABASE [$db_name] SET MULTI_USER" >/dev/null 2>&1 || true' EXIT
# One batch, which keeps the gap between the statements as short as possible.
run "ALTER DATABASE [$db_name] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; RESTORE DATABASE [$db_name] FROM DISK=N'$file' WITH REPLACE, RECOVERY; ALTER DATABASE [$db_name] SET MULTI_USER"
# COLLATE DATABASE_DEFAULT: the session runs in master, whose collation differs from the column's.
state=$(run "SET NOCOUNT ON; SELECT 'database: ' + name + ', collation ' + ISNULL(collation_name COLLATE DATABASE_DEFAULT, 'none') + ', read committed snapshot ' + CAST(is_read_committed_snapshot_on AS varchar(1)) + ', access ' + user_access_desc FROM sys.databases WHERE name = N'$db_name'" -h -1 -W)
echo "$state"
case "$state" in *"access MULTI_USER"*) ;; *) echo "the database is not back in multi-user mode after the restore" >&2; exit 1 ;; esac
echo "restored: $file"

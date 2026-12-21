#!/usr/bin/env bash
# Backs up the SonarQube database on a SQL Server instance and verifies the backup file.
# Use it as BACKUP_CMD in sonar-upgrade.conf, or replace it with your own backup procedure.
#
#   DB_HOST=db.example.com DB_USER=backup_user SQLCMDPASSWORD=... HOP_VERSION=9.9.9.104369 ./backup-mssql.sh
#
# Settings (environment variables, defaults in brackets):
#   DB_HOST [localhost]                  SQL Server host (host,port or host\instance also work)
#   DB_NAME [sonarqube]                  the SonarQube database
#   DB_USER                              a login allowed to run BACKUP DATABASE
#   SQLCMDPASSWORD                       its password (sqlcmd reads this variable; it never goes on a command line)
#   BACKUP_DIR [/var/opt/mssql/backup]   folder on the SQL Server machine that the SQL Server service can write
#   SQLCMD [/opt/mssql-tools18/bin/sqlcmd]
#   SQLCMD_OPTS []                       extra sqlcmd options, for example -C if the server certificate is not
#                                        trusted. -b is always passed: without it sqlcmd returns 0 on SQL errors
#   HOP_VERSION                          set by sonar-upgrade.sh; used in the file name
#
# The backup is COPY_ONLY, so it does not become the base of your differential backups and does not
# break the chain of your own backup schedule.
# The file name carries a UTC timestamp, so an earlier backup is never overwritten. Keep every
# backup until the whole upgrade is accepted: a rollback restores the one taken before its hop.
set -euo pipefail

db_host="${DB_HOST:-localhost}"
db_name="${DB_NAME:-sonarqube}"
backup_dir="${BACKUP_DIR:-/var/opt/mssql/backup}"
sqlcmd="${SQLCMD:-/opt/mssql-tools18/bin/sqlcmd}"
sqlcmd_opts="-b ${SQLCMD_OPTS:-}"
: "${DB_USER:?set DB_USER}"
: "${SQLCMDPASSWORD:?set SQLCMDPASSWORD}"
version="${HOP_VERSION:?set HOP_VERSION}"
[[ "$version" =~ ^[0-9A-Za-z][0-9A-Za-z._-]*$ ]] || { echo "HOP_VERSION looks wrong: $version" >&2; exit 1; }
[[ "$db_name" =~ ^[A-Za-z0-9_]+$ ]] || { echo "DB_NAME must be letters, digits and underscores: $db_name" >&2; exit 1; }
test -x "$sqlcmd" || { echo "sqlcmd not found: $sqlcmd (set SQLCMD)" >&2; exit 1; }

file="${backup_dir%/}/sonarqube-pre-${version}-$(date -u +%Y%m%dT%H%M%SZ).bak"
export SQLCMDPASSWORD

run() {
  # shellcheck disable=SC2086
  "$sqlcmd" -S "$db_host" -U "$DB_USER" $sqlcmd_opts -Q "$1"
}

echo "backup: $file"
run "BACKUP DATABASE [$db_name] TO DISK=N'$file' WITH COPY_ONLY, COMPRESSION, CHECKSUM, INIT"
run "RESTORE VERIFYONLY FROM DISK=N'$file' WITH CHECKSUM"
echo "backup verified: $file"

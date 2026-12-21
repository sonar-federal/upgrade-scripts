#!/usr/bin/env bash
# Rolls the instance back to an earlier version: stops the service, restores the database backup taken
# before the hop you are undoing, points the install and the service at the earlier tree, starts it, and
# checks that it reports that version.
#
#   sudo ./sonar-rollback.sh <earlier full version> <java binary that version needs> <backup file>
#
# Example, back to 8.9.10.61524 from any later version (the backup taken before hop 1):
#   sudo ./sonar-rollback.sh 8.9.10.61524 /usr/lib/jvm/jre-11-openjdk/bin/java /var/opt/mssql/backup/sonarqube-pre-9.9.9.104369-<timestamp>.bak
#
# <backup file> is the path on the SQL Server machine, as printed by backup-mssql.sh ("backup verified: ...").
# The install tree of the earlier version must still be next to the active one. The database restore
# replaces the current database. Trees of the later versions stay on disk; remove them before you run the
# upgrade again, because sonar-upgrade.sh refuses to start a hop when its tree already exists.
#
# Settings come from the same file as sonar-upgrade.sh (sonar-upgrade.conf in this folder, or
# SONAR_UPGRADE_CONF). RESTORE_CMD is required there; restore-mssql.sh is the SQL Server example.
set -euo pipefail

usage="usage: $0 <earlier full version> <java binary> <backup file>"
version="${1:?$usage}"
java="${2:?$usage}"
backup="${3:?$usage}"

here=$(cd "$(dirname "$0")" && pwd)
conf="${SONAR_UPGRADE_CONF:-$here/sonar-upgrade.conf}"
test -r "$conf" || { echo "settings file not found: $conf" >&2; exit 2; }
# shellcheck disable=SC1090
source "$conf"
: "${SONAR_URL:=http://localhost:9000}"
: "${SERVICE_NAME:=sonarqube}"
: "${SONAR_LINK:=/opt/sonarqube}"
: "${RESTORE_CMD:=}"
: "${START_TIMEOUT:=300}"
: "${LOG_DIR:=$here}"
: "${POLL_SECONDS:=5}"
[[ "$POLL_SECONDS" =~ ^[1-9][0-9]*$ ]] || { echo "POLL_SECONDS must be a whole number of at least 1" >&2; exit 2; }
export SONAR_LINK SERVICE_NAME
for name in SONAR_USER SONAR_GROUP UNIT_FILE UPDATE_UNIT STAGING_DIR ZIP_PREFIX DB_HOST DB_NAME; do
  [ -z "${!name+x}" ] || export "${name?}"
done

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() { log "ERROR: $*"; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root"
trap '' HUP
logfile="$LOG_DIR/sonar-rollback-$(date -u +%Y%m%dT%H%M%SZ).log"
exec > >(tee -a "$logfile") 2>&1
log "log file: $logfile"

[ -n "$RESTORE_CMD" ] || die "RESTORE_CMD is not set in $conf"
[[ "$backup" =~ ^[A-Za-z0-9._/:\\-]+\.bak$ ]] || die "the backup file must be a plain path ending in .bak"
[[ "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)+$ ]] || die "version looks wrong: $version"
tree="$(cd "$(dirname "$SONAR_LINK")" && pwd -P)/sonarqube-$version"
test -d "$tree" || die "the install tree of $version is not there: $tree; nothing was changed"
test -x "$java" || die "$java is not installed; nothing was changed"
[ -L "$SONAR_LINK" ] || die "$SONAR_LINK must be a symlink to the install tree; nothing was changed"

status_of() { curl -s --max-time 30 "$SONAR_URL/api/system/status" | sed -n 's/.*"status":"\([A-Z_]*\)".*/\1/p'; }
version_of() { curl -s --max-time 30 "$SONAR_URL/api/system/status" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p'; }

case "$(basename "$backup")" in
  sonarqube-pre-*) log "this backup was taken before the upgrade to $(basename "$backup" | sed -E 's/^sonarqube-pre-([^-]+)-.*/\1/'); it holds the data of the version that ran before that. Make sure that is the version you are rolling back to ($version)." ;;
esac
# The same checks sonar-hop.sh makes later, while nothing has been touched yet.
out=$(DRY_RUN=1 "$here/sonar-hop.sh" "$version" "$java" 2>&1) || { printf '%s\n' "$out"; die "sonar-hop.sh would refuse this rollback; nothing was changed"; }

log "running before: $(curl -s --max-time 30 "$SONAR_URL/api/system/status")"
systemctl stop "$SERVICE_NAME" || true
for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
  systemctl is-active --quiet "$SERVICE_NAME" || break
  sleep "$POLL_SECONDS"
done
if systemctl is-active --quiet "$SERVICE_NAME"; then die "$SERVICE_NAME is still running after the stop; the database was not touched"; fi
log "SonarQube stopped"

log "restoring the database from $backup"
restored=0 switched=0
on_exit() {
  rc=$?
  if [ "$rc" -ne 0 ] && [ "$restored" = 1 ] && [ "$switched" = 1 ]; then
    log "The database was restored and the install was switched, but the start did not succeed. Read the service log, fix the cause and start $SERVICE_NAME."
  elif [ "$rc" -ne 0 ] && [ "$restored" = 1 ]; then
    log "The database was restored from $backup, but the install may still point at $(readlink -f "$SONAR_LINK"). Do NOT start the service now:"
    log "the database and the install are out of step. Fix the cause shown above and run this script again with the same arguments (it restores again, then switches)."
  fi
}
trap on_exit EXIT
BACKUP_FILE=$backup bash -c "$RESTORE_CMD" || die "the restore failed; the install was not switched and the service stays stopped. The database may be partly restored: run this script again after fixing the cause"
restored=1

"$here/sonar-hop.sh" "$version" "$java" | sed 's/^/  /'
switched=1
systemctl reset-failed "$SERVICE_NAME" 2>/dev/null || true
systemctl start "$SERVICE_NAME"

waited=0 status=""
while [ "$waited" -lt "$START_TIMEOUT" ]; do
  status=$(status_of || true)
  [ "$status" != UP ] || break
  case "$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)" in
    inactive|failed) die "$SERVICE_NAME stopped while starting (status: ${status:-none}); read the service log" ;;
  esac
  [ "$(systemctl show -p SubState --value "$SERVICE_NAME" 2>/dev/null || true)" != auto-restart ] \
    || die "$SERVICE_NAME exited and systemd is restarting it (status: ${status:-none}); read the service log"
  sleep "$POLL_SECONDS"; waited=$((waited + POLL_SECONDS))
done
[ "$status" = UP ] || die "the rolled-back version did not come up (status: ${status:-none})"
reported=$(version_of || true)
[ "$reported" = "$version" ] || die "the server is UP but reports version ${reported:-none}, not $version"
log "after rollback: $(curl -s --max-time 30 "$SONAR_URL/api/system/status")"
log "rollback finished"

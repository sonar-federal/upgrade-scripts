#!/usr/bin/env bash
# Runs the SonarQube Server upgrade hops one after the other on the SonarQube host.
# For every hop: check, stop the service, run your database backup, switch the install tree
# (sonar-hop.sh), start, wait for the migration prompt, run the migration, wait for UP, check the
# version, then run your own post-hop check. Any failed step stops the run.
#
#   sudo ./sonar-upgrade.sh --check     check what can be checked, change nothing
#   sudo ./sonar-upgrade.sh             all hops
#   sudo ./sonar-upgrade.sh 2           only hop 2 (the server must already run the version hop 2 starts from)
#   sudo ./sonar-upgrade.sh --from 2    hop 2 and every hop after it (to carry on after a failed hop)
#
# Settings come from a bash file, sonar-upgrade.conf in this folder by default (override with
# SONAR_UPGRADE_CONF). See sonar-upgrade.conf.example for every setting.
#
# Run it in tmux or screen: a dropped SSH session must not interrupt a hop. The script also ignores
# SIGHUP once it has started.
#
# A failure after the service was stopped never restarts the old version by itself: the database may
# already be migrated. The README describes how to continue or roll back.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
conf="${SONAR_UPGRADE_CONF:-$here/sonar-upgrade.conf}"
test -r "$conf" || { echo "settings file not found: $conf (copy sonar-upgrade.conf.example)" >&2; exit 2; }
# Java defaults come first so that a HOPS list in the settings file can use them.
: "${JAVA17:=/usr/lib/jvm/jre-17-openjdk/bin/java}"
: "${JAVA21:=/usr/lib/jvm/java-21-openjdk/bin/java}"
# shellcheck disable=SC1090
source "$conf"

: "${SONAR_URL:=http://localhost:9000}"
: "${SERVICE_NAME:=sonarqube}"
: "${SONAR_LINK:=/opt/sonarqube}"
: "${STAGING_DIR:=/opt/staging}"
: "${ZIP_PREFIX:=sonarqube-enterprise}"
: "${BACKUP_CMD:=}"
: "${POST_HOP_CMD:=}"
: "${JDBC_FIX:=}"
: "${START_TIMEOUT:=300}"
: "${MIGRATION_TIMEOUT:=3600}"
: "${LOG_DIR:=$here}"
: "${POLL_SECONDS:=5}"
# number|full version|java|version the hop starts from (prefix)
if [ -z "${HOPS+x}" ]; then
  HOPS=(
    "1|9.9.9.104369|$JAVA17|8.9"
    "2|2025.1.8.123366|$JAVA17|9.9"
    "3|2026.1.9.135606|$JAVA21|2025.1"
    "4|2026.5.7.136475|$JAVA21|2026.1"
  )
fi
[[ "$POLL_SECONDS" =~ ^[1-9][0-9]*$ ]] || { echo "POLL_SECONDS must be a whole number of at least 1" >&2; exit 2; }
export SONAR_LINK STAGING_DIR ZIP_PREFIX SERVICE_NAME
# Settings that only sonar-hop.sh reads are passed on when the settings file sets them.
for name in SONAR_USER SONAR_GROUP UNIT_FILE UPDATE_UNIT EXTRA_PROPERTIES_FILE; do
  [ -z "${!name+x}" ] || export "${name?}"
done

check_only=0
only=""
from=""
from_set=0
usage="usage: $0 [--check] [hop number | --from hop number]"
while [ $# -gt 0 ]; do
  case "$1" in
    --check) check_only=1 ;;
    --from) [ "$from_set" = 0 ] && [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }; from="$2"; from_set=1; shift ;;
    --from=*) [ "$from_set" = 0 ] || { echo "$usage" >&2; exit 2; }; from="${1#--from=}"; from_set=1 ;;
    [1-9]) [ -z "$only" ] || { echo "$usage" >&2; exit 2; }; only="$1" ;;
    *) echo "$usage" >&2; exit 2 ;;
  esac
  shift
done
[ "$from_set" = 0 ] || [[ "$from" =~ ^[1-9]$ ]] || { echo "$usage" >&2; exit 2; }
[ -z "$from" ] || [ -z "$only" ] || { echo "use either a hop number or --from, not both" >&2; exit 2; }

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() { log "ERROR: $*"; exit 1; }

[ "$check_only" = 1 ] || [ "$(id -u)" = 0 ] || die "run as root (--check does not need it)"
if [ "$check_only" = 0 ]; then
  trap '' HUP
  logfile="$LOG_DIR/sonar-upgrade-$(date -u +%Y%m%dT%H%M%SZ).log"
  exec > >(tee -a "$logfile") 2>&1
  log "log file: $logfile"
fi
[ -n "$BACKUP_CMD" ] || die "BACKUP_CMD is not set in $conf; every hop needs a database backup before the switch"

api() { curl -s --max-time 30 "$@"; }
status_of() { api "$SONAR_URL/api/system/status" | sed -n 's/.*"status":"\([A-Z_]*\)".*/\1/p'; }
version_of() { api "$SONAR_URL/api/system/status" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p'; }

# True when systemd says the service is not running any more: inactive, failed, or waiting to be
# restarted after it exited (a unit with Restart=always shows "activating" with the sub-state
# "auto-restart"). A plain "activating" is a service that is still starting, so it does not count.
service_gone() {
  case "$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)" in inactive|failed) return 0 ;; esac
  [ "$(systemctl show -p SubState --value "$SERVICE_NAME" 2>/dev/null || true)" = auto-restart ]
}

# Waits until the web API reports one of the given statuses; prints the status that ended it.
wait_status() { # wait_status <timeout seconds> <status> [<status> ...]
  local limit=$1; shift
  local waited=0 status="" want
  while [ "$waited" -lt "$limit" ]; do
    status=$(status_of || true)
    for want in "$@"; do
      if [ "$status" = "$want" ]; then printf '%s' "$status"; return 0; fi
    done
    if service_gone; then printf SERVICE_EXITED; return 1; fi
    sleep "$POLL_SECONDS"; waited=$((waited + POLL_SECONDS))
  done
  printf '%s' "${status:-NO_ANSWER}"; return 1
}

# Waits for UP after the migration was started. DOWN is the status Sonar documents for a failed
# migration; it must be reported on three polls in a row before it counts, so a short change of
# state is not taken for a failure.
wait_migration() { # wait_migration <timeout seconds>
  local limit=$1 waited=0 down=0 status=""
  while [ "$waited" -lt "$limit" ]; do
    status=$(status_of || true)
    case "$status" in
      UP) printf UP; return 0 ;;
      # DB_MIGRATION_NEEDED again after the migration was accepted means the server restarted.
      DOWN|DB_MIGRATION_NEEDED) down=$((down + 1)); if [ "$down" -ge 3 ]; then printf '%s' "$status"; return 1; fi ;;
      "") ;;
      *) down=0 ;;
    esac
    if service_gone; then printf SERVICE_EXITED; return 1; fi
    sleep "$POLL_SECONDS"; waited=$((waited + POLL_SECONDS))
  done
  printf '%s' "${status:-NO_ANSWER}"; return 1
}

# Everything that can be checked while the server is still running.
preflight() { # preflight <number> <version> <java> <previous> <1: also check the running version and the hop inputs>
  local number=$1 version=$2 java=$3 previous=$4 check_running=$5 zip running_version expected out
  zip="$STAGING_DIR/$ZIP_PREFIX-$version.zip"
  [ -L "$SONAR_LINK" ] || die "hop $number: $SONAR_LINK must be a symlink to the install tree, not a plain directory (see the README, 'Install layout'); nothing was changed"
  test -f "$zip" || die "hop $number: zip is missing: $zip; nothing was changed"
  test -x "$java" || die "hop $number: $java is not installed; nothing was changed"
  if [ -f "$zip.sha256" ]; then
    expected=$(awk '{print $1; exit}' "$zip.sha256")
    [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || die "hop $number: $zip.sha256 does not start with a SHA-256 value; download it again; nothing was changed"
    (cd "$STAGING_DIR" && echo "$expected  $(basename "$zip")" | sha256sum -c --quiet -) \
      || die "hop $number: checksum of $(basename "$zip") does not match its .sha256 file; nothing was changed"
  else
    log "WARNING: hop $number: $zip.sha256 is missing; the zip is not checked"
  fi
  test ! -e "$(dirname "$SONAR_LINK")/sonarqube-$version" \
    || die "hop $number: $(dirname "$SONAR_LINK")/sonarqube-$version already exists (an earlier run); remove it if it is leftover; nothing was changed"
  if [ "$check_running" = 1 ]; then
    running_version=$(version_of || true)
    case "$running_version" in
      "$previous".*) ;;
      *) die "hop $number starts from $previous but the server runs ${running_version:-nothing}; nothing was changed" ;;
    esac
    # The same checks sonar-hop.sh makes later, while the service still runs.
    out=$(DRY_RUN=1 "$here/sonar-hop.sh" "$version" "$java" 2>&1) || { printf '%s\n' "$out"; die "hop $number: sonar-hop.sh would refuse this hop; nothing was changed"; }
  fi
}

stopped_for_hop=""   # a hop is in progress
service_stopped=0    # the stop was confirmed
link_before=""       # where the link pointed before the hop
switched=0           # sonar-hop.sh finished: the link and the unit point at the new version
on_exit() {
  rc=$?
  if [ "$rc" -ne 0 ] && [ -n "$stopped_for_hop" ]; then
    now=$(status_of || true)
    log "Hop $stopped_for_hop did not finish. Server status now: ${now:-no answer from the web API (service state: $(systemctl is-active "$SERVICE_NAME" 2>/dev/null || true))}"
    [ "$(readlink -f "$SONAR_LINK")" = "$link_before" ] || switched=1
    if [ "$service_stopped" = 0 ]; then
      log "The service did not stop; the old version is still running and nothing was changed."
    elif [ "$switched" = 0 ]; then
      log "The install was NOT switched: the link still points at the old version, which this script does not restart. Fix the cause shown above,"
      log "start the old version (systemctl start $SERVICE_NAME), remove the new tree if it was left behind, then run this hop again."
    else
      log "The service was stopped for this hop and the old version is NOT restarted by this script. If a status is shown above,"
      log "SonarQube is running but not usable (DB_MIGRATION_NEEDED, DB_MIGRATION_RUNNING and DOWN all mean that); if there is no answer, the web API is not up (check the service state shown above)."
      log "Read the log above, then continue or roll back as described in the README."
    fi
  fi
}
trap on_exit EXIT

# Pick the hops to run.
selected=()
for hop in "${HOPS[@]}"; do
  IFS='|' read -r number _ _ _ <<<"$hop"
  if { [ -z "$only" ] && [ -z "$from" ]; } || [ "$only" = "$number" ] || { [ -n "$from" ] && [ "$number" -ge "$from" ]; }; then selected+=("$hop"); fi
done
[ "${#selected[@]}" -gt 0 ] || die "no hop matches '${only:-$from}'"

if [ "$check_only" = 1 ]; then
  log "CHECK ONLY: nothing will be changed"
  # Only the first selected hop can be compared with the running version; later hops start from
  # a version that does not exist yet.
  check_running=1
  for hop in "${selected[@]}"; do
    IFS='|' read -r number version java previous <<<"$hop"
    preflight "$number" "$version" "$java" "$previous" "$check_running"
    check_running=0
    log "hop $number ($version): zip, checksum, java and tree name are fine"
  done
  log "check finished; no change was made. This does not test your backup command, the database login, disk space or POST_HOP_CMD."
  exit 0
fi

for hop in "${selected[@]}"; do
  IFS='|' read -r number version java previous <<<"$hop"
  log "=== hop $number: to $version ==="
  log "running before: $(api "$SONAR_URL/api/system/status")"
  preflight "$number" "$version" "$java" "$previous" 1

  stopped_for_hop=$number; service_stopped=0; switched=0; link_before=$(readlink -f "$SONAR_LINK")
  systemctl stop "$SERVICE_NAME" || true
  # Java exits with 143 when it is stopped, so systemd may report the unit as failed; that is normal.
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
    systemctl is-active --quiet "$SERVICE_NAME" || break
    sleep "$POLL_SECONDS"
  done
  if systemctl is-active --quiet "$SERVICE_NAME"; then die "hop $number: $SERVICE_NAME is still running after the stop; the backup was not taken"; fi
  service_stopped=1
  log "SonarQube stopped (unit state: $(systemctl is-active "$SERVICE_NAME" || true))"

  log "database backup for $version"
  HOP_NUMBER=$number HOP_VERSION=$version bash -c "$BACKUP_CMD" || die "hop $number: the backup command failed; the switch was not made"

  "$here/sonar-hop.sh" "$version" "$java" | sed 's/^/  /'
  switched=1
  systemctl reset-failed "$SERVICE_NAME" 2>/dev/null || true
  since=$(date '+%F %T')
  systemctl start "$SERVICE_NAME"

  if status=$(wait_status "$START_TIMEOUT" DB_MIGRATION_NEEDED UP); then
    log "after start: $status"
  elif [ "$number" = 1 ] && [[ "$JDBC_FIX" =~ ^(encrypt=false|trustServerCertificate=true)$ ]]; then
    # SQL Server driver certificate error: apply the documented setting once, only if the log shows it.
    pkix=$(journalctl -u "$SERVICE_NAME" --since "$since" --no-pager | grep -E 'PKIX|secure connection to SQL Server' | cut -c1-300 | head -4 || true)
    [ -n "$pkix" ] || die "hop 1 did not start (status: $status) and the log shows no certificate error; JDBC_FIX was not applied"
    printf '%s\n' "$pkix" | sed 's/^/  /'
    log "applying the documented JDBC setting: $JDBC_FIX"
    systemctl stop "$SERVICE_NAME" || true
    # Drop an existing setting of the same name, then append the documented one to the URL line.
    sed -i -E "/^sonar\\.jdbc\\.url=/{s/;${JDBC_FIX%%=*}=[^;]*//g;s#\$#;${JDBC_FIX}#;}" "$SONAR_LINK/conf/sonar.properties"
    systemctl reset-failed "$SERVICE_NAME" 2>/dev/null || true
    since=$(date '+%F %T')
    systemctl start "$SERVICE_NAME"
    status=$(wait_status "$START_TIMEOUT" DB_MIGRATION_NEEDED UP) || die "still not up after the JDBC setting (status: $status)"
    log "after the JDBC setting: $status"
  else
    err=$(journalctl -u "$SERVICE_NAME" --since "$since" --no-pager 2>/dev/null | grep -E 'Caused by|ERROR|Exception' | cut -c1-250 | tail -3 || true)
    [ -z "$err" ] || { log "last errors in the service log:"; printf '%s\n' "$err" | sed 's/^/  /'; }
    die "hop $number: the server did not start (status: $status). For a certificate error on SQL Server see JDBC_FIX in the settings file and the README"
  fi

  if [ "$status" = DB_MIGRATION_NEEDED ]; then
    started=$(date +%s)
    log "migration: $(api -X POST --max-time 60 "$SONAR_URL/api/system/migrate_db" | cut -c1-160)"
    end=$(wait_migration "$MIGRATION_TIMEOUT") || die "hop $number: the migration did not finish (status: ${end:-none}); see the log of the service"
    log "migration finished: UP after $(( $(date +%s) - started )) s"
  fi
  reported=$(version_of || true)
  [ "$reported" = "$version" ] || die "hop $number: the server is UP but reports version ${reported:-none}, not $version"
  log "status: $(api "$SONAR_URL/api/system/status")"
  stopped_for_hop=""   # the new version is up and is the right one; a later failure is a failed check, not an outage

  if [ -n "$POST_HOP_CMD" ]; then
    log "post-hop check"
    HOP_NUMBER=$number HOP_VERSION=$version bash -c "$POST_HOP_CMD" || die "hop $number: the post-hop check failed"
  fi
  log "=== hop $number done ==="
done
log "all requested hops finished"

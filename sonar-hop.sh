#!/usr/bin/env bash
# Installs one SonarQube Server version next to the running one and points the service
# at it. It does not start the new version.
#
#   sonar-hop.sh <full-version> <java-binary> [jdbc-url-suffix]
#
#   full-version      for example 9.9.9.104369 (the zip must already be in STAGING_DIR)
#   java-binary       the java the service must use, for example /usr/lib/jvm/jre-17-openjdk/bin/java
#   jdbc-url-suffix   optional, for example ";encrypt=false". Replaces the encrypt setting of
#                     the JDBC URL. Left out, the URL of the running version is carried over unchanged.
#
# Settings (environment variables, defaults in brackets):
#   SONAR_LINK [/opt/sonarqube]            symlink that points at the active install tree
#   STAGING_DIR [/opt/staging]             folder that holds the downloaded zip and its .sha256 file
#   ZIP_PREFIX [sonarqube-enterprise]      the zip is <prefix>-<version>.zip (use "sonarqube" for Community Build)
#   SERVICE_NAME [sonarqube]               systemd service name
#   UNIT_FILE [/etc/systemd/system/<SERVICE_NAME>.service]
#   SONAR_USER [sonarqube], SONAR_GROUP [same as user]   owner of the install tree
#   UPDATE_UNIT [1]                        1: rewrite ExecStart and Description in the unit file. Set 0 if
#                                          your unit starts SonarQube another way (for example bin/.../sonar.sh)
#                                          and handle the Java version yourself
#   EXTRA_PROPERTIES_FILE []               file of extra sonar.properties lines to append to the new tree
#                                          (for example your LDAP settings)
#   DRY_RUN [0]                            1: run every check, print the plan, change nothing
#
# The old conf/sonar.properties is not copied. Only the settings that identify the database
# (url, username, password) and the listener (host, port) are carried into the new file;
# everything else goes in through EXTRA_PROPERTIES_FILE.
#
# Run on its own, everything is checked before the service is stopped, so a bad input leaves the
# running server untouched. sonar-upgrade.sh runs the same checks with DRY_RUN=1 before it stops
# anything. Running it again for the version that is already active does nothing.
#
# SONAR_LINK must be a symlink to the active install tree. If your installation is a plain
# directory, convert it once first (see the README).
set -euo pipefail

usage="usage: $0 <full-version> <java-binary> [jdbc-url-suffix]"
version="${1:?$usage}"
java_bin="${2:?$usage}"
jdbc_suffix="${3:-}"

link="${SONAR_LINK:-/opt/sonarqube}"
staging="${STAGING_DIR:-/opt/staging}"
zip_prefix="${ZIP_PREFIX:-sonarqube-enterprise}"
service="${SERVICE_NAME:-sonarqube}"
unit="${UNIT_FILE:-/etc/systemd/system/${service}.service}"
sonar_user="${SONAR_USER:-sonarqube}"
sonar_group="${SONAR_GROUP:-$sonar_user}"
update_unit="${UPDATE_UNIT:-1}"
extra_props="${EXTRA_PROPERTIES_FILE:-}"
dry_run="${DRY_RUN:-0}"

# The folder is resolved the same way readlink -f resolves the old tree (symlinked parents), so the
# two can be compared.
base_dir=$(cd "$(dirname "$link")" 2>/dev/null && pwd -P) || { echo "ERROR: folder of $link not found" >&2; exit 1; }
new_dir="${base_dir}/sonarqube-${version}"
zip="${staging}/${zip_prefix}-${version}.zip"

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }
# \, & and # are special in the replacement text of the sed commands that write the unit file
esc() { printf '%s' "$1" | sed -e 's/[\\&#]/\\&/g'; }
die() { log "ERROR: $*"; exit 1; }

# --- Checks that must pass before anything changes ------------------------------------
[[ "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)+$ ]] || die "version looks wrong: $version"
[ -z "$jdbc_suffix" ] || [[ "$jdbc_suffix" =~ ^\;[A-Za-z]+=[A-Za-z0-9]+$ ]] \
  || die "jdbc-url-suffix must look like ;encrypt=false (got: $jdbc_suffix)"
[ "$dry_run" = 1 ] || [ "$(id -u)" = 0 ] || die "run as root (or set DRY_RUN=1 to only check)"
id -u "$sonar_user" >/dev/null 2>&1 || die "the service user '$sonar_user' does not exist; set SONAR_USER to the account that owns your install tree"
test -x "$java_bin" || die "java binary not found: $java_bin"
[[ "$java_bin" =~ ^[^[:space:]%]+$ ]] || die "the java path may not contain spaces or % (systemd would misread it): $java_bin"
if [ "$update_unit" = 1 ]; then
  test -f "$unit" || die "unit file not found: $unit"
  grep -q '^ExecStart=.*sonar-application' "$unit" \
    || die "$unit does not start SonarQube with 'java -jar .../sonar-application-<version>.jar'; set UPDATE_UNIT=0 and switch Java yourself"
fi
[ -L "$link" ] || die "$link must be a symlink to an install tree, not a plain directory (see the README, section 'Install layout')"
old_dir=$(readlink -f "$link") || die "$link does not point at an install tree"
if [ "$old_dir" = "$new_dir" ]; then
  # The link may already be switched while the unit is not (an earlier run failed in between).
  if [ "$update_unit" = 1 ] && ! grep -qF "ExecStart=$java_bin -jar $link/lib/sonar-application-${version}.jar" "$unit"; then
    log "$version is the active tree but the unit does not start it with $java_bin; updating the unit"
    if [ "$dry_run" != 1 ]; then
      sed -i -E "s#^ExecStart=.*#ExecStart=$(esc "$java_bin") -jar $(esc "$link")/lib/sonar-application-${version}.jar -Dsonar.log.console=true#" "$unit"
      sed -i -E "s#^Description=.*#Description=SonarQube Server ${version}#" "$unit"
      systemctl daemon-reload
      log "unit now: $(grep '^ExecStart=' "$unit")"
    fi
    exit 0
  fi
  log "$version is already the active version; nothing to do"
  exit 0
fi
old_props="$old_dir/conf/sonar.properties"
test -r "$old_props" || die "cannot read $old_props"
[ -z "$extra_props" ] || test -r "$extra_props" || die "cannot read EXTRA_PROPERTIES_FILE: $extra_props"

get() { grep -E "^${1//./\\.}=" "$old_props" | tail -1 | cut -d= -f2- | tr -d '\r' || true; }
jdbc_url=$(get sonar.jdbc.url)
jdbc_user=$(get sonar.jdbc.username)
jdbc_pass=$(get sonar.jdbc.password)
web_host=$(get sonar.web.host)
web_port=$(get sonar.web.port)
for pair in "sonar.jdbc.url:$jdbc_url" "sonar.jdbc.username:$jdbc_user" "sonar.jdbc.password:$jdbc_pass"; do
  [ -n "${pair#*:}" ] || die "${pair%%:*} is not set in $old_props"
done

if [ ! -d "$new_dir" ]; then
  test -f "$zip" || die "zip not found: $zip"
  if [ -f "$zip.sha256" ]; then
    expected=$(awk '{print $1; exit}' "$zip.sha256")
    [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || die "$zip.sha256 does not start with a SHA-256 value; download it again"
    (cd "$staging" && echo "$expected  $(basename "$zip")" | sha256sum -c --quiet -) || die "checksum mismatch for $zip"
    log "checksum of $(basename "$zip") matches its .sha256 file"
  else
    log "WARNING: $zip.sha256 is missing; the zip was not checked"
  fi
fi
log "current install: $old_dir"

if [ "$dry_run" = 1 ]; then
  log "DRY RUN: would unpack $zip to $new_dir (unless it exists), write its sonar.properties,"
  log "DRY RUN: stop $service, point $link at $new_dir and set Java to $java_bin. Nothing was changed."
  exit 0
fi

# --- Unpack into a temporary name so an interrupted run cannot leave a half tree -------
if [ ! -d "$new_dir" ]; then
  tmp_dir=$(mktemp -d "$(dirname "$new_dir")/.unpack.XXXXXX")
  trap 'rm -rf "$tmp_dir"' EXIT
  unzip -q "$zip" -d "$tmp_dir"
  mv "$tmp_dir/sonarqube-${version}" "$new_dir"
  rm -rf "$tmp_dir"; trap - EXIT
fi
jar="$new_dir/lib/sonar-application-${version}.jar"
test -f "$jar" || die "application jar not found: $jar"
chown -R "$sonar_user:$sonar_group" "$new_dir"

# --- Fresh properties file for the new tree ---------------------------------------------
props="$new_dir/conf/sonar.properties"
# A tree that already carries its own settings (a rollback target, or a rerun) is left alone.
if ! grep -qE '^(# Settings carried over|sonar\.jdbc\.url=)' "$props"; then
  {
    printf '\n# Settings carried over from %s\n' "$(basename "$old_dir")"
    # Existing JDBC options are kept. Only an encrypt setting is replaced, and only when
    # a suffix is given.
    if [ -n "$jdbc_suffix" ]; then
      jdbc_url=$(printf '%s' "$jdbc_url" | sed -E 's/;encrypt=[^;]*//')${jdbc_suffix}
    fi
    printf 'sonar.jdbc.url=%s\n' "$jdbc_url"
    printf 'sonar.jdbc.username=%s\n' "$jdbc_user"
    printf 'sonar.jdbc.password=%s\n' "$jdbc_pass"
    [ -z "$web_host" ] || printf 'sonar.web.host=%s\n' "$web_host"
    [ -z "$web_port" ] || printf 'sonar.web.port=%s\n' "$web_port"
    if [ -n "$extra_props" ]; then
      printf '\n# Additional settings from %s\n' "$(basename "$extra_props")"
      cat "$extra_props"
    fi
  } >> "$props"
fi
chown "$sonar_user:$sonar_group" "$props"
chmod 640 "$props"

# --- Switch. The service is stopped only now, with everything in place ------------------
systemctl stop "$service"
log "service stopped"
ln -sfn "$new_dir" "$link"
if [ "$update_unit" = 1 ]; then
  sed -i -E "s#^ExecStart=.*#ExecStart=$(esc "$java_bin") -jar $(esc "$link")/lib/sonar-application-${version}.jar -Dsonar.log.console=true#" "$unit"
  sed -i -E "s#^Description=.*#Description=SonarQube Server ${version}#" "$unit"
  systemctl daemon-reload
  log "unit now: $(grep '^ExecStart=' "$unit")"
fi
log "jdbc url: $(grep -E '^sonar.jdbc.url=' "$props" | tail -1 | sed -E 's/(password=)[^;]*/\1***/I')"
log "switched to $version; service is stopped"

#!/usr/bin/env bash
# Deploys a released version of a Disc Golf app on the VPS.
# See deploy/README.md for the server layout and the one-time setup.
set -euo pipefail

GITHUB_OWNER="${GITHUB_OWNER:-Mickss}"
APPS_DIR="${DG_APPS_DIR:-$HOME/dg-apps}"
WEB_ROOT="${DG_WEB_ROOT:-/var/www/html/app.disc-golf.pl}"
HEALTH_TIMEOUT="${DG_HEALTH_TIMEOUT:-120}"
STABLE_SECONDS="${DG_STABLE_SECONDS:-10}"
BACKUP_DATABASES="${DG_BACKUP_DATABASES:-disc_golf}"
BACKUP_KEEP="${DG_BACKUP_KEEP:-14}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

RELEASES_DIR="$APPS_DIR/releases"
CURRENT_DIR="$APPS_DIR/current"
BACKUPS_DIR="$APPS_DIR/backups"
HISTORY_LOG="$APPS_DIR/deploy-history.log"

# app name -> "kind port" (kind: jar | dotnet | static)
declare -A APPS=(
  [axion-api-gateway]="jar 24001"
  [axion-auth-service]="jar 24003"
  [disc-golf-service]="jar 25001"
  [axion-mail-service]="dotnet 24004"
  [disc-golf-ui]="static -"
)

usage() {
  cat <<EOF
Usage: $(basename "$0") <command> [args]

  deploy <app> <version>   download, verify, switch and restart (auto rollback on failure)
  rollback <app>           switch back to the previously deployed version
  status                   show deployed versions and service states
  versions <app>           list downloaded versions of an app
  install-unit <app>       install/replace the systemd unit of an app (does not start it)
  backup-db                dump the database to ~/dg-apps/backups (keeps the newest $BACKUP_KEEP)
  backups                  list database backups

Apps: ${!APPS[*]}
EOF
}

log()  { printf '[deploy] %s\n' "$*"; }
die()  { printf '[deploy] ERROR: %s\n' "$*" >&2; exit 1; }

app_kind() { local spec="${APPS[$1]}"; echo "${spec% *}"; }
app_port() { local spec="${APPS[$1]}"; echo "${spec#* }"; }
artifact_ext() { [[ "$(app_kind "$1")" == jar ]] && echo jar || echo zip; }

require_app() {
  [[ -n "${1:-}" && -n "${APPS[$1]+x}" ]] || die "unknown app '${1:-}'. Known: ${!APPS[*]}"
}

require_version() {
  [[ "${1:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || die "invalid version '${1:-}', expected e.g. 1.2.3"
}

current_release() {
  local link="$CURRENT_DIR/$1"
  if [[ -L "$link" ]]; then basename "$(readlink "$link")"; fi
}

previous_release() {
  local f="$CURRENT_DIR/$1.previous"
  if [[ -f "$f" ]]; then cat "$f"; fi
}

record_history() {
  printf '%s user=%s app=%s from=%s to=%s result=%s\n' \
    "$(date -u +%FT%TZ)" "$(id -un)" "$1" "${2:-none}" "$3" "$4" >> "$HISTORY_LOG"
}

unzip_to() {
  if command -v unzip >/dev/null; then
    unzip -q "$1" -d "$2"
  else
    python3 -m zipfile -e "$1" "$2"
  fi
}

# Downloads (if needed) and verifies a release, then prepares <release>/app.
fetch_release() {
  local app="$1" version="$2"
  local ext artifact dir url tmp
  ext="$(artifact_ext "$app")"
  artifact="$app-$version.$ext"
  dir="$RELEASES_DIR/$app-$version"
  url="https://github.com/$GITHUB_OWNER/$app/releases/download/v$version"

  if [[ ! -f "$dir/$artifact" || ! -f "$dir/SHA256SUMS" ]]; then
    log "downloading $artifact"
    tmp="$(mktemp -d "$RELEASES_DIR/.download-XXXXXX")"
    if ! (cd "$tmp" && curl -fsSLO "$url/$artifact" && curl -fsSLO "$url/SHA256SUMS"); then
      rm -rf "$tmp"
      die "download failed: $url/$artifact (does release v$version exist?)"
    fi
    mkdir -p "$dir"
    mv "$tmp/$artifact" "$tmp/SHA256SUMS" "$dir/"
    rm -rf "$tmp"
  fi

  log "verifying checksum"
  (cd "$dir" && sha256sum --quiet -c SHA256SUMS) || die "checksum mismatch in $dir"

  if [[ ! -d "$dir/app" ]]; then
    rm -rf "$dir/app.tmp"
    mkdir "$dir/app.tmp"
    if [[ "$ext" == jar ]]; then
      cp "$dir/$artifact" "$dir/app.tmp/app.jar"
    else
      unzip_to "$dir/$artifact" "$dir/app.tmp"
    fi
    mv "$dir/app.tmp" "$dir/app"
  fi
}

switch_current() {
  local app="$1" release="$2"
  ln -sfn "../releases/$release" "$CURRENT_DIR/.$app.tmp"
  mv -T "$CURRENT_DIR/.$app.tmp" "$CURRENT_DIR/$app"
}

port_pids() {
  sudo ss -ltnpH "sport = :$1" | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u
}

unit_main_pid() { systemctl show -p MainPID --value "$1.service"; }

# Refuses to continue if the port is held by a process that is not this app's service.
check_port_owner() {
  local app="$1" port pid main
  port="$(app_port "$app")"
  main="$(unit_main_pid "$app")"
  for pid in $(port_pids "$port"); do
    if [[ "$pid" != "$main" ]]; then
      ps -o pid=,lstart=,args= -p "$pid" >&2 || true
      die "port $port is held by PID $pid, which is not $app.service. Stop it first (see README)."
    fi
  done
}

wait_healthy() {
  local app="$1" port pid deadline restarts
  port="$(app_port "$app")"
  restarts="$(systemctl show -p NRestarts --value "$app.service")"
  deadline=$((SECONDS + HEALTH_TIMEOUT))
  log "waiting up to ${HEALTH_TIMEOUT}s for $app.service on port $port"
  while (( SECONDS < deadline )); do
    if systemctl is-failed --quiet "$app.service" \
        || [[ "$(systemctl show -p NRestarts --value "$app.service")" != "$restarts" ]]; then
      log "$app.service crashed during startup"
      return 1
    fi
    pid="$(unit_main_pid "$app")"
    if [[ "$pid" != 0 ]] && grep -qx "$pid" <<<"$(port_pids "$port")"; then
      sleep "$STABLE_SECONDS"
      if systemctl is-active --quiet "$app.service" && [[ "$(unit_main_pid "$app")" == "$pid" ]]; then
        log "$app.service is healthy (PID $pid, port $port)"
        return 0
      fi
      log "$app.service restarted during the stability check"
      return 1
    fi
    sleep 2
  done
  log "timeout: $app.service is not listening on port $port"
  return 1
}

# Runs inside `if`, where `set -e` is off, so failures must be returned explicitly.
restart_and_check() {
  local app="$1"
  if [[ "$(app_kind "$app")" == static ]]; then
    local src="$CURRENT_DIR/$app/app/"
    [[ -f "${src}index.html" ]] || { log "index.html missing in $src"; return 1; }
    sudo rsync -rlt --delete --chmod=D755,F644 "$src" "$WEB_ROOT/" || return 1
    cmp -s "${src}index.html" "$WEB_ROOT/index.html"
    return
  fi
  systemctl cat "$app.service" >/dev/null 2>&1 || die "$app.service is not installed. Run: $0 install-unit $app"
  # Clears a previous start-limit hit so a rollback restart is not refused.
  sudo systemctl reset-failed "$app.service" 2>/dev/null || true
  sudo systemctl restart "$app.service" || return 1
  wait_healthy "$app"
}

show_failure_logs() {
  [[ "$(app_kind "$1")" == static ]] && return
  log "last log lines of $1.service:"
  sudo journalctl -u "$1.service" -n 30 --no-pager >&2 || true
}

cmd_deploy() {
  local app="$1" version="$2" release from
  require_app "$app"
  require_version "$version"
  release="$app-$version"
  from="$(current_release "$app")"

  [[ "$from" != "$release" ]] || die "$release is already deployed"
  fetch_release "$app" "$version"
  [[ "$(app_kind "$app")" == static ]] || check_port_owner "$app"

  log "switching $app: ${from:-none} -> $release"
  switch_current "$app" "$release"
  if restart_and_check "$app"; then
    [[ -n "$from" ]] && echo "$from" > "$CURRENT_DIR/$app.previous"
    record_history "$app" "$from" "$release" ok
    log "OK: $release deployed"
    return 0
  fi

  show_failure_logs "$app"
  if [[ -z "$from" ]]; then
    [[ "$(app_kind "$app")" == static ]] || sudo systemctl stop "$app.service"
    record_history "$app" "$from" "$release" failed-no-previous
    die "$release failed and there is no previous version to roll back to ($app stopped)"
  fi
  log "rolling back to $from"
  switch_current "$app" "$from"
  if restart_and_check "$app"; then
    record_history "$app" "$from" "$release" failed-rolled-back
    die "$release failed, rolled back to $from"
  fi
  record_history "$app" "$from" "$release" failed-rollback-failed
  die "$release failed AND rollback to $from failed - manual action needed"
}

cmd_rollback() {
  local app="$1" from to
  require_app "$app"
  from="$(current_release "$app")"
  to="$(previous_release "$app")"
  [[ -n "$to" ]] || die "no previous version recorded for $app"
  [[ -d "$RELEASES_DIR/$to/app" ]] || die "$RELEASES_DIR/$to/app does not exist"

  log "rolling back $app: $from -> $to"
  switch_current "$app" "$to"
  if restart_and_check "$app"; then
    echo "$from" > "$CURRENT_DIR/$app.previous"
    record_history "$app" "$from" "$to" rollback-ok
    log "OK: $to is active"
    return 0
  fi
  show_failure_logs "$app"
  record_history "$app" "$from" "$to" rollback-failed
  die "rollback to $to failed - manual action needed"
}

cmd_status() {
  local app state
  printf '%-20s %-30s %-30s %s\n' APP CURRENT PREVIOUS STATE
  for app in $(printf '%s\n' "${!APPS[@]}" | sort); do
    if [[ "$(app_kind "$app")" == static ]]; then
      state="static ($WEB_ROOT)"
    else
      state="$(systemctl is-active "$app.service" 2>/dev/null) / $(systemctl is-enabled "$app.service" 2>/dev/null)" || true
    fi
    printf '%-20s %-30s %-30s %s\n' "$app" "$(current_release "$app")" "$(previous_release "$app")" "$state"
  done
}

cmd_versions() {
  require_app "$1"
  find "$RELEASES_DIR" -maxdepth 1 -type d -name "$1-*" -printf '%f\n' | sort -V
}

cmd_install_unit() {
  local app="$1" template target backup_dir java dotnet
  require_app "$app"
  [[ "$(app_kind "$app")" != static ]] || die "$app has no systemd unit"
  template="$SCRIPT_DIR/systemd/$app.service.in"
  target="/etc/systemd/system/$app.service"
  backup_dir="/etc/disc-golf/backup"
  [[ -f "$template" ]] || die "missing template $template"
  java="$(command -v java || echo /usr/bin/java)"
  dotnet="$(command -v dotnet || echo /usr/bin/dotnet)"

  if [[ -f "$target" ]]; then
    sudo install -d -m 700 "$backup_dir"
    sudo cp -p "$target" "$backup_dir/$app.service.$(date +%F-%H%M%S)"
    log "backed up existing $target to $backup_dir"
  fi
  sed -e "s|@APPS_DIR@|$APPS_DIR|g" -e "s|@USER@|$(id -un)|g" \
      -e "s|@JAVA@|$java|g" -e "s|@DOTNET@|$dotnet|g" "$template" \
    | sudo tee "$target" >/dev/null
  sudo chmod 644 "$target"
  sudo systemctl daemon-reload
  sudo systemctl enable "$app.service"
  log "installed and enabled $target (not started)"
}

cmd_backup_db() {
  local name file tmp db
  [[ "$BACKUP_KEEP" =~ ^[1-9][0-9]*$ ]] || die "DG_BACKUP_KEEP must be a positive number"
  # shellcheck disable=SC2086
  for db in $BACKUP_DATABASES; do
    sudo mariadb -N -e "SELECT 1 FROM information_schema.schemata WHERE schema_name = '$db'" | grep -qx 1 \
      || die "database '$db' does not exist"
  done

  install -d -m 700 "$BACKUPS_DIR"
  name="db-$(date +%F-%H%M%S).sql.gz"
  file="$BACKUPS_DIR/$name"
  tmp="$BACKUPS_DIR/.$name.tmp"
  log "dumping $BACKUP_DATABASES to $file"
  # shellcheck disable=SC2086
  if ! (umask 077 && sudo mariadb-dump --single-transaction --routines --triggers --events \
          --databases $BACKUP_DATABASES | gzip > "$tmp"); then
    rm -f "$tmp"
    die "mariadb-dump failed"
  fi
  if ! zcat "$tmp" | tail -n 1 | grep -q '^-- Dump completed'; then
    rm -f "$tmp"
    die "backup is incomplete"
  fi
  mv "$tmp" "$file"
  log "OK: $file ($(du -h "$file" | cut -f1))"

  find "$BACKUPS_DIR" -maxdepth 1 -type f -name 'db-*.sql.gz' -printf '%f\n' | sort -r \
    | tail -n +"$((BACKUP_KEEP + 1))" | while read -r old; do
        rm -f "$BACKUPS_DIR/$old"
        log "removed old backup $old"
      done
}

cmd_backups() {
  [[ -d "$BACKUPS_DIR" ]] || { log "no backups in $BACKUPS_DIR"; return 0; }
  find "$BACKUPS_DIR" -maxdepth 1 -type f -name 'db-*.sql.gz' -printf '%f  %s bytes\n' | sort
}

main() {
  [[ "$(id -u)" != 0 ]] || die "run as the app user (it uses sudo where needed), not as root"
  local cmd="${1:-}"
  [[ -n "$cmd" ]] || { usage; exit 1; }
  shift

  mkdir -p "$RELEASES_DIR" "$CURRENT_DIR"
  exec 9>"$APPS_DIR/.deploy.lock"
  flock -n 9 || die "another deploy is running"

  case "$cmd" in
    deploy)       [[ $# -eq 2 ]] || { usage; exit 1; }; cmd_deploy "$1" "$2" ;;
    rollback)     [[ $# -eq 1 ]] || { usage; exit 1; }; cmd_rollback "$1" ;;
    status)       cmd_status ;;
    versions)     [[ $# -eq 1 ]] || { usage; exit 1; }; cmd_versions "$1" ;;
    install-unit) [[ $# -eq 1 ]] || { usage; exit 1; }; cmd_install_unit "$1" ;;
    backup-db)    [[ $# -eq 0 ]] || { usage; exit 1; }; cmd_backup_db ;;
    backups)      cmd_backups ;;
    -h|--help|help) usage ;;
    *) usage; exit 1 ;;
  esac
}

main "$@"

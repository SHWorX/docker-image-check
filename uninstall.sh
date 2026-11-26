#!/usr/bin/env bash
# Remove docker-image-check (script, systemd units and/or cron job).
# Configuration is retained unless --purge-config is given.
set -Eeuo pipefail

readonly SCRIPT_NAME=docker-image-check
readonly CONFIG_DIR=/etc/docker-image-check
readonly CONFIG_FILE=$CONFIG_DIR/config.conf
readonly SCHEDULER_FILE=$CONFIG_DIR/scheduler
readonly INSTALL_BIN=/usr/local/bin/docker-image-check.sh
readonly RUN_DIR=/run/docker-image-check
readonly SERVICE_FILE=/etc/systemd/system/docker-image-check.service
readonly TIMER_FILE=/etc/systemd/system/docker-image-check.timer
readonly TMPFILES_FILE=/etc/tmpfiles.d/docker-image-check.conf
readonly CRON_FILE=/etc/cron.d/docker-image-check
readonly LOGROTATE_FILE=/etc/logrotate.d/docker-image-check
readonly CRON_LOG=/var/log/docker-image-check.log

usage() {
  cat <<'USAGE'
Usage: sudo ./uninstall.sh [--purge-config]

Remove the checker together with whatever scheduler integration is installed
(systemd service and timer, and/or cron job). Configuration and credentials
are preserved by default. A crontab entry you added yourself with
--scheduler none is not touched; remove it with `crontab -e`.

Options:
  --purge-config  Also permanently delete /etc/docker-image-check/config.conf
                  and the cron log file /var/log/docker-image-check.log.
  -h, --help      Show this help.
USAGE
}

fail() { printf '%s: %s\n' "$SCRIPT_NAME uninstaller: error" "$*" >&2; exit 1; }
info() { printf '%s: %s\n' "$SCRIPT_NAME uninstaller: info" "$*"; }

purge_config=false
while (($#)); do
  case $1 in
    --purge-config) purge_config=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "unknown option: $1 (use --help)" ;;
  esac
done

(( EUID == 0 )) || fail "run this uninstaller as root (for example: sudo ./uninstall.sh)"

# systemd integration (skipped silently on systems without systemd). These
# operations are intentionally tolerant of units that were never enabled or
# are already inactive.
have_systemctl=false
if command -v systemctl >/dev/null 2>&1; then have_systemctl=true; fi

if [[ $have_systemctl == true ]]; then
  systemctl disable --now docker-image-check.timer >/dev/null 2>&1 || true
  systemctl stop docker-image-check.service >/dev/null 2>&1 || true
fi
rm -f -- "$TIMER_FILE" "$SERVICE_FILE" "$TMPFILES_FILE"
rmdir -- "$RUN_DIR" 2>/dev/null || rm -rf -- "$RUN_DIR"
if [[ $have_systemctl == true ]]; then
  systemctl daemon-reload >/dev/null 2>&1 || true
  systemctl reset-failed docker-image-check.service >/dev/null 2>&1 || true
fi

# cron integration
rm -f -- "$CRON_FILE" "$LOGROTATE_FILE"

rm -f -- "$INSTALL_BIN" "$SCHEDULER_FILE"
info "removed the script and scheduler integration"

if [[ $purge_config == true ]]; then
  rm -f -- "$CONFIG_FILE" "$CRON_LOG"
  rmdir -- "$CONFIG_DIR" 2>/dev/null || true
  info "configuration, credentials and cron log removed"
else
  info "configuration preserved at $CONFIG_FILE"
fi

info "uninstallation complete"

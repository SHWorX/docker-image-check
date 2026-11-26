#!/usr/bin/env bash
# Remove docker-image-check. Configuration is retained unless --purge-config is given.
set -Eeuo pipefail

readonly SCRIPT_NAME=docker-image-check
readonly CONFIG_DIR=/etc/docker-image-check
readonly CONFIG_FILE=$CONFIG_DIR/config.conf
readonly INSTALL_BIN=/usr/local/bin/docker-image-check.sh
readonly SERVICE_FILE=/etc/systemd/system/docker-image-check.service
readonly TIMER_FILE=/etc/systemd/system/docker-image-check.timer
readonly TMPFILES_FILE=/etc/tmpfiles.d/docker-image-check.conf

usage() {
  cat <<'USAGE'
Usage: sudo ./uninstall.sh [--purge-config]

Remove the checker, systemd service, and timer. Configuration and credentials
are preserved by default.

Options:
  --purge-config  Also permanently delete /etc/docker-image-check/config.conf.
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
command -v systemctl >/dev/null 2>&1 || fail "systemctl is required"

# Stop before removing unit files. These operations are intentionally tolerant
# of units that were never enabled or are already inactive.
systemctl disable --now docker-image-check.timer >/dev/null 2>&1 || true
systemctl stop docker-image-check.service >/dev/null 2>&1 || true

rm -f -- "$TIMER_FILE" "$SERVICE_FILE" "$INSTALL_BIN" "$TMPFILES_FILE"
rmdir -- /run/docker-image-check 2>/dev/null || rm -rf -- /run/docker-image-check
systemctl daemon-reload || fail "systemd daemon-reload failed after removing unit files"
systemctl reset-failed docker-image-check.service >/dev/null 2>&1 || true

if [[ $purge_config == true ]]; then
  rm -f -- "$CONFIG_FILE"
  rmdir -- "$CONFIG_DIR" 2>/dev/null || true
  info "configuration and credentials removed"
else
  info "configuration preserved at $CONFIG_FILE"
fi

info "uninstallation complete"

#!/usr/bin/env bash
# Install docker-image-check and its systemd service/timer.
set -Eeuo pipefail

readonly SCRIPT_NAME=docker-image-check
readonly SOURCE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
readonly INSTALL_BIN_DIR=/usr/local/bin
readonly CONFIG_DIR=/etc/docker-image-check
readonly CONFIG_FILE=$CONFIG_DIR/config.conf
readonly SYSTEMD_DIR=/etc/systemd/system
readonly SERVICE_FILE=$SYSTEMD_DIR/docker-image-check.service
readonly TIMER_FILE=$SYSTEMD_DIR/docker-image-check.timer

usage() {
  cat <<'USAGE'
Usage: sudo ./install.sh [--config FILE]

Install the checker and systemd units. An existing configuration is preserved.
If no configuration exists, config.example is installed and the timer is left
disabled until the required email settings have been configured. Run the
installer again to enable the timer.

Options:
  --config FILE  Use FILE as the initial configuration instead of config.example.
  -h, --help     Show this help.
USAGE
}

fail() { printf '%s: %s\n' "$SCRIPT_NAME installer: error" "$*" >&2; exit 1; }
info() { printf '%s: %s\n' "$SCRIPT_NAME installer: info" "$*"; }
warn() { printf '%s: %s\n' "$SCRIPT_NAME installer: warning" "$*" >&2; }

config_source=""
use_template=true
while (($#)); do
  case $1 in
    --config)
      (($# >= 2)) || fail "--config requires a file path"
      config_source=$2
      use_template=false
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *) fail "unknown option: $1 (use --help)" ;;
  esac
done

(( EUID == 0 )) || fail "run this installer as root (for example: sudo ./install.sh)"

for file in "$SOURCE_DIR/docker-image-check.sh" \
            "$SOURCE_DIR/systemd/docker-image-check.service" \
            "$SOURCE_DIR/systemd/docker-image-check.timer"; do
  [[ -f $file && -r $file ]] || fail "required project file is missing or unreadable: $file"
done
if [[ -n $config_source ]]; then
  [[ -f $config_source && ! -L $config_source && -r $config_source ]] ||
    fail "configuration source must be a readable regular file (not a symlink): $config_source"
else
  config_source=$SOURCE_DIR/config.example
  [[ -f $config_source && -r $config_source ]] || fail "config.example is missing or unreadable"
fi

id coder >/dev/null 2>&1 || fail "required service account 'coder' does not exist"
getent group docker >/dev/null 2>&1 || fail "required Docker group 'docker' does not exist"
command -v systemctl >/dev/null 2>&1 || fail "systemctl is required"
if [[ -e $CONFIG_FILE || -L $CONFIG_FILE ]]; then
  [[ -f $CONFIG_FILE && ! -L $CONFIG_FILE ]] || fail "existing configuration is not a regular file: $CONFIG_FILE"
fi

# Install immutable program/unit files. Configuration is handled separately so
# a repeated installation can never overwrite credentials or local settings.
install -d -o root -g root -m 0755 "$INSTALL_BIN_DIR" "$CONFIG_DIR" "$SYSTEMD_DIR"
install -o root -g root -m 0755 "$SOURCE_DIR/docker-image-check.sh" "$INSTALL_BIN_DIR/docker-image-check.sh"
install -o root -g root -m 0644 "$SOURCE_DIR/systemd/docker-image-check.service" "$SERVICE_FILE"
install -o root -g root -m 0644 "$SOURCE_DIR/systemd/docker-image-check.timer" "$TIMER_FILE"

template_installed=false
if [[ -e $CONFIG_FILE || -L $CONFIG_FILE ]]; then
  chown coder:coder "$CONFIG_FILE"
  chmod 0600 "$CONFIG_FILE"
  info "preserved existing configuration and enforced coder:coder ownership with mode 0600"
else
  install -o coder -g coder -m 0600 "$config_source" "$CONFIG_FILE"
  template_installed=$use_template
  info "installed initial configuration at $CONFIG_FILE"
fi

systemctl daemon-reload || fail "systemd daemon-reload failed"

if [[ $template_installed == true ]]; then
  warn "the template has no required email settings; the timer was not enabled"
  info "edit $CONFIG_FILE, then run this installer again to enable the daily timer"
else
  systemctl enable --now docker-image-check.timer ||
    fail "could not enable/start the timer; files remain installed, fix the issue and rerun this installer"
  info "enabled and started docker-image-check.timer"
fi

if ! id -nG coder | tr ' ' '\n' | grep -Fxq docker; then
  warn "user 'coder' does not appear to belong to the docker group; the service may not be able to access Docker"
  warn "after adding the user to that group, rerun the installer (or restart the service)"
fi

info "installation complete"

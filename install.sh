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
readonly TMPFILES_DIR=/etc/tmpfiles.d
readonly TMPFILES_FILE=$TMPFILES_DIR/docker-image-check.conf

usage() {
  cat <<'USAGE'
Usage: sudo ./install.sh [--config FILE] [--user NAME]

Install the checker and systemd units. An existing configuration is preserved.
The account the service runs as is taken from USER= in the configuration, or
from --user, which takes precedence and is written to the configuration as
USER=NAME (other settings are left untouched). One of the two is required.
After changing USER, run this installer again.
If no configuration exists, config.example is installed and the timer is left
disabled until the required email settings have been configured. Run the
installer again to enable the timer.

Options:
  --config FILE  Use FILE as the initial configuration instead of config.example.
  --user NAME    Run the service as NAME and store USER=NAME in the configuration.
  -h, --help     Show this help.
USAGE
}

fail() { printf '%s: %s\n' "$SCRIPT_NAME installer: error" "$*" >&2; exit 1; }
info() { printf '%s: %s\n' "$SCRIPT_NAME installer: info" "$*"; }
warn() { printf '%s: %s\n' "$SCRIPT_NAME installer: warning" "$*" >&2; }

# read_config_user FILE: print the value of USER= from a configuration file
# without sourcing it (same rules as the checker: KEY=value, optional matching
# quotes, no duplicates). Prints nothing if USER is not set.
read_config_user() {
  local file=$1 line value first count=0 result=""
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == *$'\r'* ]] && fail "$file: carriage return found (convert the file to Unix line endings)"
    line=${line#"${line%%[![:space:]]*}"}
    [[ $line == USER=* ]] || continue
    count=$((count + 1))
    value=${line#USER=}
    if [[ $value == \"* || $value == \'* ]]; then
      first=${value:0:1}
      value=${value%"${value##*[![:space:]]}"}
      (( ${#value} >= 2 )) && [[ ${value: -1} == "$first" ]] ||
        fail "$file: unterminated quoted value for 'USER'"
      value=${value:1:${#value}-2}
    else
      value=${value%"${value##*[![:space:]]}"}
    fi
    result=$value
  done <"$file"
  (( count <= 1 )) || fail "$file: duplicate configuration key 'USER'"
  printf '%s' "$result"
}

# render_config SRC DEST USER: copy SRC to DEST with the USER= line set to USER
# (replaced in place if present, otherwise appended). Other lines are untouched.
render_config() {
  local src=$1 dest=$2 user=$3 line found=false
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ ${line#"${line%%[![:space:]]*}"} == USER=* ]]; then
      printf 'USER=%s\n' "$user"
      found=true
    else
      printf '%s\n' "$line"
    fi
  done <"$src" >"$dest"
  [[ $found == true ]] || printf 'USER=%s\n' "$user" >>"$dest"
}

unit_tmp="" config_tmp=""
trap 'rm -f -- "$unit_tmp" "$config_tmp"' EXIT

config_source=""
user_arg=""
use_template=true
while (($#)); do
  case $1 in
    --config)
      (($# >= 2)) || fail "--config requires a file path"
      config_source=$2
      use_template=false
      shift 2
      ;;
    --user)
      (($# >= 2)) || fail "--user requires an account name"
      user_arg=$2
      [[ $user_arg =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || fail "--user is not a valid account name: $user_arg"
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

# The service account is defined by USER= in the configuration that will be
# active after installation: the existing file if present, else the source.
if [[ -e $CONFIG_FILE || -L $CONFIG_FILE ]]; then
  [[ -f $CONFIG_FILE && ! -L $CONFIG_FILE ]] || fail "existing configuration is not a regular file: $CONFIG_FILE"
  user_source=$CONFIG_FILE
else
  user_source=$config_source
fi
cfg_user=$(read_config_user "$user_source")
svc_user=${user_arg:-$cfg_user}
[[ -n $svc_user ]] || fail "USER is not set in $user_source (add a line such as USER=myuser, or pass --user NAME)"
config_update_needed=false
[[ -z $user_arg || $user_arg == "$cfg_user" ]] || config_update_needed=true
[[ $svc_user =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || fail "USER in $user_source is not a valid account name: $svc_user"
id "$svc_user" >/dev/null 2>&1 || fail "service account '$svc_user' does not exist"
svc_group=$(id -gn "$svc_user")
svc_home=$(getent passwd "$svc_user" | cut -d: -f6)
[[ $svc_home =~ ^/[A-Za-z0-9._/@+-]*$ ]] || fail "home directory of '$svc_user' is not usable in a unit file: ${svc_home:-<empty>}"
[[ -d $svc_home ]] || warn "home directory $svc_home of '$svc_user' does not exist"
if [[ $(id -u "$svc_user") == 0 ]]; then
  warn "service account is root; an unprivileged account in the docker group is recommended"
fi
getent group docker >/dev/null 2>&1 || fail "required Docker group 'docker' does not exist"
command -v systemctl >/dev/null 2>&1 || fail "systemctl is required"

# Install immutable program/unit files. Configuration is handled separately so
# a repeated installation can never overwrite credentials or local settings.
install -d -o root -g root -m 0755 "$INSTALL_BIN_DIR" "$CONFIG_DIR" "$SYSTEMD_DIR"
install -o root -g root -m 0755 "$SOURCE_DIR/docker-image-check.sh" "$INSTALL_BIN_DIR/docker-image-check.sh"
# The service unit is a template; render the account and its home directory.
unit_text=$(<"$SOURCE_DIR/systemd/docker-image-check.service")
unit_text=${unit_text//@USER@/$svc_user}
unit_text=${unit_text//@HOME@/$svc_home}
unit_tmp=$(mktemp)
printf '%s\n' "$unit_text" >"$unit_tmp"
install -o root -g root -m 0644 "$unit_tmp" "$SERVICE_FILE"
info "service will run as '$svc_user' (home: $svc_home)"
install -o root -g root -m 0644 "$SOURCE_DIR/systemd/docker-image-check.timer" "$TIMER_FILE"

template_installed=false
if [[ -e $CONFIG_FILE || -L $CONFIG_FILE ]]; then
  if [[ $config_update_needed == true ]]; then
    config_tmp=$(mktemp)
    render_config "$CONFIG_FILE" "$config_tmp" "$svc_user"
    install -o "$svc_user" -g "$svc_group" -m 0600 "$config_tmp" "$CONFIG_FILE"
    info "set USER=$svc_user in $CONFIG_FILE"
  fi
  chown "$svc_user:$svc_group" "$CONFIG_FILE"
  chmod 0600 "$CONFIG_FILE"
  info "preserved existing configuration and enforced $svc_user:$svc_group ownership with mode 0600"
else
  if [[ $config_update_needed == true ]]; then
    config_tmp=$(mktemp)
    render_config "$config_source" "$config_tmp" "$svc_user"
    config_source=$config_tmp
  fi
  install -o "$svc_user" -g "$svc_group" -m 0600 "$config_source" "$CONFIG_FILE"
  template_installed=$use_template
  info "installed initial configuration at $CONFIG_FILE"
fi

# Persistent runtime directory so manual runs (sudo -u <user> ...) share the
# same path and lock as the service. Without this, /run/docker-image-check
# exists only while the service is running (and is recreated empty at boot).
install -d -o root -g root -m 0755 "$TMPFILES_DIR"
printf 'd /run/docker-image-check 0700 %s %s -\n' "$svc_user" "$svc_group" >"$TMPFILES_FILE"
chmod 0644 "$TMPFILES_FILE"
systemd-tmpfiles --create "$TMPFILES_FILE" ||
  fail "could not create /run/docker-image-check via systemd-tmpfiles"
info "ensured /run/docker-image-check exists (owner $svc_user:$svc_group, mode 0700)"

systemctl daemon-reload || fail "systemd daemon-reload failed"

if [[ $template_installed == true ]]; then
  warn "the template has no required email settings; the timer was not enabled"
  info "edit $CONFIG_FILE, then run this installer again to enable the daily timer"
else
  systemctl enable --now docker-image-check.timer ||
    fail "could not enable/start the timer; files remain installed, fix the issue and rerun this installer"
  info "enabled and started docker-image-check.timer"
fi

if ! id -nG "$svc_user" | tr ' ' '\n' | grep -Fxq docker; then
  warn "user '$svc_user' does not appear to belong to the docker group; the service may not be able to access Docker"
  warn "after adding the user to that group, rerun the installer (or restart the service)"
fi

info "installation complete"

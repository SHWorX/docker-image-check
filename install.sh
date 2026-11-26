#!/usr/bin/env bash
# Install docker-image-check and, optionally, schedule it with systemd or cron.
set -Eeuo pipefail

readonly SCRIPT_NAME=docker-image-check
readonly SOURCE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
readonly INSTALL_BIN_DIR=/usr/local/bin
readonly INSTALL_BIN=$INSTALL_BIN_DIR/docker-image-check.sh
readonly CONFIG_DIR=/etc/docker-image-check
readonly CONFIG_FILE=$CONFIG_DIR/config.conf
readonly SCHEDULER_FILE=$CONFIG_DIR/scheduler   # remembers the chosen scheduler
readonly RUN_DIR=/run/docker-image-check

# systemd integration (only used with --scheduler systemd)
readonly SYSTEMD_DIR=/etc/systemd/system
readonly SERVICE_FILE=$SYSTEMD_DIR/docker-image-check.service
readonly TIMER_FILE=$SYSTEMD_DIR/docker-image-check.timer
readonly TMPFILES_DIR=/etc/tmpfiles.d
readonly TMPFILES_FILE=$TMPFILES_DIR/docker-image-check.conf

# cron integration (only used with --scheduler cron)
readonly CRON_DIR=/etc/cron.d
readonly CRON_FILE=$CRON_DIR/docker-image-check
readonly CRON_LOG=/var/log/docker-image-check.log
readonly LOGROTATE_DIR=/etc/logrotate.d
readonly LOGROTATE_FILE=$LOGROTATE_DIR/docker-image-check
readonly DEFAULT_CRON_SCHEDULE="0 6 * * *"

usage() {
  cat <<'USAGE'
Usage: sudo ./install.sh [--config FILE] [--user NAME]
                         [--scheduler systemd|cron|none] [--cron-schedule "M H DOM MON DOW"]

Install the checker and, optionally, a daily schedule. An existing configuration
is preserved. The account the checker runs as is taken from USER= in the
configuration, or from --user, which takes precedence and is written to the
configuration as USER=NAME (other settings are left untouched). One of the two
is required. After changing USER, run this installer again.
If no configuration exists, config.example is installed and no schedule is
created until the required email settings have been configured. Run the
installer again to install the schedule.

Scheduling is entirely optional and you choose how it is done:
  systemd  Install a systemd service and daily timer.
  cron     Install /etc/cron.d/docker-image-check (output is appended to
           /var/log/docker-image-check.log, rotated by logrotate if present).
  none     Install only the script and configuration; schedule it yourself.
Without --scheduler, the choice remembered from an earlier installation is
used; on a first installation systemd is used if it is the running init
system, otherwise cron if /etc/cron.d exists, otherwise none. Switching the
scheduler removes the integration of the previous one.

Options:
  --config FILE        Use FILE as the initial configuration instead of config.example.
  --user NAME          Run the checker as NAME and store USER=NAME in the configuration.
  --scheduler NAME     One of: systemd, cron, none (see above).
  --cron-schedule EXPR Five-field cron schedule for --scheduler cron
                       (default: "0 6 * * *", daily at 06:00; an existing
                       schedule is kept when this option is omitted).
  -h, --help           Show this help.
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

# valid_cron_schedule EXPR: five space-separated fields of digits, '*', '/', ',' and '-'.
valid_cron_schedule() {
  local re='^[-0-9*/,]+( [-0-9*/,]+){4}$'
  [[ $1 =~ $re ]]
}

# existing_cron_schedule: print the schedule of the installed cron entry, if any.
existing_cron_schedule() {
  local m h dom mon dow rest
  [[ -f $CRON_FILE ]] || return 0
  while read -r m h dom mon dow rest || [[ -n ${m:-} ]]; do
    if [[ ${rest:-} == *"$INSTALL_BIN"* ]]; then
      printf '%s %s %s %s %s' "$m" "$h" "$dom" "$mon" "$dow"
      return 0
    fi
    m=""
  done <"$CRON_FILE"
}

valid_scheduler() {
  case $1 in systemd|cron|none) return 0 ;; *) return 1 ;; esac
}

remove_systemd_integration() {
  local f found=false
  for f in "$TIMER_FILE" "$SERVICE_FILE" "$TMPFILES_FILE"; do
    if [[ -e $f || -L $f ]]; then found=true; fi
  done
  [[ $found == true ]] || return 0

  if command -v systemctl >/dev/null 2>&1; then
    systemctl disable --now docker-image-check.timer >/dev/null 2>&1 || true
    systemctl stop docker-image-check.service >/dev/null 2>&1 || true
  fi
  rm -f -- "$TIMER_FILE" "$SERVICE_FILE" "$TMPFILES_FILE"
  rmdir -- "$RUN_DIR" 2>/dev/null || rm -rf -- "$RUN_DIR"
  if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl reset-failed docker-image-check.service >/dev/null 2>&1 || true
  fi
  info "removed the systemd units"
}

remove_cron_integration() {
  if [[ -e $CRON_FILE || -L $CRON_FILE || -e $LOGROTATE_FILE || -L $LOGROTATE_FILE ]]; then
    rm -f -- "$CRON_FILE" "$LOGROTATE_FILE"
    info "removed the cron job (log file $CRON_LOG, if any, was kept)"
  fi
}

setup_systemd() {
  install -d -o root -g root -m 0755 "$SYSTEMD_DIR" "$TMPFILES_DIR"

  # The service unit is a template; render the account and its home directory.
  local unit_text
  unit_text=$(<"$SOURCE_DIR/systemd/docker-image-check.service")
  unit_text=${unit_text//@USER@/$svc_user}
  unit_text=${unit_text//@HOME@/$svc_home}
  unit_tmp=$(mktemp)
  printf '%s\n' "$unit_text" >"$unit_tmp"
  install -o root -g root -m 0644 "$unit_tmp" "$SERVICE_FILE"
  install -o root -g root -m 0644 "$SOURCE_DIR/systemd/docker-image-check.timer" "$TIMER_FILE"

  # Persistent runtime directory so manual runs (sudo -u <user> ...) share the
  # same path and lock as the service. Without this, /run/docker-image-check
  # exists only while the service is running (and is recreated empty at boot).
  printf 'd %s 0700 %s %s -\n' "$RUN_DIR" "$svc_user" "$svc_group" >"$TMPFILES_FILE"
  chmod 0644 "$TMPFILES_FILE"
  systemd-tmpfiles --create "$TMPFILES_FILE" ||
    fail "could not create $RUN_DIR via systemd-tmpfiles"
  info "ensured $RUN_DIR exists (owner $svc_user:$svc_group, mode 0700)"

  systemctl daemon-reload || fail "systemd daemon-reload failed"

  if [[ $template_installed == true ]]; then
    warn "the template has no required email settings; the timer was not enabled"
    info "edit $CONFIG_FILE, then run this installer again to enable the daily timer"
  else
    systemctl enable --now docker-image-check.timer ||
      fail "could not enable/start the timer; files remain installed, fix the issue and rerun this installer"
    info "enabled and started docker-image-check.timer"
  fi
}

setup_cron() {
  if [[ $template_installed == true ]]; then
    warn "the template has no required email settings; no cron job was installed"
    info "edit $CONFIG_FILE, then run this installer again to install the cron job"
    return 0
  fi

  # Log file for the job's output (cron would otherwise try to mail it).
  install -d -o root -g root -m 0755 "$CRON_DIR"
  if [[ -e $CRON_LOG || -L $CRON_LOG ]]; then
    [[ -f $CRON_LOG && ! -L $CRON_LOG ]] || fail "log file is not a regular file: $CRON_LOG"
    chown "$svc_user:$svc_group" "$CRON_LOG"
    chmod 0640 "$CRON_LOG"
  else
    install -o "$svc_user" -g "$svc_group" -m 0640 /dev/null "$CRON_LOG"
  fi

  if [[ -d $LOGROTATE_DIR ]]; then
    cron_tmp=$(mktemp)
    cat >"$cron_tmp" <<LOGROTATE
$CRON_LOG {
    weekly
    rotate 8
    compress
    missingok
    notifempty
    create 0640 $svc_user $svc_group
}
LOGROTATE
    install -o root -g root -m 0644 "$cron_tmp" "$LOGROTATE_FILE"
  else
    warn "$LOGROTATE_DIR not found; $CRON_LOG will not be rotated automatically"
  fi

  cron_tmp=$(mktemp)
  cat >"$cron_tmp" <<CRON
# Managed by docker-image-check install.sh; rerun the installer to change it.
SHELL=/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
$cron_schedule $svc_user $INSTALL_BIN >>$CRON_LOG 2>&1
CRON
  install -o root -g root -m 0644 "$cron_tmp" "$CRON_FILE"
  info "installed cron job $CRON_FILE (schedule: $cron_schedule, user: $svc_user)"
  info "output is appended to $CRON_LOG"
}

setup_none() {
  info "no scheduler configured; run $INSTALL_BIN as '$svc_user' whenever you like"
  info "for example, add this line to that user's crontab (crontab -e):"
  info "  $cron_schedule $INSTALL_BIN"
}

unit_tmp="" config_tmp="" cron_tmp=""
trap 'rm -f -- "$unit_tmp" "$config_tmp" "$cron_tmp"' EXIT

config_source=""
user_arg=""
scheduler_arg=""
cron_schedule_arg=""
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
    --scheduler)
      (($# >= 2)) || fail "--scheduler requires one of: systemd, cron, none"
      scheduler_arg=$2
      valid_scheduler "$scheduler_arg" || fail "--scheduler must be one of: systemd, cron, none (got: $scheduler_arg)"
      shift 2
      ;;
    --cron-schedule)
      (($# >= 2)) || fail "--cron-schedule requires a five-field cron expression"
      cron_schedule_arg=$2
      valid_cron_schedule "$cron_schedule_arg" ||
        fail "--cron-schedule must be five fields of digits, '*', '/', ',' and '-' (for example \"0 6 * * *\"): $cron_schedule_arg"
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

# --- Choose the scheduler ------------------------------------------------------
scheduler=$scheduler_arg
scheduler_origin="selected with --scheduler"
if [[ -z $scheduler ]]; then
  if [[ -f $SCHEDULER_FILE ]]; then
    scheduler=$(<"$SCHEDULER_FILE")
    valid_scheduler "$scheduler" || fail "$SCHEDULER_FILE contains an invalid value; delete it or pass --scheduler"
    scheduler_origin="remembered from the previous installation"
  elif [[ -e $TIMER_FILE ]]; then
    scheduler=systemd
    scheduler_origin="existing systemd timer found"
  elif [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
    scheduler=systemd
    scheduler_origin="auto-detected; override with --scheduler"
  elif [[ -d $CRON_DIR ]]; then
    scheduler=cron
    scheduler_origin="auto-detected; override with --scheduler"
  else
    scheduler=none
    scheduler_origin="auto-detected; override with --scheduler"
  fi
fi

cron_schedule=$cron_schedule_arg
if [[ -z $cron_schedule && $scheduler == cron ]]; then
  cron_schedule=$(existing_cron_schedule)
  if [[ -n $cron_schedule ]] && ! valid_cron_schedule "$cron_schedule"; then
    cron_schedule=""
  fi
fi
cron_schedule=${cron_schedule:-$DEFAULT_CRON_SCHEDULE}
if [[ -n $cron_schedule_arg && $scheduler == systemd ]]; then
  warn "--cron-schedule is ignored with --scheduler systemd (edit the timer's OnCalendar= instead)"
fi

case $scheduler in
  systemd)
    command -v systemctl >/dev/null 2>&1 ||
      fail "systemctl not found; this system does not appear to use systemd (use --scheduler cron or --scheduler none)"
    [[ -d /run/systemd/system ]] ||
      fail "systemd is not the running init system (use --scheduler cron or --scheduler none)"
    command -v systemd-tmpfiles >/dev/null 2>&1 || fail "systemd-tmpfiles is required for --scheduler systemd"
    ;;
  cron)
    [[ -d $CRON_DIR ]] ||
      fail "$CRON_DIR not found; install cron (for example: apt install cron) or use --scheduler none"
    if ! command -v cron >/dev/null 2>&1 && ! command -v crond >/dev/null 2>&1; then
      warn "no cron daemon found in PATH; make sure cron is installed and running"
    fi
    ;;
esac
info "scheduler: $scheduler ($scheduler_origin)"

required_files=("$SOURCE_DIR/docker-image-check.sh")
if [[ $scheduler == systemd ]]; then
  required_files+=("$SOURCE_DIR/systemd/docker-image-check.service" "$SOURCE_DIR/systemd/docker-image-check.timer")
fi
for file in "${required_files[@]}"; do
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

# Install the program. Configuration is handled separately so a repeated
# installation can never overwrite credentials or local settings.
install -d -o root -g root -m 0755 "$INSTALL_BIN_DIR" "$CONFIG_DIR"
install -o root -g root -m 0755 "$SOURCE_DIR/docker-image-check.sh" "$INSTALL_BIN"
printf '%s\n' "$scheduler" >"$SCHEDULER_FILE"
chmod 0644 "$SCHEDULER_FILE"
info "checks will run as '$svc_user' (home: $svc_home)"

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

# Remove whatever the other schedulers installed earlier, then set up the
# selected one.
if [[ $scheduler != systemd ]]; then remove_systemd_integration; fi
if [[ $scheduler != cron ]]; then remove_cron_integration; fi

case $scheduler in
  systemd) setup_systemd ;;
  cron)    setup_cron ;;
  none)
    if [[ $template_installed == true ]]; then
      info "edit $CONFIG_FILE before scheduling the checker"
    fi
    setup_none
    ;;
esac

if ! id -nG "$svc_user" | tr ' ' '\n' | grep -Fxq docker; then
  warn "user '$svc_user' does not appear to belong to the docker group; the checker may not be able to access Docker"
  warn "after adding the user to that group, rerun the installer (or restart the service)"
fi

info "installation complete"

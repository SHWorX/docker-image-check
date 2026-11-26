#!/usr/bin/env bash
#
# docker-image-check.sh - Docker image update checker (monitoring only).
#
# This script never pulls, updates, restarts, or modifies containers or images.
# See "Architecture and Technical Specifications" (revision 2.3) for the design.
#
# Implementation status: STAGE 3 - configuration, dependency checks, logging,
# locking, cleanup and exit handling (stage 1); running-container discovery,
# inspection, Compose metadata and exclusions (stage 2); image reference
# normalization with normalized exclusion matching and the skip rules for
# digest-pinned, image-ID and local-only images (stage 3); registry HTTP
# access with Docker credential lookup, bearer/basic authentication, bounded
# retries, and secrets passed to curl only through protected config files
# (stage 4); Docker image store detection and remote manifest resolution:
# top-level digest, image index, platform selection, config digest (stage 5).
# Layered image comparison: UP_TO_DATE, UPDATE_AVAILABLE or CHECK_FAILED
# (stage 6); plain-text report generation and the notification policy
# (stage 7); email delivery over SMTP with curl (stage 8); Telegram delivery
# through the Bot API (stage 9).
#
# Usage:
#   docker-image-check.sh [--dry-run]
#   docker-image-check.sh --help
#
# Environment overrides (intended for testing and manual runs):
#   DOCKER_IMAGE_CHECK_CONFIG       Configuration file path
#                                   (default: /etc/docker-image-check/config.conf)
#   DOCKER_IMAGE_CHECK_RUNTIME_DIR  Directory for the lock file
#                                   (default: $RUNTIME_DIRECTORY set by systemd,
#                                   else /run/docker-image-check if usable,
#                                   else a private per-user directory in /tmp,
#                                   which is what cron/manual runs use)
#   DOCKER_IMAGE_CHECK_RETRY_BASE   Base delay in seconds for registry retry
#                                   backoff (default 1; 0 disables sleeping)
#   DOCKER_CONFIG                   Docker configuration directory (standard
#                                   Docker variable; default $HOME/.docker)
#
# Exit codes (Section 13):
#   0 success   1 checks failed / unexpected error   2 configuration or
#   dependency error   3 another execution is running   4 notification failed

set -Eeuo pipefail

# Bash 5 is required. Checked before anything that depends on newer features.
if (( BASH_VERSINFO[0] < 5 )); then
  printf 'docker-image-check: Bash 5 or newer is required (found %s)\n' "$BASH_VERSION" >&2
  exit 2
fi

readonly SCRIPT_NAME="docker-image-check"
readonly SCRIPT_VERSION="0.9.0-stage9"

# --- Exit codes (Section 13) --------------------------------------------------
readonly EXIT_OK=0
# shellcheck disable=SC2034  # used from Stage 6 onwards
readonly EXIT_CHECK_FAILED=1
readonly EXIT_CONFIG=2
readonly EXIT_LOCKED=3
# shellcheck disable=SC2034  # used from Stage 8 onwards
readonly EXIT_NOTIFY=4

readonly DEFAULT_CONFIG_FILE="/etc/docker-image-check/config.conf"
readonly DEFAULT_RUNTIME_DIR="/run/docker-image-check"

# --- Configuration defaults (Section 10.2) ------------------------------------
# The configuration key USER names the account the scheduled job (systemd
# service or cron entry) runs as. It is consumed by install.sh (which renders it
# into the unit file or cron entry); the script only validates it and compares
# it with the current user. It is stored in
# CONFIG_USER because USER is a standard environment variable.
CONFIG_USER=""
LOG_LEVEL="INFO"
NOTIFICATION_POLICY="updates-or-errors"
EXCLUDED_CONTAINERS=""
EXCLUDED_IMAGES=""
REGISTRY_TIMEOUT="15"
REGISTRY_RETRIES="3"
REGISTRY_AUTH_FILE=""
SMTP_HOST=""
SMTP_PORT=""
SMTP_TIMEOUT="30"
SMTP_SECURITY="starttls"
SMTP_USERNAME=""
SMTP_PASSWORD=""
EMAIL_FROM=""
EMAIL_TO=""
TELEGRAM_ENABLED="false"
TELEGRAM_BOT_TOKEN=""
TELEGRAM_CHAT_ID=""
TELEGRAM_TIMEOUT="30"

# Whitelist of keys accepted in the configuration file (Section 10.4).
declare -rA CONFIG_KEY_OK=(
  [USER]=1 [LOG_LEVEL]=1 [NOTIFICATION_POLICY]=1
  [EXCLUDED_CONTAINERS]=1 [EXCLUDED_IMAGES]=1
  [REGISTRY_TIMEOUT]=1 [REGISTRY_RETRIES]=1 [REGISTRY_AUTH_FILE]=1
  [SMTP_HOST]=1 [SMTP_PORT]=1 [SMTP_TIMEOUT]=1 [SMTP_SECURITY]=1 [SMTP_USERNAME]=1
  [SMTP_PASSWORD]=1 [EMAIL_FROM]=1 [EMAIL_TO]=1
  [TELEGRAM_ENABLED]=1 [TELEGRAM_BOT_TOKEN]=1 [TELEGRAM_CHAT_ID]=1 [TELEGRAM_TIMEOUT]=1
)

# --- Runtime state ------------------------------------------------------------
DRY_RUN="false"
CONFIG_FILE=""
RUNTIME_DIR=""
LOCK_FILE=""
LOCK_FD=""
WORKDIR=""

# =============================================================================
# Logging (Section 12.1)
# =============================================================================
# All log output goes to stderr. Under systemd (JOURNAL_STREAM is set) lines
# carry a syslog priority prefix so journald records the correct level;
# otherwise (cron, terminal) a timestamped human-readable format is used.
# Secrets must never be passed to these functions.

declare -rA LOG_LEVEL_NUM=([DEBUG]=0 [INFO]=1 [WARNING]=2 [ERROR]=3)
declare -rA LOG_PRIORITY=([DEBUG]=7 [INFO]=6 [WARNING]=4 [ERROR]=3)

log_message() {
  local level=$1
  shift
  local msg="$*"
  local threshold=${LOG_LEVEL_NUM[$LOG_LEVEL]:-1}

  (( ${LOG_LEVEL_NUM[$level]} >= threshold )) || return 0

  # Keep every record on a single line.
  msg=${msg//$'\n'/ }
  msg=${msg//$'\r'/ }

  if [[ -n ${JOURNAL_STREAM:-} ]]; then
    printf '<%s>%s\n' "${LOG_PRIORITY[$level]}" "$msg" >&2
  else
    printf '%(%Y-%m-%dT%H:%M:%S%z)T [%s] %s\n' -1 "$level" "$msg" >&2
  fi
}

log_debug()   { log_message DEBUG "$@"; }
log_info()    { log_message INFO "$@"; }
log_warning() { log_message WARNING "$@"; }
log_error()   { log_message ERROR "$@"; }

# die CODE MESSAGE...: log an error and exit with the given code.
die() {
  local code=$1
  shift
  log_error "$*"
  exit "$code"
}

# =============================================================================
# Command-line interface (Section 14)
# =============================================================================

usage() {
  printf '%s\n' \
    "Usage: ${SCRIPT_NAME}.sh [--dry-run]" \
    "" \
    "Checks running Docker containers for newer images in their registries." \
    "Monitoring only: nothing is pulled, updated, or restarted." \
    "" \
    "Options:" \
    "  --dry-run   Discover and check, but send no notifications." \
    "  -h, --help  Show this help and exit."
}

parse_args() {
  while (( $# > 0 )); do
    case $1 in
      --dry-run)
        DRY_RUN="true"
        ;;
      -h|--help)
        usage
        exit "$EXIT_OK"
        ;;
      *)
        log_error "Unknown option: $1"
        usage >&2
        exit "$EXIT_CONFIG"
        ;;
    esac
    shift
  done
}

# =============================================================================
# Dependency checks (Section 3.1)
# =============================================================================

check_dependencies() {
  local -a missing=()
  local cmd

  for cmd in docker curl jq flock sha256sum mktemp stat rm mkdir sleep base64 timeout; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      missing+=("$cmd")
    fi
  done

  if (( ${#missing[@]} > 0 )); then
    die "$EXIT_CONFIG" "Missing required dependencies: ${missing[*]}"
  fi
}

# =============================================================================
# Configuration (Sections 10.2 - 10.4)
# =============================================================================

# The configuration file must not be accessible by group or others (10.3).
# check_config_permissions FILE [LABEL]
check_config_permissions() {
  local file=$1 label=${2:-Configuration file}
  local mode

  [[ -e $file ]] || die "$EXIT_CONFIG" "$label not found: $file"
  [[ -f $file ]] || die "$EXIT_CONFIG" "$label path is not a regular file: $file"
  [[ -r $file ]] || die "$EXIT_CONFIG" "$label is not readable: $file"

  mode=$(stat -L -c '%a' -- "$file") ||
    die "$EXIT_CONFIG" "Cannot determine permissions of $file"

  if (( (8#$mode & 8#077) != 0 )); then
    die "$EXIT_CONFIG" \
      "$label $file has mode $mode; it must not be accessible by group or others (run: chmod 600 $file)"
  fi
}

# Whitelist parser for KEY=value files. The file is never sourced or evaluated.
# Rules (Section 10.4):
#   - blank lines and lines starting with '#' are ignored; leading whitespace is ignored
#   - KEY=value, with no whitespace around '='; no inline comments
#   - a value may be enclosed in matching single or double quotes; the quote
#     character used must not appear inside the value; no expansion of any kind
#   - unquoted values lose trailing whitespace; quoted values are kept verbatim
#   - unknown keys, duplicate keys, malformed lines, and CR characters are errors
parse_config_file() {
  local file=$1
  local line key value first
  local lineno=0
  local -A seen=()
  local -r line_re='^([A-Z][A-Z0-9_]*)=(.*)$'

  while IFS= read -r line || [[ -n $line ]]; do
    lineno=$((lineno + 1))

    if [[ $line == *$'\r'* ]]; then
      die "$EXIT_CONFIG" "$file:$lineno: carriage return found (convert the file to Unix line endings)"
    fi

    line=${line#"${line%%[![:space:]]*}"}
    if [[ -z $line || $line == \#* ]]; then
      continue
    fi

    if ! [[ $line =~ $line_re ]]; then
      die "$EXIT_CONFIG" "$file:$lineno: malformed line (expected KEY=value)"
    fi
    key=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[2]}

    if [[ -z ${CONFIG_KEY_OK[$key]+x} ]]; then
      die "$EXIT_CONFIG" "$file:$lineno: unknown configuration key '$key'"
    fi
    if [[ -n ${seen[$key]+x} ]]; then
      die "$EXIT_CONFIG" "$file:$lineno: duplicate configuration key '$key'"
    fi
    seen[$key]=1

    if [[ $value == \"* || $value == \'* ]]; then
      first=${value:0:1}
      value=${value%"${value##*[![:space:]]}"}
      if (( ${#value} < 2 )) || [[ ${value: -1} != "$first" ]]; then
        die "$EXIT_CONFIG" "$file:$lineno: unterminated quoted value for '$key'"
      fi
      value=${value:1:${#value}-2}
      if [[ $value == *"$first"* ]]; then
        die "$EXIT_CONFIG" "$file:$lineno: value for '$key' contains its own quote character"
      fi
    else
      value=${value%"${value##*[![:space:]]}"}
    fi

    # USER must not overwrite the environment variable of the same name.
    if [[ $key == USER ]]; then
      key=CONFIG_USER
    fi
    # $key was validated against the whitelist above, so this is safe.
    printf -v "$key" '%s' "$value"
  done <"$file"
}

# Validate the parsed configuration and apply derived defaults.
# Notification settings are fatal problems in a normal run, but only warnings
# in --dry-run mode, where no notification is sent.
validate_config() {
  local -a errors=()
  local -a notif=()
  local msg rcpt

  if [[ -n $CONFIG_USER ]]; then
    if ! [[ $CONFIG_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
      errors+=("USER must be a valid account name (lowercase letters, digits, '_' and '-')")
    elif [[ $CONFIG_USER != "$(id -un 2>/dev/null || true)" ]]; then
      # Not fatal: administrators may run the script manually as another user.
      if [[ $DRY_RUN == true ]]; then
        log_debug "Configuration USER=$CONFIG_USER differs from the current user"
      else
        log_warning "Configuration USER=$CONFIG_USER differs from the current user; rerun install.sh after changing USER"
      fi
    fi
  fi

  case $LOG_LEVEL in
    DEBUG|INFO|WARNING|ERROR) ;;
    *) errors+=("LOG_LEVEL must be DEBUG, INFO, WARNING, or ERROR") ;;
  esac
  case $NOTIFICATION_POLICY in
    always|updates|updates-or-errors) ;;
    *) errors+=("NOTIFICATION_POLICY must be always, updates, or updates-or-errors") ;;
  esac
  case $SMTP_SECURITY in
    starttls|tls|none) ;;
    *) errors+=("SMTP_SECURITY must be starttls, tls, or none") ;;
  esac
  case $TELEGRAM_ENABLED in
    true|false) ;;
    *) errors+=("TELEGRAM_ENABLED must be true or false") ;;
  esac

  if ! [[ $REGISTRY_TIMEOUT =~ ^[0-9]{1,3}$ ]] ||
     (( 10#$REGISTRY_TIMEOUT < 1 || 10#$REGISTRY_TIMEOUT > 300 )); then
    errors+=("REGISTRY_TIMEOUT must be an integer from 1 to 300 (seconds)")
  fi
  if ! [[ $REGISTRY_RETRIES =~ ^[0-9]{1,2}$ ]] ||
     (( 10#$REGISTRY_RETRIES > 10 )); then
    errors+=("REGISTRY_RETRIES must be an integer from 0 to 10")
  fi
  if ! [[ $SMTP_TIMEOUT =~ ^[0-9]{1,3}$ ]] ||
     (( 10#$SMTP_TIMEOUT < 1 || 10#$SMTP_TIMEOUT > 300 )); then
    errors+=("SMTP_TIMEOUT must be an integer from 1 to 300 (seconds)")
  fi
  if ! [[ $TELEGRAM_TIMEOUT =~ ^[0-9]{1,3}$ ]] ||
     (( 10#$TELEGRAM_TIMEOUT < 1 || 10#$TELEGRAM_TIMEOUT > 300 )); then
    errors+=("TELEGRAM_TIMEOUT must be an integer from 1 to 300 (seconds)")
  fi

  if [[ -n $REGISTRY_AUTH_FILE && $REGISTRY_AUTH_FILE != /* ]]; then
    errors+=("REGISTRY_AUTH_FILE must be an absolute path")
  fi

  # SMTP port: validate if given, otherwise derive from the security mode.
  if [[ -n $SMTP_PORT ]]; then
    if ! [[ $SMTP_PORT =~ ^[0-9]{1,5}$ ]] ||
       (( 10#$SMTP_PORT < 1 || 10#$SMTP_PORT > 65535 )); then
      errors+=("SMTP_PORT must be an integer from 1 to 65535")
    fi
  else
    case $SMTP_SECURITY in
      starttls) SMTP_PORT=587 ;;
      tls)      SMTP_PORT=465 ;;
      none)     SMTP_PORT=25 ;;
    esac
  fi

  # Email is the required notification channel (Section 8.2).
  [[ -n $SMTP_HOST ]]  || notif+=("SMTP_HOST is required for email notifications")
  [[ -n $EMAIL_FROM ]] || notif+=("EMAIL_FROM is required for email notifications")
  [[ -n $EMAIL_TO ]]   || notif+=("EMAIL_TO is required for email notifications")
  if [[ -n $SMTP_HOST ]] &&
     ! [[ $SMTP_HOST =~ ^([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?|\[[0-9A-Fa-f:.]+\])$ ]]; then
    errors+=("SMTP_HOST must be a host name, an IPv4 address, or a bracketed IPv6 address")
  fi
  if [[ -n $EMAIL_FROM ]] && ! valid_mail_address "$EMAIL_FROM"; then
    errors+=("EMAIL_FROM must be a plain address such as name@example.org")
  fi
  if [[ -n $EMAIL_TO ]]; then
    parse_recipients
    if (( ${#MAIL_RCPTS[@]} == 0 || ${#MAIL_RCPTS[@]} > 20 )); then
      errors+=("EMAIL_TO must contain between 1 and 20 addresses")
    fi
    for rcpt in "${MAIL_RCPTS[@]}"; do
      if ! valid_mail_address "$rcpt"; then
        errors+=("EMAIL_TO contains an invalid address: $rcpt")
      fi
    done
  fi
  if [[ $SMTP_USERNAME == *:* ]]; then
    errors+=("SMTP_USERNAME must not contain ':'")
  fi
  if [[ -n $SMTP_USERNAME && -z $SMTP_PASSWORD ]] ||
     [[ -z $SMTP_USERNAME && -n $SMTP_PASSWORD ]]; then
    errors+=("SMTP_USERNAME and SMTP_PASSWORD must be set together")
  fi
  if [[ $SMTP_SECURITY == none && -n $SMTP_PASSWORD ]]; then
    errors+=("SMTP credentials must not be sent unencrypted (SMTP_SECURITY=none)")
  fi

  # Telegram is optional (Section 8.4). The token is embedded in a URL path,
  # so its format is validated strictly. The token itself is never logged.
  if [[ $TELEGRAM_ENABLED == true ]]; then
    [[ -n $TELEGRAM_BOT_TOKEN ]] || notif+=("TELEGRAM_BOT_TOKEN is required when TELEGRAM_ENABLED=true")
    [[ -n $TELEGRAM_CHAT_ID ]]   || notif+=("TELEGRAM_CHAT_ID is required when TELEGRAM_ENABLED=true")
  fi
  if [[ -n $TELEGRAM_BOT_TOKEN ]] &&
     ! [[ $TELEGRAM_BOT_TOKEN =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
    errors+=("TELEGRAM_BOT_TOKEN has an invalid format (expected <digits>:<letters, digits, '_' or '-'>)")
  fi
  if [[ -n $TELEGRAM_CHAT_ID ]] &&
     ! [[ $TELEGRAM_CHAT_ID =~ ^(-?[0-9]+|@[A-Za-z0-9_]+)$ ]]; then
    errors+=("TELEGRAM_CHAT_ID must be a numeric chat ID or an @channelname")
  fi

  # Image exclusions are normalized (Section 4.5); invalid entries are errors.
  compile_excluded_images errors

  if [[ $DRY_RUN == true ]]; then
    for msg in "${notif[@]}"; do
      log_warning "Configuration (ignored in dry-run mode): $msg"
    done
  else
    errors+=("${notif[@]}")
  fi

  if (( ${#errors[@]} > 0 )); then
    for msg in "${errors[@]}"; do
      log_error "Configuration error: $msg"
    done
    die "$EXIT_CONFIG" "Configuration is invalid (${#errors[@]} problem(s)); see above"
  fi
}

# Log the effective configuration at DEBUG level. Secrets are never printed.
log_effective_config() {
  local pw=not-set token=not-set
  [[ -z $SMTP_PASSWORD ]] || pw=set
  [[ -z $TELEGRAM_BOT_TOKEN ]] || token=set

  log_debug "Config file: $CONFIG_FILE"
  log_debug "Config: USER=${CONFIG_USER:-(not set)}"
  log_debug "Config: LOG_LEVEL=$LOG_LEVEL NOTIFICATION_POLICY=$NOTIFICATION_POLICY" \
            "REGISTRY_TIMEOUT=$REGISTRY_TIMEOUT REGISTRY_RETRIES=$REGISTRY_RETRIES"
  log_debug "Config: EXCLUDED_CONTAINERS='$EXCLUDED_CONTAINERS' EXCLUDED_IMAGES='$EXCLUDED_IMAGES'" \
            "REGISTRY_AUTH_FILE=${REGISTRY_AUTH_FILE:-(none)}"
  log_debug "Config: SMTP_HOST=$SMTP_HOST SMTP_PORT=$SMTP_PORT SMTP_TIMEOUT=$SMTP_TIMEOUT SMTP_SECURITY=$SMTP_SECURITY" \
            "SMTP_PASSWORD=($pw) EMAIL_FROM=$EMAIL_FROM EMAIL_TO=$EMAIL_TO"
  log_debug "Config: TELEGRAM_ENABLED=$TELEGRAM_ENABLED TELEGRAM_BOT_TOKEN=($token)" \
            "TELEGRAM_CHAT_ID=$TELEGRAM_CHAT_ID TELEGRAM_TIMEOUT=$TELEGRAM_TIMEOUT"
}

load_config() {
  CONFIG_FILE=${DOCKER_IMAGE_CHECK_CONFIG:-$DEFAULT_CONFIG_FILE}
  check_config_permissions "$CONFIG_FILE"
  parse_config_file "$CONFIG_FILE"
  validate_config
  if [[ -n $REGISTRY_AUTH_FILE ]]; then
    check_config_permissions "$REGISTRY_AUTH_FILE" "Registry credentials file"
  fi
  log_effective_config
}

# =============================================================================
# Runtime directory, locking, and temporary files (Sections 12.4, 12.5)
# =============================================================================

# Resolution order:
#   1. DOCKER_IMAGE_CHECK_RUNTIME_DIR (testing)
#   2. RUNTIME_DIRECTORY (set by systemd for RuntimeDirectory=)
#   3. /run/docker-image-check, if it exists and is writable (created by the
#      installer's tmpfiles.d entry when the systemd scheduler is used)
#   4. $XDG_RUNTIME_DIR/docker-image-check (manual runs by an unprivileged
#      user); this lock is NOT shared with the systemd service, so a warning
#      is logged.
#   5. /tmp/docker-image-check-<uid>, a private per-user directory. This is
#      what cron jobs and manual runs use on systems without systemd, so the
#      tool does not depend on systemd in any way.

# make_private_runtime_dir DIR: create DIR (mode 0700) if needed and verify it is
# a real directory (not a symlink), owned by the current user and not writable
# by anyone else. Returns non-zero if it cannot be made safe.
make_private_runtime_dir() {
  local dir=$1
  [[ ! -L $dir ]] || return 1
  [[ -d $dir ]] || mkdir -m 0700 -- "$dir" 2>/dev/null || [[ -d $dir ]] || return 1
  [[ -d $dir && ! -L $dir && -O $dir && -w $dir ]] || return 1
  [[ $(stat -c %a -- "$dir" 2>/dev/null) == 700 ]] || chmod 0700 -- "$dir" 2>/dev/null || return 1
}

resolve_runtime_dir() {
  local fallback_dir=/tmp/$SCRIPT_NAME-$EUID

  if [[ -n ${DOCKER_IMAGE_CHECK_RUNTIME_DIR:-} ]]; then
    RUNTIME_DIR=$DOCKER_IMAGE_CHECK_RUNTIME_DIR
  elif [[ -n ${RUNTIME_DIRECTORY:-} ]]; then
    RUNTIME_DIR=${RUNTIME_DIRECTORY%%:*}
  elif [[ -d $DEFAULT_RUNTIME_DIR && -w $DEFAULT_RUNTIME_DIR ]]; then
    RUNTIME_DIR=$DEFAULT_RUNTIME_DIR
  elif [[ -n ${XDG_RUNTIME_DIR:-} && -d $XDG_RUNTIME_DIR && -w $XDG_RUNTIME_DIR ]]; then
    RUNTIME_DIR=$XDG_RUNTIME_DIR/$SCRIPT_NAME
    mkdir -p -m 0700 -- "$RUNTIME_DIR" ||
      die "$EXIT_CONFIG" "Cannot create runtime directory $RUNTIME_DIR"
    log_warning "$DEFAULT_RUNTIME_DIR is not available; using $RUNTIME_DIR." \
                "This lock is not shared with the systemd service."
  elif make_private_runtime_dir "$fallback_dir"; then
    RUNTIME_DIR=$fallback_dir
    log_debug "$DEFAULT_RUNTIME_DIR is not available; using $RUNTIME_DIR"
  else
    die "$EXIT_CONFIG" \
      "No usable runtime directory: $DEFAULT_RUNTIME_DIR is not available and $fallback_dir could not be used (set DOCKER_IMAGE_CHECK_RUNTIME_DIR to a writable directory)"
  fi

  [[ -d $RUNTIME_DIR && -w $RUNTIME_DIR ]] ||
    die "$EXIT_CONFIG" "Runtime directory is missing or not writable: $RUNTIME_DIR"
}

# Take an exclusive, non-blocking lock. The lock is held on a file descriptor
# until the process exits, so it is released automatically on any exit path.
acquire_lock() {
  local rc=0
  LOCK_FILE=$RUNTIME_DIR/lock

  exec {LOCK_FD}>"$LOCK_FILE" ||
    die "$EXIT_CONFIG" "Cannot open lock file $LOCK_FILE"

  flock -n -E 200 "$LOCK_FD" || rc=$?
  case $rc in
    0)   log_debug "Acquired lock $LOCK_FILE" ;;
    200) die "$EXIT_LOCKED" "Another execution is already running (lock: $LOCK_FILE)" ;;
    *)   die "$EXIT_CONFIG" "Cannot lock $LOCK_FILE (flock exit status $rc)" ;;
  esac
}

# Per-run private temporary directory (mode 0700, created by mktemp -d).
create_workdir() {
  WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/${SCRIPT_NAME}.XXXXXXXX") ||
    die "$EXIT_CONFIG" "Cannot create a temporary directory under ${TMPDIR:-/tmp}"
  log_debug "Temporary directory: $WORKDIR"
}

cleanup_workdir() {
  if [[ -n $WORKDIR && -d $WORKDIR && $WORKDIR == */"$SCRIPT_NAME".* ]]; then
    rm -rf -- "$WORKDIR" || log_warning "Could not remove temporary directory $WORKDIR"
  fi
  WORKDIR=""
}

# =============================================================================
# Image reference normalization (Section 5)
# =============================================================================

# parse_image_reference REF
# Parses and normalizes a Docker image reference. On success it returns 0 and
# sets:
#   REF_KIND        tag | digest | id
#   REF_REGISTRY    canonical registry host (Docker Hub is "docker.io")
#   REF_API_HOST    host to use for registry API requests
#   REF_REPOSITORY  repository path ("library/" added for Docker Hub)
#   REF_TAG         tag ("latest" if none and not digest-pinned; may be empty
#                   for digest-pinned references)
#   REF_DIGEST      digest, if the reference contains one
#   REF_CANON       canonical text: registry/repository[:tag][@digest]
# For REF_KIND=id (a bare image ID) only REF_CANON is set (to the input).
# On a malformed reference it returns 1 and sets LAST_ERROR; a malformed
# reference is never "fixed up" by guessing.
REF_KIND="" REF_REGISTRY="" REF_API_HOST="" REF_REPOSITORY="" REF_TAG="" REF_DIGEST="" REF_CANON=""

parse_image_reference() {
  local ref=$1 name digest="" tag="" last first domain repo comp port
  local -a comps=()
  local -r id_re='^(sha256:)?[0-9a-f]{12,64}$'
  local -r digest_re='^[A-Za-z][A-Za-z0-9]*([-_+.][A-Za-z][A-Za-z0-9]*)*:[0-9a-fA-F]{32,}$'
  local -r tag_re='^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$'
  local -r domain_re='^(([A-Za-z0-9]|[A-Za-z0-9][A-Za-z0-9-]*[A-Za-z0-9])(\.([A-Za-z0-9]|[A-Za-z0-9][A-Za-z0-9-]*[A-Za-z0-9]))*|\[[0-9A-Fa-f:]+\])(:[0-9]+)?$'
  local -r comp_re='^[a-z0-9]+(([._]|__|-+)[a-z0-9]+)*$'

  REF_KIND="" REF_REGISTRY="" REF_API_HOST="" REF_REPOSITORY="" REF_TAG="" REF_DIGEST="" REF_CANON=""

  if [[ -z $ref ]]; then
    LAST_ERROR="empty image reference"
    return 1
  fi
  if [[ $ref =~ [[:space:]] || $ref == *[[:cntrl:]]* ]]; then
    LAST_ERROR="image reference contains whitespace or control characters"
    return 1
  fi

  # A bare image ID (full or abbreviated) has no repository or tag.
  if [[ $ref =~ $id_re ]]; then
    REF_KIND=id
    REF_CANON=$ref
    return 0
  fi

  # Digest part.
  name=$ref
  if [[ $ref == *@* ]]; then
    if [[ $ref == *@*@* ]]; then
      LAST_ERROR="more than one '@' in image reference"
      return 1
    fi
    name=${ref%%@*}
    digest=${ref#*@}
    if ! [[ $digest =~ $digest_re ]]; then
      LAST_ERROR="malformed digest"
      return 1
    fi
  fi
  if [[ -z $name ]]; then
    LAST_ERROR="image reference has no name"
    return 1
  fi

  # Tag: only a colon in the LAST path component starts a tag. A colon in an
  # earlier component is a registry port (localhost:5000/app).
  last=${name##*/}
  if [[ $last == *:* ]]; then
    tag=${last#*:}
    name=${name%":$tag"}
    if ! [[ $tag =~ $tag_re ]]; then
      LAST_ERROR="malformed tag"
      return 1
    fi
  fi
  if [[ -z $name ]]; then
    LAST_ERROR="image reference has no name"
    return 1
  fi

  # Registry: the first component is a registry host only if it contains a '.'
  # or ':' or is exactly "localhost"; otherwise it belongs to the repository
  # path on Docker Hub.
  first=${name%%/*}
  if [[ $name == */* && ( $first == *.* || $first == *:* || $first == localhost ) ]]; then
    domain=${first,,}
    repo=${name#*/}
  else
    domain=docker.io
    repo=$name
  fi

  if ! [[ $domain =~ $domain_re ]]; then
    LAST_ERROR="malformed registry host '$domain'"
    return 1
  fi
  # Port: at most 5 digits is checked BEFORE any arithmetic, because bash
  # arithmetic silently wraps around on huge numbers. Leading zeros are
  # removed so localhost:00080 and localhost:80 normalize identically.
  if [[ $domain =~ :([0-9]+)$ ]]; then
    port=${BASH_REMATCH[1]}
    if (( ${#port} > 5 )) || (( 10#$port < 1 || 10#$port > 65535 )); then
      LAST_ERROR="registry port out of range"
      return 1
    fi
    domain=${domain%:*}:$((10#$port))
  fi

  case $domain in
    docker.io|index.docker.io|registry-1.docker.io)
      domain=docker.io
      [[ $repo == */* ]] || repo=library/$repo
      ;;
  esac

  # Repository path: lowercase components separated by single '/'.
  if [[ -z $repo || $repo == /* || $repo == */ || $repo == *//* ]]; then
    LAST_ERROR="malformed repository path"
    return 1
  fi
  if (( ${#repo} > 255 )); then
    LAST_ERROR="repository path is too long"
    return 1
  fi
  IFS=/ read -ra comps <<<"$repo"
  for comp in "${comps[@]}"; do
    if ! [[ $comp =~ $comp_re ]]; then
      LAST_ERROR="malformed repository path (components must be lowercase letters, digits, and '.', '_', '-' separators)"
      return 1
    fi
  done

  if [[ -z $tag && -z $digest ]]; then
    tag=latest
  fi

  REF_REGISTRY=$domain
  REF_REPOSITORY=$repo
  REF_TAG=$tag
  REF_DIGEST=$digest
  if [[ $domain == docker.io ]]; then
    REF_API_HOST=registry-1.docker.io
  else
    REF_API_HOST=$domain
  fi
  if [[ -n $digest ]]; then
    REF_KIND=digest
  else
    REF_KIND=tag
  fi
  REF_CANON=$domain/$repo
  [[ -z $tag ]] || REF_CANON+=":$tag"
  [[ -z $digest ]] || REF_CANON+="@$digest"
  return 0
}

# compile_excluded_images ERRORS_ARRAY_NAME
# Normalizes the EXCLUDED_IMAGES entries into EXCLUDED_IMAGE_CANON, so that for
# example "nginx" matches a container configured with docker.io/library/nginx:latest.
# Invalid entries (and image IDs) are appended to the named errors array.
compile_excluded_images() {
  local -n _errs=$1
  local entry
  local -a entries=()

  EXCLUDED_IMAGE_CANON=()
  read -ra entries <<<"$EXCLUDED_IMAGES"
  for entry in "${entries[@]}"; do
    if ! parse_image_reference "$entry"; then
      _errs+=("EXCLUDED_IMAGES entry '$entry' is not a valid image reference: $LAST_ERROR")
    elif [[ $REF_KIND == id ]]; then
      _errs+=("EXCLUDED_IMAGES entry '$entry' is an image ID; use an image reference or EXCLUDED_CONTAINERS")
    else
      EXCLUDED_IMAGE_CANON+=("$REF_CANON")
    fi
  done
}

# Normalize the image reference configured on a container (Section 5.2).
normalize_container_image() {
  local id=$1

  if ! parse_image_reference "${C_IMAGE_REF[$id]}"; then
    LAST_ERROR="invalid image reference '${C_IMAGE_REF[$id]}': $LAST_ERROR"
    return 1
  fi
  C_REF_KIND[$id]=$REF_KIND
  C_REGISTRY[$id]=$REF_REGISTRY
  C_API_HOST[$id]=$REF_API_HOST
  C_REPOSITORY[$id]=$REF_REPOSITORY
  C_TAG[$id]=$REF_TAG
  C_DIGEST[$id]=$REF_DIGEST
  C_NORM_REF[$id]=$REF_CANON
}

# =============================================================================
# Container discovery and inspection (Section 4)
# =============================================================================
# Only read-only Docker commands are used: ps, inspect, image inspect.
# Container data is held in parallel associative arrays keyed by the full
# container ID (Section 15.3). RES_STATUS starts as PENDING; PENDING means
# "discovered but not yet compared" and is never shown in a report.

declare -a CONTAINER_IDS=()
declare -A C_NAME=() C_IMAGE_REF=() C_IMAGE_ID=() C_REPO_DIGESTS=()
declare -A C_OS=() C_ARCH=() C_VARIANT=()
declare -A C_REF_KIND=() C_REGISTRY=() C_API_HOST=() C_REPOSITORY=() C_TAG=() C_DIGEST=() C_NORM_REF=()
declare -A C_PROJECT=() C_SERVICE=() C_WORKDIR=() C_CONFIGFILES=() C_COMPOSE_IMAGE=()
declare -A RES_STATUS=() RES_REASON=()
LAST_ERROR=""
declare -a RUN_ERRORS=()
EXCLUDED_IMAGE_CANON=()
N_PENDING=0
N_UPTODATE=0
N_UPDATES=0
N_SKIPPED=0
N_FAILED=0

# First line of a file, truncated, for use in log messages.
first_line() {
  local line=""
  IFS= read -r line <"$1" || true
  printf '%.200s' "$line"
}

# run_docker OUTFILE DESCRIPTION ARGS...
# Runs docker with stdout in OUTFILE and stderr in OUTFILE.err. On failure it
# sets LAST_ERROR and returns 1; it never exits, so callers can isolate errors.
run_docker() {
  local out=$1 desc=$2 rc=0
  shift 2
  docker "$@" >"$out" 2>"$out.err" || rc=$?
  if (( rc != 0 )); then
    LAST_ERROR="$desc failed (exit status $rc): $(first_line "$out.err")"
    return 1
  fi
}

# read_json_field VARNAME FILE FILTER
# Stores the raw (jq -r) result of FILTER in VARNAME. Returns 1 and sets
# LAST_ERROR if the file is not valid JSON or the filter fails.
read_json_field() {
  local -n _dest=$1
  local _v
  _v=$(jq -r "$3" "$2") || {
    LAST_ERROR="cannot parse ${2##*/} (invalid JSON or unexpected structure)"
    return 1
  }
  _dest=$_v
}

# Inspect the local image a container was created from. Results are cached per
# image ID, so containers sharing an image cost one `docker image inspect`.
inspect_image() {
  local id=$1 image_id=${C_IMAGE_ID[$1]}
  local file=$WORKDIR/image-${image_id//[^A-Za-z0-9_.-]/_}.json
  local digests os arch variant

  if [[ ! -f $file ]]; then
    run_docker "$file" "docker image inspect $image_id" image inspect -- "$image_id" || {
      rm -f -- "$file"
      return 1
    }
  fi

  read_json_field digests "$file" '.[0].RepoDigests[]?' || return 1
  read_json_field os      "$file" '.[0].Os // ""' || return 1
  read_json_field arch    "$file" '.[0].Architecture // ""' || return 1
  read_json_field variant "$file" '.[0].Variant // ""' || return 1

  if [[ -z $os || -z $arch ]]; then
    LAST_ERROR="image $image_id has no operating system or architecture information"
    return 1
  fi

  C_REPO_DIGESTS[$id]=${digests//$'\n'/ }
  C_OS[$id]=$os
  C_ARCH[$id]=$arch
  C_VARIANT[$id]=$variant
}

# Inspect one container and record its data. Returns 1 (with LAST_ERROR set)
# on any problem; the caller marks only this container as failed.
collect_container() {
  local id=$1
  local file=$WORKDIR/inspect-$id.json
  local name ref image_id project service workdir cfgfiles compose_image

  # IDs come from `docker ps`, but they are used in file names: be strict.
  if ! [[ $id =~ ^[0-9a-f]{12,64}$ ]]; then
    LAST_ERROR="unexpected container ID format from docker ps"
    return 1
  fi

  run_docker "$file" "docker inspect (container ${id:0:12})" \
    inspect --type container -- "$id" || return 1

  read_json_field name  "$file" '.[0].Name // ""' || return 1
  read_json_field ref   "$file" '.[0].Config.Image // ""' || return 1
  read_json_field image_id "$file" '.[0].Image // ""' || return 1
  read_json_field project  "$file" '.[0].Config.Labels["com.docker.compose.project"] // ""' || return 1
  read_json_field service  "$file" '.[0].Config.Labels["com.docker.compose.service"] // ""' || return 1
  read_json_field workdir  "$file" '.[0].Config.Labels["com.docker.compose.project.working_dir"] // ""' || return 1
  read_json_field cfgfiles "$file" '.[0].Config.Labels["com.docker.compose.project.config_files"] // ""' || return 1
  read_json_field compose_image "$file" '.[0].Config.Labels["com.docker.compose.image"] // ""' || return 1

  name=${name#/}
  C_NAME[$id]=${name:-${id:0:12}}

  if [[ -z $name || -z $ref || -z $image_id ]]; then
    LAST_ERROR="inspect output lacks the container name, image reference, or image ID"
    return 1
  fi
  if ! [[ $image_id =~ ^[a-z0-9]+:[0-9a-f]{32,128}$ ]]; then
    LAST_ERROR="unexpected image ID format in inspect output"
    return 1
  fi

  C_IMAGE_REF[$id]=$ref
  C_IMAGE_ID[$id]=$image_id
  C_PROJECT[$id]=$project
  C_SERVICE[$id]=$service
  C_WORKDIR[$id]=$workdir
  C_CONFIGFILES[$id]=$cfgfiles
  C_COMPOSE_IMAGE[$id]=$compose_image

  normalize_container_image "$id"
}

# Exclusions (Section 4.5):
#   - EXCLUDED_CONTAINERS: exact match on the container name.
#   - EXCLUDED_IMAGES: match on the NORMALIZED image reference, so "nginx"
#     also excludes docker.io/library/nginx:latest (but not nginx:1.27).
# The lists are whitespace-separated and split with `read -a`, so glob
# characters are never expanded. EXCLUDED_IMAGE_CANON is prepared by
# compile_excluded_images. Sets LAST_ERROR to the reason and returns 0 if the
# container is excluded.
is_excluded() {
  local id=$1 item
  local -a names=()

  read -ra names <<<"$EXCLUDED_CONTAINERS"

  for item in "${names[@]}"; do
    if [[ ${C_NAME[$id]} == "$item" ]]; then
      LAST_ERROR="excluded by configuration (EXCLUDED_CONTAINERS)"
      return 0
    fi
  done
  for item in "${EXCLUDED_IMAGE_CANON[@]}"; do
    if [[ ${C_NORM_REF[$id]} == "$item" ]]; then
      LAST_ERROR="excluded by configuration (EXCLUDED_IMAGES)"
      return 0
    fi
  done
  return 1
}

# skip_container ID REASON: mark a container SKIPPED with a reason.
skip_container() {
  RES_STATUS[$1]=SKIPPED
  RES_REASON[$1]=$2
  log_info "Container ${C_NAME[$1]}: skipped, $2"
}

# Discover running containers and collect everything Section 4.2 requires.
# A failure for one container never aborts the run (Section 12.2); only a
# failure to list containers at all is fatal.
discover_containers() {
  local list=$WORKDIR/containers.txt
  local id

  # Failing to list containers at all is a run-level error: it is reported
  # (so the notification policy can notify) and ends the run with exit code 1.
  if ! run_docker "$list" "docker ps" ps --quiet --no-trunc; then
    RUN_ERRORS+=("Cannot list running containers: $LAST_ERROR")
    log_error "${RUN_ERRORS[-1]}"
    return 0
  fi

  CONTAINER_IDS=()
  while IFS= read -r id || [[ -n $id ]]; do
    [[ -n $id ]] || continue
    CONTAINER_IDS+=("$id")
  done <"$list"

  log_info "Discovered ${#CONTAINER_IDS[@]} running container(s)"

  for id in "${CONTAINER_IDS[@]}"; do
    RES_STATUS[$id]=PENDING
    RES_REASON[$id]=""

    if ! collect_container "$id"; then
      C_NAME[$id]=${C_NAME[$id]:-${id:0:12}}
      RES_STATUS[$id]=CHECK_FAILED
      RES_REASON[$id]=$LAST_ERROR
      log_error "Container ${C_NAME[$id]}: $LAST_ERROR"
      continue
    fi

    if is_excluded "$id"; then
      skip_container "$id" "$LAST_ERROR"
      continue
    fi

    # Images that cannot be tracked through a mutable tag (Section 5.3).
    case ${C_REF_KIND[$id]} in
      digest)
        skip_container "$id" "image is pinned to a digest and is not tracked through a mutable tag"
        continue
        ;;
      id)
        skip_container "$id" "container was created from an image ID; there is no repository or tag to check"
        continue
        ;;
    esac

    if ! inspect_image "$id"; then
      RES_STATUS[$id]=CHECK_FAILED
      RES_REASON[$id]=$LAST_ERROR
      log_error "Container ${C_NAME[$id]}: $LAST_ERROR"
      continue
    fi

    # Local-only images cannot be compared with a registry (Section 5.4).
    if [[ -z ${C_REPO_DIGESTS[$id]} ]]; then
      skip_container "$id" "no registry digest recorded; image appears to be locally built or loaded"
      continue
    fi

    log_debug "Container ${C_NAME[$id]}: image=${C_IMAGE_REF[$id]} normalized=${C_NORM_REF[$id]}" \
              "id=${C_IMAGE_ID[$id]} platform=${C_OS[$id]}/${C_ARCH[$id]}/${C_VARIANT[$id]:-}" \
              "compose=${C_PROJECT[$id]:--}/${C_SERVICE[$id]:--}" \
              "repo-digests=${C_REPO_DIGESTS[$id]:--}" \
              "compose-image-label=${C_COMPOSE_IMAGE[$id]:--}"
  done
}

count_results() {
  local id
  N_PENDING=0 N_UPTODATE=0 N_UPDATES=0 N_SKIPPED=0 N_FAILED=0
  for id in "${CONTAINER_IDS[@]}"; do
    case ${RES_STATUS[$id]} in
      PENDING)          N_PENDING=$((N_PENDING + 1)) ;;
      UP_TO_DATE)       N_UPTODATE=$((N_UPTODATE + 1)) ;;
      UPDATE_AVAILABLE) N_UPDATES=$((N_UPDATES + 1)) ;;
      SKIPPED)          N_SKIPPED=$((N_SKIPPED + 1)) ;;
      CHECK_FAILED)     N_FAILED=$((N_FAILED + 1)) ;;
    esac
  done
}

# =============================================================================
# Registry access (Sections 7 and 12.3)
# =============================================================================
# Every HTTP request goes through http_request, which gives curl ONLY a
# protected configuration file (curl -K): URLs, headers, and any credentials or
# tokens are never visible in the process list. The file is created by mktemp
# with mode 0600 inside the private work directory and removed right after the
# request. TLS verification is never disabled, and only HTTPS is used.

readonly MANIFEST_ACCEPT="application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"

HTTP_SEQ=0
HTTP_STATUS=""
HTTP_EFFECTIVE_URL=""
HTTP_BODY_FILE=""
HTTP_HDR_FILE=""
RESP_STATUS_LINE=""
declare -A RESP_HDR=()
declare -A TOKEN_CACHE=() CRED_B64=() CRED_DONE=() REDIRECT_HOST=()
declare -a AUTH_SOURCES=()
REG_AUTH_B64=""
REG_TOKEN=""
CH_SCHEME="" CH_REALM="" CH_SERVICE="" CH_SCOPE=""
LAST_TOKEN_HOST=""

# curl_cfg_quote VALUE: print VALUE as a curl config-file string. Backslash and
# double quote are escaped. Control characters are rejected (returns 1), which
# also prevents header or option injection through newlines.
curl_cfg_quote() {
  local v=$1
  if [[ $v == *[[:cntrl:]]* ]]; then
    return 1
  fi
  v=${v//\\/\\\\}
  v=${v//\"/\\\"}
  printf '"%s"' "$v"
}

# parse_response_headers FILE
# Reads a curl --dump-header file into RESP_HDR (lower-case names; repeated
# headers are joined with newlines). When redirects were followed the file
# holds several responses; only the LAST one is kept.
parse_response_headers() {
  local file=$1 line name value

  RESP_HDR=()
  RESP_STATUS_LINE=""
  [[ -f $file ]] || return 0

  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    if [[ $line == HTTP/* ]]; then
      RESP_HDR=()
      RESP_STATUS_LINE=$line
      continue
    fi
    [[ $line == *:* ]] || continue
    name=${line%%:*}
    name=${name,,}
    value=${line#*:}
    value=${value#"${value%%[![:space:]]*}"}
    value=${value%"${value##*[![:space:]]}"}
    if [[ -n ${RESP_HDR[$name]+x} ]]; then
      RESP_HDR[$name]+=$'\n'$value
    else
      RESP_HDR[$name]=$value
    fi
  done <"$file"
}

status_text() {
  case $1 in
    200) printf 'OK' ;;
    401) printf 'authentication required or failed' ;;
    403) printf 'access forbidden' ;;
    404) printf 'not found' ;;
    429) printf 'rate limit exceeded' ;;
    5??) printf 'registry server error' ;;
    *)   printf 'unexpected status' ;;
  esac
}

# http_request METHOD URL ACCEPT AUTH_VALUE
# One HTTP request (METHOD is GET or HEAD). AUTH_VALUE is the content of the
# Authorization header ("Bearer ..." or "Basic ..."), or empty.
# Returns 0 when an HTTP response was received (any status): HTTP_STATUS,
# HTTP_EFFECTIVE_URL (the URL after any redirects), HTTP_BODY_FILE and
# HTTP_HDR_FILE are set and RESP_HDR is filled.
# Returns 1 on a transport failure (DNS, connect, TLS, timeout), with LAST_ERROR.
http_request() {
  local method=$1 url=$2 accept=$3 auth=$4
  local n cfg out status rc=0 host timeout

  HTTP_STATUS=""
  HTTP_EFFECTIVE_URL=""
  RESP_HDR=()

  if [[ $url != https://* ]]; then
    LAST_ERROR="refusing to use a non-HTTPS URL"
    return 1
  fi
  if [[ $method != GET && $method != HEAD ]]; then
    LAST_ERROR="unsupported HTTP method '$method'"
    return 1
  fi
  if [[ $url == *[[:cntrl:]]* || $url == *[[:space:]]* || $accept == *[[:cntrl:]]* || $auth == *[[:cntrl:]]* ]]; then
    LAST_ERROR="request contains invalid characters"
    return 1
  fi

  host=${url#https://}
  host=${host%%/*}
  timeout=$((10#$REGISTRY_TIMEOUT))

  # The config file (which may hold a token or credentials) and the response
  # files (a token response body is a secret too) are created by mktemp, which
  # guarantees mode 0600 regardless of the umask, inside the private work dir.
  HTTP_SEQ=$((HTTP_SEQ + 1))
  n=$HTTP_SEQ
  cfg=$(mktemp "$WORKDIR/http-$n.cfg.XXXXXX") &&
  HTTP_BODY_FILE=$(mktemp "$WORKDIR/http-$n.body.XXXXXX") &&
  HTTP_HDR_FILE=$(mktemp "$WORKDIR/http-$n.hdr.XXXXXX") || {
    LAST_ERROR="cannot create temporary files for an HTTP request"
    return 1
  }

  # Everything, including the URL and any secret header, goes into the file.
  {
    printf '%s\n' "silent" "show-error" "location" "max-redirs = 5" \
      'proto = "=https"' 'proto-redir = "=https"'
    printf 'connect-timeout = %s\nmax-time = %s\n' "$timeout" "$timeout"
    printf 'user-agent = "%s/%s"\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf 'write-out = "%%{http_code} %%{url_effective}"\n'
    if [[ $method == HEAD ]]; then
      printf 'head\n'
    fi
    printf 'output = %s\n' "$(curl_cfg_quote "$HTTP_BODY_FILE")"
    printf 'dump-header = %s\n' "$(curl_cfg_quote "$HTTP_HDR_FILE")"
    printf 'url = %s\n' "$(curl_cfg_quote "$url")"
    printf 'header = %s\n' "$(curl_cfg_quote "Accept: $accept")"
    if [[ -n $auth ]]; then
      printf 'header = %s\n' "$(curl_cfg_quote "Authorization: $auth")"
    fi
  } >"$cfg"

  # -q (first argument) ignores any ~/.curlrc.
  status=$(curl -q -K "$cfg" 2>"$cfg.err") || rc=$?
  rm -f -- "$cfg"

  if (( rc != 0 )); then
    LAST_ERROR="request to $host failed (curl exit status $rc): $(first_line "$cfg.err")"
    rm -f -- "$cfg.err" "$HTTP_BODY_FILE" "$HTTP_HDR_FILE"
    return 1
  fi
  rm -f -- "$cfg.err"

  if ! [[ $status =~ ^([0-9]{3})\ (https://[^[:space:]]+)$ ]]; then
    LAST_ERROR="request to $host returned no valid HTTP status"
    return 1
  fi
  HTTP_STATUS=${BASH_REMATCH[1]}
  HTTP_EFFECTIVE_URL=${BASH_REMATCH[2]}
  parse_response_headers "$HTTP_HDR_FILE"
  return 0
}

# compute_retry_delay ATTEMPT RETRY_AFTER BASE
# Bounded exponential backoff: BASE * 2^ATTEMPT seconds, at most 30. An integer
# Retry-After header (at most 60) takes precedence. BASE=0 means no waiting.
compute_retry_delay() {
  local attempt=$1 retry_after=$2 base=$3 delay

  if ! [[ $base =~ ^[0-9]+$ ]]; then
    base=1
  fi
  if (( base == 0 )); then
    printf '0'
    return 0
  fi
  if [[ $retry_after =~ ^[0-9]{1,3}$ ]]; then
    delay=$((10#$retry_after))
    (( delay <= 60 )) || delay=60
  else
    (( attempt > 10 )) && attempt=10
    delay=$(( base * (1 << attempt) ))
    (( delay <= 30 )) || delay=30
  fi
  printf '%s' "$delay"
}

# http_retry METHOD URL ACCEPT AUTH_VALUE
# Wraps http_request with bounded retries (Section 12.3) for transport failures
# and for HTTP 429, 500, 502, 503, and 504. Returns 0 with a final response
# (any other status, including 401/403/404, is returned to the caller), or 1
# when the transient failure persisted after REGISTRY_RETRIES retries.
http_retry() {
  local attempt=0 max=$((10#$REGISTRY_RETRIES))
  local base=${DOCKER_IMAGE_CHECK_RETRY_BASE:-1}
  local reason delay

  while true; do
    if http_request "$@"; then
      case $HTTP_STATUS in
        429|500|502|503|504) reason="HTTP $HTTP_STATUS ($(status_text "$HTTP_STATUS"))" ;;
        *) return 0 ;;
      esac
    else
      reason=$LAST_ERROR
    fi

    if (( attempt >= max )); then
      LAST_ERROR="$reason; gave up after $((attempt + 1)) attempt(s)"
      return 1
    fi
    delay=$(compute_retry_delay "$attempt" "${RESP_HDR[retry-after]:-}" "$base")
    log_debug "Transient failure ($reason); retry $((attempt + 1)) of $max in ${delay}s"
    if (( delay > 0 )); then
      sleep "$delay"
    fi
    attempt=$((attempt + 1))
  done
}

# --- WWW-Authenticate challenges (Section 7.3) --------------------------------

# parse_www_authenticate HEADER_VALUE -> CH_SCHEME CH_REALM CH_SERVICE CH_SCOPE
parse_www_authenticate() {
  local v=$1 rest key value
  local -r quoted_re='^[[:space:],]*([A-Za-z_][A-Za-z0-9_-]*)="([^"]*)"(.*)$'
  local -r bare_re='^[[:space:],]*([A-Za-z_][A-Za-z0-9_-]*)=([^,[:space:]]*)(.*)$'

  CH_SCHEME="" CH_REALM="" CH_SERVICE="" CH_SCOPE=""
  CH_SCHEME=${v%%[[:space:]]*}
  CH_SCHEME=${CH_SCHEME,,}
  rest=${v#"${v%%[[:space:]]*}"}

  while true; do
    if [[ $rest =~ $quoted_re ]] || [[ $rest =~ $bare_re ]]; then
      key=${BASH_REMATCH[1],,}
      value=${BASH_REMATCH[2]}
      rest=${BASH_REMATCH[3]}
      case $key in
        realm)   CH_REALM=$value ;;
        service) CH_SERVICE=$value ;;
        scope)   CH_SCOPE=$value ;;
      esac
    else
      break
    fi
  done
}

# select_challenge: choose one WWW-Authenticate header of the last response,
# preferring Bearer over Basic. Sets the CH_* variables; returns 1 if none.
select_challenge() {
  local line best=""
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    case ${line,,} in
      bearer*) best=$line; break ;;
      basic*)  [[ -n $best ]] || best=$line ;;
    esac
  done <<<"${RESP_HDR[www-authenticate]:-}"

  [[ -n $best ]] || return 1
  parse_www_authenticate "$best"
}

# url_encode VALUE: percent-encode everything except unreserved characters
# (and ':' and '/', which are harmless in a query component).
url_encode() {
  local s=$1 out="" c i hex
  for (( i = 0; i < ${#s}; i++ )); do
    c=${s:i:1}
    case $c in
      [A-Za-z0-9._~:/-]) out+=$c ;;
      *) printf -v hex '%02X' "'$c"; out+="%$hex" ;;
    esac
  done
  printf '%s' "$out"
}

# --- Credentials (Section 7.2) ------------------------------------------------

# canon_cred_host KEY: reduce a Docker config key to a bare host.
canon_cred_host() {
  local h=${1,,}
  h=${h#http://}
  h=${h#https://}
  h=${h%%/*}
  case $h in
    docker.io|index.docker.io|registry-1.docker.io|registry.hub.docker.com) h=docker.io ;;
  esac
  printf '%s' "$h"
}

# The key under which Docker stores credentials for a registry host; used as
# the server name passed to credential helpers.
cred_server_name() {
  if [[ $1 == docker.io ]]; then
    printf 'https://index.docker.io/v1/'
  else
    printf '%s' "$1"
  fi
}

# Locate the Docker configuration and the optional dedicated credentials file.
prepare_registry_auth() {
  local dcfg="" owner mode

  AUTH_SOURCES=()
  if [[ -n $REGISTRY_AUTH_FILE ]]; then
    AUTH_SOURCES+=("$REGISTRY_AUTH_FILE")
  fi

  if [[ -n ${DOCKER_CONFIG:-} ]]; then
    dcfg=$DOCKER_CONFIG/config.json
  elif [[ -n ${HOME:-} ]]; then
    dcfg=$HOME/.docker/config.json
  fi

  if [[ -n $dcfg && -f $dcfg ]]; then
    owner=$(stat -L -c '%u' -- "$dcfg") || owner=""
    mode=$(stat -L -c '%a' -- "$dcfg") || mode=""
    if [[ $owner != "$EUID" ]]; then
      # Never use another user's (for example root's) Docker credentials.
      log_warning "Ignoring Docker configuration $dcfg: it is not owned by the current user"
    else
      if [[ -n $mode ]] && (( (8#$mode & 8#077) != 0 )); then
        log_warning "Docker configuration $dcfg has mode $mode; it should not be accessible by group or others"
      fi
      AUTH_SOURCES+=("$dcfg")
    fi
  elif [[ -n $dcfg ]]; then
    log_debug "No Docker configuration file at $dcfg; registries are accessed anonymously"
  fi
  log_debug "Registry credential sources: ${#AUTH_SOURCES[@]}"
}

# credential_helper_b64 HELPER HOST: ask docker-credential-HELPER for the
# credentials of HOST (the server name goes in on STDIN, never as an argument).
# On success sets REG_AUTH_B64 (base64 of user:secret) and returns 0.
credential_helper_b64() {
  local helper=$1 host=$2 out user secret

  if ! [[ $helper =~ ^[A-Za-z0-9_.-]+$ ]]; then
    log_warning "Ignoring credential helper with an invalid name"
    return 1
  fi
  if ! command -v "docker-credential-$helper" >/dev/null 2>&1; then
    log_warning "Credential helper docker-credential-$helper is not installed"
    return 1
  fi
  out=$(cred_server_name "$host" | timeout "$((10#$REGISTRY_TIMEOUT))" "docker-credential-$helper" get 2>/dev/null) || {
    log_warning "Credential helper docker-credential-$helper failed for $host"
    return 1
  }
  user=$(printf '%s' "$out" | jq -r '.Username // ""') || return 1
  secret=$(printf '%s' "$out" | jq -r '.Secret // ""') || return 1
  out=""
  if [[ -z $user || -z $secret ]]; then
    return 1
  fi
  if [[ $user == "<token>" ]]; then
    log_warning "Credential helper returned an identity token for $host; identity tokens are not supported"
    return 1
  fi
  REG_AUTH_B64=$(printf '%s:%s' "$user" "$secret" | base64 -w0)
  secret=""
  return 0
}

# lookup_credentials_in_file FILE HOST: Docker's order is credHelpers, then
# credsStore, then auths. A missing or failing helper falls through to the
# next source (headless systems often lack the helper named in a copied config).
lookup_credentials_in_file() {
  local file=$1 host=$2 key helper store b64 decoded

  if ! jq -e . "$file" >/dev/null 2>&1; then
    log_warning "Docker configuration $file is not valid JSON; ignoring it"
    return 1
  fi

  helper=""
  while IFS= read -r key; do
    [[ -n $key ]] || continue
    if [[ $(canon_cred_host "$key") == "$host" ]]; then
      helper=$(jq -r --arg k "$key" '.credHelpers[$k] // ""' "$file") || helper=""
      break
    fi
  done < <(jq -r '.credHelpers // {} | keys[]' "$file")
  if [[ -n $helper ]] && credential_helper_b64 "$helper" "$host"; then
    return 0
  fi

  store=$(jq -r '.credsStore // ""' "$file") || store=""
  if [[ -n $store ]] && credential_helper_b64 "$store" "$host"; then
    return 0
  fi

  while IFS= read -r key; do
    [[ -n $key ]] || continue
    if [[ $(canon_cred_host "$key") == "$host" ]]; then
      b64=$(jq -r --arg k "$key" '.auths[$k].auth // ""' "$file") || b64=""
      if [[ $b64 =~ ^[A-Za-z0-9+/]+=*$ ]]; then
        decoded=$(printf '%s' "$b64" | base64 -d 2>/dev/null) || decoded=""
        if [[ $decoded == *:* ]]; then
          REG_AUTH_B64=$b64
          return 0
        fi
        log_warning "Ignoring malformed auth entry for $host in $file"
      fi
    fi
  done < <(jq -r '.auths // {} | keys[]' "$file")
  return 1
}

# registry_credentials HOST: sets REG_AUTH_B64 (empty if none). Cached per run.
# HOST is the canonical registry host (docker.io for Docker Hub).
registry_credentials() {
  local host=$1 file

  REG_AUTH_B64=""
  if [[ -n ${CRED_DONE[$host]+x} ]]; then
    REG_AUTH_B64=${CRED_B64[$host]:-}
    return 0
  fi
  for file in "${AUTH_SOURCES[@]}"; do
    if lookup_credentials_in_file "$file" "$host"; then
      break
    fi
  done
  CRED_DONE[$host]=1
  CRED_B64[$host]=$REG_AUTH_B64
  if [[ -n $REG_AUTH_B64 ]]; then
    log_debug "Found credentials for registry $host"
  else
    log_debug "No credentials for registry $host; using anonymous access"
  fi
}

# realm_allows_credentials API_HOST CANON_HOST REALM
# Registry credentials are only sent to a token endpoint that plausibly belongs
# to the same registry: the same host, the same registrable domain (last two
# labels), or Docker Hub's auth.docker.io.
realm_allows_credentials() {
  local api=${1%%:*} canon=${2%%:*} realm=$3 rhost two_r two_a

  rhost=${realm#https://}
  rhost=${rhost%%/*}
  rhost=${rhost%%:*}
  rhost=${rhost,,}

  [[ $rhost == "${api,,}" || $rhost == "${canon,,}" ]] && return 0
  [[ $canon == docker.io && $rhost == auth.docker.io ]] && return 0
  # Same registrable domain (never for IP addresses or single-label names).
  if [[ $rhost == *.* && $api == *.* && ! $rhost =~ ^[0-9.]+$ && ! $api =~ ^[0-9.]+$ ]]; then
    two_r=${rhost#"${rhost%.*.*}".}
    two_a=${api#"${api%.*.*}".}
    [[ $rhost == *.*.* ]] || two_r=$rhost
    [[ $api == *.*.* ]] || two_a=$api
    [[ ${two_r,,} == "${two_a,,}" ]] && return 0
  fi
  return 1
}

# fetch_bearer_token API_HOST CANON_HOST: request a token from the realm named
# in the current challenge (CH_*). Sets REG_TOKEN. Credentials are attached only
# if they exist and the realm passes realm_allows_credentials.
fetch_bearer_token() {
  local api=$1 canon=$2 scope=$3 url auth="" sep='?'
  local -r realm_re='^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[^[:space:]"]*)?$'

  REG_TOKEN=""
  if ! [[ $CH_REALM =~ $realm_re ]]; then
    LAST_ERROR="registry sent an unusable authentication realm"
    return 1
  fi

  url=$CH_REALM
  [[ $url == *\?* ]] && sep='&'
  if [[ -n $CH_SERVICE ]]; then
    url+="${sep}service=$(url_encode "$CH_SERVICE")"
    sep='&'
  fi
  url+="${sep}scope=$(url_encode "${CH_SCOPE:-$scope}")"

  LAST_TOKEN_HOST=${CH_REALM#https://}
  LAST_TOKEN_HOST=${LAST_TOKEN_HOST%%/*}
  log_debug "Requesting a token for $scope from $LAST_TOKEN_HOST"

  registry_credentials "$canon"
  if [[ -n $REG_AUTH_B64 ]]; then
    if realm_allows_credentials "$api" "$canon" "$CH_REALM"; then
      auth="Basic $REG_AUTH_B64"
    else
      log_warning "Not sending credentials for $canon to the unrelated token endpoint ${CH_REALM#https://}"
    fi
  fi

  if ! http_retry GET "$url" "application/json" "$auth"; then
    LAST_ERROR="token request failed: $LAST_ERROR"
    return 1
  fi
  if [[ $HTTP_STATUS != 200 ]]; then
    LAST_ERROR="token request returned HTTP $HTTP_STATUS ($(status_text "$HTTP_STATUS"))"
    return 1
  fi

  read_json_field REG_TOKEN "$HTTP_BODY_FILE" '.token // ""' || return 1
  if [[ -z $REG_TOKEN ]]; then
    read_json_field REG_TOKEN "$HTTP_BODY_FILE" '.access_token // ""' || return 1
  fi
  if ! [[ $REG_TOKEN =~ ^[A-Za-z0-9._~+/=-]+$ ]]; then
    REG_TOKEN=""
    LAST_ERROR="token response did not contain a usable token"
    return 1
  fi
}

# registry_request API_HOST CANON_HOST REPOSITORY METHOD PATH ACCEPT
# Performs a registry API request following the Registry HTTP API v2
# authentication challenge: an anonymous (or cached-token) attempt, then on 401
# a bearer token or basic credentials, then one authenticated retry.
#
# Redirects: curl drops a custom Authorization header when a redirect leads to
# another host (correct and safe), so a token would never reach the final host.
# When a request ends on a different host (some registries and CDNs redirect;
# lscr.io was observed NOT to), that host is remembered in REDIRECT_HOST and all further requests
# for the registry go to it directly, where the challenge, token and request
# all belong to the same host.
# Returns 0 only for HTTP 200 (HTTP_STATUS, HTTP_BODY_FILE and RESP_HDR are
# set). Otherwise returns 1 with LAST_ERROR describing the failure.
registry_request() {
  local api=$1 canon=$2 repo=$3 method=$4 path=$5 accept=$6
  local url=https://${REDIRECT_HOST[$api]:-$api}$path scope="repository:$repo:pull"
  local cache_key="$api|$scope" auth="" challenged=false req_host eff_host

  if [[ -n ${TOKEN_CACHE[$cache_key]+x} ]]; then
    auth="Bearer ${TOKEN_CACHE[$cache_key]}"
  fi

  while true; do
    http_retry "$method" "$url" "$accept" "$auth" || return 1

    req_host=${url#https://}
    req_host=${req_host%%/*}
    eff_host=${HTTP_EFFECTIVE_URL#https://}
    eff_host=${eff_host%%/*}
    if [[ -n $eff_host && ${eff_host,,} != "${req_host,,}" ]]; then
      log_debug "Registry $api redirects to $eff_host"
      REDIRECT_HOST[$api]=$eff_host
      url=$HTTP_EFFECTIVE_URL
    fi

    case $HTTP_STATUS in
      200)
        return 0
        ;;
      401)
        if [[ $challenged == true ]]; then
          LAST_ERROR="registry rejected the credentials (HTTP 401) for $api$path"
          return 1
        fi
        challenged=true
        if ! select_challenge; then
          LAST_ERROR="registry returned HTTP 401 without a supported authentication challenge for $api$path"
          return 1
        fi
        case $CH_SCHEME in
          bearer)
            fetch_bearer_token "$api" "$canon" "$scope" || return 1
            TOKEN_CACHE[$cache_key]=$REG_TOKEN
            auth="Bearer $REG_TOKEN"
            ;;
          basic)
            registry_credentials "$canon"
            if [[ -z $REG_AUTH_B64 ]]; then
              LAST_ERROR="registry $api requires authentication and no credentials are configured"
              return 1
            fi
            auth="Basic $REG_AUTH_B64"
            ;;
          *)
            LAST_ERROR="registry requires an unsupported authentication scheme '$CH_SCHEME'"
            return 1
            ;;
        esac
        ;;
      *)
        LAST_ERROR="registry returned HTTP $HTTP_STATUS ($(status_text "$HTTP_STATUS")) for $api$path"
        return 1
        ;;
    esac
  done
}

# =============================================================================
# Docker image store and remote manifest resolution (Section 6)
# =============================================================================
# Nothing here compares anything (that is Stage 6); it only establishes facts
# about the registry's image, as cheaply as possible:
#   Step 1: one HEAD per unique image reference gives the top-level digest.
#   Step 3: only when needed, GET the manifest, select the platform's entry in
#           an image index, GET that manifest, and read its config digest.
# All results are cached per unique normalized reference (and per platform), so
# containers sharing an image cost one set of requests. Failures are cached too.

readonly MAX_MANIFEST_BYTES=4194304
readonly MAX_INDEX_ENTRIES=256

IMAGE_STORE="unknown"
MANIFEST_KIND="" MANIFEST_COUNT=0 MANIFEST_CONFIG="" MANIFEST_DIGEST="" SELECTED_DIGEST=""
NP_OS="" NP_ARCH="" NP_VARIANT=""
declare -A R_TOP_DIGEST=() R_ERROR=() R_MANIFEST_FILE=() R_KIND=() R_COUNT=() R_CONFIG=()
declare -A P_MANIFEST=() P_CONFIG=() P_ERROR=()
declare -A C_REMOTE_TOP=() C_REMOTE_PLATFORM=() C_REMOTE_CONFIG=()

# detect_image_store: classic (graph driver) or containerd image store. The
# local image ID has a different meaning in each (Section 6.1). Read-only.
detect_image_store() {
  local file=$WORKDIR/docker-info.json out

  IMAGE_STORE=unknown
  if ! run_docker "$file" "docker info" info --format '{{json .DriverStatus}}'; then
    log_warning "Cannot determine the Docker image store: $LAST_ERROR"
    return 0
  fi
  out=$(<"$file")
  if [[ $out == *io.containerd.snapshotter.v1* ]]; then
    IMAGE_STORE=containerd
  elif [[ $out == \[\[* ]]; then
    IMAGE_STORE=classic
  fi
  log_info "Docker image store: $IMAGE_STORE"
}

# normalize_platform OS ARCH VARIANT -> NP_OS NP_ARCH NP_VARIANT
# One place for platform normalization (Section 6.3): lower case, common
# architecture aliases, arm64 "v8" and amd64 "v1" mean "no variant", and an
# absent or numeric arm variant becomes v7 (or v6 for armel).
normalize_platform() {
  local os=${1,,} arch=${2,,} variant=${3,,}

  case $arch in
    x86_64|x86-64) arch=amd64 ;;
    aarch64)       arch=arm64 ;;
    i386)          arch=386 ;;
    armhf)         arch=arm; if [[ -z $variant ]]; then variant=v7; fi ;;
    armel)         arch=arm; if [[ -z $variant ]]; then variant=v6; fi ;;
  esac
  if [[ $variant =~ ^[0-9]+$ ]]; then
    variant=v$variant
  fi
  case $arch in
    arm64) if [[ $variant == v8 ]]; then variant=""; fi ;;
    amd64) if [[ $variant == v1 ]]; then variant=""; fi ;;
    arm)   if [[ -z $variant ]]; then variant=v7; fi ;;
  esac
  NP_OS=$os NP_ARCH=$arch NP_VARIANT=$variant
}

# sha256_of FILE: print sha256:<hex> of the raw bytes of FILE.
sha256_of() {
  local out
  out=$(sha256sum -- "$1") || return 1
  printf 'sha256:%s' "${out%% *}"
}

# classify_manifest FILE
# Sets MANIFEST_KIND to "index" (OCI image index or Docker manifest list, with
# MANIFEST_COUNT descriptors) or "manifest" (a single image manifest, with
# MANIFEST_CONFIG). The structure decides, not the declared media type, because
# some registries omit mediaType.
classify_manifest() {
  local file=$1 count cfg

  MANIFEST_KIND="" MANIFEST_COUNT=0 MANIFEST_CONFIG=""
  read_json_field count "$file" '.manifests // [] | length' || return 1
  if [[ $count =~ ^[0-9]+$ ]] && (( count > MAX_INDEX_ENTRIES )); then
    LAST_ERROR="image index has too many entries ($count; the limit is $MAX_INDEX_ENTRIES)"
    return 1
  fi
  if [[ $count =~ ^[0-9]+$ ]] && (( count > 0 )); then
    MANIFEST_KIND=index
    MANIFEST_COUNT=$count
    return 0
  fi
  read_json_field cfg "$file" '.config.digest // ""' || return 1
  if [[ $cfg =~ ^[a-z0-9]+:[0-9a-f]{32,128}$ ]]; then
    MANIFEST_KIND=manifest
    MANIFEST_CONFIG=$cfg
    return 0
  fi
  LAST_ERROR="unsupported manifest format (neither an image index nor an image manifest)"
  return 1
}

# get_manifest ID REFERENCE
# GET the manifest of the container's repository for a tag or digest. Sets
# HTTP_BODY_FILE and MANIFEST_DIGEST. The content is verified: a manifest
# fetched BY DIGEST must hash to that digest, and a Docker-Content-Digest
# header must match the body. Without a header the digest is computed from the
# raw body (never from re-serialized JSON).
get_manifest() {
  local id=$1 reference=$2 computed header size

  registry_request "${C_API_HOST[$id]}" "${C_REGISTRY[$id]}" "${C_REPOSITORY[$id]}" GET \
    "/v2/${C_REPOSITORY[$id]}/manifests/$reference" "$MANIFEST_ACCEPT" || return 1

  size=$(stat -L -c '%s' -- "$HTTP_BODY_FILE") || size=0
  if (( size == 0 )); then
    LAST_ERROR="registry returned an empty manifest for $reference"
    return 1
  fi
  if (( size > MAX_MANIFEST_BYTES )); then
    LAST_ERROR="manifest for $reference is unreasonably large ($size bytes)"
    return 1
  fi
  computed=$(sha256_of "$HTTP_BODY_FILE") || {
    LAST_ERROR="cannot compute the digest of the manifest"
    return 1
  }

  header=${RESP_HDR[docker-content-digest]:-}
  if [[ $reference == sha256:* ]]; then
    if [[ $computed != "$reference" ]]; then
      LAST_ERROR="the manifest returned for $reference does not match that digest"
      return 1
    fi
    MANIFEST_DIGEST=$reference
  elif [[ $header =~ ^[a-z0-9]+:[0-9a-f]{32,128}$ ]]; then
    if [[ $header == sha256:* && $header != "$computed" ]]; then
      LAST_ERROR="the Docker-Content-Digest header does not match the manifest content"
      return 1
    fi
    MANIFEST_DIGEST=$header
  else
    MANIFEST_DIGEST=$computed
  fi
}

# fetch_top_manifest ID: GET and classify the manifest of the container's tag.
# Cached per normalized reference in R_MANIFEST_FILE / R_KIND / R_COUNT / R_CONFIG.
fetch_top_manifest() {
  local id=$1 key=${C_NORM_REF[$1]}

  if [[ -n ${R_MANIFEST_FILE[$key]+x} ]]; then
    return 0
  fi
  get_manifest "$id" "${C_TAG[$id]}" || return 1
  classify_manifest "$HTTP_BODY_FILE" || return 1

  if [[ -n ${R_TOP_DIGEST[$key]:-} && ${R_TOP_DIGEST[$key]} != "$MANIFEST_DIGEST" ]]; then
    log_debug "The digest of $key changed between requests; using the newer one"
  fi
  R_TOP_DIGEST[$key]=$MANIFEST_DIGEST
  R_MANIFEST_FILE[$key]=$HTTP_BODY_FILE
  R_KIND[$key]=$MANIFEST_KIND
  R_COUNT[$key]=$MANIFEST_COUNT
  R_CONFIG[$key]=$MANIFEST_CONFIG
}

# fetch_top_digest ID: Step 1. One HEAD request; GET fallback when the registry
# does not support HEAD or omits Docker-Content-Digest.
fetch_top_digest() {
  local id=$1 key=${C_NORM_REF[$1]} digest

  if registry_request "${C_API_HOST[$id]}" "${C_REGISTRY[$id]}" "${C_REPOSITORY[$id]}" HEAD \
       "/v2/${C_REPOSITORY[$id]}/manifests/${C_TAG[$id]}" "$MANIFEST_ACCEPT"; then
    digest=${RESP_HDR[docker-content-digest]:-}
    if [[ $digest =~ ^[a-z0-9]+:[0-9a-f]{32,128}$ ]]; then
      R_TOP_DIGEST[$key]=$digest
      return 0
    fi
    log_debug "HEAD for $key gave no usable Docker-Content-Digest; falling back to GET"
  elif [[ $HTTP_STATUS != 405 && $HTTP_STATUS != 501 ]]; then
    return 1
  else
    log_debug "HEAD is not supported for $key (HTTP $HTTP_STATUS); falling back to GET"
  fi
  fetch_top_manifest "$id"
}

# resolve_top_digest ID: sets C_REMOTE_TOP[ID]. Cached (including failures).
resolve_top_digest() {
  local id=$1 key=${C_NORM_REF[$1]}

  if [[ -n ${R_ERROR[$key]+x} ]]; then
    LAST_ERROR=${R_ERROR[$key]}
    return 1
  fi
  if [[ -z ${R_TOP_DIGEST[$key]+x} ]]; then
    if ! fetch_top_digest "$id"; then
      R_ERROR[$key]=$LAST_ERROR
      return 1
    fi
  fi
  C_REMOTE_TOP[$id]=${R_TOP_DIGEST[$key]}
}

# select_platform_descriptor ID FILE COUNT -> SELECTED_DIGEST
# Pick the entry of an image index that matches the container's actual image
# platform (Section 6.3). Attestation and "unknown/unknown" entries are not
# runnable images and are ignored. Exactly one distinct image must match.
select_platform_descriptor() {
  local id=$1 file=$2 count=$3 i out want dos darch dvar existing seen
  local -a f=() matches=()

  normalize_platform "${C_OS[$id]}" "${C_ARCH[$id]}" "${C_VARIANT[$id]:-}"
  local wos=$NP_OS warch=$NP_ARCH wvar=$NP_VARIANT
  want=$wos/$warch
  if [[ -n $wvar ]]; then want+=/$wvar; fi

  for (( i = 0; i < count; i++ )); do
    out=$(jq -r ".manifests[$i] | .digest // \"\", .platform.os // \"\", .platform.architecture // \"\", .platform.variant // \"\", .annotations[\"vnd.docker.reference.type\"] // \"\"" "$file") || {
      LAST_ERROR="cannot read entry $i of the image index"
      return 1
    }
    mapfile -t f <<<"$out"

    if [[ ${f[4]:-} == attestation-manifest ]]; then continue; fi
    if [[ ${f[1]:-} == unknown || ${f[2]:-} == unknown ]]; then continue; fi
    if [[ -z ${f[1]:-} || -z ${f[2]:-} ]]; then continue; fi
    if ! [[ ${f[0]:-} =~ ^[a-z0-9]+:[0-9a-f]{32,128}$ ]]; then continue; fi

    normalize_platform "${f[1]}" "${f[2]}" "${f[3]:-}"
    dos=$NP_OS darch=$NP_ARCH dvar=$NP_VARIANT
    if [[ $dos == "$wos" && $darch == "$warch" && $dvar == "$wvar" ]]; then
      seen=false
      for existing in "${matches[@]}"; do
        if [[ $existing == "${f[0]}" ]]; then seen=true; fi
      done
      if [[ $seen == false ]]; then matches+=("${f[0]}"); fi
    fi
  done

  case ${#matches[@]} in
    0) LAST_ERROR="the registry has no image for platform $want"; return 1 ;;
    1) SELECTED_DIGEST=${matches[0]} ;;
    *) LAST_ERROR="ambiguous platform selection: ${#matches[@]} different images match $want"; return 1 ;;
  esac
}

# fetch_platform_config ID PKEY: Step 3. Resolve the platform-specific manifest
# and its config digest; fills P_MANIFEST[PKEY] and P_CONFIG[PKEY].
fetch_platform_config() {
  local id=$1 pkey=$2 key=${C_NORM_REF[$1]}

  fetch_top_manifest "$id" || return 1
  if [[ ${R_KIND[$key]} == manifest ]]; then
    # A single-platform manifest: it is the platform manifest.
    P_MANIFEST[$pkey]=${R_TOP_DIGEST[$key]}
    P_CONFIG[$pkey]=${R_CONFIG[$key]}
    return 0
  fi

  select_platform_descriptor "$id" "${R_MANIFEST_FILE[$key]}" "${R_COUNT[$key]}" || return 1
  get_manifest "$id" "$SELECTED_DIGEST" || return 1
  classify_manifest "$HTTP_BODY_FILE" || return 1
  if [[ $MANIFEST_KIND != manifest ]]; then
    LAST_ERROR="the entry selected from the image index is not an image manifest"
    return 1
  fi
  P_MANIFEST[$pkey]=$SELECTED_DIGEST
  P_CONFIG[$pkey]=$MANIFEST_CONFIG
}

# resolve_platform ID: sets C_REMOTE_PLATFORM[ID] (platform manifest digest) and
# C_REMOTE_CONFIG[ID] (its config digest). Cached per reference and platform.
resolve_platform() {
  local id=$1 pkey

  normalize_platform "${C_OS[$id]}" "${C_ARCH[$id]}" "${C_VARIANT[$id]:-}"
  pkey="${C_NORM_REF[$id]}|$NP_OS/$NP_ARCH/$NP_VARIANT"

  if [[ -n ${P_ERROR[$pkey]+x} ]]; then
    LAST_ERROR=${P_ERROR[$pkey]}
    return 1
  fi
  if [[ -z ${P_CONFIG[$pkey]+x} ]]; then
    if ! fetch_platform_config "$id" "$pkey"; then
      P_ERROR[$pkey]=$LAST_ERROR
      return 1
    fi
  fi
  C_REMOTE_PLATFORM[$id]=${P_MANIFEST[$pkey]}
  C_REMOTE_CONFIG[$id]=${P_CONFIG[$pkey]}
}

# Step 1 for every container that is still PENDING.
resolve_remote_tops() {
  local id

  for id in "${CONTAINER_IDS[@]}"; do
    [[ ${RES_STATUS[$id]} == PENDING ]] || continue
    if ! resolve_top_digest "$id"; then
      RES_STATUS[$id]=CHECK_FAILED
      RES_REASON[$id]=$LAST_ERROR
      log_error "Container ${C_NAME[$id]}: $LAST_ERROR"
      continue
    fi
    log_debug "Container ${C_NAME[$id]}: remote digest ${C_REMOTE_TOP[$id]}"
  done
}

# =============================================================================
# Image comparison (Section 6.2 and 6.4)
# =============================================================================
# Layered, so that the common case costs one HEAD request per image:
#   Layer 1  The registry's top-level digest equals a local RepoDigest of the
#            same repository: UP_TO_DATE. Valid on every image store.
#   Layer 2  Otherwise the platform image is resolved from the registry
#            (resolve_platform) and compared as precisely as the Docker image
#            store allows:
#     classic store      local image ID (a config digest) against the remote
#                        platform config digest.
#     containerd store   the local ID is the top-level digest and says nothing
#                        about the platform image. For containers created by
#                        Docker Compose the label com.docker.compose.image
#                        holds the digest of the platform manifest (verified
#                        on the target: it equals the arm64 entry of the
#                        registry's index). It is compared with the remote
#                        platform manifest digest (and, for robustness, the
#                        remote config digest). Equality proves that the
#                        container runs exactly the published image, so this
#                        can only ever confirm UP_TO_DATE; if the label is
#                        absent or different, the result is UPDATE_AVAILABLE,
#                        and is described as precise only if a label existed.
#     unknown store      only a matching label can prove UP_TO_DATE; otherwise
#                        the result is CHECK_FAILED (nothing is guessed).
# A failure to resolve the registry's image is CHECK_FAILED, never a guess.

declare -A RES_BASIS=() RES_LOCAL=() RES_REMOTE=()

# set_result ID STATUS BASIS LOCAL_DIGEST REMOTE_DIGEST REASON
set_result() {
  RES_STATUS[$1]=$2
  RES_BASIS[$1]=$3
  RES_LOCAL[$1]=$4
  RES_REMOTE[$1]=$5
  RES_REASON[$1]=$6
}

# local_repo_digests ID: print the digests recorded in RepoDigests for the
# container's own repository (an entry for another repository is ignored).
local_repo_digests() {
  local id=$1 entry name digest

  for entry in ${C_REPO_DIGESTS[$id]:-}; do
    [[ $entry == *@* ]] || continue
    name=${entry%%@*}
    digest=${entry#*@}
    parse_image_reference "$name" || continue
    if [[ $REF_REGISTRY == "${C_REGISTRY[$id]}" && $REF_REPOSITORY == "${C_REPOSITORY[$id]}" ]]; then
      printf '%s\n' "$digest"
    fi
  done
}

# compare_container ID: decide UP_TO_DATE, UPDATE_AVAILABLE or CHECK_FAILED.
compare_container() {
  local id=$1
  local top=${C_REMOTE_TOP[$id]:-} label=${C_COMPOSE_IMAGE[$id]:-}
  local d platform config local_first="" label_ok=false
  local -a locals=()

  mapfile -t locals < <(local_repo_digests "$id")
  for d in "${locals[@]}"; do
    [[ -n $d ]] || continue
    [[ -n $local_first ]] || local_first=$d
    if [[ $d == "$top" ]]; then
      set_result "$id" UP_TO_DATE digest "$d" "$top" "the registry's digest equals the local image digest"
      return 0
    fi
  done

  if ! resolve_platform "$id"; then
    set_result "$id" CHECK_FAILED none "$local_first" "$top" "$LAST_ERROR"
    return 0
  fi
  platform=${C_REMOTE_PLATFORM[$id]}
  config=${C_REMOTE_CONFIG[$id]}

  if [[ $label =~ ^[a-z0-9]+:[0-9a-f]{32,128}$ ]]; then
    label_ok=true
  fi

  if [[ $IMAGE_STORE == classic ]]; then
    if [[ ${C_IMAGE_ID[$id]} == "$config" ]]; then
      set_result "$id" UP_TO_DATE config "${C_IMAGE_ID[$id]}" "$config" \
        "the image configuration is unchanged (only the tag's manifest or index changed)"
    else
      set_result "$id" UPDATE_AVAILABLE config "${C_IMAGE_ID[$id]}" "$config" \
        "the image configuration published for this tag and platform differs"
    fi
    return 0
  fi

  # containerd store, or store unknown.
  if [[ $label_ok == true && ( $label == "$platform" || $label == "$config" ) ]]; then
    set_result "$id" UP_TO_DATE platform "$label" "$platform" \
      "the platform image is unchanged (only the tag's index changed)"
  elif [[ $IMAGE_STORE != containerd ]]; then
    set_result "$id" CHECK_FAILED none "$local_first" "$top" \
      "the Docker image store could not be determined, so the local image cannot be compared"
  elif [[ $label_ok == true ]]; then
    set_result "$id" UPDATE_AVAILABLE platform "$label" "$platform" \
      "a different image is published for this platform"
  else
    set_result "$id" UPDATE_AVAILABLE index "$local_first" "$top" \
      "the tag points to a different image index; the image for this platform may be unchanged (no Compose image metadata to confirm)"
  fi
}

# Compare every container that is still PENDING (Step 1 succeeded).
compare_containers() {
  local id

  for id in "${CONTAINER_IDS[@]}"; do
    [[ ${RES_STATUS[$id]} == PENDING ]] || continue
    compare_container "$id"
    case ${RES_STATUS[$id]} in
      UP_TO_DATE)
        log_debug "Container ${C_NAME[$id]}: up to date (${RES_REASON[$id]})"
        ;;
      UPDATE_AVAILABLE)
        log_info "Container ${C_NAME[$id]}: update available for ${C_IMAGE_REF[$id]}:" \
                 "${RES_REASON[$id]} (local ${RES_LOCAL[$id]:0:19}, registry ${RES_REMOTE[$id]:0:19})"
        ;;
      CHECK_FAILED)
        log_error "Container ${C_NAME[$id]}: ${RES_REASON[$id]}"
        ;;
    esac
  done
}

# =============================================================================
# Report generation and notification policy (Sections 8.6 and 8.7)
# =============================================================================
# The report is plain text, built entirely with shell builtins into a file in
# the private work directory; the notification stages (8 and 9) send that file.
# It contains facts only: it never suggests commands, because the checker must
# stay independent of the administrator's update workflow (Section 9).
#
# Containers that need attention come first (UPDATE_AVAILABLE, then
# CHECK_FAILED), then UP_TO_DATE and SKIPPED; within a group they are sorted by
# name. Every value that comes from Docker or a registry is reduced to a single
# line of printable text before it is written.

REPORT_FILE=""
REPORT_SUBJECT=""
NOTIFY_DUE=false
declare -a SORTED_IDS=()

# clean_field VALUE: print VALUE with control characters replaced by spaces.
clean_field() {
  local v=$1
  v=${v//[[:cntrl:]]/ }
  printf '%s' "$v"
}

# platform_text ID: os/arch[/variant] of the container's local image.
platform_text() {
  local id=$1 s
  s=${C_OS[$id]:-}/${C_ARCH[$id]:-}
  if [[ -n ${C_VARIANT[$id]:-} ]]; then
    s+=/${C_VARIANT[$id]}
  fi
  printf '%s' "$s"
}

# basis_text BASIS ID: what the two digests in a result refer to.
basis_text() {
  case $1 in
    digest)   printf 'image digest' ;;
    platform) printf 'platform image manifest (%s)' "$(platform_text "$2")" ;;
    config)   printf 'image configuration (%s)' "$(platform_text "$2")" ;;
    index)    printf 'image index digest (the image for this platform may be unchanged)' ;;
    *)        printf '%s' "$1" ;;
  esac
}

# sort_container_ids: SORTED_IDS = CONTAINER_IDS ordered by container name
# (insertion sort: no external sort needed, and there are few containers).
sort_container_ids() {
  local -a ids=("${CONTAINER_IDS[@]}")
  local i j key n=${#ids[@]}

  for (( i = 1; i < n; i++ )); do
    key=${ids[i]}
    j=$((i - 1))
    while (( j >= 0 )) && [[ ${C_NAME[${ids[j]}]:-} > ${C_NAME[$key]:-} ]]; do
      ids[j + 1]=${ids[j]}
      j=$((j - 1))
    done
    ids[j + 1]=$key
  done
  SORTED_IDS=("${ids[@]}")
}

# report_entry ID: the report block of one container (written to stdout).
report_entry() {
  local id=$1 status=${RES_STATUS[$1]}

  printf 'Container: %s\n' "$(clean_field "${C_NAME[$id]}")"
  if [[ -n ${C_PROJECT[$id]:-} ]]; then printf 'Project: %s\n' "$(clean_field "${C_PROJECT[$id]}")"; fi
  if [[ -n ${C_SERVICE[$id]:-} ]]; then printf 'Service: %s\n' "$(clean_field "${C_SERVICE[$id]}")"; fi
  printf 'Image: %s\n' "$(clean_field "${C_IMAGE_REF[$id]:-(unknown)}")"

  case $status in
    UPDATE_AVAILABLE)
      printf 'Reason: %s\n' "$(clean_field "${RES_REASON[$id]}")"
      printf 'Compared: %s\n\n' "$(basis_text "${RES_BASIS[$id]}" "$id")"
      printf 'Local digest:\n%s\n\n' "$(clean_field "${RES_LOCAL[$id]:-(not available)}")"
      printf 'Remote digest:\n%s\n' "$(clean_field "${RES_REMOTE[$id]:-(not available)}")"
      ;;
    CHECK_FAILED)
      printf '\nError:\n%s\n' "$(clean_field "${RES_REASON[$id]}")"
      ;;
    SKIPPED)
      printf 'Reason: %s\n' "$(clean_field "${RES_REASON[$id]}")"
      ;;
  esac

  if [[ $status == UPDATE_AVAILABLE || $status == CHECK_FAILED ]]; then
    if [[ -n ${C_WORKDIR[$id]:-} ]]; then
      printf '\nProject directory:\n%s\n' "$(clean_field "${C_WORKDIR[$id]}")"
    fi
    if [[ -n ${C_CONFIGFILES[$id]:-} ]]; then
      printf '\nCompose file(s):\n%s\n' "$(clean_field "${C_CONFIGFILES[$id]}")"
    fi
  fi
}

# generate_report FILE
generate_report() {
  local file=$1 now id status group any msg underline

  printf -v now '%(%Y-%m-%d %H:%M:%S)T' -1
  sort_container_ids

  {
    printf 'Docker Image Update Report\n==========================\n\n'
    printf 'Date: %s\nHost: %s\n\n' "$now" "$(clean_field "${HOSTNAME:-unknown}")"

    if (( ${#RUN_ERRORS[@]} > 0 )); then
      printf 'RUN ERROR\n---------\n\n'
      for msg in "${RUN_ERRORS[@]}"; do
        printf '%s\n' "$(clean_field "$msg")"
      done
      printf '\n'
    fi

    for group in UPDATE_AVAILABLE CHECK_FAILED UP_TO_DATE SKIPPED; do
      any=false
      for id in "${SORTED_IDS[@]}"; do
        [[ ${RES_STATUS[$id]} == "$group" ]] || continue
        if [[ $any == false ]]; then
          underline=${group//?/-}
          printf '%s\n%s\n\n' "$group" "$underline"
          any=true
        fi
        report_entry "$id"
        printf '\n'
      done
    done

    printf 'Summary\n=======\n\n'
    printf 'Updates available: %s\nUp to date: %s\nFailed checks: %s\nSkipped: %s\n' \
      "$N_UPDATES" "$N_UPTODATE" "$N_FAILED" "$N_SKIPPED"
    if (( ${#RUN_ERRORS[@]} > 0 )); then
      printf 'Run errors: %s\n' "${#RUN_ERRORS[@]}"
    fi
  } >"$file"
}

# plural COUNT SINGULAR PLURAL
plural() {
  if [[ $1 == 1 ]]; then printf '%s %s' "$1" "$2"; else printf '%s %s' "$1" "$3"; fi
}

# build_report_subject -> REPORT_SUBJECT (one line, no untrusted text)
build_report_subject() {
  local host failures=$((N_FAILED + ${#RUN_ERRORS[@]}))
  local -a parts=()

  host=$(clean_field "${HOSTNAME:-host}")
  if (( N_UPDATES > 0 )); then
    parts+=("$(plural "$N_UPDATES" 'update available' 'updates available')")
  fi
  if (( failures > 0 )); then
    parts+=("$(plural "$failures" 'check failed' 'checks failed')")
  fi
  if (( ${#parts[@]} == 0 )); then
    parts+=("all images up to date")
  fi
  REPORT_SUBJECT="[$SCRIPT_NAME] $host: ${parts[0]}"
  if (( ${#parts[@]} > 1 )); then
    REPORT_SUBJECT+=", ${parts[1]}"
  fi
}

# should_notify: the notification policy (Section 8.6). Returns 0 if a
# notification is due. Run errors and failed checks both count as errors.
should_notify() {
  case $NOTIFICATION_POLICY in
    always)            return 0 ;;
    updates)           (( N_UPDATES > 0 )) ;;
    updates-or-errors) (( N_UPDATES > 0 || N_FAILED > 0 || ${#RUN_ERRORS[@]} > 0 )) ;;
    *)                 return 1 ;;
  esac
}

# print_file FILE: write a file to stdout using builtins only.
print_file() {
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    printf '%s\n' "$line"
  done <"$1"
}

# emit_report: build the report and apply the policy. The report goes to
# stdout (the logs go to stderr) when it is due or in --dry-run mode, so it is
# also recorded in the journal (systemd) or the cron log file. A due notification is then delivered.
emit_report() {
  REPORT_FILE=$WORKDIR/report.txt
  generate_report "$REPORT_FILE"
  build_report_subject

  NOTIFY_DUE=false
  if should_notify; then
    NOTIFY_DUE=true
  fi

  if [[ $DRY_RUN == true ]]; then
    print_file "$REPORT_FILE"
    if [[ $NOTIFY_DUE == true ]]; then
      log_info "Dry run: no notification is sent (policy '$NOTIFICATION_POLICY' would send: $REPORT_SUBJECT)"
    else
      log_info "Dry run: no notification is sent (policy '$NOTIFICATION_POLICY' would send nothing)"
    fi
  elif [[ $NOTIFY_DUE == true ]]; then
    print_file "$REPORT_FILE"
    log_info "Policy '$NOTIFICATION_POLICY': a notification is due: $REPORT_SUBJECT"
    deliver_notifications
  else
    log_info "Policy '$NOTIFICATION_POLICY': nothing to report"
  fi
}

# =============================================================================
# Email delivery (Sections 8.2 and 8.3)
# =============================================================================
# The message is built as RFC 5322 text with CRLF line endings (strict servers
# reject bare LF) and sent with one `curl -q -K <file>` call, so that the SMTP
# credentials never appear in the process list. TLS verification is never
# disabled. Delivery is only attempted for real runs when the policy says a
# notification is due; --dry-run never sends anything.

NOTIFY_FAILED=false
declare -a MAIL_RCPTS=()

# valid_mail_address ADDRESS: a deliberately conservative syntax (no quoted
# local parts, no display names, no internationalized domains).
valid_mail_address() {
  [[ $1 =~ ^[A-Za-z0-9._%+=\&-]+@[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]
}

# parse_recipients: EMAIL_TO (comma or whitespace separated) -> MAIL_RCPTS
parse_recipients() {
  local list=${EMAIL_TO//,/ }
  MAIL_RCPTS=()
  read -ra MAIL_RCPTS <<<"$list"
}

# mime_header_value TEXT: ASCII text is used as is; anything else becomes an
# RFC 2047 encoded word, so a header can never carry raw 8-bit data.
mime_header_value() {
  local v=$1
  if [[ $v =~ [^[:print:]] ]]; then
    printf '=?UTF-8?B?%s?=' "$(printf '%s' "$v" | base64 -w0)"
  else
    printf '%s' "$v"
  fi
}

# build_mail_message FILE: write the complete message (headers and body).
# The report body is sent as 7bit text when it is plain ASCII with short
# lines, and as base64 otherwise.
build_mail_message() {
  local file=$1 line encoding=7bit host to_header

  if [[ $(<"$REPORT_FILE") =~ [^[:print:][:space:]] ]]; then
    encoding=base64
  fi
  while IFS= read -r line || [[ -n $line ]]; do
    if (( ${#line} > 900 )); then encoding=base64; fi
  done <"$REPORT_FILE"

  host=${HOSTNAME:-localhost}
  host=${host//[^A-Za-z0-9.-]/-}
  to_header=${MAIL_RCPTS[*]}
  to_header=${to_header// /, }

  {
    printf 'From: %s\r\n' "$EMAIL_FROM"
    printf 'To: %s\r\n' "$to_header"
    printf 'Subject: %s\r\n' "$(mime_header_value "$REPORT_SUBJECT")"
    printf 'Date: %(%a, %d %b %Y %H:%M:%S %z)T\r\n' -1
    printf 'Message-ID: <%s.%s.%s@%s>\r\n' "$EPOCHSECONDS" "$$" "$RANDOM" "$host"
    printf 'MIME-Version: 1.0\r\n'
    printf 'Content-Type: text/plain; charset=UTF-8\r\n'
    printf 'Content-Transfer-Encoding: %s\r\n' "$encoding"
    printf 'Auto-Submitted: auto-generated\r\n'
    printf 'X-Mailer: %s/%s\r\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
    printf '\r\n'
    if [[ $encoding == base64 ]]; then
      base64 -w76 <"$REPORT_FILE" | while IFS= read -r line || [[ -n $line ]]; do
        printf '%s\r\n' "$line"
      done
    else
      while IFS= read -r line || [[ -n $line ]]; do
        printf '%s\r\n' "$line"
      done <"$REPORT_FILE"
    fi
  } >"$file"
}

# smtp_send_once MESSAGE_FILE
# One delivery attempt. Everything, including the credentials, is in a
# mktemp-created (mode 0600) curl configuration file that is removed right
# after the call. Returns 0 on success; otherwise 1 with LAST_ERROR and
# SMTP_CURL_RC set.
smtp_send_once() {
  local msg=$1 cfg scheme=smtp rc=0 rcpt timeout=$((10#$SMTP_TIMEOUT))

  SMTP_CURL_RC=0
  cfg=$(mktemp "$WORKDIR/smtp.cfg.XXXXXX") || {
    LAST_ERROR="cannot create a temporary file for the SMTP request"
    SMTP_CURL_RC=1
    return 1
  }
  {
    printf '%s\n' "silent" "show-error"
    printf 'connect-timeout = %s\nmax-time = %s\n' "$timeout" "$timeout"
    case $SMTP_SECURITY in
      tls)
        scheme=smtps
        printf '%s\n' 'proto = "=smtps"' "tlsv1.2"
        ;;
      starttls)
        printf '%s\n' 'proto = "=smtp"' "ssl-reqd" "tlsv1.2"
        ;;
      *)
        printf '%s\n' 'proto = "=smtp"'
        ;;
    esac
    printf 'url = %s\n' "$(curl_cfg_quote "$scheme://$SMTP_HOST:$SMTP_PORT")"
    printf 'mail-from = %s\n' "$(curl_cfg_quote "<$EMAIL_FROM>")"
    for rcpt in "${MAIL_RCPTS[@]}"; do
      printf 'mail-rcpt = %s\n' "$(curl_cfg_quote "<$rcpt>")"
    done
    printf 'upload-file = %s\n' "$(curl_cfg_quote "$msg")"
    if [[ -n $SMTP_USERNAME ]]; then
      printf 'user = %s\n' "$(curl_cfg_quote "$SMTP_USERNAME:$SMTP_PASSWORD")"
    fi
  } >"$cfg"

  curl -q -K "$cfg" 2>"$cfg.err" || rc=$?
  rm -f -- "$cfg"
  if (( rc != 0 )); then
    SMTP_CURL_RC=$rc
    LAST_ERROR="SMTP delivery to $SMTP_HOST:$SMTP_PORT failed (curl exit status $rc): $(first_line "$cfg.err")"
    rm -f -- "$cfg.err"
    return 1
  fi
  rm -f -- "$cfg.err"
  return 0
}

# send_email_report: build and deliver the report. Transient network failures
# (resolve, connect, timeout, empty or broken connection) are retried, at most
# twice; authentication, certificate and protocol errors are not. Returns 1
# with LAST_ERROR if the email could not be delivered.
send_email_report() {
  local msg attempt=0 max_attempts=3 delay
  local base=${DOCKER_IMAGE_CHECK_RETRY_BASE:-1}

  parse_recipients
  msg=$(mktemp "$WORKDIR/mail.XXXXXX") || {
    LAST_ERROR="cannot create a temporary file for the email"
    return 1
  }
  build_mail_message "$msg"

  while true; do
    attempt=$((attempt + 1))
    if smtp_send_once "$msg"; then
      rm -f -- "$msg"
      return 0
    fi
    case $SMTP_CURL_RC in
      6|7|28|52|55|56) ;;
      *) break ;;
    esac
    if (( attempt >= max_attempts )); then
      LAST_ERROR="$LAST_ERROR; gave up after $attempt attempt(s)"
      break
    fi
    delay=$(compute_retry_delay "$((attempt - 1))" "" "$base")
    log_debug "SMTP delivery attempt $attempt failed; retrying in ${delay}s"
    if (( delay > 0 )); then
      sleep "$delay"
    fi
  done
  rm -f -- "$msg"
  return 1
}

# deliver_notifications: send the report through every enabled channel. The
# channels are independent (Section 8.5): each one is attempted whatever the
# other one did. An email failure sets NOTIFY_FAILED, which turns into exit
# code 4 unless a check failed too. A Telegram failure is only a warning and
# never changes the exit code.
deliver_notifications() {
  if send_email_report; then
    log_info "Email sent to ${#MAIL_RCPTS[@]} recipient(s): $REPORT_SUBJECT"
  else
    NOTIFY_FAILED=true
    log_error "Email delivery failed: $LAST_ERROR"
  fi

  if [[ $TELEGRAM_ENABLED == true ]]; then
    if send_telegram_report; then
      log_info "Telegram message sent ($TG_PARTS part(s))"
    else
      TELEGRAM_FAILED=true
      log_warning "Telegram delivery failed: $LAST_ERROR"
    fi
  fi
}

# =============================================================================
# Telegram delivery (Sections 8.4 and 8.5)
# =============================================================================
# The report is sent with the Bot API method sendMessage over HTTPS, as plain
# text. The bot token is part of the request URL, so the request goes to curl
# only through a protected configuration file (curl -K): the token never
# appears in the process list or in any log line. The message text is passed
# with `data-urlencode text@FILE`, which keeps newlines and UTF-8 intact.
# Telegram messages are limited to 4096 characters; longer reports are split
# at entry (blank line) boundaries. Telegram is independent of email, and a
# Telegram failure never changes the exit code.

readonly TELEGRAM_LIMIT=4096
TELEGRAM_FAILED=false
TG_PARTS=0
TG_BASE=""
TG_STATUS=""
TG_RETRY_AFTER=""
TG_CURL_RC=0
declare -a TG_CHUNK_FILES=()
declare -a TG_PIECES=()

# utf8_prefix_len STRING MAX: print the longest length <= MAX (in bytes) that
# does not cut a multi-byte UTF-8 character in the middle.
utf8_prefix_len() {
  local LC_ALL=C s=$1 cut=$2 c n

  if (( ${#s} <= cut )); then
    printf '%s' "${#s}"
    return 0
  fi
  while (( cut > 0 )); do
    c=${s:cut:1}
    printf -v n '%d' "'$c"
    if (( n < 0 )); then n=$((n + 256)); fi
    if (( n >= 128 && n <= 191 )); then   # a continuation byte: still inside a character
      cut=$((cut - 1))
    else
      break
    fi
  done
  printf '%s' "$cut"
}

# split_oversized UNIT LIMIT -> TG_PIECES: split a block that is longer than
# LIMIT bytes, at line boundaries; a single line that is too long is cut at a
# character boundary.
split_oversized() {
  local LC_ALL=C unit=$1 limit=$2 line cur="" n
  local -a lines=()

  TG_PIECES=()
  mapfile -t lines <<<"$unit"
  for line in "${lines[@]}"; do
    while (( ${#line} > limit )); do
      n=$(utf8_prefix_len "$line" "$limit")
      if [[ -n $cur ]]; then TG_PIECES+=("$cur"); cur=""; fi
      TG_PIECES+=("${line:0:n}")
      line=${line:n}
    done
    if [[ -z $cur ]]; then
      cur=$line
    elif (( ${#cur} + 1 + ${#line} <= limit )); then
      cur+=$'\n'$line
    else
      TG_PIECES+=("$cur")
      cur=$line
    fi
  done
  if [[ -n $cur ]]; then TG_PIECES+=("$cur"); fi
}

# telegram_chunks FILE -> TG_CHUNK_FILES
# Split the text into messages of at most TELEGRAM_LIMIT bytes (so certainly at
# most that many characters). Blocks are separated by blank lines; a group
# heading (a line plus an underline) stays with the block that follows it.
# With several messages, each starts with a marker such as "[2/3]".
telegram_chunks() {
  local LC_ALL=C file=$1 limit=$((TELEGRAM_LIMIT - 16))
  local IFS=$'\n'
  local line blk heading="" unit piece cur="" i total
  local -a blines=() units=() chunks=()

  TG_CHUNK_FILES=()
  flush_block() {
    (( ${#blines[@]} > 0 )) || return 0
    blk="${blines[*]}"
    blines=()
    if [[ -n $heading ]]; then
      unit=$heading$'\n\n'$blk
      heading=""
      units+=("$unit")
    elif (( ${#blines[@]} == 0 )) && [[ $blk =~ ^[^$'\n']+$'\n'[-=]+$ ]]; then
      heading=$blk
    else
      units+=("$blk")
    fi
  }

  while IFS= read -r line || [[ -n $line ]]; do
    if [[ -z $line ]]; then
      flush_block
    else
      blines+=("$line")
    fi
  done <"$file"
  flush_block
  if [[ -n $heading ]]; then units+=("$heading"); fi

  for unit in "${units[@]}"; do
    if (( ${#unit} > limit )); then
      split_oversized "$unit" "$limit"
      for piece in "${TG_PIECES[@]}"; do
        if [[ -n $cur ]]; then chunks+=("$cur"); cur=""; fi
        chunks+=("$piece")
      done
    elif [[ -z $cur ]]; then
      cur=$unit
    elif (( ${#cur} + 2 + ${#unit} <= limit )); then
      cur+=$'\n\n'$unit
    else
      chunks+=("$cur")
      cur=$unit
    fi
  done
  if [[ -n $cur ]]; then chunks+=("$cur"); fi
  unset -f flush_block

  total=${#chunks[@]}
  for (( i = 0; i < total; i++ )); do
    TG_CHUNK_FILES[i]=$WORKDIR/telegram.$((i + 1)).txt
    if (( total > 1 )); then
      printf '[%d/%d]\n%s\n' "$((i + 1))" "$total" "${chunks[i]}" >"${TG_CHUNK_FILES[i]}"
    else
      printf '%s\n' "${chunks[i]}" >"${TG_CHUNK_FILES[i]}"
    fi
  done
}

# telegram_api_base -> TG_BASE. The token is only ever sent to Telegram. The
# DOCKER_IMAGE_CHECK_TELEGRAM_API override exists for tests and accepts a
# loopback address only.
telegram_api_base() {
  local base=${DOCKER_IMAGE_CHECK_TELEGRAM_API:-https://api.telegram.org}

  if [[ $base == https://api.telegram.org ]] ||
     [[ $base =~ ^https://(localhost|127\.[0-9]+\.[0-9]+\.[0-9]+|\[::1\])(:[0-9]+)?$ ]]; then
    TG_BASE=$base
    return 0
  fi
  LAST_ERROR="refusing to send the Telegram token to $base (only api.telegram.org is allowed)"
  return 1
}

# redact_telegram TEXT: remove the bot token from a text before it is logged.
# Both the whole token and its secret half (the part after the colon) are
# removed, in case a tool prints the URL in a slightly different form.
redact_telegram() {
  local v=$1 secret
  if [[ -n $TELEGRAM_BOT_TOKEN ]]; then
    secret=${TELEGRAM_BOT_TOKEN#*:}
    v=${v//"$TELEGRAM_BOT_TOKEN"/<token>}
    if (( ${#secret} >= 6 )); then
      v=${v//"$secret"/<token>}
    fi
  fi
  printf '%s' "$v"
}

# telegram_send_once TEXT_FILE
# One sendMessage request. Returns 0 on success. Otherwise returns 1 with
# LAST_ERROR set, TG_TRANSIENT=true when a retry makes sense.
telegram_send_once() {
  local textfile=$1 cfg body rc=0 status ok desc timeout=$((10#$TELEGRAM_TIMEOUT))

  TG_TRANSIENT=false
  TG_STATUS=""
  TG_RETRY_AFTER=""
  TG_CURL_RC=0
  telegram_api_base || return 1

  cfg=$(mktemp "$WORKDIR/telegram.cfg.XXXXXX") &&
  body=$(mktemp "$WORKDIR/telegram.body.XXXXXX") || {
    LAST_ERROR="cannot create temporary files for the Telegram request"
    return 1
  }
  {
    printf '%s\n' "silent" "show-error" 'proto = "=https"' "tlsv1.2"
    printf 'connect-timeout = %s\nmax-time = %s\n' "$timeout" "$timeout"
    printf 'write-out = "%%{http_code}"\n'
    printf 'output = %s\n' "$(curl_cfg_quote "$body")"
    printf 'url = %s\n' "$(curl_cfg_quote "$TG_BASE/bot$TELEGRAM_BOT_TOKEN/sendMessage")"
    printf 'data-urlencode = %s\n' "$(curl_cfg_quote "chat_id=$TELEGRAM_CHAT_ID")"
    printf 'data-urlencode = %s\n' '"disable_web_page_preview=true"'
    printf 'data-urlencode = %s\n' "$(curl_cfg_quote "text@$textfile")"
  } >"$cfg"

  status=$(curl -q -K "$cfg" 2>"$cfg.err") || rc=$?
  rm -f -- "$cfg"

  if (( rc != 0 )); then
    TG_CURL_RC=$rc
    LAST_ERROR="the Telegram request failed (curl exit status $rc): $(first_line "$cfg.err")"
    case $rc in 6|7|28|52|55|56) TG_TRANSIENT=true ;; esac
    rm -f -- "$cfg.err" "$body"
    return 1
  fi
  rm -f -- "$cfg.err"

  TG_STATUS=$status
  if ! [[ $status =~ ^[0-9]{3}$ ]]; then
    LAST_ERROR="the Telegram request returned no valid HTTP status"
    rm -f -- "$body"
    return 1
  fi

  ok=""
  desc=""
  if jq -e . "$body" >/dev/null 2>&1; then
    ok=$(jq -r '.ok // false' "$body") || ok=""
    desc=$(jq -r '.description // ""' "$body") || desc=""
    TG_RETRY_AFTER=$(jq -r '.parameters.retry_after // ""' "$body") || TG_RETRY_AFTER=""
  fi
  rm -f -- "$body"
  desc=$(clean_field "${desc:0:200}")

  if [[ $status == 200 && $ok == true ]]; then
    return 0
  fi
  case $status in
    429|500|502|503|504) TG_TRANSIENT=true ;;
  esac
  if [[ $status == 200 ]]; then
    LAST_ERROR="Telegram answered HTTP 200 but did not confirm the message"
  else
    LAST_ERROR="Telegram rejected the message (HTTP $status${desc:+: $desc})"
  fi
  return 1
}

# send_telegram_report: send the report (preceded by the subject line) in as
# many messages as needed. Transient failures are retried (three attempts per
# message, bounded backoff, Retry-After honored). Returns 1 with LAST_ERROR if
# a message could not be delivered; the token is removed from LAST_ERROR.
send_telegram_report() {
  local full i total attempt delay base=${DOCKER_IMAGE_CHECK_RETRY_BASE:-1}

  TG_PARTS=0
  full=$(mktemp "$WORKDIR/telegram.full.XXXXXX") || {
    LAST_ERROR="cannot create a temporary file for the Telegram message"
    return 1
  }
  {
    printf '%s\n\n' "$REPORT_SUBJECT"
    print_file "$REPORT_FILE"
  } >"$full"
  telegram_chunks "$full"
  rm -f -- "$full"
  total=${#TG_CHUNK_FILES[@]}

  for (( i = 0; i < total; i++ )); do
    attempt=0
    while true; do
      attempt=$((attempt + 1))
      if telegram_send_once "${TG_CHUNK_FILES[i]}"; then
        TG_PARTS=$((TG_PARTS + 1))
        break
      fi
      if [[ $TG_TRANSIENT != true ]] || (( attempt >= 3 )); then
        if [[ $TG_TRANSIENT == true ]]; then
          LAST_ERROR="$LAST_ERROR; gave up after $attempt attempt(s)"
        fi
        if (( total > 1 )); then
          LAST_ERROR="$LAST_ERROR (sent $TG_PARTS of $total parts)"
        fi
        LAST_ERROR=$(redact_telegram "$LAST_ERROR")
        return 1
      fi
      delay=$(compute_retry_delay "$((attempt - 1))" "$TG_RETRY_AFTER" "$base")
      log_debug "Telegram attempt $attempt failed; retrying in ${delay}s"
      if (( delay > 0 )); then sleep "$delay"; fi
    done
    # Telegram allows about one message per second to the same chat.
    if (( i + 1 < total )) && [[ $base != 0 ]]; then sleep 1; fi
  done
  return 0
}

# =============================================================================
# Traps and exit handling
# =============================================================================

on_exit() {
  local rc=$?
  cleanup_workdir
  exit "$rc"
}

# Any unexpected failure ends the run with exit code 1. The command text shown
# is the unexpanded source text, so it cannot contain secret values.
on_err() {
  local rc=$1 line=$2 cmd=$3
  log_error "Unexpected error (status $rc) at line $line: $cmd"
  exit "$EXIT_CHECK_FAILED"
}

on_signal() {
  log_warning "Received signal $1; shutting down"
  exit "$2"
}

# =============================================================================
# Main
# =============================================================================

main() {
  umask 077
  export LC_ALL=C

  trap on_exit EXIT
  trap 'on_err $? $LINENO "$BASH_COMMAND"' ERR
  trap 'on_signal HUP 129' HUP
  trap 'on_signal INT 130' INT
  trap 'on_signal TERM 143' TERM

  parse_args "$@"
  check_dependencies
  load_config
  resolve_runtime_dir
  acquire_lock
  create_workdir
  prepare_registry_auth

  log_info "$SCRIPT_NAME $SCRIPT_VERSION started (dry-run: $DRY_RUN)"

  discover_containers
  if (( ${#RUN_ERRORS[@]} == 0 )); then
    detect_image_store
    resolve_remote_tops
    compare_containers
  fi

  count_results
  log_info "Containers: ${#CONTAINER_IDS[@]} discovered, $N_UPTODATE up to date," \
           "$N_UPDATES updates available, $N_SKIPPED skipped, $N_FAILED failed"
  if (( N_PENDING > 0 )); then
    log_warning "$N_PENDING container(s) were not compared; this is a bug"
  fi

  emit_report

  # Exit code (Section 13). A failed check or run-level error gives 1, and
  # takes precedence over a notification failure (4); both were logged.
  # `exit` is used rather than `return`, so the ERR trap is not triggered.
  if (( N_FAILED > 0 || ${#RUN_ERRORS[@]} > 0 )); then
    if [[ $NOTIFY_FAILED == true ]]; then
      log_error "The notification could not be delivered either (see above); exiting with the check failure status"
    fi
    exit "$EXIT_CHECK_FAILED"
  fi
  if [[ $NOTIFY_FAILED == true ]]; then
    exit "$EXIT_NOTIFY"
  fi
  exit "$EXIT_OK"
}

# Run main only when executed, not when sourced (the test suite sources this
# file to unit-test individual functions).
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi

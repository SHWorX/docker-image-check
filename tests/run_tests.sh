#!/usr/bin/env bash
#
# Self-contained test runner for docker-image-check.sh (no Bats required).
#
# Usage: tests/run_tests.sh [name-filter]
#
# Each test runs in its own sandbox with a restricted PATH that contains only
# the tools the checker is allowed to use, plus the mock docker and curl.
# If the real jq is not installed, a small Python stand-in (tests/mocks/jq) is
# used; it supports only the subset of jq the checker uses. Run the suite on a
# machine with the real jq (for example the Raspberry Pi) to validate the jq
# programs themselves.

set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT=$HERE/../docker-image-check.sh
MOCKS=$HERE/mocks

PASS=0
FAIL=0
FAILED_TESTS=()

SANDBOX=""
CONF=""
RT=""
OUT=""
ERR=""
RC=0
RUN_ENV=()
FX=""
CFX=""
SKIP=0

# --- Sandbox ------------------------------------------------------------------

setup() {
  SANDBOX=$(mktemp -d)
  CONF=$SANDBOX/config.conf
  RT=$SANDBOX/runtime
  OUT=$SANDBOX/stdout
  ERR=$SANDBOX/stderr
  FX=$SANDBOX/fx
  CFX=$SANDBOX/cfx
  mkdir -p "$SANDBOX/bin" "$SANDBOX/tmp" "$RT" "$FX" "$CFX"
  : >"$FX/ps.out"          # default: no running containers
  echo '[["driver-type","io.containerd.snapshotter.v1"]]' >"$FX/info.out"
  RUN_ENV=()
  # comparison-scenario inputs (Stage 6) must never leak from one test into the next
  T_REPO="" T_ID="" T_LABEL="" T_STORE="" T_ARCH="" T_VARIANT=v8
  REG_PRE="" DISC_PRE="" T_TG_API="" T_REPORT=""

  local tool path
  for tool in env bash flock sha256sum mktemp stat rm mkdir sleep base64 timeout; do
    path=$(command -v "$tool") || { echo "test setup: $tool not found" >&2; exit 2; }
    ln -s "$path" "$SANDBOX/bin/$tool"
  done
  if path=$(command -v jq 2>/dev/null); then
    ln -s "$path" "$SANDBOX/bin/jq"
  elif path=$(command -v python3 2>/dev/null); then
    mock_wrapper jq "$path"
  else
    echo "test setup: neither jq nor python3 is available" >&2; exit 2
  fi
  mock_wrapper docker
  mock_wrapper curl
}

# Mocks are run through wrapper scripts created inside the sandbox, so the
# suite does not depend on the execute bit of the files in tests/mocks.
# mock_wrapper NAME [INTERPRETER]   (default interpreter: bash)
mock_wrapper() {
  printf '#!/usr/bin/env bash\nexec "%s" "%s" "$@"\n' "${2:-$BASH}" "$MOCKS/$1" >"$SANDBOX/bin/$1"
  chmod +x "$SANDBOX/bin/$1"
}

teardown() {
  if [[ -n $SANDBOX && -d $SANDBOX ]]; then
    chmod -R u+rwx "$SANDBOX" 2>/dev/null
    rm -rf "$SANDBOX"
  fi
}

# A valid base configuration (all required notification settings present).
base_config() {
  printf '%s\n' \
    'LOG_LEVEL=INFO' \
    'SMTP_HOST=mail.example.com' \
    'EMAIL_FROM=checker@example.com' \
    'EMAIL_TO=admin@example.com'
}

# write_config [mode]: reads the config from stdin.
write_config() {
  local mode=${1:-600}
  # Remove first: a previous write may have left the file read-only (mode 400),
  # which only matters when the tests run as a non-root user.
  rm -f -- "$CONF"
  cat >"$CONF" || return 1
  chmod "$mode" "$CONF"
}

use_base_config() { base_config | write_config; }

run_script() {
  RC=0
  env -i PATH="$SANDBOX/bin" HOME="$SANDBOX" TMPDIR="$SANDBOX/tmp" \
    DOCKER_IMAGE_CHECK_CONFIG="$CONF" \
    DOCKER_IMAGE_CHECK_RUNTIME_DIR="$RT" \
    MOCK_LOG="$SANDBOX/mock.log" MOCK_DOCKER_DIR="$FX" MOCK_CURL_DIR="$CFX" \
    DOCKER_IMAGE_CHECK_RETRY_BASE=0 \
    "${RUN_ENV[@]}" \
    "$BASH" "$SCRIPT" "$@" >"$OUT" 2>"$ERR" || RC=$?
}

# --- Assertions ---------------------------------------------------------------

fail() { printf '    FAIL: %s\n' "$*"; return 1; }

assert_rc() {
  [[ $RC -eq $1 ]] || { fail "expected exit code $1, got $RC; stderr: $(<"$ERR")"; return 1; }
}
assert_err_has() {
  grep -qF -- "$1" "$ERR" || { fail "stderr does not contain '$1'; stderr: $(<"$ERR")"; return 1; }
}
assert_err_lacks() {
  if grep -qF -- "$1" "$ERR"; then fail "stderr unexpectedly contains '$1'"; return 1; fi
}
assert_out_has() {
  grep -qF -- "$1" "$OUT" || { fail "stdout does not contain '$1'"; return 1; }
}
assert_no_secret() {
  local secret=$1
  if grep -qF -- "$secret" "$OUT" "$ERR"; then fail "secret value leaked into output"; return 1; fi
}
assert_eq() {
  [[ $1 == "$2" ]] || { fail "expected '$2', got '$1'"; return 1; }
}

# Run a command in a subshell that has sourced the script (functions only).
in_script() {
  ( export LC_ALL=C; source "$SCRIPT"; "$@" )
}

# =============================================================================
# Tests
# =============================================================================

test_help_exits_zero() {
  run_script --help
  assert_rc 0 && assert_out_has "Usage:"
}

test_unknown_option_exits_2() {
  use_base_config
  run_script --bogus
  assert_rc 2 && assert_err_has "Unknown option"
}

test_missing_config_exits_2() {
  run_script
  assert_rc 2 && assert_err_has "Configuration file not found"
}

test_config_path_must_be_regular_file() {
  mkdir "$SANDBOX/confdir"
  CONF=$SANDBOX/confdir
  run_script
  assert_rc 2 && assert_err_has "not a regular file"
}

test_config_modes_with_group_or_other_access_are_rejected() {
  local mode
  for mode in 640 644 660 602 604 666; do
    base_config | write_config "$mode"
    run_script
    assert_rc 2 || return 1
    assert_err_has "must not be accessible by group or others" || return 1
  done
}

test_config_modes_owner_only_are_accepted() {
  local mode
  for mode in 600 400 700; do
    base_config | write_config "$mode"
    run_script
    assert_rc 0 || return 1
  done
}

test_valid_config_runs_and_creates_lock_file() {
  use_base_config
  run_script
  assert_rc 0 || return 1
  [[ -e $RT/lock ]] || { fail "lock file not created in runtime directory"; return 1; }
}

test_dry_run_tolerates_missing_notification_settings() {
  printf 'LOG_LEVEL=INFO\n' | write_config
  run_script --dry-run
  assert_rc 0 && assert_err_has "ignored in dry-run mode"
}

test_normal_run_requires_email_settings() {
  printf 'LOG_LEVEL=INFO\n' | write_config
  run_script
  assert_rc 2 && assert_err_has "SMTP_HOST is required" && assert_err_has "EMAIL_TO is required"
}

test_unknown_key_is_rejected() {
  { base_config; echo 'SMTP_PASWORD=x'; } | write_config
  run_script
  assert_rc 2 && assert_err_has "unknown configuration key 'SMTP_PASWORD'"
}

test_malformed_line_is_rejected() {
  { base_config; echo 'THIS IS NOT A KEY VALUE LINE'; } | write_config
  run_script
  assert_rc 2 && assert_err_has "malformed line"
}

test_lowercase_key_and_spaces_around_equals_are_rejected() {
  { base_config; echo 'log_level=DEBUG'; } | write_config
  run_script
  assert_rc 2 || return 1
  { base_config; echo 'LOG_LEVEL = DEBUG'; } | write_config
  run_script
  assert_rc 2 && assert_err_has "malformed line"
}

test_duplicate_key_is_rejected() {
  { base_config; echo 'LOG_LEVEL=DEBUG'; } | write_config
  run_script
  assert_rc 2 && assert_err_has "duplicate configuration key 'LOG_LEVEL'"
}

test_carriage_returns_are_rejected() {
  printf 'LOG_LEVEL=INFO\r\nSMTP_HOST=mail.example.com\r\n' | write_config
  run_script
  assert_rc 2 && assert_err_has "carriage return"
}

test_unterminated_quote_is_rejected() {
  { base_config; echo 'EXCLUDED_CONTAINERS="pihole'; } | write_config
  run_script
  assert_rc 2 && assert_err_has "unterminated quoted value"
}

test_quote_inside_quoted_value_is_rejected() {
  { base_config; echo 'EXCLUDED_CONTAINERS="a"b"'; } | write_config
  run_script
  assert_rc 2 && assert_err_has "its own quote character"
}

test_invalid_enumerated_values_are_rejected() {
  local line
  for line in 'LOG_LEVEL=LOUD' 'NOTIFICATION_POLICY=sometimes' \
              'SMTP_SECURITY=ssl' 'TELEGRAM_ENABLED=yes'; do
    { base_config | grep -v '^LOG_LEVEL='; echo "$line"; } | write_config
    run_script
    assert_rc 2 || { fail "value not rejected: $line"; return 1; }
  done
}

test_invalid_numbers_are_rejected() {
  local line
  for line in 'REGISTRY_TIMEOUT=abc' 'REGISTRY_TIMEOUT=0' 'REGISTRY_TIMEOUT=301' \
              'REGISTRY_RETRIES=11' 'REGISTRY_RETRIES=-1' \
              'SMTP_PORT=0' 'SMTP_PORT=70000' 'SMTP_PORT=25x'; do
    { base_config; echo "$line"; } | write_config
    run_script
    assert_rc 2 || { fail "value not rejected: $line"; return 1; }
  done
}

test_quoting_and_no_expansion() {
  # shellcheck disable=SC2016  # the dollar signs and backticks are meant literally
  {
    echo 'EMAIL_TO="admin one@example.com"'
    echo "SMTP_HOST='mail.example.com'"
    echo 'EMAIL_FROM=checker@example.com   '
    echo 'SMTP_PASSWORD='"'"'p#ss $(touch PWNED) `touch PWNED2` $HOME'"'"
    echo '# a comment'
    echo '   LOG_LEVEL=DEBUG'
  } | write_config
  local result
  result=$( cd "$SANDBOX" && ( export LC_ALL=C; source "$SCRIPT"
    parse_config_file "$CONF"
    printf '[%s][%s][%s][%s][%s]' "$EMAIL_TO" "$SMTP_HOST" "$EMAIL_FROM" "$SMTP_PASSWORD" "$LOG_LEVEL" ) )
  # shellcheck disable=SC2016
  assert_eq "$result" '[admin one@example.com][mail.example.com][checker@example.com][p#ss $(touch PWNED) `touch PWNED2` $HOME][DEBUG]' || return 1
  [[ ! -e $SANDBOX/PWNED && ! -e $SANDBOX/PWNED2 ]] || { fail "command substitution was executed"; return 1; }
}

test_empty_value_is_allowed() {
  { base_config; echo 'EXCLUDED_IMAGES='; } | write_config
  run_script
  assert_rc 0
}

test_smtp_port_defaults_follow_security_mode() {
  local mode expected got
  for mode in starttls:587 tls:465 none:25; do
    expected=${mode#*:}
    printf 'SMTP_SECURITY=%s\n' "${mode%%:*}" | write_config
    got=$( ( export LC_ALL=C; source "$SCRIPT"; DRY_RUN=true
             parse_config_file "$CONF"; validate_config 2>/dev/null; printf '%s' "$SMTP_PORT" ) )
    assert_eq "$got" "$expected" || return 1
  done
}

test_smtp_credentials_must_be_set_together() {
  { base_config; echo 'SMTP_USERNAME=user'; } | write_config
  run_script
  assert_rc 2 && assert_err_has "must be set together"
}

test_smtp_credentials_rejected_without_encryption() {
  { base_config; echo 'SMTP_SECURITY=none'; echo 'SMTP_USERNAME=user'; echo 'SMTP_PASSWORD=pw'; } | write_config
  run_script
  assert_rc 2 && assert_err_has "must not be sent unencrypted"
}

test_telegram_settings_are_validated() {
  { base_config; echo 'TELEGRAM_ENABLED=true'; } | write_config
  run_script
  assert_rc 2 && assert_err_has "TELEGRAM_BOT_TOKEN is required" || return 1

  { base_config; echo 'TELEGRAM_ENABLED=true'; echo 'TELEGRAM_BOT_TOKEN=not a token'
    echo 'TELEGRAM_CHAT_ID=12345'; } | write_config
  run_script
  assert_rc 2 && assert_err_has "invalid format" || return 1

  { base_config; echo 'TELEGRAM_ENABLED=true'; echo 'TELEGRAM_BOT_TOKEN=123456:ABC-def_GHI'
    echo 'TELEGRAM_CHAT_ID=-100123456'; } | write_config
  run_script
  assert_rc 0
}

test_secrets_never_appear_in_output() {
  local pw='Sup3rS3cretPassw0rd' tok='123456:SECRETtokenValue'
  { base_config | grep -v '^LOG_LEVEL='; echo 'LOG_LEVEL=DEBUG'; echo 'SMTP_USERNAME=user'; echo "SMTP_PASSWORD=$pw"
    echo 'TELEGRAM_ENABLED=true'; echo "TELEGRAM_BOT_TOKEN=$tok"; echo 'TELEGRAM_CHAT_ID=42'; } | write_config
  run_script
  assert_rc 0 && assert_no_secret "$pw" && assert_no_secret "$tok" && assert_no_secret "SECRETtokenValue" || return 1

  # ...and also on a failing configuration.
  { base_config | grep -v '^LOG_LEVEL='; echo 'LOG_LEVEL=DEBUG'; echo 'SMTP_PORT=99999'
    echo "SMTP_USERNAME=user"; echo "SMTP_PASSWORD=$pw"; echo "TELEGRAM_BOT_TOKEN=$tok"; } | write_config
  run_script
  assert_rc 2 && assert_no_secret "$pw" && assert_no_secret "SECRETtokenValue"
}

test_log_level_filtering() {
  { base_config | grep -v '^LOG_LEVEL='; echo 'LOG_LEVEL=ERROR'; } | write_config
  run_script
  assert_rc 0 && assert_err_lacks "[INFO]" || return 1

  { base_config | grep -v '^LOG_LEVEL='; echo 'LOG_LEVEL=INFO'; } | write_config
  run_script
  assert_rc 0 && assert_err_has "[INFO]" && assert_err_lacks "[DEBUG]" || return 1

  { base_config | grep -v '^LOG_LEVEL='; echo 'LOG_LEVEL=DEBUG'; } | write_config
  run_script
  assert_rc 0 && assert_err_has "[DEBUG]"
}

test_journald_priority_prefixes() {
  RUN_ENV=(JOURNAL_STREAM=8:12345)
  { base_config | grep -v '^LOG_LEVEL='; echo 'LOG_LEVEL=DEBUG'; } | write_config
  run_script
  assert_rc 0 || return 1
  grep -q '^<6>' "$ERR" || { fail "no <6> (info) prefix"; return 1; }
  grep -q '^<7>' "$ERR" || { fail "no <7> (debug) prefix"; return 1; }
  assert_err_lacks "[INFO]"
}

test_log_records_stay_on_one_line() {
  local out
  out=$( ( export LC_ALL=C; source "$SCRIPT"; log_message ERROR $'line one\nline two' ) 2>&1 )
  assert_eq "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" 1 || return 1
}

test_missing_dependencies_are_all_reported() {
  use_base_config
  rm "$SANDBOX/bin/jq" "$SANDBOX/bin/sha256sum"
  run_script
  assert_rc 2 && assert_err_has "Missing required dependencies" &&
    assert_err_has "jq" && assert_err_has "sha256sum"
}

test_lock_contention_exits_3_and_lock_is_released() {
  use_base_config
  # The holder keeps the lock until the marker file is removed. It spawns only
  # short-lived children, so the lock is released as soon as it exits.
  ( exec 8>"$RT/lock"; flock -n 8 && : >"$SANDBOX/held" \
      && while [[ -e $SANDBOX/held ]]; do sleep 0.1; done ) &
  local holder=$! i
  for i in $(seq 1 50); do [[ -e $SANDBOX/held ]] && break; sleep 0.1; done
  [[ -e $SANDBOX/held ]] || { kill "$holder" 2>/dev/null; fail "could not take the lock in the test"; return 1; }

  run_script
  local contended_rc=$RC contended_err; contended_err=$(<"$ERR")
  rm -f "$SANDBOX/held"; wait "$holder" 2>/dev/null

  [[ $contended_rc -eq 3 ]] || { fail "expected exit code 3 while locked, got $contended_rc"; return 1; }
  [[ $contended_err == *"Another execution is already running"* ]] || { fail "missing lock message"; return 1; }

  run_script
  assert_rc 0
}

test_sequential_runs_both_succeed() {
  use_base_config
  run_script; assert_rc 0 || return 1
  run_script; assert_rc 0
}

test_runtime_directory_must_be_writable() {
  use_base_config
  RT=$SANDBOX/does-not-exist
  run_script
  assert_rc 2 && assert_err_has "Runtime directory is missing or not writable"
}

test_temp_directory_is_removed_after_run() {
  use_base_config
  run_script
  assert_rc 0 || return 1
  local leftovers=("$SANDBOX"/tmp/*)
  [[ ! -e ${leftovers[0]} ]] || { fail "temporary files left behind: ${leftovers[*]}"; return 1; }
}

test_cleanup_workdir_removes_only_its_own_directory() {
  local result
  result=$( ( export LC_ALL=C TMPDIR="$SANDBOX/tmp"; source "$SCRIPT"
    create_workdir; w=$WORKDIR; [[ -d $w ]] || { echo "not-created"; exit; }
    mkdir "$SANDBOX/tmp/innocent"; cleanup_workdir
    [[ ! -e $w && -d $SANDBOX/tmp/innocent ]] && echo ok || echo wrong ) )
  assert_eq "$result" ok
}

test_cleanup_refuses_foreign_paths() {
  mkdir "$SANDBOX/tmp/victim"
  ( export LC_ALL=C; source "$SCRIPT"; WORKDIR="$SANDBOX/tmp/victim"; cleanup_workdir )
  [[ -d $SANDBOX/tmp/victim ]] || { fail "cleanup removed a directory it did not create"; return 1; }
}

test_mock_docker_rejects_modifying_commands() {
  local cmd
  for cmd in "rm x" "run -d x" "pull x" "stop x" "restart x" "image rm x" "image pull x" \
             "compose up -d" "container rm x" "system prune -f"; do
    # shellcheck disable=SC2086  # word splitting of $cmd is intended
    MOCK_LOG=$SANDBOX/mock.log "$BASH" "$MOCKS/docker" $cmd >/dev/null 2>&1
    [[ $? -eq 99 ]] || { fail "mock docker accepted: docker $cmd"; return 1; }
  done
  grep -q '^REJECTED docker' "$SANDBOX/mock.log" || { fail "rejections not logged"; return 1; }
}

test_mock_docker_allows_inspection_commands() {
  local sub
  for sub in ps info inspect image_inspect; do echo "out-$sub" >"$SANDBOX/fx/$sub.out"; done
  [[ $(MOCK_DOCKER_DIR=$SANDBOX/fx "$BASH" "$MOCKS/docker" ps) == out-ps ]] || { fail "ps"; return 1; }
  [[ $(MOCK_DOCKER_DIR=$SANDBOX/fx "$BASH" "$MOCKS/docker" info) == out-info ]] || { fail "info"; return 1; }
  [[ $(MOCK_DOCKER_DIR=$SANDBOX/fx "$BASH" "$MOCKS/docker" inspect abc) == out-inspect ]] || { fail "inspect"; return 1; }
  [[ $(MOCK_DOCKER_DIR=$SANDBOX/fx "$BASH" "$MOCKS/docker" image inspect abc) == out-image_inspect ]] || { fail "image inspect"; return 1; }
}

test_mock_curl_records_config_file_separately_from_arguments() {
  printf 'url = "https://api.telegram.org/botSECRET/sendMessage"\n' >"$SANDBOX/cfg"
  MOCK_LOG=$SANDBOX/mock.log "$BASH" "$MOCKS/curl" -sS -K "$SANDBOX/cfg" >/dev/null 2>&1
  grep -q '^curl .*-K' "$SANDBOX/mock.log" || { fail "argv not logged"; return 1; }
  if grep '^curl ' "$SANDBOX/mock.log" | grep -q SECRET; then fail "secret visible in argv record"; return 1; fi
  grep -q 'curl-config\[.*\]: url = .*botSECRET' "$SANDBOX/mock.log" || { fail "config contents not logged"; return 1; }
}

# =============================================================================
# Stage 2: container discovery and inspection
# =============================================================================

# Real values observed on the target Raspberry Pi.
PIHOLE_IMG=sha256:66c798d79a95c2691f280329c3611dba1746117c61c9f331907ca35a06a52778
PIHOLE_CFG=sha256:13089e5c4d33c5cd8eb7b011949a380145f3ff1405dea24c81dd54dcb255b792
F2B_IMG=sha256:81696e19ae06d957e9f3f81468e80986f0636d8c98086372070e2bb3fc8b6efc
F2B_CFG=sha256:8e008489b67c5b4fcb7bdcc6c75eb543d122c0c50a53928f9c785a9ab84d369d

PIHOLE_LABELS='{"com.docker.compose.image":"'$PIHOLE_CFG'","com.docker.compose.project":"pi-hole","com.docker.compose.project.config_files":"/home/coder/Docker/Pi-hole/docker-compose.yml","com.docker.compose.project.working_dir":"/home/coder/Docker/Pi-hole","com.docker.compose.service":"pihole","org.opencontainers.image.version":"2026.11.0"}'
F2B_LABELS='{"com.docker.compose.image":"'$F2B_CFG'","com.docker.compose.project":"fail2ban-ui","com.docker.compose.project.config_files":"/home/coder/Docker/fail2ban-ui/docker-compose.yml","com.docker.compose.project.working_dir":"/home/coder/Docker/fail2ban-ui","com.docker.compose.service":"fail2ban-ui","io.buildah.version":"1.43.1"}'

# Full container ID for a name (deterministic, 64 hex characters).
cid() { local h; h=$(printf '%s' "$1" | sha256sum); printf '%s' "${h%% *}"; }
safe() { printf '%s' "${1//[^A-Za-z0-9_.-]/_}"; }

# fx_add_container NAME IMAGE_REF IMAGE_ID [LABELS_JSON]
fx_add_container() {
  local name=$1 ref=$2 image_id=$3 labels=${4:-null} id
  id=$(cid "$name")
  printf '%s\n' "$id" >>"$FX/ps.out"
  printf '[{"Id":"%s","Name":"/%s","Image":"%s","Config":{"Image":"%s","Labels":%s}}]\n' \
    "$id" "$name" "$image_id" "$ref" "$labels" >"$FX/inspect.$id.out"
}

# fx_add_image IMAGE_ID OS ARCH VARIANT [REPO_DIGESTS_JSON]
fx_add_image() {
  local image_id=$1 os=$2 arch=$3 variant=$4 digests=${5:-null} extra=""
  [[ -z $variant ]] || extra=",\"Variant\":\"$variant\""
  printf '[{"Id":"%s","RepoDigests":%s,"Os":"%s","Architecture":"%s"%s}]\n' \
    "$image_id" "$digests" "$os" "$arch" "$extra" >"$FX/image_inspect.$(safe "$image_id").out"
}

# The two containers running on the target Pi.
fx_pi() {
  fx_add_container pihole pihole/pihole:latest "$PIHOLE_IMG" "$PIHOLE_LABELS"
  fx_add_container fail2ban-ui swissmakers/fail2ban-ui:latest "$F2B_IMG" "$F2B_LABELS"
  fx_add_image "$PIHOLE_IMG" linux arm64 "" "[\"pihole/pihole@$PIHOLE_IMG\"]"
  fx_add_image "$F2B_IMG" linux arm64 v8 "[\"swissmakers/fail2ban-ui@$F2B_IMG\"]"
  # registry: the remote digests equal the local ones (everything up to date)
  cfx_resp "$(ckey https://registry-1.docker.io/v2/pihole/pihole/manifests/latest).HEAD" 200 "Docker-Content-Digest: $PIHOLE_IMG"
  cfx_resp "$(ckey https://registry-1.docker.io/v2/swissmakers/fail2ban-ui/manifests/latest).HEAD" 200 "Docker-Content-Digest: $F2B_IMG"
}

fx_fail() {   # fx_fail KIND TARGET EXIT_STATUS [STDERR_TEXT]
  local prefix=$FX/$1.$2
  [[ -f $prefix.out ]] || : >"$prefix.out"
  echo "$3" >"$prefix.rc"
  [[ -z ${4:-} ]] || echo "$4" >"$prefix.err"
}

# DISC_PRE is evaluated after the script is sourced (to set configuration
# variables such as EXCLUDED_CONTAINERS for a single test).
DISC_PRE=""

# in_discovery CMD...: source the script, run discover_containers, then run CMD.
in_discovery() {
  (
    export PATH="$SANDBOX/bin" LC_ALL=C TMPDIR="$SANDBOX/tmp" \
           MOCK_LOG="$SANDBOX/mock.log" MOCK_DOCKER_DIR="$FX"
    source "$SCRIPT"
    eval "$DISC_PRE"
    create_workdir
    discover_containers
    "$@"
  ) 2>/dev/null
}

# One line per container:
# name|status|ref|imageID|os/arch/variant|repoDigests|project|service|workdir|configfiles|composeImage|reason
dump_records() {
  local id
  for id in "${CONTAINER_IDS[@]}"; do
    printf '%s|%s|%s|%s|%s/%s/%s|%s|%s|%s|%s|%s|%s|%s\n' \
      "${C_NAME[$id]}" "${RES_STATUS[$id]}" "${C_IMAGE_REF[$id]:-}" "${C_IMAGE_ID[$id]:-}" \
      "${C_OS[$id]:-}" "${C_ARCH[$id]:-}" "${C_VARIANT[$id]:-}" "${C_REPO_DIGESTS[$id]:-}" \
      "${C_PROJECT[$id]:-}" "${C_SERVICE[$id]:-}" "${C_WORKDIR[$id]:-}" \
      "${C_CONFIGFILES[$id]:-}" "${C_COMPOSE_IMAGE[$id]:-}" "${RES_REASON[$id]:-}"
  done
}

# record_for NAME RECORDS: the dump line whose first field is NAME.
record_for() {
  local line
  while IFS= read -r line; do
    [[ ${line%%|*} == "$1" ]] && { printf '%s' "$line"; return 0; }
  done <<<"$2"
  return 1
}

test_discovers_containers_with_compose_metadata() {
  fx_pi
  local recs; recs=$(in_discovery dump_records)
  assert_eq "$(record_for pihole "$recs")" \
    "pihole|PENDING|pihole/pihole:latest|$PIHOLE_IMG|linux/arm64/|pihole/pihole@$PIHOLE_IMG|pi-hole|pihole|/home/coder/Docker/Pi-hole|/home/coder/Docker/Pi-hole/docker-compose.yml|$PIHOLE_CFG|" || return 1
  assert_eq "$(record_for fail2ban-ui "$recs")" \
    "fail2ban-ui|PENDING|swissmakers/fail2ban-ui:latest|$F2B_IMG|linux/arm64/v8|swissmakers/fail2ban-ui@$F2B_IMG|fail2ban-ui|fail2ban-ui|/home/coder/Docker/fail2ban-ui|/home/coder/Docker/fail2ban-ui/docker-compose.yml|$F2B_CFG|"
}

test_no_running_containers_is_not_an_error() {
  use_base_config
  run_script
  assert_rc 0 && assert_err_has "Discovered 0 running container(s)"
}

test_docker_ps_failure_exits_1_with_docker_message() {
  use_base_config
  fx_fail ps.out_placeholder x 0 2>/dev/null; rm -f "$FX"/ps.out_placeholder.*
  echo 1 >"$FX/ps.rc"; echo "permission denied while trying to connect to the docker API" >"$FX/ps.err"
  run_script
  assert_rc 1 && assert_err_has "Cannot list running containers" && assert_err_has "permission denied"
}

test_inspect_failure_is_isolated_to_one_container() {
  fx_pi
  fx_fail inspect "$(cid pihole)" 1 "Error: No such container"
  local recs; recs=$(in_discovery dump_records)
  local short; short=$(cid pihole); short=${short:0:12}
  assert_eq "$(record_for "$short" "$recs" | cut -d'|' -f2)" CHECK_FAILED || return 1
  assert_eq "$(record_for fail2ban-ui "$recs" | cut -d'|' -f2)" PENDING
}

test_image_inspect_failure_is_isolated_to_one_container() {
  fx_pi
  fx_fail image_inspect "$(safe "$PIHOLE_IMG")" 1 "Error: No such image"
  local recs; recs=$(in_discovery dump_records)
  assert_eq "$(record_for pihole "$recs" | cut -d'|' -f2)" CHECK_FAILED || return 1
  [[ $(record_for pihole "$recs") == *"docker image inspect"* ]] || { fail "reason missing: $recs"; return 1; }
  assert_eq "$(record_for fail2ban-ui "$recs" | cut -d'|' -f2)" PENDING
}

test_malformed_inspect_json_fails_only_that_container() {
  fx_pi
  echo 'this is not json' >"$FX/inspect.$(cid pihole).out"
  local recs short; recs=$(in_discovery dump_records)
  short=$(cid pihole); short=${short:0:12}   # the name is unknown when parsing fails
  [[ $(record_for "$short" "$recs") == *"|CHECK_FAILED|"*"cannot parse"* ]] || { fail "got: $recs"; return 1; }
  assert_eq "$(record_for fail2ban-ui "$recs" | cut -d'|' -f2)" PENDING
}

test_inspect_output_missing_required_fields_is_a_failure() {
  fx_add_container pihole "" "$PIHOLE_IMG" "$PIHOLE_LABELS"
  local recs; recs=$(in_discovery dump_records)
  [[ $recs == *"|CHECK_FAILED|"*"lacks the container name, image reference, or image ID"* ]] || { fail "got: $recs"; return 1; }
}

test_unexpected_image_id_format_is_a_failure() {
  fx_add_container pihole pihole/pihole:latest latest "$PIHOLE_LABELS"
  local recs; recs=$(in_discovery dump_records)
  [[ $recs == *"|CHECK_FAILED|"*"unexpected image ID format"* ]] || { fail "got: $recs"; return 1; }
}

test_image_without_platform_information_is_a_failure() {
  fx_add_container pihole pihole/pihole:latest "$PIHOLE_IMG" "$PIHOLE_LABELS"
  printf '[{"Id":"%s","RepoDigests":[]}]\n' "$PIHOLE_IMG" >"$FX/image_inspect.$(safe "$PIHOLE_IMG").out"
  local recs; recs=$(in_discovery dump_records)
  [[ $recs == *"|CHECK_FAILED|"*"no operating system or architecture"* ]] || { fail "got: $recs"; return 1; }
}

test_unsafe_container_id_from_ps_is_rejected_without_calling_docker_inspect() {
  printf '%s\n' '../../etc/passwd' >"$FX/ps.out"
  local recs; recs=$(in_discovery dump_records)
  [[ $recs == *"|CHECK_FAILED|"*"unexpected container ID format"* ]] || { fail "got: $recs"; return 1; }
  if grep -q 'inspect' "$SANDBOX/mock.log" 2>/dev/null; then fail "docker inspect was called"; return 1; fi
}

test_exclusion_by_container_name_and_image_reference() {
  fx_pi
  DISC_PRE='EXCLUDED_CONTAINERS="pihole"; EXCLUDED_IMAGES="swissmakers/fail2ban-ui:latest"; declare -a _e=(); compile_excluded_images _e'
  local recs; recs=$(in_discovery dump_records)
  DISC_PRE=""
  [[ $(record_for pihole "$recs") == "pihole|SKIPPED|"*"|excluded by configuration (EXCLUDED_CONTAINERS)" ]] || { fail "got: $recs"; return 1; }
  [[ $(record_for fail2ban-ui "$recs") == "fail2ban-ui|SKIPPED|"*"|excluded by configuration (EXCLUDED_IMAGES)" ]] || { fail "got: $recs"; return 1; }
  if grep -q 'image inspect' "$SANDBOX/mock.log"; then fail "excluded containers must not trigger image inspection"; return 1; fi
}

test_exclusion_lists_are_not_glob_expanded() {
  fx_pi
  : >"$SANDBOX/pihole"        # a file that a careless 'p*' expansion would match
  DISC_PRE='EXCLUDED_CONTAINERS="p*"'
  local recs; recs=$( cd "$SANDBOX" && in_discovery dump_records )
  DISC_PRE=""
  assert_eq "$(record_for pihole "$recs" | cut -d'|' -f2)" PENDING
}

test_container_without_compose_labels_is_supported() {
  fx_add_container standalone nginx:latest "$PIHOLE_IMG" null
  fx_add_image "$PIHOLE_IMG" linux arm64 "" '["nginx@'"$PIHOLE_IMG"'"]'
  local recs; recs=$(in_discovery dump_records)
  assert_eq "$(record_for standalone "$recs")" \
    "standalone|PENDING|nginx:latest|$PIHOLE_IMG|linux/arm64/|nginx@$PIHOLE_IMG||||||"
}

test_local_only_image_without_repo_digests_is_skipped() {
  fx_add_container local-build myapp:dev "$PIHOLE_IMG" null
  fx_add_image "$PIHOLE_IMG" linux arm64 "" null
  local recs; recs=$(in_discovery dump_records)
  [[ $(record_for local-build "$recs") == "local-build|SKIPPED|"*"|no registry digest recorded; image appears to be locally built or loaded" ]] || { fail "got: $recs"; return 1; }
}

test_shared_image_is_inspected_once() {
  fx_add_container web1 nginx:latest "$PIHOLE_IMG" null
  fx_add_container web2 nginx:latest "$PIHOLE_IMG" null
  fx_add_image "$PIHOLE_IMG" linux arm64 "" null
  in_discovery dump_records >/dev/null
  assert_eq "$(grep -c '^docker image inspect' "$SANDBOX/mock.log")" 1
}

test_run_uses_only_read_only_docker_commands_and_protected_curl() {
  fx_pi; use_base_config
  run_script
  assert_rc 0 || return 1
  if grep -q REJECTED "$SANDBOX/mock.log"; then fail "a command was rejected"; return 1; fi
  local line docker_calls=0 curl_calls=0
  while IFS= read -r line; do
    case $line in
      "docker ps "*|"docker inspect "*|"docker image inspect "*|"docker info "*) docker_calls=$((docker_calls + 1)) ;;
      "docker "*) fail "unexpected docker command: $line"; return 1 ;;
      "curl "*)
        [[ $line =~ ^curl\ -q\ -K\ [^\ ]+\ $ ]] || { fail "curl with unexpected arguments: $line"; return 1; }
        curl_calls=$((curl_calls + 1)) ;;
    esac
  done <"$SANDBOX/mock.log"
  [[ $docker_calls -gt 0 && $curl_calls -eq 2 ]] || { fail "docker=$docker_calls curl=$curl_calls"; return 1; }
}

test_run_summary_and_exit_code_when_all_containers_are_discovered() {
  fx_pi; use_base_config
  run_script
  assert_rc 0 && assert_err_has "Containers: 2 discovered, 2 up to date, 0 updates available, 0 skipped, 0 failed"
}

test_run_exits_1_when_a_container_check_failed() {
  fx_pi; use_base_config
  fx_fail image_inspect "$(safe "$F2B_IMG")" 1 "Error: No such image"
  run_script
  assert_rc 1 && assert_err_has "1 failed" && assert_err_has "Container fail2ban-ui:"
}

test_exclusions_from_the_config_file_apply() {
  fx_pi
  { base_config; echo 'EXCLUDED_CONTAINERS="pihole fail2ban-ui"'; } | write_config
  run_script
  assert_rc 0 && assert_err_has "2 skipped"
}

test_debug_log_includes_compose_image_label_for_later_verification() {
  fx_pi
  { base_config | grep -v '^LOG_LEVEL='; echo 'LOG_LEVEL=DEBUG'; } | write_config
  run_script
  assert_rc 0 && assert_err_has "compose-image-label=$PIHOLE_CFG"
}

test_mock_docker_prefers_per_target_fixtures() {
  echo generic >"$FX/inspect.out"; echo specific >"$FX/inspect.abc.out"
  assert_eq "$(MOCK_DOCKER_DIR=$FX "$BASH" "$MOCKS/docker" inspect --type container -- abc)" specific || return 1
  assert_eq "$(MOCK_DOCKER_DIR=$FX "$BASH" "$MOCKS/docker" inspect other)" generic
}

# =============================================================================
# Stage 3: image reference normalization
# =============================================================================

D64=sha256:$(printf '%064d' 0)
D64B=sha256:$(printf '%064d' 1)

# parse_ref REF: prints kind|registry|apihost|repository|tag|digest|canonical, or ERR:reason
parse_ref() {
  ( export LC_ALL=C; source "$SCRIPT"
    if parse_image_reference "$1"; then
      printf '%s|%s|%s|%s|%s|%s|%s' "$REF_KIND" "$REF_REGISTRY" "$REF_API_HOST" \
        "$REF_REPOSITORY" "$REF_TAG" "$REF_DIGEST" "$REF_CANON"
    else
      printf 'ERR:%s' "$LAST_ERROR"
    fi )
}

# expect_ref REF EXPECTED
expect_ref() {
  local got; got=$(parse_ref "$1")
  [[ $got == "$2" ]] || { fail "'$1': expected '$2', got '$got'"; return 1; }
}

expect_malformed() {
  local got; got=$(parse_ref "$1")
  [[ $got == ERR:* ]] || { fail "'$1' should be malformed, got '$got'"; return 1; }
}

test_normalization_of_the_spec_examples() {
  expect_ref pihole/pihole:latest "tag|docker.io|registry-1.docker.io|pihole/pihole|latest||docker.io/pihole/pihole:latest" &&
  expect_ref nginx:1.27 "tag|docker.io|registry-1.docker.io|library/nginx|1.27||docker.io/library/nginx:1.27" &&
  expect_ref ghcr.io/user/app:2.0 "tag|ghcr.io|ghcr.io|user/app|2.0||ghcr.io/user/app:2.0" &&
  expect_ref lscr.io/linuxserver/fail2ban:latest "tag|lscr.io|lscr.io|linuxserver/fail2ban|latest||lscr.io/linuxserver/fail2ban:latest" &&
  expect_ref registry.example.com/app:v1 "tag|registry.example.com|registry.example.com|app|v1||registry.example.com/app:v1"
}

test_normalization_defaults_and_library_namespace() {
  expect_ref nginx "tag|docker.io|registry-1.docker.io|library/nginx|latest||docker.io/library/nginx:latest" &&
  expect_ref docker.io/nginx "tag|docker.io|registry-1.docker.io|library/nginx|latest||docker.io/library/nginx:latest" &&
  expect_ref swissmakers/fail2ban-ui:latest "tag|docker.io|registry-1.docker.io|swissmakers/fail2ban-ui|latest||docker.io/swissmakers/fail2ban-ui:latest"
}

test_docker_hub_aliases_are_equivalent() {
  local want="tag|docker.io|registry-1.docker.io|library/nginx|latest||docker.io/library/nginx:latest"
  expect_ref docker.io/library/nginx:latest "$want" &&
  expect_ref index.docker.io/library/nginx "$want" &&
  expect_ref registry-1.docker.io/nginx "$want" &&
  expect_ref INDEX.DOCKER.IO/library/nginx:latest "$want"
}

test_registry_ports_are_not_confused_with_tags() {
  expect_ref localhost:5000/app "tag|localhost:5000|localhost:5000|app|latest||localhost:5000/app:latest" &&
  expect_ref localhost:5000/app:2 "tag|localhost:5000|localhost:5000|app|2||localhost:5000/app:2" &&
  expect_ref localhost/app:1 "tag|localhost|localhost|app|1||localhost/app:1" &&
  expect_ref registry.example.com:5000/team/app:v2 "tag|registry.example.com:5000|registry.example.com:5000|team/app|v2||registry.example.com:5000/team/app:v2" &&
  expect_ref '[::1]:5000/app:1' "tag|[::1]:5000|[::1]:5000|app|1||[::1]:5000/app:1" &&
  expect_ref localhost:65535/app "tag|localhost:65535|localhost:65535|app|latest||localhost:65535/app:latest" &&
  expect_ref localhost:00080/app "tag|localhost:80|localhost:80|app|latest||localhost:80/app:latest"
}

test_registry_host_is_lowercased_but_first_component_without_dot_is_a_repository() {
  expect_ref GHCR.IO/user/app:1 "tag|ghcr.io|ghcr.io|user/app|1||ghcr.io/user/app:1" &&
  expect_ref user/app:1 "tag|docker.io|registry-1.docker.io|user/app|1||docker.io/user/app:1"
}

test_digest_references_are_classified_as_digest_pinned() {
  expect_ref "nginx@$D64" "digest|docker.io|registry-1.docker.io|library/nginx||$D64|docker.io/library/nginx@$D64" &&
  expect_ref "nginx:1.27@$D64" "digest|docker.io|registry-1.docker.io|library/nginx|1.27|$D64|docker.io/library/nginx:1.27@$D64" &&
  expect_ref "ghcr.io/user/app@$D64" "digest|ghcr.io|ghcr.io|user/app||$D64|ghcr.io/user/app@$D64"
}

test_bare_image_ids_are_recognized() {
  expect_ref "$D64" "id||||||$D64" &&
  expect_ref "${D64#sha256:}" "id||||||${D64#sha256:}" &&
  expect_ref 1a2b3c4d5e6f "id||||||1a2b3c4d5e6f"
}

test_malformed_references_are_rejected_not_guessed() {
  local ref
  for ref in "" "a b" "UPPER/case:1" "Nginx" "nginx:" ":tag" "nginx:t1:t2" "nginx@sha256:abc" \
             "nginx@$D64@$D64B" "a//b" "/a" "a/" 'foo/ba$r' "-bad.io/app" "localhost:99999/app" \
             "example.com:0/app" "localhost:18446744073709551617/app" "localhost:65536/app" \
             "localhost:0000080/app" "nginx:$(printf 'x%.0s' {1..129})"; do
    expect_malformed "$ref" || return 1
  done
  expect_malformed $'nginx\nlatest'
}

test_normalized_fields_are_recorded_for_containers() {
  fx_pi
  fx_add_container web ghcr.io/user/app:2.0 "$PIHOLE_IMG" null
  local recs; recs=$(in_discovery dump_refs)
  assert_eq "$(record_for pihole "$recs")" "pihole|tag|docker.io|registry-1.docker.io|pihole/pihole|latest||docker.io/pihole/pihole:latest" || return 1
  assert_eq "$(record_for fail2ban-ui "$recs")" "fail2ban-ui|tag|docker.io|registry-1.docker.io|swissmakers/fail2ban-ui|latest||docker.io/swissmakers/fail2ban-ui:latest" || return 1
  assert_eq "$(record_for web "$recs")" "web|tag|ghcr.io|ghcr.io|user/app|2.0||ghcr.io/user/app:2.0"
}

dump_refs() {
  local id
  for id in "${CONTAINER_IDS[@]}"; do
    printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "${C_NAME[$id]}" "${C_REF_KIND[$id]:-}" "${C_REGISTRY[$id]:-}" \
      "${C_API_HOST[$id]:-}" "${C_REPOSITORY[$id]:-}" "${C_TAG[$id]:-}" "${C_DIGEST[$id]:-}" "${C_NORM_REF[$id]:-}"
  done
}

test_image_exclusions_match_normalized_references() {
  fx_add_image "$PIHOLE_IMG" linux arm64 "" "[\"x@$PIHOLE_IMG\"]"
  fx_add_container web1 docker.io/library/nginx:latest "$PIHOLE_IMG" null
  fx_add_container web2 nginx:1.27 "$PIHOLE_IMG" null
  fx_add_container web3 index.docker.io/nginx "$PIHOLE_IMG" null
  fx_add_container web4 ghcr.io/user/app:2.0 "$PIHOLE_IMG" null
  fx_add_container web5 ghcr.io/user/other:2.0 "$PIHOLE_IMG" null
  DISC_PRE='EXCLUDED_IMAGES="nginx GHCR.IO/user/app:2.0"; declare -a _e=(); compile_excluded_images _e'
  local recs; recs=$(in_discovery dump_records)
  DISC_PRE=""
  assert_eq "$(record_for web1 "$recs" | cut -d'|' -f2)" SKIPPED || return 1
  assert_eq "$(record_for web2 "$recs" | cut -d'|' -f2)" PENDING || return 1   # nginx:1.27 is not nginx:latest
  assert_eq "$(record_for web3 "$recs" | cut -d'|' -f2)" SKIPPED || return 1
  assert_eq "$(record_for web4 "$recs" | cut -d'|' -f2)" SKIPPED || return 1
  assert_eq "$(record_for web5 "$recs" | cut -d'|' -f2)" PENDING
}

test_invalid_excluded_images_entries_are_configuration_errors() {
  { base_config; echo 'EXCLUDED_IMAGES="nginx Bad/Ref:1"'; } | write_config
  run_script
  assert_rc 2 && assert_err_has "EXCLUDED_IMAGES entry 'Bad/Ref:1' is not a valid image reference" || return 1

  { base_config; echo "EXCLUDED_IMAGES=\"$D64\""; } | write_config
  run_script
  assert_rc 2 && assert_err_has "is an image ID"
}

test_valid_excluded_images_pass_configuration_validation() {
  { base_config; echo "EXCLUDED_IMAGES=\"nginx ghcr.io/user/app:2.0 localhost:5000/x nginx@$D64\""; } | write_config
  run_script
  assert_rc 0
}

test_digest_pinned_container_is_skipped_without_image_inspection() {
  fx_add_container pinned "nginx@$D64" "$PIHOLE_IMG" null
  local recs; recs=$(in_discovery dump_records)
  [[ $(record_for pinned "$recs") == "pinned|SKIPPED|"*"|image is pinned to a digest and is not tracked through a mutable tag" ]] || { fail "got: $recs"; return 1; }
  if grep -q 'image inspect' "$SANDBOX/mock.log"; then fail "image inspect must not be called"; return 1; fi
}

test_container_created_from_an_image_id_is_skipped() {
  fx_add_container by-id "$D64" "$PIHOLE_IMG" null
  fx_add_container by-short-id 1a2b3c4d5e6f "$PIHOLE_IMG" null
  local recs; recs=$(in_discovery dump_records)
  [[ $(record_for by-id "$recs") == "by-id|SKIPPED|"*"|container was created from an image ID; there is no repository or tag to check" ]] || { fail "got: $recs"; return 1; }
  assert_eq "$(record_for by-short-id "$recs" | cut -d'|' -f2)" SKIPPED
}

test_malformed_image_reference_fails_only_that_container() {
  fx_pi
  fx_add_container broken "UPPER/Case:1" "$PIHOLE_IMG" null
  local recs; recs=$(in_discovery dump_records)
  [[ $(record_for broken "$recs") == "broken|CHECK_FAILED|"*"|invalid image reference 'UPPER/Case:1'"* ]] || { fail "got: $recs"; return 1; }
  assert_eq "$(record_for pihole "$recs" | cut -d'|' -f2)" PENDING
}

test_run_summary_counts_skipped_containers() {
  fx_pi; use_base_config
  fx_add_container pinned "nginx@$D64" "$PIHOLE_IMG" null
  run_script
  assert_rc 0 && assert_err_has "Containers: 3 discovered, 2 up to date, 0 updates available, 1 skipped, 0 failed"
}

test_debug_log_shows_the_normalized_reference() {
  fx_pi
  { base_config | grep -v '^LOG_LEVEL='; echo 'LOG_LEVEL=DEBUG'; } | write_config
  run_script
  assert_rc 0 && assert_err_has "normalized=docker.io/pihole/pihole:latest"
}

# =============================================================================
# Stage 4: registry access and authentication
# =============================================================================

HUB_API=registry-1.docker.io
HUB_REPO=pihole/pihole
HUB_PATH=/v2/pihole/pihole/manifests/latest
HUB_DIGEST=sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
TOKEN_VALUE=TOKENVALUE123.abc-def_GHI
HUB_USER_PASS=hubuser:hubpass
HUB_B64=$(printf '%s' "$HUB_USER_PASS" | base64 -w0)

# ckey URL: the mock curl's fixture key for a URL.
ckey() { local k=${1#https://}; k=${k%%\?*}; printf '%s' "${k//[^A-Za-z0-9._-]/_}"; }
HUB_MANIFEST_KEY=$(ckey "https://$HUB_API$HUB_PATH")
HUB_TOKEN_KEY=$(ckey https://auth.docker.io/token)

# cfx_resp FIXTURE STATUS [HEADER_LINE...]
cfx_resp() {
  local p=$CFX/$1 status=$2
  shift 2
  echo "$status" >"$p.status"
  if (( $# > 0 )); then printf '%s\n' "$@" >"$p.hdrs"; fi
}
cfx_body() { printf '%s\n' "$2" >"$CFX/$1.body"; }

# Docker Hub: anonymous HEAD gets a bearer challenge; the token endpoint answers
# 200; the HEAD with a bearer token returns the manifest headers.
fx_hub_bearer() {
  cfx_resp "$HUB_MANIFEST_KEY.HEAD.none" 401 \
    'Www-Authenticate: Bearer realm="https://auth.docker.io/token",service="registry.docker.io",scope="repository:pihole/pihole:pull"'
  cfx_resp "$HUB_TOKEN_KEY.GET" 200
  cfx_body "$HUB_TOKEN_KEY.GET" "{\"token\":\"$TOKEN_VALUE\",\"access_token\":\"$TOKEN_VALUE\"}"
  cfx_resp "$HUB_MANIFEST_KEY.HEAD.bearer" 200 \
    "Docker-Content-Digest: $HUB_DIGEST" 'Content-Type: application/vnd.oci.image.index.v1+json'
}

write_docker_config() {   # write_docker_config JSON [MODE]
  mkdir -p "$SANDBOX/.docker"
  rm -f "$SANDBOX/.docker/config.json"
  printf '%s\n' "$1" >"$SANDBOX/.docker/config.json"
  chmod "${2:-600}" "$SANDBOX/.docker/config.json"
}

# REG_PRE is evaluated after the script is sourced (to set variables for one test).
REG_PRE=""

# in_registry CMD...: source the script in a clean environment, prepare the
# registry layer, then run CMD. Callers merge stderr (2>&1) when they need logs.
in_registry() {
  (
    unset DOCKER_CONFIG
    export PATH="$SANDBOX/bin" LC_ALL=C TMPDIR="$SANDBOX/tmp" HOME="$SANDBOX" \
           MOCK_LOG="$SANDBOX/mock.log" MOCK_CURL_DIR="$CFX" DOCKER_IMAGE_CHECK_RETRY_BASE=0
    source "$SCRIPT"
    REGISTRY_TIMEOUT=5
    REGISTRY_RETRIES=3
    eval "$REG_PRE"
    create_workdir
    prepare_registry_auth
    "$@"
  )
}

do_req() {   # do_req [API CANON REPO PATH]
  if registry_request "${1:-$HUB_API}" "${2:-docker.io}" "${3:-$HUB_REPO}" HEAD "${4:-$HUB_PATH}" "$MANIFEST_ACCEPT"; then
    printf 'RESULT:ok|%s|%s\n' "$HTTP_STATUS" "${RESP_HDR[docker-content-digest]:-}"
  else
    printf 'RESULT:err|%s\n' "$LAST_ERROR"
  fi
}

do_req_twice() { do_req; do_req; }
try_http() { if http_request "$@"; then echo ACCEPTED; else echo "REFUSED:$LAST_ERROR"; fi; }

do_cred() { registry_credentials "$1"; printf 'RESULT:%s\n' "$REG_AUTH_B64"; }

result_of() { local l; while IFS= read -r l; do [[ $l == RESULT:* ]] && { printf '%s' "${l#RESULT:}"; return 0; }; done <<<"$1"; return 1; }
requests() { grep '^curl-request: ' "$SANDBOX/mock.log" 2>/dev/null; }
request_count() { local n; n=$(requests | wc -l); printf '%s' "${n// /}"; }

# --- pure functions -------------------------------------------------------------

test_curl_cfg_quote_escapes_and_rejects_control_characters() {
  local got
  # shellcheck disable=SC2016
  got=$( ( export LC_ALL=C; source "$SCRIPT"; curl_cfg_quote 'a"b\c' ) )
  assert_eq "$got" '"a\"b\\c"' || return 1
  ( export LC_ALL=C; source "$SCRIPT"; curl_cfg_quote $'bad\nvalue' ) >/dev/null 2>&1 && { fail "newline accepted"; return 1; }
  ( export LC_ALL=C; source "$SCRIPT"; curl_cfg_quote $'bad\tvalue' ) >/dev/null 2>&1 && { fail "tab accepted"; return 1; }
  return 0
}

test_parse_response_headers_keeps_only_the_last_response() {
  printf 'HTTP/1.1 302 Found\r\nLocation: https://ghcr.io/x\r\nX-First: yes\r\n\r\nHTTP/2 401\r\nWww-Authenticate: Bearer realm="r"\r\nWWW-Authenticate: Basic realm="b"\r\nDocker-Content-Digest:   sha256:abc  \r\n\r\n' >"$SANDBOX/h.txt"
  local got
  got=$( ( export LC_ALL=C; source "$SCRIPT"; parse_response_headers "$SANDBOX/h.txt"
           printf '%s|%s|%s|%s' "$RESP_STATUS_LINE" "${RESP_HDR[x-first]:-none}" \
             "${RESP_HDR[docker-content-digest]}" "${RESP_HDR[www-authenticate]//$'\n'/ ; }" ) )
  assert_eq "$got" 'HTTP/2 401|none|sha256:abc|Bearer realm="r" ; Basic realm="b"'
}

test_parse_www_authenticate_variants() {
  local got
  got=$( ( export LC_ALL=C; source "$SCRIPT"
    parse_www_authenticate 'Bearer realm="https://auth.docker.io/token",service="registry.docker.io",scope="repository:pihole/pihole:pull"'
    printf '%s|%s|%s|%s\n' "$CH_SCHEME" "$CH_REALM" "$CH_SERVICE" "$CH_SCOPE"
    parse_www_authenticate 'BEARER realm="https://ghcr.io/token", service=ghcr.io, scope="repository:u/a:pull,push"'
    printf '%s|%s|%s|%s\n' "$CH_SCHEME" "$CH_REALM" "$CH_SERVICE" "$CH_SCOPE"
    parse_www_authenticate 'Basic realm="Registry Realm"'
    printf '%s|%s|%s|%s\n' "$CH_SCHEME" "$CH_REALM" "$CH_SERVICE" "$CH_SCOPE" ) )
  local expected
  expected='bearer|https://auth.docker.io/token|registry.docker.io|repository:pihole/pihole:pull
bearer|https://ghcr.io/token|ghcr.io|repository:u/a:pull,push
basic|Registry Realm||'
  assert_eq "$got" "$expected"
}

test_select_challenge_prefers_bearer_over_basic() {
  local got
  got=$( ( export LC_ALL=C; source "$SCRIPT"
    RESP_HDR[www-authenticate]=$'Basic realm="b"\nBearer realm="https://x.example/t",service="s"'
    select_challenge && printf '%s' "$CH_SCHEME" ) )
  assert_eq "$got" bearer
}

test_cred_host_canonicalization_and_server_names() {
  local got
  got=$( ( export LC_ALL=C; source "$SCRIPT"
    printf '%s|' "$(canon_cred_host https://index.docker.io/v1/)" "$(canon_cred_host docker.io)" \
      "$(canon_cred_host REGISTRY-1.DOCKER.IO)" "$(canon_cred_host https://ghcr.io)" \
      "$(canon_cred_host localhost:5000/path)" "$(cred_server_name docker.io)" "$(cred_server_name ghcr.io)" ) )
  assert_eq "$got" 'docker.io|docker.io|docker.io|ghcr.io|localhost:5000|https://index.docker.io/v1/|ghcr.io|'
}

test_compute_retry_delay_is_bounded_exponential() {
  local got
  got=$( ( export LC_ALL=C; source "$SCRIPT"
    for a in 0 1 2 3 4 5 8 20; do printf '%s,' "$(compute_retry_delay $a '' 1)"; done; printf '|'
    printf '%s,' "$(compute_retry_delay 0 5 1)" "$(compute_retry_delay 3 500 1)" "$(compute_retry_delay 1 'Wed, 21 Oct' 1)" \
      "$(compute_retry_delay 2 '' 0)" "$(compute_retry_delay 2 '' abc)" ) )
  assert_eq "$got" '1,2,4,8,16,30,30,30,|5,60,2,0,4,'
}

test_url_encode() {
  local got
  got=$( ( export LC_ALL=C; source "$SCRIPT"
    url_encode 'repository:a/b-c_d.e~f:pull'; printf '|'; url_encode 'a b&c=d+e#f' ) )
  assert_eq "$got" 'repository:a/b-c_d.e~f:pull|a%20b%26c%3Dd%2Be%23f'
}

test_realm_allows_credentials_only_for_related_hosts() {
  local got
  got=$( ( export LC_ALL=C; source "$SCRIPT"
    chk() { if realm_allows_credentials "$1" "$2" "$3"; then printf 'Y'; else printf 'n'; fi; }
    chk registry-1.docker.io docker.io https://auth.docker.io/token
    chk ghcr.io ghcr.io https://ghcr.io/token
    chk registry.example.com registry.example.com https://auth.example.com/token
    chk localhost:5000 localhost:5000 https://localhost:5000/token
    printf '|'
    chk registry.example.com registry.example.com https://evil.example.net/token
    chk lscr.io lscr.io https://ghcr.io/token
    chk registry-1.docker.io docker.io https://auth.docker.io.evil.com/token
    chk 10.0.0.5 10.0.0.5 https://10.0.0.9/token
    chk myreg.local myreg.local https://other.local/token ) )
  assert_eq "$got" 'YYYY|nnnnn'
}

# --- http_request safety ----------------------------------------------------------

test_http_requests_must_use_https_and_clean_values() {
  local out
  out=$(in_registry try_http GET http://registry.example/v2/ x "" 2>&1)
  assert_eq "$out" "REFUSED:refusing to use a non-HTTPS URL" || return 1
  out=$(in_registry try_http GET $'https://registry.example/v2/\nHost: evil' x "" 2>&1)
  assert_eq "$out" "REFUSED:request contains invalid characters" || return 1
  out=$(in_registry try_http GET https://registry.example/v2/ $'x\r\nX-Evil: 1' "" 2>&1)
  assert_eq "$out" "REFUSED:request contains invalid characters" || return 1
  out=$(in_registry try_http GET https://registry.example/v2/ x $'Bearer a\nX-Evil: 1' 2>&1)
  assert_eq "$out" "REFUSED:request contains invalid characters" || return 1
  out=$(in_registry try_http POST https://registry.example/v2/ x "" 2>&1)
  assert_eq "$out" "REFUSED:unsupported HTTP method 'POST'" || return 1
  [[ ! -s $SANDBOX/mock.log ]] || { fail "curl was called for a refused request"; return 1; }
}

# --- request flows -----------------------------------------------------------------

test_anonymous_request_succeeds() {
  cfx_resp "$HUB_MANIFEST_KEY.HEAD" 200 "Docker-Content-Digest: $HUB_DIGEST"
  local out; out=$(in_registry do_req 2>&1)
  assert_eq "$(result_of "$out")" "ok|200|$HUB_DIGEST" || return 1
  assert_eq "$(request_count)" 1
}

test_bearer_token_flow_for_docker_hub() {
  fx_hub_bearer
  local out; out=$(in_registry do_req 2>&1)
  assert_eq "$(result_of "$out")" "ok|200|$HUB_DIGEST" || return 1
  local -a reqs; mapfile -t reqs < <(requests)
  assert_eq "${#reqs[@]}" 3 || return 1
  assert_eq "${reqs[0]}" "curl-request: HEAD https://$HUB_API$HUB_PATH auth=none" || return 1
  assert_eq "${reqs[1]}" "curl-request: GET https://auth.docker.io/token?service=registry.docker.io&scope=repository:pihole/pihole:pull auth=none" || return 1
  assert_eq "${reqs[2]}" "curl-request: HEAD https://$HUB_API$HUB_PATH auth=bearer"
}

test_access_token_field_is_used_when_token_is_absent() {
  fx_hub_bearer
  cfx_body "$HUB_TOKEN_KEY.GET" "{\"access_token\":\"$TOKEN_VALUE\"}"
  local out; out=$(in_registry do_req 2>&1)
  assert_eq "$(result_of "$out")" "ok|200|$HUB_DIGEST"
}

test_bearer_token_is_cached_for_later_requests() {
  fx_hub_bearer
  local out
  out=$(in_registry do_req_twice 2>&1)
  local -a reqs; mapfile -t reqs < <(requests)
  # first call: 401, token, 200; second call: 200 straight away with the cached token
  assert_eq "${#reqs[@]}" 4 || return 1
  assert_eq "${reqs[3]}" "curl-request: HEAD https://$HUB_API$HUB_PATH auth=bearer"
}

test_token_request_carries_basic_credentials_when_configured() {
  fx_hub_bearer
  write_docker_config "{\"auths\":{\"https://index.docker.io/v1/\":{\"auth\":\"$HUB_B64\"}}}"
  local out; out=$(in_registry do_req 2>&1)
  assert_eq "$(result_of "$out")" "ok|200|$HUB_DIGEST" || return 1
  local -a reqs; mapfile -t reqs < <(requests)
  assert_eq "${reqs[1]##* }" "auth=basic" || return 1
  grep -qF "Authorization: Basic $HUB_B64" "$SANDBOX/mock.log" || { fail "basic header missing from the curl config"; return 1; }
}

test_credentials_are_not_sent_to_an_unrelated_token_endpoint() {
  fx_hub_bearer
  cfx_resp "$HUB_MANIFEST_KEY.HEAD.none" 401 \
    'Www-Authenticate: Bearer realm="https://evil.example.net/token",service="x",scope="repository:pihole/pihole:pull"'
  local evil; evil=$(ckey https://evil.example.net/token)
  cfx_resp "$evil.GET" 200; cfx_body "$evil.GET" "{\"token\":\"$TOKEN_VALUE\"}"
  write_docker_config "{\"auths\":{\"https://index.docker.io/v1/\":{\"auth\":\"$HUB_B64\"}}}"
  local out; out=$(in_registry do_req 2>&1)
  assert_eq "$(result_of "$out")" "ok|200|$HUB_DIGEST" || return 1
  [[ $out == *"Not sending credentials for docker.io to the unrelated token endpoint"* ]] || { fail "no warning: $out"; return 1; }
  if grep -qF "$HUB_B64" "$SANDBOX/mock.log"; then fail "credentials reached the unrelated endpoint's request"; return 1; fi
}

test_basic_challenge_is_answered_with_configured_credentials() {
  local key; key=$(ckey https://registry.example.com/v2/team/app/manifests/v1)
  cfx_resp "$key.HEAD.none" 401 'Www-Authenticate: Basic realm="Registry"'
  cfx_resp "$key.HEAD.basic" 200 "Docker-Content-Digest: $HUB_DIGEST"
  write_docker_config "{\"auths\":{\"registry.example.com\":{\"auth\":\"$HUB_B64\"}}}"
  local out; out=$(in_registry do_req registry.example.com registry.example.com team/app /v2/team/app/manifests/v1 2>&1)
  assert_eq "$(result_of "$out")" "ok|200|$HUB_DIGEST" || return 1
  assert_eq "$(request_count)" 2
}

test_basic_challenge_without_credentials_fails_clearly() {
  local key; key=$(ckey https://registry.example.com/v2/team/app/manifests/v1)
  cfx_resp "$key.HEAD.none" 401 'Www-Authenticate: Basic realm="Registry"'
  local out; out=$(in_registry do_req registry.example.com registry.example.com team/app /v2/team/app/manifests/v1 2>&1)
  [[ $(result_of "$out") == "err|registry registry.example.com requires authentication and no credentials are configured" ]] || { fail "got: $out"; return 1; }
  assert_eq "$(request_count)" 1
}

test_401_without_a_challenge_fails() {
  cfx_resp "$HUB_MANIFEST_KEY.HEAD" 401
  local out; out=$(in_registry do_req 2>&1)
  [[ $(result_of "$out") == err*"without a supported authentication challenge"* ]] || { fail "got: $out"; return 1; }
}

test_rejected_token_does_not_loop() {
  fx_hub_bearer
  cfx_resp "$HUB_MANIFEST_KEY.HEAD.bearer" 401 \
    'Www-Authenticate: Bearer realm="https://auth.docker.io/token",service="registry.docker.io",scope="repository:pihole/pihole:pull"'
  local out; out=$(in_registry do_req 2>&1)
  [[ $(result_of "$out") == err*"rejected the credentials (HTTP 401)"* ]] || { fail "got: $out"; return 1; }
  [[ $(request_count) -le 3 ]] || { fail "too many requests: $(request_count)"; return 1; }
}

test_403_and_404_are_reported_and_not_retried() {
  local status text
  for status in 403:forbidden 404:"not found"; do
    rm -f "$CFX"/.count.* "$SANDBOX/mock.log"
    cfx_resp "$HUB_MANIFEST_KEY.HEAD" "${status%%:*}"
    local out; out=$(in_registry do_req 2>&1)
    [[ $(result_of "$out") == "err|registry returned HTTP ${status%%:*} ("*"${status#*:}"*")"* ]] || { fail "got: $out"; return 1; }
    assert_eq "$(request_count)" 1 || return 1
  done
}

test_rate_limit_then_success_is_retried() {
  cfx_resp "$HUB_MANIFEST_KEY.HEAD.none.1" 429 'Retry-After: 2'
  cfx_resp "$HUB_MANIFEST_KEY.HEAD" 200 "Docker-Content-Digest: $HUB_DIGEST"
  local out; out=$(in_registry do_req 2>&1)
  assert_eq "$(result_of "$out")" "ok|200|$HUB_DIGEST" || return 1
  assert_eq "$(request_count)" 2
}

test_persistent_server_error_stops_after_the_configured_retries() {
  cfx_resp "$HUB_MANIFEST_KEY.HEAD" 503
  REG_PRE='REGISTRY_RETRIES=2'
  local out; out=$(in_registry do_req 2>&1)
  REG_PRE=""
  [[ $(result_of "$out") == "err|HTTP 503 (registry server error); gave up after 3 attempt(s)" ]] || { fail "got: $out"; return 1; }
  assert_eq "$(request_count)" 3
}

test_zero_retries_means_a_single_attempt() {
  cfx_resp "$HUB_MANIFEST_KEY.HEAD" 500
  REG_PRE='REGISTRY_RETRIES=0'
  local out; out=$(in_registry do_req 2>&1)
  REG_PRE=""
  [[ $(result_of "$out") == "err|HTTP 500"*"gave up after 1 attempt(s)" ]] || { fail "got: $out"; return 1; }
  assert_eq "$(request_count)" 1
}

test_transport_failures_are_retried_and_then_reported() {
  echo 28 >"$CFX/$HUB_MANIFEST_KEY.HEAD.rc"
  REG_PRE='REGISTRY_RETRIES=1'
  local out; out=$(in_registry do_req 2>&1)
  REG_PRE=""
  [[ $(result_of "$out") == "err|request to $HUB_API failed (curl exit status 28)"*"gave up after 2 attempt(s)" ]] || { fail "got: $out"; return 1; }
  assert_eq "$(request_count)" 2
}

test_redirect_to_another_host_is_followed_and_remembered() {
  # A registry front end (front.example.org) redirects to another host (back.example.net). curl drops Authorization across hosts, so the
  # checker must continue against the final host, with that host's own token.
  local key gkey tkey
  key=$(ckey https://front.example.org/v2/linuxserver/fail2ban/manifests/latest)
  gkey=$(ckey https://back.example.net/v2/linuxserver/fail2ban/manifests/latest)
  tkey=$(ckey https://back.example.net/token)
  cfx_resp "$key.HEAD.none" 401 \
    'HTTP/1.1 302 Found' 'Location: https://back.example.net/v2/linuxserver/fail2ban/manifests/latest' '' \
    'HTTP/2 401' 'Www-Authenticate: Bearer realm="https://back.example.net/token",service="back.example.net",scope="repository:linuxserver/fail2ban:pull"'
  echo https://back.example.net/v2/linuxserver/fail2ban/manifests/latest >"$CFX/$key.HEAD.none.effective"
  cfx_resp "$tkey.GET" 200; cfx_body "$tkey.GET" "{\"token\":\"$TOKEN_VALUE\"}"
  cfx_resp "$gkey.HEAD.bearer" 200 "Docker-Content-Digest: $HUB_DIGEST"
  write_docker_config "{\"auths\":{\"front.example.org\":{\"auth\":\"$HUB_B64\"}}}"

  local out; out=$(in_registry do_req_twice_lscr 2>&1)
  [[ $out == *"RESULT:ok|200|$HUB_DIGEST"* ]] || { fail "got: $out"; return 1; }
  local -a reqs; mapfile -t reqs < <(requests)
  assert_eq "${#reqs[@]}" 4 || return 1
  assert_eq "${reqs[0]}" "curl-request: HEAD https://front.example.org/v2/linuxserver/fail2ban/manifests/latest auth=none" || return 1
  assert_eq "${reqs[1]}" "curl-request: GET https://back.example.net/token?service=back.example.net&scope=repository:linuxserver/fail2ban:pull auth=none" || return 1
  assert_eq "${reqs[2]}" "curl-request: HEAD https://back.example.net/v2/linuxserver/fail2ban/manifests/latest auth=bearer" || return 1
  # the second request goes straight to the remembered host
  assert_eq "${reqs[3]}" "curl-request: HEAD https://back.example.net/v2/linuxserver/fail2ban/manifests/latest auth=bearer" || return 1
  # credentials configured for front.example.org never reach back.example.net
  [[ $out == *"Not sending credentials for front.example.org to the unrelated token endpoint back.example.net/token"* ]] || { fail "no warning: $out"; return 1; }
  if grep -F "$HUB_B64" "$SANDBOX/mock.log" | grep -q .; then fail "credentials were written into a curl config"; return 1; fi
}

do_req_twice_lscr() {
  do_req front.example.org front.example.org linuxserver/fail2ban /v2/linuxserver/fail2ban/manifests/latest
  do_req front.example.org front.example.org linuxserver/fail2ban /v2/linuxserver/fail2ban/manifests/latest
}

test_unusable_realm_and_token_are_rejected() {
  fx_hub_bearer
  cfx_resp "$HUB_MANIFEST_KEY.HEAD.none" 401 'Www-Authenticate: Bearer realm="http://auth.docker.io/token",service="x"'
  local out; out=$(in_registry do_req 2>&1)
  [[ $(result_of "$out") == "err|registry sent an unusable authentication realm" ]] || { fail "realm: $out"; return 1; }

  fx_hub_bearer
  cfx_body "$HUB_TOKEN_KEY.GET" '{"token":"has space and\nnewline"}'
  out=$(in_registry do_req 2>&1)
  [[ $(result_of "$out") == "err|token response did not contain a usable token" ]] || { fail "token: $out"; return 1; }
}

test_token_endpoint_failure_is_reported() {
  fx_hub_bearer
  cfx_resp "$HUB_TOKEN_KEY.GET" 401
  local out; out=$(in_registry do_req 2>&1)
  [[ $(result_of "$out") == "err|token request returned HTTP 401"* ]] || { fail "got: $out"; return 1; }
}

# --- secrets never leak ---------------------------------------------------------------

test_curl_argument_lists_contain_no_urls_or_secrets() {
  fx_hub_bearer
  write_docker_config "{\"auths\":{\"https://index.docker.io/v1/\":{\"auth\":\"$HUB_B64\"}}}"
  in_registry do_req >/dev/null 2>&1
  local line n=0
  while IFS= read -r line; do
    n=$((n + 1))
    [[ $line =~ ^curl\ -q\ -K\ [^\ ]+\ $ ]] || { fail "unexpected argv: $line"; return 1; }
  done < <(grep '^curl ' "$SANDBOX/mock.log")
  [[ $n -ge 3 ]] || { fail "expected at least 3 curl calls, saw $n"; return 1; }
}

test_curl_config_files_are_private_and_removed_promptly() {
  fx_hub_bearer
  in_registry do_req >/dev/null 2>&1
  local line path modes=0
  while IFS= read -r line; do
    [[ ${line#curl-config-mode: } == 600 ]] || { fail "config file mode: $line"; return 1; }
    modes=$((modes + 1))
  done < <(grep '^curl-config-mode: ' "$SANDBOX/mock.log")
  [[ $modes -ge 3 ]] || { fail "no config files seen"; return 1; }
  while IFS= read -r line; do
    path=${line#curl-config-path: }
    [[ ! -e $path ]] || { fail "config file left behind: $path"; return 1; }
  done < <(grep '^curl-config-path: ' "$SANDBOX/mock.log")
}

test_response_files_are_private() {
  fx_hub_bearer
  local out
  out=$(in_registry do_req_and_list 2>&1)
  local line
  while IFS= read -r line; do
    [[ $line == MODE:600:* ]] || { fail "response file not private: $line"; return 1; }
  done < <(grep '^MODE:' <<<"$out")
  [[ $out == *MODE:* ]] || { fail "no response files seen"; return 1; }
}

do_req_and_list() {
  do_req >/dev/null
  local f
  for f in "$WORKDIR"/http-*.body.* "$WORKDIR"/http-*.hdr.*; do
    [[ -e $f ]] && printf 'MODE:%s:%s\n' "$(stat -c '%a' "$f")" "${f##*/}"
  done
}

test_tokens_and_credentials_never_reach_logs_or_output() {
  fx_hub_bearer
  write_docker_config "{\"auths\":{\"https://index.docker.io/v1/\":{\"auth\":\"$HUB_B64\"}}}"
  REG_PRE='LOG_LEVEL=DEBUG'
  local out; out=$(in_registry do_req 2>&1)
  REG_PRE=""
  assert_eq "$(result_of "$out")" "ok|200|$HUB_DIGEST" || return 1
  [[ $out != *"$TOKEN_VALUE"* && $out != *"hubpass"* && $out != *"$HUB_B64"* ]] || { fail "a secret appeared in the output"; return 1; }
}

# --- credentials ------------------------------------------------------------------------

test_credentials_from_auths_use_the_docker_hub_key_mapping() {
  write_docker_config "{\"auths\":{\"https://index.docker.io/v1/\":{\"auth\":\"$HUB_B64\"},\"ghcr.io\":{\"auth\":\"$(printf 'g:h' | base64 -w0)\"},\"https://registry.example.com\":{\"auth\":\"$(printf 'e:f' | base64 -w0)\"}}}"
  assert_eq "$(result_of "$(in_registry do_cred docker.io 2>/dev/null)")" "$HUB_B64" || return 1
  assert_eq "$(result_of "$(in_registry do_cred ghcr.io 2>/dev/null)")" "$(printf 'g:h' | base64 -w0)" || return 1
  assert_eq "$(result_of "$(in_registry do_cred registry.example.com 2>/dev/null)")" "$(printf 'e:f' | base64 -w0)" || return 1
  assert_eq "$(result_of "$(in_registry do_cred quay.io 2>/dev/null)")" ""
}

test_no_docker_config_means_anonymous_access() {
  assert_eq "$(result_of "$(in_registry do_cred docker.io 2>/dev/null)")" ""
}

test_dedicated_credentials_file_takes_precedence() {
  write_docker_config "{\"auths\":{\"ghcr.io\":{\"auth\":\"$(printf 'docker:cfg' | base64 -w0)\"}}}"
  printf '{"auths":{"ghcr.io":{"auth":"%s"}}}\n' "$(printf 'dedicated:file' | base64 -w0)" >"$SANDBOX/auth.json"
  chmod 600 "$SANDBOX/auth.json"
  REG_PRE="REGISTRY_AUTH_FILE=$SANDBOX/auth.json"
  assert_eq "$(result_of "$(in_registry do_cred ghcr.io 2>/dev/null)")" "$(printf 'dedicated:file' | base64 -w0)"
  REG_PRE=""
}

test_dedicated_credentials_file_is_validated_at_startup() {
  printf '{"auths":{}}\n' >"$SANDBOX/auth.json"; chmod 644 "$SANDBOX/auth.json"
  { base_config; echo "REGISTRY_AUTH_FILE=$SANDBOX/auth.json"; } | write_config
  run_script
  assert_rc 2 && assert_err_has "Registry credentials file" && assert_err_has "must not be accessible by group or others" || return 1

  { base_config; echo "REGISTRY_AUTH_FILE=$SANDBOX/missing.json"; } | write_config
  run_script
  assert_rc 2 && assert_err_has "Registry credentials file not found" || return 1

  { base_config; echo "REGISTRY_AUTH_FILE=relative.json"; } | write_config
  run_script
  assert_rc 2 && assert_err_has "REGISTRY_AUTH_FILE must be an absolute path"
}

fake_helper() {   # fake_helper NAME USERNAME SECRET
  cat >"$SANDBOX/bin/docker-credential-$1" <<EOF
#!/usr/bin/env bash
printf 'ARGV:%s\n' "\$*" >>"$SANDBOX/helper.log"
read -r server
printf 'STDIN:%s\n' "\$server" >>"$SANDBOX/helper.log"
printf '{"ServerURL":"%s","Username":"$2","Secret":"$3"}\n' "\$server"
EOF
  chmod +x "$SANDBOX/bin/docker-credential-$1"
}

test_credential_helper_receives_the_server_on_stdin_not_in_arguments() {
  fake_helper fake hubuser hubsecret
  write_docker_config '{"credHelpers":{"docker.io":"fake"}}'
  assert_eq "$(result_of "$(in_registry do_cred docker.io 2>/dev/null)")" "$(printf 'hubuser:hubsecret' | base64 -w0)" || return 1
  assert_eq "$(<"$SANDBOX/helper.log")" $'ARGV:get\nSTDIN:https://index.docker.io/v1/'
}

test_global_credsstore_is_used_for_other_registries() {
  fake_helper fake hubuser hubsecret
  write_docker_config '{"credsStore":"fake"}'
  assert_eq "$(result_of "$(in_registry do_cred ghcr.io 2>/dev/null)")" "$(printf 'hubuser:hubsecret' | base64 -w0)" || return 1
  assert_eq "$(<"$SANDBOX/helper.log")" $'ARGV:get\nSTDIN:ghcr.io'
}

test_missing_credential_helper_falls_back_to_auths_with_a_warning() {
  write_docker_config "{\"credsStore\":\"nonexistent\",\"auths\":{\"ghcr.io\":{\"auth\":\"$HUB_B64\"}}}"
  local out; out=$(in_registry do_cred ghcr.io 2>&1)
  assert_eq "$(result_of "$out")" "$HUB_B64" || return 1
  [[ $out == *"docker-credential-nonexistent is not installed"* ]] || { fail "no warning: $out"; return 1; }
}

test_identity_tokens_from_helpers_are_not_used() {
  fake_helper tok '<token>' sometoken
  write_docker_config '{"credHelpers":{"ghcr.io":"tok"}}'
  local out; out=$(in_registry do_cred ghcr.io 2>&1)
  assert_eq "$(result_of "$out")" "" || return 1
  [[ $out == *"identity tokens are not supported"* ]] || { fail "no warning: $out"; return 1; }
}

test_invalid_helper_names_are_never_executed() {
  write_docker_config '{"credHelpers":{"ghcr.io":"../../bin/evil; touch PWNED"}}'
  local out; out=$(cd "$SANDBOX" && in_registry do_cred ghcr.io 2>&1)
  assert_eq "$(result_of "$out")" "" || return 1
  [[ ! -e $SANDBOX/PWNED ]] || { fail "helper name was executed"; return 1; }
}

test_malformed_docker_config_is_ignored_with_a_warning() {
  write_docker_config 'this is not json'
  local out; out=$(in_registry do_cred docker.io 2>&1)
  assert_eq "$(result_of "$out")" "" || return 1
  [[ $out == *"is not valid JSON; ignoring it"* ]] || { fail "no warning: $out"; return 1; }
}

test_malformed_auth_entries_are_ignored() {
  write_docker_config '{"auths":{"ghcr.io":{"auth":"bm9jb2xvbg=="},"quay.io":{"auth":"not base64!"}}}'
  assert_eq "$(result_of "$(in_registry do_cred ghcr.io 2>/dev/null)")" "" || return 1
  assert_eq "$(result_of "$(in_registry do_cred quay.io 2>/dev/null)")" ""
}

test_docker_config_owned_by_another_user_is_ignored() {
  [[ $EUID -eq 0 ]] || return 77
  write_docker_config "{\"auths\":{\"ghcr.io\":{\"auth\":\"$HUB_B64\"}}}"
  chown 65534 "$SANDBOX/.docker/config.json"
  local out; out=$(in_registry do_cred ghcr.io 2>&1)
  assert_eq "$(result_of "$out")" "" || return 1
  [[ $out == *"not owned by the current user"* ]] || { fail "no warning: $out"; return 1; }
}

test_run_warns_about_a_group_readable_docker_config() {
  write_docker_config '{"auths":{}}' 640
  use_base_config
  run_script
  assert_rc 0 && assert_err_has "should not be accessible by group or others"
}

test_new_dependencies_are_checked() {
  use_base_config
  rm "$SANDBOX/bin/sleep" "$SANDBOX/bin/base64" "$SANDBOX/bin/timeout"
  run_script
  assert_rc 2 && assert_err_has "sleep" && assert_err_has "base64" && assert_err_has "timeout"
}

# =============================================================================
# Stage 5: image store detection and remote manifest resolution
# =============================================================================

HEX() { printf '%064x' "$1"; }
dg() { printf 'sha256:%s' "$(HEX "$1")"; }
fhash() { local o; o=$(sha256sum "$1"); printf 'sha256:%s' "${o%% *}"; }
mkey() { ckey "https://$HUB_API/v2/$1/manifests/$2"; }   # mkey REPO REFERENCE

# mk_manifest NAME CONFIG_DIGEST: write an OCI image manifest; print its digest.
mk_manifest() {
  mkdir -p "$SANDBOX/mf"
  printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"%s","size":1234},"layers":[{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"%s","size":99}]}\n' \
    "$2" "$(dg 7)" >"$SANDBOX/mf/$1.json"
  fhash "$SANDBOX/mf/$1.json"
}

# mk_index NAME ENTRY...   ENTRY = DIGEST|OS|ARCH|VARIANT|REFTYPE (last two optional)
# Writes an OCI image index (or, with INDEX_MEDIATYPE set, another media type).
mk_index() {
  local name=$1 entry first=true out d os arch var rt
  shift
  mkdir -p "$SANDBOX/mf"
  out='{"schemaVersion":2,"mediaType":"'${INDEX_MEDIATYPE:-application/vnd.oci.image.index.v1+json}'","manifests":['
  for entry in "$@"; do
    IFS='|' read -r d os arch var rt <<<"$entry"
    if [[ $first == false ]]; then out+=,; fi
    first=false
    out+='{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"'$d'","size":600'
    if [[ -n $os ]]; then
      out+=',"platform":{"os":"'$os'","architecture":"'$arch'"'
      if [[ -n $var ]]; then out+=',"variant":"'$var'"'; fi
      out+='}'
    fi
    if [[ -n $rt ]]; then out+=',"annotations":{"vnd.docker.reference.type":"'$rt'"}'; fi
    out+='}'
  done
  out+=']}'
  printf '%s\n' "$out" >"$SANDBOX/mf/$name.json"
  fhash "$SANDBOX/mf/$name.json"
}

# serve_get KEYBASE FILE [nohdr]: a GET fixture serving FILE (with its digest header).
serve_get() {
  if [[ ${3:-} == nohdr ]]; then cfx_resp "$1.GET" 200; else cfx_resp "$1.GET" 200 "Docker-Content-Digest: $(fhash "$2")"; fi
  cp "$2" "$CFX/$1.GET.body"
}

# Scenario helpers; they run inside in_registry, after the script was sourced.
setc() {   # setc ID IMAGE_REF OS ARCH [VARIANT]
  local id=$1
  parse_image_reference "$2" || return 1
  C_NORM_REF[$id]=$REF_CANON; C_API_HOST[$id]=$REF_API_HOST; C_REGISTRY[$id]=$REF_REGISTRY
  C_REPOSITORY[$id]=$REF_REPOSITORY; C_TAG[$id]=$REF_TAG
  C_OS[$id]=$3; C_ARCH[$id]=$4; C_VARIANT[$id]=${5:-}; C_NAME[$id]=$id
}
show_top() { if resolve_top_digest "$1"; then printf 'RESULT:ok|%s\n' "${C_REMOTE_TOP[$1]}"; else printf 'RESULT:err|%s\n' "$LAST_ERROR"; fi; }
show_platform() { if resolve_platform "$1"; then printf 'RESULT:ok|%s|%s\n' "${C_REMOTE_PLATFORM[$1]}" "${C_REMOTE_CONFIG[$1]}"; else printf 'RESULT:err|%s\n' "$LAST_ERROR"; fi; }
results_of() { local l; while IFS= read -r l; do if [[ $l == RESULT:* ]]; then printf '%s\n' "${l#RESULT:}"; fi; done <<<"$1"; }

sc_top()            { setc c1 pihole/pihole:latest linux arm64 v8; show_top c1; }
sc_top_two()        { setc c1 pihole/pihole:latest linux arm64 v8; setc c2 pihole/pihole:latest linux arm64 v8; show_top c1; show_top c2; }
sc_arm64()          { setc c1 pihole/pihole:latest linux arm64 v8; show_platform c1; }
sc_arm64_twice()    { setc c1 pihole/pihole:latest linux arm64 v8; setc c2 pihole/pihole:latest linux arm64 "";  setc c3 pihole/pihole:latest linux amd64 ""; show_platform c1; show_platform c2; show_platform c3; }
sc_riscv()          { setc c1 pihole/pihole:latest linux riscv64 ""; show_platform c1; show_platform c1; }

test_normalize_platform_table() {
  local got
  got=$( ( export LC_ALL=C; source "$SCRIPT"
    n() { normalize_platform "$@"; printf '%s/%s/%s;' "$NP_OS" "$NP_ARCH" "$NP_VARIANT"; }
    n linux amd64 ""; n linux x86_64 ""; n linux amd64 v1; n linux arm64 ""; n linux arm64 v8; n linux aarch64 v8
    n linux arm ""; n linux arm v7; n linux arm 7; n linux arm v6; n linux armhf ""; n linux armel ""
    n LINUX Arm64 V8; n windows amd64 ""; n linux i386 ""; n linux 386 "" ) )
  assert_eq "$got" 'linux/amd64/;linux/amd64/;linux/amd64/;linux/arm64/;linux/arm64/;linux/arm64/;linux/arm/v7;linux/arm/v7;linux/arm/v7;linux/arm/v6;linux/arm/v7;linux/arm/v6;linux/arm64/;windows/amd64/;linux/386/;linux/386/;'
}

test_sha256_of_hashes_the_raw_bytes() {
  printf 'no trailing newline' >"$SANDBOX/a.bin"
  printf 'crlf\r\nline\r\n' >"$SANDBOX/b.bin"
  local got ea eb
  ea=$(sha256sum "$SANDBOX/a.bin"); eb=$(sha256sum "$SANDBOX/b.bin")
  got=$( ( export LC_ALL=C; source "$SCRIPT"; sha256_of "$SANDBOX/a.bin"; printf '|'; sha256_of "$SANDBOX/b.bin" ) )
  assert_eq "$got" "sha256:${ea%% *}|sha256:${eb%% *}"
}

test_manifest_classification() {
  local cfg; cfg=$(dg 5)
  mk_manifest m "$cfg" >/dev/null
  mk_index oci_index "$(dg 1)|linux|amd64|" >/dev/null
  INDEX_MEDIATYPE=application/vnd.docker.distribution.manifest.list.v2+json mk_index docker_list "$(dg 1)|linux|amd64|" >/dev/null
  # a manifest without a declared mediaType, and a Docker schema 2 manifest
  printf '{"schemaVersion":2,"config":{"digest":"%s"},"layers":[]}\n' "$cfg" >"$SANDBOX/mf/nomedia.json"
  printf '{"schemaVersion":2,"mediaType":"application/vnd.docker.distribution.manifest.v2+json","config":{"mediaType":"application/vnd.docker.container.image.v1+json","digest":"%s"},"layers":[]}\n' "$cfg" >"$SANDBOX/mf/dockerv2.json"
  printf '{"schemaVersion":1,"name":"x","tag":"y","fsLayers":[]}\n' >"$SANDBOX/mf/schema1.json"
  printf '{"schemaVersion":2,"manifests":[]}\n' >"$SANDBOX/mf/emptyindex.json"
  printf 'not json\n' >"$SANDBOX/mf/garbage.json"
  local got
  got=$( ( export LC_ALL=C PATH="$SANDBOX/bin:$PATH"; source "$SCRIPT"
    c() { if classify_manifest "$SANDBOX/mf/$1.json"; then printf '%s:%s:%s;' "$MANIFEST_KIND" "$MANIFEST_COUNT" "${MANIFEST_CONFIG:+cfg}"; else printf 'ERR;'; fi; }
    c m; c oci_index; c docker_list; c nomedia; c dockerv2; c schema1; c emptyindex; c garbage ) 2>/dev/null )
  assert_eq "$got" 'manifest:0:cfg;index:1:;index:1:;manifest:0:cfg;manifest:0:cfg;ERR;ERR;ERR;'
}

test_image_store_detection() {
  local got
  detect() { ( unset DOCKER_CONFIG; export PATH="$SANDBOX/bin" LC_ALL=C TMPDIR="$SANDBOX/tmp" MOCK_LOG="$SANDBOX/mock.log" MOCK_DOCKER_DIR="$FX"
               source "$SCRIPT"; create_workdir; detect_image_store 2>&1; printf 'STORE:%s' "$IMAGE_STORE" ); }
  echo '[["driver-type","io.containerd.snapshotter.v1"]]' >"$FX/info.out"
  got=$(detect); [[ $got == *"Docker image store: containerd"* && $got == *STORE:containerd ]] || { fail "containerd: $got"; return 1; }
  echo '[["Backing Filesystem","extfs"],["Supports d_type","true"],["Native Overlay Diff","true"]]' >"$FX/info.out"
  got=$(detect); [[ $got == *STORE:classic ]] || { fail "classic: $got"; return 1; }
  echo 'null' >"$FX/info.out"
  got=$(detect); [[ $got == *STORE:unknown ]] || { fail "null: $got"; return 1; }
  echo 1 >"$FX/info.rc"; echo "Cannot connect to the Docker daemon" >"$FX/info.err"
  got=$(detect); [[ $got == *"Cannot determine the Docker image store"* && $got == *STORE:unknown ]] || { fail "failing: $got"; return 1; }
}

test_oversized_or_malformed_indexes_are_rejected_without_crashing() {
  local i entries=()
  for (( i = 1; i <= 300; i++ )); do entries+=("$(dg "$i")|linux|amd64|"); done
  mk_index big "${entries[@]}" >/dev/null
  printf '{"schemaVersion":2,"manifests":"not an array"}\n' >"$SANDBOX/mf/str.json"
  printf '{"schemaVersion":2,"manifests":{"a":1}}\n' >"$SANDBOX/mf/obj.json"
  local got
  got=$( ( export LC_ALL=C PATH="$SANDBOX/bin:$PATH"; source "$SCRIPT"
    for f in big str obj; do
      if classify_manifest "$SANDBOX/mf/$f.json"; then printf '%s:%s;' "$MANIFEST_KIND" "$MANIFEST_COUNT"; else printf 'ERR(%s);' "$LAST_ERROR"; fi
    done ) 2>/dev/null )
  [[ $got == "ERR(image index has too many entries (300; the limit is 256));"* ]] || { fail "got: $got"; return 1; }
}

# --- platform selection ---------------------------------------------------------------

select_with() {   # select_with INDEX_NAME OS ARCH VARIANT -> RESULT line
  ( export LC_ALL=C PATH="$SANDBOX/bin:$PATH"; source "$SCRIPT"
    declare -A C_OS=() C_ARCH=() C_VARIANT=()
    C_OS[x]=$2; C_ARCH[x]=$3; C_VARIANT[x]=$4
    local n; n=$(jq -r '.manifests // [] | length' "$SANDBOX/mf/$1.json")
    if select_platform_descriptor x "$SANDBOX/mf/$1.json" "$n"; then printf '%s' "$SELECTED_DIGEST"; else printf 'ERR:%s' "$LAST_ERROR"; fi )
}

test_platform_selection_ignores_attestations_and_normalizes_variants() {
  local A B C
  A=$(dg 11) B=$(dg 12) C=$(dg 13)
  mk_index idx "$A|linux|amd64|" "$(dg 90)|unknown|unknown||attestation-manifest" "$B|linux|arm|v7" \
    "$(dg 91)|unknown|unknown||attestation-manifest" "$C|linux|arm64|" "$(dg 92)|linux|arm64||attestation-manifest" >/dev/null
  assert_eq "$(select_with idx linux arm64 v8)" "$C" || return 1     # local v8, remote no variant
  assert_eq "$(select_with idx linux arm64 "")" "$C" || return 1
  assert_eq "$(select_with idx linux aarch64 v8)" "$C" || return 1
  assert_eq "$(select_with idx linux amd64 "")" "$A" || return 1
  assert_eq "$(select_with idx linux arm v7)" "$B" || return 1
  assert_eq "$(select_with idx linux arm "")" "$B"                   # absent arm variant means v7
}

test_platform_selection_distinguishes_arm_variants() {
  mk_index idx "$(dg 21)|linux|arm|v6" "$(dg 22)|linux|arm|v7" "$(dg 23)|linux|arm64|v8" >/dev/null
  assert_eq "$(select_with idx linux arm v6)" "$(dg 21)" || return 1
  assert_eq "$(select_with idx linux arm v7)" "$(dg 22)" || return 1
  assert_eq "$(select_with idx linux arm64 "")" "$(dg 23)"            # remote v8 equals no variant
}

test_platform_selection_without_a_match_fails_clearly() {
  mk_index idx "$(dg 31)|linux|amd64|" "$(dg 90)|unknown|unknown||attestation-manifest" >/dev/null
  assert_eq "$(select_with idx linux arm64 v8)" "ERR:the registry has no image for platform linux/arm64" || return 1
  assert_eq "$(select_with idx windows amd64 "")" "ERR:the registry has no image for platform windows/amd64"
}

test_platform_selection_ambiguity_is_an_error_but_duplicates_are_not() {
  mk_index amb "$(dg 41)|linux|arm64|" "$(dg 42)|linux|arm64|v8" >/dev/null
  assert_eq "$(select_with amb linux arm64 v8)" "ERR:ambiguous platform selection: 2 different images match linux/arm64" || return 1
  mk_index dup "$(dg 43)|linux|arm64|" "$(dg 43)|linux|arm64|v8" >/dev/null
  assert_eq "$(select_with dup linux arm64 v8)" "$(dg 43)"
}

# --- requests -------------------------------------------------------------------------

test_head_provides_the_top_digest_with_a_single_request() {
  cfx_resp "$(mkey pihole/pihole latest).HEAD" 200 "Docker-Content-Digest: $(dg 51)"
  local out; out=$(in_registry sc_top 2>&1)
  assert_eq "$(results_of "$out")" "ok|$(dg 51)" || return 1
  assert_eq "$(request_count)" 1
}

test_head_without_a_digest_header_falls_back_to_get_and_hashes_the_raw_body() {
  mk_manifest m "$(dg 52)" >/dev/null
  cfx_resp "$(mkey pihole/pihole latest).HEAD" 200
  serve_get "$(mkey pihole/pihole latest)" "$SANDBOX/mf/m.json" nohdr
  local out; out=$(in_registry sc_top 2>&1)
  assert_eq "$(results_of "$out")" "ok|$(fhash "$SANDBOX/mf/m.json")" || return 1
  assert_eq "$(request_count)" 2
}

test_head_not_supported_falls_back_to_get() {
  mk_manifest m "$(dg 53)" >/dev/null
  cfx_resp "$(mkey pihole/pihole latest).HEAD" 405
  serve_get "$(mkey pihole/pihole latest)" "$SANDBOX/mf/m.json"
  local out; out=$(in_registry sc_top 2>&1)
  assert_eq "$(results_of "$out")" "ok|$(fhash "$SANDBOX/mf/m.json")"
}

test_other_head_failures_do_not_fall_back_and_are_cached() {
  cfx_resp "$(mkey pihole/pihole latest).HEAD" 404
  local out; out=$(in_registry sc_top_two 2>&1)
  local -a r; mapfile -t r < <(results_of "$out")
  [[ ${r[0]} == "err|registry returned HTTP 404 (not found) for $HUB_API/v2/pihole/pihole/manifests/latest" ]] || { fail "got: $out"; return 1; }
  assert_eq "${r[1]}" "${r[0]}" || return 1
  assert_eq "$(request_count)" 1
}

test_the_top_digest_is_requested_once_per_reference() {
  cfx_resp "$(mkey pihole/pihole latest).HEAD" 200 "Docker-Content-Digest: $(dg 54)"
  local out; out=$(in_registry sc_top_two 2>&1)
  local -a r; mapfile -t r < <(results_of "$out")
  assert_eq "${r[0]}" "ok|$(dg 54)" || return 1
  assert_eq "${r[1]}" "ok|$(dg 54)" || return 1
  assert_eq "$(request_count)" 1
}

test_manifest_digest_header_must_match_the_body() {
  mk_manifest m "$(dg 55)" >/dev/null
  cfx_resp "$(mkey pihole/pihole latest).HEAD" 405
  cfx_resp "$(mkey pihole/pihole latest).GET" 200 "Docker-Content-Digest: $(dg 999)"
  cp "$SANDBOX/mf/m.json" "$CFX/$(mkey pihole/pihole latest).GET.body"
  local out; out=$(in_registry sc_top 2>&1)
  assert_eq "$(results_of "$out")" "err|the Docker-Content-Digest header does not match the manifest content"
}

test_manifest_fetched_by_digest_must_hash_to_that_digest() {
  local arm64 idx
  arm64=$(mk_manifest arm64 "$(dg 61)")
  idx=$(mk_index top "$arm64|linux|arm64|")
  serve_get "$(mkey pihole/pihole latest)" "$SANDBOX/mf/top.json"
  mk_manifest other "$(dg 62)" >/dev/null              # different content, served under arm64's digest
  cfx_resp "$(mkey pihole/pihole "$arm64").GET" 200
  cp "$SANDBOX/mf/other.json" "$CFX/$(mkey pihole/pihole "$arm64").GET.body"
  local out; out=$(in_registry sc_arm64 2>&1)
  assert_eq "$(results_of "$out")" "err|the manifest returned for $arm64 does not match that digest"
}

test_empty_and_oversized_manifests_are_rejected() {
  cfx_resp "$(mkey pihole/pihole latest).HEAD" 405
  cfx_resp "$(mkey pihole/pihole latest).GET" 200
  : >"$CFX/$(mkey pihole/pihole latest).GET.body"
  local out; out=$(in_registry sc_top 2>&1)
  [[ $(results_of "$out") == "err|registry returned an empty manifest"* ]] || { fail "empty: $out"; return 1; }

  yes "$(printf 'a%.0s' {1..99})" | head -n 43000 >"$CFX/$(mkey pihole/pihole latest).GET.body"
  out=$(in_registry sc_top 2>&1)
  [[ $(results_of "$out") == "err|manifest for latest is unreasonably large"* ]] || { fail "large: $out"; return 1; }
}

test_platform_resolution_through_an_image_index() {
  local arm64 amd64
  amd64=$(mk_manifest amd64 "$(dg 72)"); arm64=$(mk_manifest arm64 "$(dg 71)")
  mk_index top "$amd64|linux|amd64|" "$(dg 90)|unknown|unknown||attestation-manifest" "$arm64|linux|arm64|" >/dev/null
  serve_get "$(mkey pihole/pihole latest)" "$SANDBOX/mf/top.json"
  serve_get "$(mkey pihole/pihole "$arm64")" "$SANDBOX/mf/arm64.json"
  local out; out=$(in_registry sc_arm64 2>&1)
  assert_eq "$(results_of "$out")" "ok|$arm64|$(dg 71)" || return 1
  local -a reqs; mapfile -t reqs < <(requests)
  assert_eq "${#reqs[@]}" 2 || return 1
  assert_eq "${reqs[0]}" "curl-request: GET https://$HUB_API/v2/pihole/pihole/manifests/latest auth=none" || return 1
  assert_eq "${reqs[1]}" "curl-request: GET https://$HUB_API/v2/pihole/pihole/manifests/$arm64 auth=none"
}

test_docker_manifest_list_is_handled_like_an_oci_index() {
  local arm64; arm64=$(mk_manifest arm64 "$(dg 73)")
  INDEX_MEDIATYPE=application/vnd.docker.distribution.manifest.list.v2+json mk_index top "$arm64|linux|arm64|v8" >/dev/null
  serve_get "$(mkey pihole/pihole latest)" "$SANDBOX/mf/top.json"
  serve_get "$(mkey pihole/pihole "$arm64")" "$SANDBOX/mf/arm64.json"
  local out; out=$(in_registry sc_arm64 2>&1)
  assert_eq "$(results_of "$out")" "ok|$arm64|$(dg 73)"
}

test_single_platform_manifest_is_its_own_platform_manifest() {
  local top; top=$(mk_manifest single "$(dg 74)")
  serve_get "$(mkey pihole/pihole latest)" "$SANDBOX/mf/single.json"
  local out; out=$(in_registry sc_arm64 2>&1)
  assert_eq "$(results_of "$out")" "ok|$top|$(dg 74)" || return 1
  assert_eq "$(request_count)" 1
}

test_platform_results_are_cached_per_reference_and_platform() {
  local arm64 amd64
  amd64=$(mk_manifest amd64 "$(dg 76)"); arm64=$(mk_manifest arm64 "$(dg 75)")
  mk_index top "$amd64|linux|amd64|" "$arm64|linux|arm64|" >/dev/null
  serve_get "$(mkey pihole/pihole latest)" "$SANDBOX/mf/top.json"
  serve_get "$(mkey pihole/pihole "$arm64")" "$SANDBOX/mf/arm64.json"
  serve_get "$(mkey pihole/pihole "$amd64")" "$SANDBOX/mf/amd64.json"
  local out; out=$(in_registry sc_arm64_twice 2>&1)
  local -a r; mapfile -t r < <(results_of "$out")
  assert_eq "${r[0]}" "ok|$arm64|$(dg 75)" || return 1
  assert_eq "${r[1]}" "ok|$arm64|$(dg 75)" || return 1      # arm64 with no variant: same platform, from the cache
  assert_eq "${r[2]}" "ok|$amd64|$(dg 76)" || return 1
  assert_eq "$(request_count)" 3                             # top manifest + arm64 + amd64, each once
}

test_platform_failures_are_cached() {
  local amd64; amd64=$(mk_manifest amd64 "$(dg 77)")
  mk_index top "$amd64|linux|amd64|" >/dev/null
  serve_get "$(mkey pihole/pihole latest)" "$SANDBOX/mf/top.json"
  local out; out=$(in_registry sc_riscv 2>&1)
  local -a r; mapfile -t r < <(results_of "$out")
  assert_eq "${r[0]}" "err|the registry has no image for platform linux/riscv64" || return 1
  assert_eq "${r[1]}" "${r[0]}" || return 1
  assert_eq "$(request_count)" 1
}

test_an_index_entry_that_is_itself_an_index_is_rejected() {
  local nested; nested=$(mk_index nested "$(dg 78)|linux|arm64|")
  mk_index top "$nested|linux|arm64|" >/dev/null
  serve_get "$(mkey pihole/pihole latest)" "$SANDBOX/mf/top.json"
  serve_get "$(mkey pihole/pihole "$nested")" "$SANDBOX/mf/nested.json"
  local out; out=$(in_registry sc_arm64 2>&1)
  assert_eq "$(results_of "$out")" "err|the entry selected from the image index is not an image manifest"
}

# --- the main flow --------------------------------------------------------------------

test_run_records_the_docker_image_store() {
  fx_pi; use_base_config
  run_script; assert_rc 0 && assert_err_has "Docker image store: containerd" || return 1
  echo '[["Backing Filesystem","extfs"]]' >"$FX/info.out"
  run_script; assert_rc 0 && assert_err_has "Docker image store: classic"
}

test_run_continues_when_docker_info_fails() {
  fx_pi; use_base_config
  echo 1 >"$FX/info.rc"; echo "daemon unreachable" >"$FX/info.err"
  run_script
  assert_rc 0 && assert_err_has "Cannot determine the Docker image store"
}

test_registry_failure_for_one_image_does_not_affect_the_other() {
  fx_pi; use_base_config
  cfx_resp "$(ckey https://registry-1.docker.io/v2/swissmakers/fail2ban-ui/manifests/latest).HEAD" 404
  run_script
  assert_rc 1 && assert_err_has "Container fail2ban-ui: registry returned HTTP 404" &&
    assert_err_has "Containers: 2 discovered, 1 up to date, 0 updates available, 0 skipped, 1 failed"
}

test_one_head_request_per_unique_reference_in_a_run() {
  fx_pi; use_base_config
  fx_add_container web1 pihole/pihole:latest "$PIHOLE_IMG" null
  fx_add_container web2 pihole/pihole:latest "$PIHOLE_IMG" null
  run_script
  assert_rc 0 || return 1
  assert_eq "$(request_count)" 2          # pihole/pihole:latest once for three containers, plus fail2ban-ui
}

test_skipped_containers_cause_no_registry_requests() {
  fx_add_container pinned "nginx@$D64" "$PIHOLE_IMG" null
  fx_add_container local-build myapp:dev "$PIHOLE_IMG" null
  fx_add_image "$PIHOLE_IMG" linux arm64 "" null
  use_base_config
  run_script
  assert_rc 0 || return 1
  assert_eq "$(request_count)" 0
}

# =============================================================================
# Stage 6: image comparison
# =============================================================================

# Registry side: an index with an arm64 entry, served on the Docker Hub test host.
# Sets R_TOP (top-level digest), R_ARM64 (platform manifest digest), R_CFG (its config digest).
fx_remote_index() {
  local amd64
  R_CFG=$(dg 801)
  R_ARM64=$(mk_manifest arm64 "$R_CFG"); amd64=$(mk_manifest amd64 "$(dg 802)")
  R_TOP=$(mk_index top "$amd64|linux|amd64|" "$(dg 90)|unknown|unknown||attestation-manifest" "$R_ARM64|linux|arm64|")
  cfx_resp "$(mkey pihole/pihole latest).HEAD" 200 "Docker-Content-Digest: $R_TOP"
  serve_get "$(mkey pihole/pihole latest)" "$SANDBOX/mf/top.json"
  serve_get "$(mkey pihole/pihole "$R_ARM64")" "$SANDBOX/mf/arm64.json"
}

# Scenario: one container; inputs come from the variables T_REPO, T_ID, T_LABEL, T_STORE, T_PLATFORM_ARCH.
sc_cmp() {
  RES_STATUS[$1]=PENDING
  if resolve_top_digest "$1"; then
    compare_container "$1"
  else
    RES_STATUS[$1]=CHECK_FAILED; RES_REASON[$1]=$LAST_ERROR
  fi
  printf 'RESULT:%s|%s|%s|%s|%s\n' "${RES_STATUS[$1]}" "${RES_BASIS[$1]:-}" "${RES_LOCAL[$1]:-}" "${RES_REMOTE[$1]:-}" "${RES_REASON[$1]}"
}
sc_compare() {
  setc c1 pihole/pihole:latest linux "${T_ARCH:-arm64}" "${T_VARIANT-v8}"
  C_REPO_DIGESTS[c1]=${T_REPO:-}
  C_IMAGE_ID[c1]=${T_ID:-$(dg 1)}
  C_COMPOSE_IMAGE[c1]=${T_LABEL:-}
  IMAGE_STORE=${T_STORE:-containerd}
  sc_cmp c1
}

compare() { local out; out=$(in_registry sc_compare 2>&1); results_of "$out"; }
parts() { IFS='|' read -r P_STATUS P_BASIS P_LOCAL P_REMOTE P_REASON <<<"$1"; }

test_layer1_matching_repo_digest_means_up_to_date_with_one_request() {
  fx_remote_index
  T_REPO="pihole/pihole@$R_TOP"; T_STORE=containerd
  parts "$(compare)"
  assert_eq "$P_STATUS|$P_BASIS|$P_LOCAL" "UP_TO_DATE|digest|$R_TOP" || return 1
  assert_eq "$(request_count)" 1
}

test_layer1_is_independent_of_the_image_store() {
  fx_remote_index
  T_REPO="pihole/pihole@$R_TOP"
  local store
  for store in classic containerd unknown; do
    rm -f "$CFX"/.count.* "$SANDBOX/mock.log"
    T_STORE=$store; parts "$(compare)"
    assert_eq "$P_STATUS|$P_BASIS" "UP_TO_DATE|digest" || return 1
    assert_eq "$(request_count)" 1 || return 1
  done
}

test_layer1_finds_a_match_among_several_repo_digests() {
  fx_remote_index
  T_REPO="pihole/pihole@$(dg 5) pihole/pihole@$R_TOP"
  parts "$(compare)"
  assert_eq "$P_STATUS|$P_BASIS" "UP_TO_DATE|digest"
}

test_layer1_ignores_digests_recorded_for_another_repository() {
  fx_remote_index
  T_REPO="other/image@$R_TOP"; T_LABEL=""
  parts "$(compare)"
  assert_eq "$P_STATUS|$P_BASIS" "UPDATE_AVAILABLE|index" || return 1
  assert_eq "$(request_count)" 3
}

test_containerd_label_equal_to_the_platform_manifest_means_up_to_date() {
  fx_remote_index
  T_REPO="pihole/pihole@$(dg 5)"; T_LABEL=$R_ARM64
  parts "$(compare)"
  assert_eq "$P_STATUS|$P_BASIS|$P_LOCAL|$P_REMOTE" "UP_TO_DATE|platform|$R_ARM64|$R_ARM64" || return 1
  assert_eq "$(request_count)" 3                 # HEAD, top manifest, platform manifest
}

test_containerd_label_equal_to_the_config_digest_also_means_up_to_date() {
  fx_remote_index
  T_REPO="pihole/pihole@$(dg 5)"; T_LABEL=$R_CFG
  parts "$(compare)"
  assert_eq "$P_STATUS|$P_BASIS" "UP_TO_DATE|platform"
}

test_containerd_label_that_differs_means_a_precise_update() {
  fx_remote_index
  T_REPO="pihole/pihole@$(dg 5)"; T_LABEL=$(dg 6)
  parts "$(compare)"
  assert_eq "$P_STATUS|$P_BASIS|$P_LOCAL|$P_REMOTE" "UPDATE_AVAILABLE|platform|$(dg 6)|$R_ARM64" || return 1
  assert_eq "$P_REASON" "a different image is published for this platform"
}

test_containerd_without_a_label_is_a_coarse_update() {
  fx_remote_index
  T_REPO="pihole/pihole@$(dg 5)"; T_LABEL=""
  parts "$(compare)"
  assert_eq "$P_STATUS|$P_BASIS|$P_LOCAL|$P_REMOTE" "UPDATE_AVAILABLE|index|$(dg 5)|$R_TOP" || return 1
  [[ $P_REASON == *"may be unchanged"* ]] || { fail "reason: $P_REASON"; return 1; }
}

test_an_invalid_label_is_ignored() {
  fx_remote_index
  T_REPO="pihole/pihole@$(dg 5)"; T_LABEL="not-a-digest"
  parts "$(compare)"
  assert_eq "$P_STATUS|$P_BASIS" "UPDATE_AVAILABLE|index"
}

test_a_label_can_only_confirm_never_cause_an_update_on_its_own() {
  # label differs, but layer 1 already proved the image is current
  fx_remote_index
  T_REPO="pihole/pihole@$R_TOP"; T_LABEL=$(dg 6)
  parts "$(compare)"
  assert_eq "$P_STATUS|$P_BASIS" "UP_TO_DATE|digest"
}

test_classic_store_compares_the_config_digest_with_the_image_id() {
  fx_remote_index
  T_STORE=classic; T_REPO="pihole/pihole@$(dg 5)"
  T_ID=$R_CFG; parts "$(compare)"
  assert_eq "$P_STATUS|$P_BASIS|$P_LOCAL|$P_REMOTE" "UP_TO_DATE|config|$R_CFG|$R_CFG" || return 1
  T_ID=$(dg 3); parts "$(compare)"
  assert_eq "$P_STATUS|$P_BASIS|$P_LOCAL|$P_REMOTE" "UPDATE_AVAILABLE|config|$(dg 3)|$R_CFG"
}

test_unknown_store_only_a_matching_label_can_prove_up_to_date() {
  fx_remote_index
  T_STORE=unknown; T_REPO="pihole/pihole@$(dg 5)"
  T_LABEL=""; parts "$(compare)"
  assert_eq "$P_STATUS" CHECK_FAILED || return 1
  [[ $P_REASON == *"image store could not be determined"* ]] || { fail "reason: $P_REASON"; return 1; }
  T_LABEL=$(dg 6); parts "$(compare)"
  assert_eq "$P_STATUS" CHECK_FAILED || return 1
  T_LABEL=$R_ARM64; parts "$(compare)"
  assert_eq "$P_STATUS|$P_BASIS" "UP_TO_DATE|platform"
}

test_a_platform_the_registry_does_not_have_is_a_check_failure() {
  fx_remote_index
  T_REPO="pihole/pihole@$(dg 5)"; T_ARCH=riscv64; T_VARIANT=""
  parts "$(compare)"
  assert_eq "$P_STATUS" CHECK_FAILED || return 1
  [[ $P_REASON == *"no image for platform linux/riscv64"* ]] || { fail "reason: $P_REASON"; return 1; }
  T_ARCH=arm64; T_VARIANT=v8
}

test_a_registry_failure_in_step_one_is_a_check_failure() {
  cfx_resp "$(mkey pihole/pihole latest).HEAD" 404
  T_REPO="pihole/pihole@$(dg 5)"
  parts "$(compare)"
  assert_eq "$P_STATUS" CHECK_FAILED || return 1
  [[ $P_REASON == "registry returned HTTP 404"* ]] || { fail "reason: $P_REASON"; return 1; }
}

test_a_single_platform_remote_manifest_is_compared_as_the_platform_image() {
  local single; single=$(mk_manifest single "$(dg 811)")
  cfx_resp "$(mkey pihole/pihole latest).HEAD" 200 "Docker-Content-Digest: $single"
  serve_get "$(mkey pihole/pihole latest)" "$SANDBOX/mf/single.json"
  T_REPO="pihole/pihole@$(dg 5)"
  T_LABEL=$single; parts "$(compare)"
  assert_eq "$P_STATUS|$P_BASIS" "UP_TO_DATE|platform" || return 1
  T_LABEL=$(dg 6); parts "$(compare)"
  assert_eq "$P_STATUS|$P_BASIS|$P_REMOTE" "UPDATE_AVAILABLE|platform|$single"
  T_LABEL=""
}

# --- the main flow ------------------------------------------------------------------

test_run_with_the_pi_data_reports_everything_up_to_date() {
  fx_pi; use_base_config
  run_script
  assert_rc 0 && assert_err_has "2 up to date, 0 updates available" || return 1
  assert_err_lacks "update available for"
}

test_run_reports_updates_without_failing_and_confirms_unchanged_platform_images() {
  # Both tags were republished (new top-level digests). For pihole the platform
  # image is unchanged (its Compose label equals the registry's arm64 entry);
  # for fail2ban-ui it differs.
  fx_remote_index
  local pihole_labels f2b_labels
  pihole_labels='{"com.docker.compose.image":"'$R_ARM64'","com.docker.compose.project":"pi-hole"}'
  f2b_labels='{"com.docker.compose.image":"'$F2B_CFG'","com.docker.compose.project":"fail2ban-ui"}'
  fx_add_container pihole pihole/pihole:latest "$PIHOLE_IMG" "$pihole_labels"
  fx_add_container fail2ban-ui swissmakers/fail2ban-ui:latest "$F2B_IMG" "$f2b_labels"
  fx_add_image "$PIHOLE_IMG" linux arm64 "" "[\"pihole/pihole@$PIHOLE_IMG\"]"
  fx_add_image "$F2B_IMG" linux arm64 v8 "[\"swissmakers/fail2ban-ui@$F2B_IMG\"]"
  # fail2ban-ui: new index too, with an arm64 image that differs from its label
  local f2b_arm64 f2b_idx
  f2b_arm64=$(mk_manifest f2b "$(dg 821)")
  f2b_idx=$(mk_index f2btop "$f2b_arm64|linux|arm64|v8")
  cfx_resp "$(mkey swissmakers/fail2ban-ui latest).HEAD" 200 "Docker-Content-Digest: $f2b_idx"
  serve_get "$(mkey swissmakers/fail2ban-ui latest)" "$SANDBOX/mf/f2btop.json"
  serve_get "$(mkey swissmakers/fail2ban-ui "$f2b_arm64")" "$SANDBOX/mf/f2b.json"
  use_base_config
  run_script
  assert_rc 0 || return 1                                     # updates are not failures
  assert_err_has "Containers: 2 discovered, 1 up to date, 1 updates available, 0 skipped, 0 failed" || return 1
  assert_err_has "Container fail2ban-ui: update available for swissmakers/fail2ban-ui:latest: a different image is published for this platform" || return 1
  assert_err_lacks "Container pihole: update available"
}

test_run_exits_1_when_a_platform_cannot_be_resolved_even_if_others_have_updates() {
  fx_remote_index
  fx_add_container pihole pihole/pihole:latest "$PIHOLE_IMG" '{"com.docker.compose.image":"'$(dg 6)'"}'
  fx_add_container fail2ban-ui swissmakers/fail2ban-ui:latest "$F2B_IMG" null
  fx_add_image "$PIHOLE_IMG" linux arm64 "" "[\"pihole/pihole@$PIHOLE_IMG\"]"
  fx_add_image "$F2B_IMG" linux riscv64 "" "[\"swissmakers/fail2ban-ui@$F2B_IMG\"]"
  cfx_resp "$(mkey swissmakers/fail2ban-ui latest).HEAD" 200 "Docker-Content-Digest: $(dg 830)"
  local m; m=$(mk_manifest f2b "$(dg 831)")
  mk_index f2bidx "$m|linux|amd64|" >/dev/null
  serve_get "$(mkey swissmakers/fail2ban-ui latest)" "$SANDBOX/mf/f2bidx.json"
  use_base_config
  run_script
  assert_rc 1 && assert_err_has "1 updates available" && assert_err_has "1 failed" &&
    assert_err_has "no image for platform linux/riscv64"
}

test_up_to_date_containers_need_no_manifest_downloads() {
  fx_pi; use_base_config
  run_script
  assert_rc 0 || return 1
  assert_eq "$(request_count)" 2                              # one HEAD per image, nothing else
}

# =============================================================================
# Stage 7: report generation and notification policy
# =============================================================================

# A realistic mixed situation (digests partly taken from the target Pi):
#   pihole        UP_TO_DATE        (registry digest equals the local digest)
#   fail2ban-ui   UPDATE_AVAILABLE  (a different arm64 image is published)
#   broken-app    CHECK_FAILED      (registry answers 404)
#   local-build   SKIPPED           (no registry digest recorded)
#   pinned-app    SKIPPED           (pinned to a digest)
fx_mixed() {
  fx_add_container pihole pihole/pihole:latest "$PIHOLE_IMG" "$PIHOLE_LABELS"
  fx_add_image "$PIHOLE_IMG" linux arm64 "" "[\"pihole/pihole@$PIHOLE_IMG\"]"
  cfx_resp "$(mkey pihole/pihole latest).HEAD" 200 "Docker-Content-Digest: $PIHOLE_IMG"

  fx_add_container fail2ban-ui swissmakers/fail2ban-ui:latest "$F2B_IMG" "$F2B_LABELS"
  fx_add_image "$F2B_IMG" linux arm64 v8 "[\"swissmakers/fail2ban-ui@$F2B_IMG\"]"
  F2B_NEW_ARM64=$(mk_manifest f2bnew "$(dg 851)")
  F2B_NEW_TOP=$(mk_index f2btop "$F2B_NEW_ARM64|linux|arm64|v8")
  cfx_resp "$(mkey swissmakers/fail2ban-ui latest).HEAD" 200 "Docker-Content-Digest: $F2B_NEW_TOP"
  serve_get "$(mkey swissmakers/fail2ban-ui latest)" "$SANDBOX/mf/f2btop.json"
  serve_get "$(mkey swissmakers/fail2ban-ui "$F2B_NEW_ARM64")" "$SANDBOX/mf/f2bnew.json"

  fx_add_container broken-app ghcr.io/example/app:latest "$(dg 2)" \
    '{"com.docker.compose.project":"broken","com.docker.compose.service":"app","com.docker.compose.project.working_dir":"/home/coder/Docker/broken","com.docker.compose.project.config_files":"/home/coder/Docker/broken/docker-compose.yml"}'
  fx_add_image "$(dg 2)" linux arm64 "" "[\"ghcr.io/example/app@$(dg 2)\"]"
  cfx_resp "$(ckey https://ghcr.io/v2/example/app/manifests/latest).HEAD" 404

  fx_add_container local-build myapp:dev "$(dg 3)" null
  fx_add_image "$(dg 3)" linux arm64 "" null
  fx_add_container pinned-app "nginx@$D64" "$(dg 4)" null
}

# pos TEXT STRING: byte offset of STRING in TEXT (or a huge number if absent)
pos() { local rest=${1%%"$2"*}; if [[ $rest == "$1" ]]; then echo 99999999; else echo "${#rest}"; fi; }

report_run() { fx_mixed; use_base_config; run_script; REPORT=$(<"$OUT"); }

test_report_header_date_host_and_summary() {
  report_run
  assert_rc 1 || return 1                                  # one check failed
  [[ $REPORT == "Docker Image Update Report"$'\n'"=========================="$'\n\n'"Date: "* ]] || { fail "header: ${REPORT:0:80}"; return 1; }
  [[ $REPORT =~ Date:\ [0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}$'\n'Host:\ [^$'\n']+ ]] || { fail "date/host lines"; return 1; }
  [[ $REPORT == *$'Summary\n=======\n\nUpdates available: 1\nUp to date: 1\nFailed checks: 1\nSkipped: 2' ]] || { fail "summary: ${REPORT: -120}"; return 1; }
}

test_report_orders_groups_by_attention_and_containers_by_name() {
  report_run
  local a b c d e
  a=$(pos "$REPORT" $'UPDATE_AVAILABLE\n----------------')
  b=$(pos "$REPORT" $'CHECK_FAILED\n------------')
  c=$(pos "$REPORT" $'UP_TO_DATE\n----------')
  d=$(pos "$REPORT" $'SKIPPED\n-------')
  e=$(pos "$REPORT" "Summary")
  (( a < b && b < c && c < d && d < e )) || { fail "group order: $a $b $c $d $e"; return 1; }
  (( $(pos "$REPORT" "Container: local-build") < $(pos "$REPORT" "Container: pinned-app") )) || { fail "names not sorted within SKIPPED"; return 1; }
}

test_update_entry_has_reason_digests_and_project_directory() {
  report_run
  local block
  block="Container: fail2ban-ui
Project: fail2ban-ui
Service: fail2ban-ui
Image: swissmakers/fail2ban-ui:latest
Reason: a different image is published for this platform
Compared: platform image manifest (linux/arm64/v8)

Local digest:
$F2B_CFG

Remote digest:
$F2B_NEW_ARM64

Project directory:
/home/coder/Docker/fail2ban-ui

Compose file(s):
/home/coder/Docker/fail2ban-ui/docker-compose.yml
"
  [[ $REPORT == *"$block"* ]] || { fail "update block not found in: $REPORT"; return 1; }
}

test_failed_entry_has_the_error_and_the_project_directory() {
  report_run
  local block
  block="Container: broken-app
Project: broken
Service: app
Image: ghcr.io/example/app:latest

Error:
registry returned HTTP 404 (not found) for ghcr.io/v2/example/app/manifests/latest

Project directory:
/home/coder/Docker/broken
"
  [[ $REPORT == *"$block"* ]] || { fail "failure block not found in: $REPORT"; return 1; }
}

test_skipped_and_up_to_date_entries_are_brief() {
  report_run
  [[ $REPORT == *$'Container: local-build\nImage: myapp:dev\nReason: no registry digest recorded; image appears to be locally built or loaded\n'* ]] || { fail "local-build"; return 1; }
  [[ $REPORT == *$'Container: pinned-app\nImage: nginx@'"$D64"$'\nReason: image is pinned to a digest and is not tracked through a mutable tag\n'* ]] || { fail "pinned"; return 1; }
  local up_to_date_block=${REPORT#*$'UP_TO_DATE\n----------\n'}
  up_to_date_block=${up_to_date_block%%$'SKIPPED\n'*}
  [[ $up_to_date_block == *"Container: pihole"* && $up_to_date_block != *"digest"* && $up_to_date_block != *"Project directory"* ]] || { fail "up-to-date block: $up_to_date_block"; return 1; }
}

test_report_goes_to_stdout_and_logs_to_stderr() {
  report_run
  [[ $REPORT != *"[INFO]"* && $REPORT != *"[ERROR]"* ]] || { fail "log lines in stdout"; return 1; }
  assert_err_has "[INFO]" && assert_err_has "a notification is due: [docker-image-check]"
}

test_report_contains_no_secrets() {
  fx_mixed
  { base_config; echo 'SMTP_USERNAME=user'; echo 'SMTP_PASSWORD=Sup3rS3cretPassw0rd'
    echo 'TELEGRAM_ENABLED=true'; echo 'TELEGRAM_BOT_TOKEN=123456:SECRETtokenValue'; echo 'TELEGRAM_CHAT_ID=42'; } | write_config
  run_script
  assert_no_secret Sup3rS3cretPassw0rd && assert_no_secret SECRETtokenValue
}

# --- policy -----------------------------------------------------------------------

policy_run() {   # policy_run POLICY [extra arguments]
  { base_config; echo "NOTIFICATION_POLICY=$1"; } | write_config
  shift
  run_script "$@"
}

test_policy_updates_or_errors_is_silent_when_everything_is_current() {
  fx_pi; policy_run updates-or-errors
  assert_rc 0 && assert_err_has "nothing to report" || return 1
  [[ ! -s $OUT ]] || { fail "stdout not empty: $(<"$OUT")"; return 1; }
}

test_policy_always_reports_even_when_everything_is_current() {
  fx_pi; policy_run always
  assert_rc 0 && assert_out_has "Docker Image Update Report" && assert_out_has "Up to date: 2" &&
    assert_err_has "all images up to date"
}

test_policy_updates_ignores_failures_but_the_exit_code_still_shows_them() {
  fx_pi
  cfx_resp "$(ckey https://registry-1.docker.io/v2/swissmakers/fail2ban-ui/manifests/latest).HEAD" 404
  policy_run updates
  assert_rc 1 && assert_err_has "nothing to report" || return 1
  [[ ! -s $OUT ]] || { fail "stdout not empty"; return 1; }
}

test_policy_updates_reports_when_an_update_exists() {
  fx_mixed; policy_run updates
  assert_rc 1 && assert_out_has "UPDATE_AVAILABLE" && assert_err_has "1 update available, 1 check failed"
}

test_dry_run_prints_the_report_even_when_nothing_is_due() {
  fx_pi; policy_run updates-or-errors --dry-run
  assert_rc 0 && assert_out_has "Docker Image Update Report" && assert_err_has "Dry run: no notification is sent (policy 'updates-or-errors' would send nothing)"
}

test_dry_run_states_what_the_policy_would_send() {
  fx_mixed; policy_run updates-or-errors --dry-run
  assert_err_has "Dry run: no notification is sent (policy 'updates-or-errors' would send: [docker-image-check]"
}

test_a_run_error_is_reported_and_notifies() {
  echo 1 >"$FX/ps.rc"; echo "permission denied while trying to connect to the docker API" >"$FX/ps.err"
  policy_run updates-or-errors
  assert_rc 1 && assert_out_has $'RUN ERROR\n---------\n\nCannot list running containers: ' && assert_out_has "permission denied" &&
    assert_out_has "Run errors: 1" && assert_err_has "a notification is due: [docker-image-check]" && assert_err_has "1 check failed"
}

test_a_run_error_is_not_notified_under_the_updates_policy() {
  echo 1 >"$FX/ps.rc"; echo "daemon down" >"$FX/ps.err"
  policy_run updates
  assert_rc 1 && assert_err_has "nothing to report"
}

test_should_notify_truth_table() {
  local got
  got=$( ( export LC_ALL=C; source "$SCRIPT"
    t() { NOTIFICATION_POLICY=$1 N_UPDATES=$2 N_FAILED=$3; RUN_ERRORS=(); if (( $4 > 0 )); then RUN_ERRORS=(e); fi
          if should_notify; then printf 'Y'; else printf 'n'; fi; }
    for pol in always updates updates-or-errors; do
      t $pol 0 0 0; t $pol 1 0 0; t $pol 0 1 0; t $pol 0 0 1; t $pol 2 2 1; printf '|'
    done
    t bogus 1 1 1 ) )
  assert_eq "$got" 'YYYYY|nYnnY|nYYYY|n'
}

test_report_subject_variants() {
  local got
  got=$( ( export LC_ALL=C HOSTNAME=rpi41; source "$SCRIPT"
    s() { N_UPDATES=$1 N_FAILED=$2; RUN_ERRORS=(); if (( $3 > 0 )); then RUN_ERRORS=(e); fi; build_report_subject; printf '%s\n' "$REPORT_SUBJECT"; }
    s 0 0 0; s 1 0 0; s 3 0 0; s 0 1 0; s 0 2 0; s 1 1 0; s 2 0 1 ) )
  local expected="[docker-image-check] rpi41: all images up to date
[docker-image-check] rpi41: 1 update available
[docker-image-check] rpi41: 3 updates available
[docker-image-check] rpi41: 1 check failed
[docker-image-check] rpi41: 2 checks failed
[docker-image-check] rpi41: 1 update available, 1 check failed
[docker-image-check] rpi41: 2 updates available, 1 check failed"
  assert_eq "$got" "$expected"
}

test_report_subject_never_carries_untrusted_text() {
  local got
  got=$( ( export LC_ALL=C HOSTNAME=$'evil\nBcc: x@y' ; source "$SCRIPT"; N_UPDATES=1 N_FAILED=0; RUN_ERRORS=(); build_report_subject; printf '%s' "$REPORT_SUBJECT" ) )
  [[ $got != *$'\n'* ]] || { fail "newline in subject"; return 1; }
}

# --- robustness -------------------------------------------------------------------

test_untrusted_text_becomes_single_printable_lines() {
  local esc=$'\033'
  fx_add_container weird nginx:latest "$PIHOLE_IMG" \
    '{"com.docker.compose.project":"p\nQ","com.docker.compose.project.working_dir":"/srv/a\nInjected: line\u001b[31m","com.docker.compose.service":"s"}'
  fx_add_image "$PIHOLE_IMG" linux arm64 "" "[\"nginx@$(dg 9)\"]"
  cfx_resp "$(mkey library/nginx latest).HEAD" 404
  policy_run always
  [[ $(<"$OUT") != *"$esc"* ]] || { fail "ESC character in the report"; return 1; }
  assert_out_has "Project: p Q" && assert_out_has $'Project directory:\n/srv/a Injected: line [31m'
}

test_sorting_uses_plain_byte_order() {
  local got
  got=$( ( export LC_ALL=C; source "$SCRIPT"
    CONTAINER_IDS=(i1 i2 i3 i4); C_NAME[i1]=b; C_NAME[i2]=a-b; C_NAME[i3]=B; C_NAME[i4]=a
    sort_container_ids
    for id in "${SORTED_IDS[@]}"; do printf '%s ' "${C_NAME[$id]}"; done ) )
  assert_eq "$got" 'B a a-b b '
}

test_an_empty_run_produces_a_valid_report_under_the_always_policy() {
  policy_run always
  assert_rc 0 || return 1
  [[ $(<"$OUT") == *$'Summary\n=======\n\nUpdates available: 0\nUp to date: 0\nFailed checks: 0\nSkipped: 0' ]] || { fail "got: $(<"$OUT")"; return 1; }
  [[ $(<"$OUT") != *"UP_TO_DATE"* && $(<"$OUT") != *"RUN ERROR"* ]] || { fail "unexpected sections"; return 1; }
}

test_the_report_file_is_private() {
  local mode
  mode=$( ( export LC_ALL=C TMPDIR="$SANDBOX/tmp"; umask 077; source "$SCRIPT"; create_workdir; N_UPDATES=0 N_UPTODATE=0 N_FAILED=0 N_SKIPPED=0
            CONTAINER_IDS=(); generate_report "$WORKDIR/report.txt"; stat -c '%a' "$WORKDIR/report.txt" ) )
  assert_eq "$mode" 600
}

# =============================================================================
# Stage 8: email delivery
# =============================================================================

smtp_msg() { printf '%s' "$CFX/.smtp.$1.msg"; }
smtp_calls() { local n; n=$(grep -c '^curl-smtp: ' "$SANDBOX/mock.log" 2>/dev/null) || n=0; printf '%s' "${n:-0}"; }
smtp_line() { grep '^curl-smtp: ' "$SANDBOX/mock.log" | sed -n "${1}p"; }
mail_config() { { base_config; "$@"; } | write_config; }
cfg_always() { echo 'NOTIFICATION_POLICY=always'; }

test_a_due_notification_sends_exactly_one_email_with_the_report() {
  fx_pi; mail_config cfg_always
  run_script
  assert_rc 0 || return 1
  assert_eq "$(smtp_calls)" 1 || return 1
  assert_err_has "Email sent to 1 recipient(s): [docker-image-check]" || return 1
  local m; m=$(smtp_msg 1)
  grep -q '^From: checker@example.com' "$m" && grep -q '^To: admin@example.com' "$m" &&
    grep -q '^Subject: \[docker-image-check\] .*: all images up to date' "$m" &&
    grep -q '^MIME-Version: 1.0' "$m" && grep -q '^Content-Type: text/plain; charset=UTF-8' "$m" &&
    grep -q '^Auto-Submitted: auto-generated' "$m" && grep -q '^Date: ' "$m" && grep -q '^Message-ID: <' "$m" &&
    grep -q 'Docker Image Update Report' "$m" || { fail "message headers or body missing: $(head -c 600 "$m")"; return 1; }
}

test_the_message_uses_crlf_line_endings_only() {
  fx_pi; mail_config cfg_always
  run_script
  local m total crlf; m=$(smtp_msg 1)
  total=$(grep -c '' "$m"); crlf=$(grep -c $'\r$' "$m")
  assert_eq "$crlf" "$total" || return 1
  # exactly one blank line separates headers and body
  [[ $(grep -c $'^\r$' "$m") -ge 1 ]] || { fail "no blank line"; return 1; }
}

test_the_notification_policy_decides_whether_an_email_is_sent() {
  fx_pi; use_base_config                     # policy: updates-or-errors, everything current
  run_script
  assert_rc 0 && assert_eq "$(smtp_calls)" 0 || return 1
  # an error makes a notification due
  cfx_resp "$(ckey https://registry-1.docker.io/v2/swissmakers/fail2ban-ui/manifests/latest).HEAD" 404
  run_script
  assert_rc 1 && assert_eq "$(smtp_calls)" 1 && assert_err_has "Email sent"
}

test_dry_run_never_sends_an_email() {
  fx_pi; mail_config cfg_always
  run_script --dry-run
  assert_rc 0 && assert_eq "$(smtp_calls)" 0 && assert_err_has "Dry run: no notification is sent"
}

test_starttls_requires_tls_and_uses_the_submission_port() {
  fx_pi; mail_config cfg_always
  run_script
  assert_eq "$(smtp_line 1)" "curl-smtp: url=smtp://mail.example.com:587 from=<checker@example.com> rcpt=<admin@example.com> ssl-reqd=yes tls12=yes user=none proto==smtp"
}

test_implicit_tls_uses_smtps() {
  fx_pi; mail_config bash -c 'echo NOTIFICATION_POLICY=always; echo SMTP_SECURITY=tls'
  run_script
  assert_eq "$(smtp_line 1)" "curl-smtp: url=smtps://mail.example.com:465 from=<checker@example.com> rcpt=<admin@example.com> ssl-reqd=no tls12=yes user=none proto==smtps"
}

test_plain_smtp_is_only_used_when_explicitly_configured() {
  fx_pi; mail_config bash -c 'echo NOTIFICATION_POLICY=always; echo SMTP_SECURITY=none; echo SMTP_PORT=25'
  run_script
  assert_eq "$(smtp_line 1)" "curl-smtp: url=smtp://mail.example.com:25 from=<checker@example.com> rcpt=<admin@example.com> ssl-reqd=no tls12=no user=none proto==smtp"
}

test_the_smtp_password_is_only_ever_in_the_protected_curl_config() {
  fx_pi
  mail_config bash -c 'echo NOTIFICATION_POLICY=always; echo SMTP_USERNAME=mailer; echo "SMTP_PASSWORD=Sup3r:S3cret\"pw"; echo LOG_LEVEL=DEBUG'
  { base_config | grep -v '^LOG_LEVEL='; echo NOTIFICATION_POLICY=always; echo LOG_LEVEL=DEBUG; echo SMTP_USERNAME=mailer; echo "SMTP_PASSWORD='Sup3r:S3cret\"pw'"; } | write_config
  run_script
  assert_rc 0 || return 1
  assert_eq "$(smtp_line 1 | grep -o 'user=[a-z]*')" "user=set" || return 1
  assert_no_secret 'Sup3r' || return 1                                     # not in stdout / stderr / log
  # argument lists: only "curl -q -K <file>"
  local line
  while IFS= read -r line; do
    [[ $line =~ ^curl\ -q\ -K\ [^\ ]+\ $ ]] || { fail "unexpected curl arguments: $line"; return 1; }
  done < <(grep '^curl ' "$SANDBOX/mock.log")
  # the credentials were in the config file, escaped, mode 0600, and removed
  grep -q 'curl-config\[.*\]: user = "mailer:Sup3r:S3cret\\"pw"' "$SANDBOX/mock.log" || { fail "credentials not in the curl config"; return 1; }
  if grep -q 'curl-config-mode: [0-7]*[1-7][0-7]$\|curl-config-mode: [0-7]*[1-7]$' "$SANDBOX/mock.log"; then
    grep 'curl-config-mode' "$SANDBOX/mock.log" | grep -qv ': 600$' && { fail "a curl config file was not 0600"; return 1; }
  fi
  local path
  while IFS= read -r line; do path=${line#curl-config-path: }; [[ ! -e $path ]] || { fail "config left behind: $path"; return 1; }; done < <(grep '^curl-config-path: ' "$SANDBOX/mock.log")
  [[ -z $(ls "$SANDBOX"/tmp/docker-image-check.*/ 2>/dev/null) ]]
}

test_several_recipients_are_supported() {
  fx_pi; mail_config bash -c 'echo NOTIFICATION_POLICY=always; echo "EMAIL_TO=\"a@x.org, b@y.org  c@z.org\""'
  { base_config | grep -v '^EMAIL_TO='; echo NOTIFICATION_POLICY=always; echo 'EMAIL_TO="a@x.org, b@y.org  c@z.org"'; } | write_config
  run_script
  assert_rc 0 || return 1
  [[ $(smtp_line 1) == *"rcpt=<a@x.org>,<b@y.org>,<c@z.org>"* ]] || { fail "$(smtp_line 1)"; return 1; }
  grep -q '^To: a@x.org, b@y.org, c@z.org' "$(smtp_msg 1)" || { fail "To header"; return 1; }
  assert_err_has "Email sent to 3 recipient(s)"
}

test_email_settings_are_validated_strictly() {
  local line
  for line in 'EMAIL_FROM=not-an-address' 'EMAIL_FROM=a@b@c.org' 'EMAIL_FROM=a b@c.org' 'EMAIL_TO=ok@x.org,bad' 'EMAIL_TO=ok@x.org,<bad@x.org>' \
              'SMTP_HOST=mail_example.com' 'SMTP_HOST=mail.example.com/path' 'SMTP_HOST=-bad.example.com' \
              'SMTP_TIMEOUT=0' 'SMTP_TIMEOUT=301' 'SMTP_TIMEOUT=abc'; do
    { base_config | grep -v "^${line%%=*}="; echo "$line"; } | write_config
    run_script
    assert_rc 2 || { fail "not rejected: $line (rc $RC)"; return 1; }
  done
  # too many recipients
  local many=""; for i in $(seq 1 21); do many+="u$i@x.org,"; done
  { base_config | grep -v '^EMAIL_TO='; echo "EMAIL_TO=${many%,}"; } | write_config
  run_script
  assert_rc 2 && assert_err_has "between 1 and 20 addresses" || return 1
  # a colon would split the credentials in the wrong place
  { base_config; echo 'SMTP_USERNAME=a:b'; echo 'SMTP_PASSWORD=x'; } | write_config
  run_script
  assert_rc 2 && assert_err_has "SMTP_USERNAME must not contain ':'"
}

test_valid_email_settings_are_accepted() {
  { base_config | grep -v -e '^EMAIL_' -e '^SMTP_HOST='; echo 'EMAIL_FROM=checker+docker@sub.example.org'; echo 'EMAIL_TO=a.b-c_d@example.org'; echo 'SMTP_HOST=[::1]'; echo 'SMTP_TIMEOUT=45'; } | write_config
  run_script
  assert_rc 0
}

# --- the message itself -------------------------------------------------------------

build_for() {   # build_for BODY_FILE SUBJECT -> prints the message with CR removed
  ( export LC_ALL=C; source "$SCRIPT"
    EMAIL_FROM=checker@example.com; EMAIL_TO="a@x.org"; WORKDIR=$SANDBOX; REPORT_FILE=$1; REPORT_SUBJECT=$2
    parse_recipients; build_mail_message "$SANDBOX/out.msg"; tr -d '\r' <"$SANDBOX/out.msg" )
}

test_plain_ascii_reports_are_sent_as_7bit_text() {
  printf 'line one\nline two\n' >"$SANDBOX/body.txt"
  local out; out=$(build_for "$SANDBOX/body.txt" "Hello")
  [[ $out == *"Content-Transfer-Encoding: 7bit"* && $out == *$'\nline one\nline two'* ]] || { fail "$out"; return 1; }
}

test_non_ascii_reports_and_subjects_are_encoded() {
  printf 'caf\xc3\xa9 r\xc3\xa9sum\xc3\xa9\n' >"$SANDBOX/body.txt"
  local out; out=$(build_for "$SANDBOX/body.txt" "$(printf 'Caf\xc3\xa9')")
  [[ $out == *"Content-Transfer-Encoding: base64"* ]] || { fail "body not base64: $out"; return 1; }
  [[ $out == *"Subject: =?UTF-8?B?$(printf 'Caf\xc3\xa9' | base64 -w0)?="* ]] || { fail "subject not encoded: $out"; return 1; }
  local b64; b64=$(printf '%s\n' "$out" | sed -n '/^$/,$p' | tail -n +2 | tr -d '\n')
  assert_eq "$(printf '%s' "$b64" | base64 -d)" "$(printf 'caf\xc3\xa9 r\xc3\xa9sum\xc3\xa9')"
}

test_very_long_lines_force_base64() {
  { printf 'short\n'; head -c 1200 /dev/zero | tr '\0' 'a'; printf '\n'; } >"$SANDBOX/body.txt"
  local out; out=$(build_for "$SANDBOX/body.txt" "x")
  [[ $out == *"Content-Transfer-Encoding: base64"* ]] || { fail "long line sent as 7bit"; return 1; }
  [[ $(printf '%s\n' "$out" | awk 'length($0) > 998' | wc -l) -eq 0 ]] || { fail "line longer than 998 characters"; return 1; }
}

test_headers_cannot_be_injected_through_the_host_name_or_report() {
  printf 'body\n' >"$SANDBOX/body.txt"
  local out
  out=$( ( export LC_ALL=C; source "$SCRIPT"
    HOSTNAME=$'evil\r\nBcc: attacker@example.org'
    N_UPDATES=1 N_FAILED=0; RUN_ERRORS=()
    build_report_subject
    EMAIL_FROM=checker@example.com; EMAIL_TO="a@x.org"; WORKDIR=$SANDBOX; REPORT_FILE=$SANDBOX/body.txt
    parse_recipients; build_mail_message "$SANDBOX/out.msg"; tr -d '\r' <"$SANDBOX/out.msg" ) )
  [[ $out != *$'\nBcc:'* && $out == *"Subject: [docker-image-check] "* ]] || { fail "$out"; return 1; }
  [[ $(printf '%s\n' "$out" | sed -n '1,/^$/p' | grep -c '^[A-Za-z-]*:') -eq 10 ]] || { fail "unexpected header count: $(printf '%s\n' "$out" | sed -n '1,/^$/p')"; return 1; }
}

# --- failures --------------------------------------------------------------------------

test_a_transient_delivery_failure_is_retried_and_can_succeed() {
  fx_pi; mail_config cfg_always
  echo 7 >"$CFX/smtp.1.rc"
  run_script
  assert_rc 0 && assert_eq "$(smtp_calls)" 2 && assert_err_has "Email sent"
}

test_delivery_that_keeps_failing_gives_up_and_exits_4() {
  fx_pi; mail_config cfg_always
  echo 7 >"$CFX/smtp.rc"
  run_script
  assert_rc 4 && assert_eq "$(smtp_calls)" 3 &&
    assert_err_has "Email delivery failed: SMTP delivery to mail.example.com:587 failed (curl exit status 7)" &&
    assert_err_has "gave up after 3 attempt(s)"
}

test_authentication_and_certificate_failures_are_not_retried() {
  local code
  for code in 67 60 25; do
    rm -f "$CFX"/.smtp.* "$SANDBOX/mock.log"
    fx_pi; mail_config cfg_always
    echo "$code" >"$CFX/smtp.rc"; echo "curl: ($code) Login denied" >"$CFX/smtp.err"
    run_script
    assert_rc 4 || return 1
    assert_eq "$(smtp_calls)" 1 || { fail "retried after status $code"; return 1; }
    assert_err_has "Login denied" || return 1
    : >"$FX/ps.out"
  done
}

test_a_check_failure_takes_precedence_over_a_notification_failure_but_both_are_logged() {
  fx_pi; use_base_config
  cfx_resp "$(ckey https://registry-1.docker.io/v2/swissmakers/fail2ban-ui/manifests/latest).HEAD" 404
  echo 7 >"$CFX/smtp.rc"
  run_script
  assert_rc 1 && assert_err_has "Email delivery failed" && assert_err_has "could not be delivered either"
}

test_the_report_is_still_printed_when_delivery_fails() {
  fx_pi; mail_config cfg_always
  echo 7 >"$CFX/smtp.rc"
  run_script
  assert_rc 4 && assert_out_has "Docker Image Update Report"
}

test_smtp_error_text_never_contains_the_password() {
  fx_pi
  { base_config | grep -v '^LOG_LEVEL='; echo NOTIFICATION_POLICY=always; echo LOG_LEVEL=DEBUG; echo SMTP_USERNAME=mailer; echo SMTP_PASSWORD=Sup3rS3cretPw; } | write_config
  echo 67 >"$CFX/smtp.rc"
  run_script
  assert_rc 4 && assert_no_secret "Sup3rS3cretPw"
}

# =============================================================================
# Stage 9: Telegram delivery
# =============================================================================

TG_TOKEN='123456:ABCdef_secretTOKEN-xyz'
TG_SECRET_HALF='ABCdef_secretTOKEN-xyz'

tg_calls() { local n; n=$(grep -c '^curl-telegram: ' "$SANDBOX/mock.log" 2>/dev/null) || n=0; printf '%s' "${n:-0}"; }
tg_text() { printf '%s' "$CFX/.tg.$1.txt"; }
tg_config() { { base_config; echo NOTIFICATION_POLICY=always; echo TELEGRAM_ENABLED=true; echo "TELEGRAM_BOT_TOKEN=$TG_TOKEN"; echo TELEGRAM_CHAT_ID=-100123456; "$@"; } | write_config; }
nothing() { :; }
# cfx_resp_tg PREFIX STATUS [BODY]: PREFIX is "" for every call or "N." for the N-th call
cfx_resp_tg() { echo "$2" >"$CFX/tg.$1status"; if [[ -n ${3:-} ]]; then printf '%s\n' "$3" >"$CFX/tg.$1body"; fi; }
tg_bad() { cfx_resp_tg "$1" "$2" "{\"ok\":false,\"error_code\":$2,\"description\":\"$3\"}"; }

mk_report() {   # mk_report FILE ENTRIES: a report-shaped text with ENTRIES update entries
  local file=$1 n=$2 i
  {
    printf 'Docker Image Update Report\n==========================\n\nDate: 2026-11-24 10:00:00\nHost: testhost\n\n'
    printf 'UPDATE_AVAILABLE\n----------------\n\n'
    for (( i = 1; i <= n; i++ )); do
      printf 'Container: ENTRY-%d-START\n  Project: project-%d\n  Image: example.org/team/application-%d:latest\n' "$i" "$i" "$i"
      printf '  Local digest:  sha256:%064d\n  Remote digest: sha256:%064d\n  Note: ENTRY-%d-END\n\n' "$i" "$((i + 1000))" "$i"
    done
    printf 'Summary\n=======\n\nUpdates available: %d\n' "$n"
  } >"$file"
}

chunk_files() { ( export LC_ALL=C; source "$SCRIPT"; WORKDIR=$SANDBOX/tmp; telegram_chunks "$1"; printf '%s\n' "${TG_CHUNK_FILES[@]}" ); }
file_bytes() { local s; s=$(stat -c %s "$1"); printf '%s' "$s"; }

in_notify() {
  (
    unset DOCKER_CONFIG
    export PATH="$SANDBOX/bin" LC_ALL=C TMPDIR="$SANDBOX/tmp" HOME="$SANDBOX" \
           MOCK_LOG="$SANDBOX/mock.log" MOCK_CURL_DIR="$CFX" DOCKER_IMAGE_CHECK_RETRY_BASE=0
    if [[ -n $T_TG_API ]]; then export DOCKER_IMAGE_CHECK_TELEGRAM_API=$T_TG_API; fi
    source "$SCRIPT"
    TELEGRAM_BOT_TOKEN=$TG_TOKEN TELEGRAM_CHAT_ID=-100123456 TELEGRAM_TIMEOUT=10
    REPORT_FILE=${T_REPORT:-$SANDBOX/report.txt}
    REPORT_SUBJECT="[docker-image-check] testhost: 3 updates available"
    create_workdir
    "$@"
  )
}
sc_tg_send() { if send_telegram_report; then printf 'RESULT:ok|%s\n' "$TG_PARTS"; else printf 'RESULT:err|%s\n' "$LAST_ERROR"; fi; }

# --- chunking -----------------------------------------------------------------------------

test_a_short_text_is_one_message_without_a_part_marker() {
  printf 'Docker Image Update Report\n\nUpdates available: 0\n' >"$SANDBOX/s.txt"
  local -a f; mapfile -t f < <(chunk_files "$SANDBOX/s.txt")
  assert_eq "${#f[@]}" 1 || return 1
  assert_eq "$(<"${f[0]}")" "$(printf 'Docker Image Update Report\n\nUpdates available: 0')"
}

test_a_long_report_is_split_only_between_entries_in_order() {
  mk_report "$SANDBOX/long.txt" 40
  local -a f; mapfile -t f < <(chunk_files "$SANDBOX/long.txt")
  [[ ${#f[@]} -ge 3 ]] || { fail "expected several messages, got ${#f[@]}"; return 1; }
  local i k startc endc first last_chunk=-1
  for i in "${!f[@]}"; do
    [[ $(file_bytes "${f[i]}") -le 4096 ]] || { fail "message $((i + 1)) is longer than 4096 bytes"; return 1; }
    first=$(head -n 1 "${f[i]}")
    assert_eq "$first" "[$((i + 1))/${#f[@]}]" || return 1
  done
  for k in $(seq 1 40); do
    startc=-1; endc=-2
    for i in "${!f[@]}"; do
      if grep -q "ENTRY-$k-START\$" "${f[i]}"; then startc=$i; fi
      if grep -q "ENTRY-$k-END\$" "${f[i]}"; then endc=$i; fi
    done
    [[ $startc -eq $endc ]] || { fail "entry $k was split across messages ($startc/$endc)"; return 1; }
    [[ $startc -ge $last_chunk ]] || { fail "entry $k is out of order"; return 1; }
    last_chunk=$startc
  done
}

test_a_group_heading_never_ends_a_message() {
  # one big block leaves room for the heading but not for the heading plus its first entry
  local big; big=$(head -c 4040 /dev/zero | tr '\0' 'x')
  printf '%s\n\nCHECK_FAILED\n------------\n\nContainer: first-entry\n  Error: %s\n\nContainer: second\n' "$big" "$(head -c 60 /dev/zero | tr '\0' 'e')" >"$SANDBOX/h.txt"
  local -a f; mapfile -t f < <(chunk_files "$SANDBOX/h.txt")
  assert_eq "${#f[@]}" 2 || return 1
  if grep -q 'CHECK_FAILED' "${f[0]}"; then fail "the heading was left at the end of message 1"; return 1; fi
  [[ $(sed -n '2p' "${f[1]}") == CHECK_FAILED ]] || { fail "message 2 does not start with the heading: $(head -3 "${f[1]}")"; return 1; }
}

test_oversized_blocks_and_lines_are_split_safely() {
  local i
  { for i in $(seq 1 90); do printf 'line %03d %s\n' "$i" "$(head -c 90 /dev/zero | tr '\0' 'y')"; done; } >"$SANDBOX/block.txt"
  local -a f; mapfile -t f < <(chunk_files "$SANDBOX/block.txt")
  [[ ${#f[@]} -ge 2 ]] || { fail "block not split"; return 1; }
  for i in "${!f[@]}"; do [[ $(file_bytes "${f[i]}") -le 4096 ]] || { fail "part $((i + 1)) too long"; return 1; }; done
  [[ $(cat "${f[@]}" | grep -c '^line ') -eq 90 ]] || { fail "lines were lost"; return 1; }
  head -c 9000 /dev/zero | tr '\0' 'a' >"$SANDBOX/line.txt"
  mapfile -t f < <(chunk_files "$SANDBOX/line.txt")
  local total=0
  for i in "${!f[@]}"; do
    [[ $(file_bytes "${f[i]}") -le 4096 ]] || { fail "line part $((i + 1)) too long"; return 1; }
    total=$((total + $(tr -cd 'a' <"${f[i]}" | wc -c)))
  done
  assert_eq "$total" 9000
}

test_splitting_never_cuts_a_utf8_character() {
  command -v python3 >/dev/null || return 77
  python3 -c "print('\u00e9' * 3000 + '\u20ac' * 1500 + '\U0001F600' * 800)" >"$SANDBOX/u.txt"
  local -a f; mapfile -t f < <(chunk_files "$SANDBOX/u.txt")
  [[ ${#f[@]} -ge 3 ]] || { fail "not split: ${#f[@]}"; return 1; }
  python3 - "${f[@]}" <<'ENDOFPY' || { fail "a message is not valid UTF-8, too long, or characters were lost"; return 1; }
import sys
total = {"\u00e9": 0, "\u20ac": 0, "\U0001F600": 0}
for path in sys.argv[1:]:
    raw = open(path, "rb").read()
    text = raw.decode("utf-8")                      # raises on a cut character
    assert len(text) <= 4096
    for ch in total:
        total[ch] += text.count(ch)
assert total == {"\u00e9": 3000, "\u20ac": 1500, "\U0001F600": 800}, total
ENDOFPY
}

test_utf8_prefix_len_backs_up_to_a_character_boundary() {
  local got
  got=$( ( export LC_ALL=C; source "$SCRIPT"
    s=$(printf 'a\xc3\xa9'); printf '%s,' "$(utf8_prefix_len "$s" 2)" "$(utf8_prefix_len "$s" 3)" "$(utf8_prefix_len "$s" 1)"
    e=$(printf 'x\xe2\x82\xac'); printf '%s,' "$(utf8_prefix_len "$e" 2)" "$(utf8_prefix_len "$e" 3)" "$(utf8_prefix_len "$e" 4)"
    f=$(printf 'x\xf0\x9f\x98\x80'); printf '%s,' "$(utf8_prefix_len "$f" 3)" "$(utf8_prefix_len "$f" 4)" "$(utf8_prefix_len "$f" 5)"
    printf '%s' "$(utf8_prefix_len abcdef 3)" ) )
  assert_eq "$got" '1,3,1,1,1,4,1,1,5,3'
}

# --- delivery ---------------------------------------------------------------------------------

test_a_due_notification_is_sent_to_telegram_as_well_as_email() {
  fx_pi; tg_config nothing
  run_script
  assert_rc 0 || return 1
  assert_eq "$(tg_calls)" 1 || return 1
  assert_eq "$(smtp_calls)" 1 || return 1
  assert_err_has "Telegram message sent (1 part(s))" || return 1
  local -a lines; mapfile -t lines <"$(tg_text 1)"
  [[ ${lines[0]} == "[docker-image-check] "*": all images up to date" && -z ${lines[1]} && ${lines[2]} == "Docker Image Update Report" ]] ||
    { fail "unexpected message start: ${lines[*]:0:3}"; return 1; }
  [[ $(grep -c '^curl-telegram: chat_id=-100123456$' "$SANDBOX/mock.log") -eq 1 ]] || { fail "chat id"; return 1; }
  # fidelity: after the subject line and a blank line, the Telegram text is the report printed to stdout
  local expected got
  expected=$(<"$OUT")
  got=$(tail -n +3 "$(tg_text 1)")
  assert_eq "$got" "$expected"
}

test_a_real_report_keeps_its_layout_in_telegram_including_blank_lines_after_headings() {
  fx_pi; tg_config nothing
  cfx_resp "$(ckey https://registry-1.docker.io/v2/swissmakers/fail2ban-ui/manifests/latest).HEAD" 404
  run_script
  assert_rc 1 || return 1
  # a report with a CHECK_FAILED group and an UP_TO_DATE group: every heading is followed by a blank line
  assert_eq "$(tail -n +3 "$(tg_text 1)")" "$(<"$OUT")"
}

test_telegram_is_off_unless_enabled_and_is_never_used_in_a_dry_run() {
  fx_pi
  { base_config; echo NOTIFICATION_POLICY=always; echo TELEGRAM_ENABLED=false; echo "TELEGRAM_BOT_TOKEN=$TG_TOKEN"; echo TELEGRAM_CHAT_ID=1; } | write_config
  run_script
  assert_rc 0 && assert_eq "$(tg_calls)" 0 || return 1
  tg_config nothing
  rm -f "$SANDBOX/mock.log"
  run_script --dry-run
  assert_rc 0 && assert_eq "$(tg_calls)" 0
}

test_telegram_is_not_used_when_the_policy_says_nothing_is_due() {
  fx_pi
  { base_config; echo TELEGRAM_ENABLED=true; echo "TELEGRAM_BOT_TOKEN=$TG_TOKEN"; echo TELEGRAM_CHAT_ID=1; } | write_config
  run_script
  assert_rc 0 && assert_eq "$(tg_calls)" 0
}

test_the_bot_token_is_only_ever_in_the_protected_curl_config() {
  fx_pi
  { base_config | grep -v '^LOG_LEVEL='; echo NOTIFICATION_POLICY=always; echo LOG_LEVEL=DEBUG; echo TELEGRAM_ENABLED=true; echo "TELEGRAM_BOT_TOKEN=$TG_TOKEN"; echo TELEGRAM_CHAT_ID=-100123456; } | write_config
  run_script
  assert_rc 0 || return 1
  assert_no_secret "$TG_TOKEN" && assert_no_secret "$TG_SECRET_HALF" || return 1
  local line path
  while IFS= read -r line; do
    [[ $line =~ ^curl\ -q\ -K\ [^\ ]+\ $ ]] || { fail "unexpected curl arguments: $line"; return 1; }
  done < <(grep '^curl ' "$SANDBOX/mock.log")
  grep -q "curl-config\[.*\]: url = \"https://api.telegram.org/bot$TG_TOKEN/sendMessage\"" "$SANDBOX/mock.log" || { fail "the URL is not in the curl config"; return 1; }
  if grep 'curl-config-mode' "$SANDBOX/mock.log" | grep -qv ': 600$'; then fail "a curl config file was not 0600"; return 1; fi
  while IFS= read -r line; do path=${line#curl-config-path: }; [[ ! -e $path ]] || { fail "config left behind: $path"; return 1; }; done < <(grep '^curl-config-path: ' "$SANDBOX/mock.log")
}

# --- independence and exit codes --------------------------------------------------------------

test_telegram_is_still_attempted_when_email_fails() {
  fx_pi; tg_config nothing
  echo 7 >"$CFX/smtp.rc"
  run_script
  assert_rc 4 && assert_eq "$(tg_calls)" 1 && assert_err_has "Email delivery failed" && assert_err_has "Telegram message sent"
}

test_a_telegram_failure_is_only_a_warning_and_does_not_change_the_exit_code() {
  fx_pi; tg_config nothing
  tg_bad "" 400 "Bad Request: chat not found"
  run_script
  assert_rc 0 || return 1
  assert_eq "$(smtp_calls)" 1 || return 1                       # email was still sent
  assert_err_has "[WARNING] Telegram delivery failed: Telegram rejected the message (HTTP 400: Bad Request: chat not found)" || return 1
  assert_err_lacks "[ERROR]"
}

test_both_channels_failing_gives_the_email_exit_code() {
  fx_pi; tg_config nothing
  echo 7 >"$CFX/smtp.rc"; tg_bad "" 403 "Forbidden: bot was blocked by the user"
  run_script
  assert_rc 4 && assert_err_has "Email delivery failed" && assert_err_has "Telegram delivery failed"
}

test_a_check_failure_decides_the_exit_code_whatever_telegram_does() {
  fx_pi; tg_config nothing
  cfx_resp "$(ckey https://registry-1.docker.io/v2/swissmakers/fail2ban-ui/manifests/latest).HEAD" 404
  tg_bad "" 400 "Bad Request: chat not found"
  run_script
  assert_rc 1 && assert_err_has "Telegram delivery failed"
}

# --- failures ------------------------------------------------------------------------------------

test_client_errors_are_reported_and_not_retried() {
  local code out
  printf 'Hello\n' >"$SANDBOX/report.txt"
  for code in 400:"Bad Request: chat not found" 401:"Unauthorized" 403:"Forbidden: bot was kicked from the group chat"; do
    rm -f "$CFX"/.tg.* "$CFX"/tg.* "$SANDBOX/mock.log"
    tg_bad "" "${code%%:*}" "${code#*:}"
    out=$(in_notify sc_tg_send 2>&1)
    [[ $(results_of "$out") == "err|Telegram rejected the message (HTTP ${code%%:*}: ${code#*:})" ]] || { fail "got: $out"; return 1; }
    assert_eq "$(tg_calls)" 1 || { fail "retried after ${code%%:*}"; return 1; }
  done
}

test_rate_limits_and_server_errors_are_retried() {
  printf 'Hello\n' >"$SANDBOX/report.txt"
  cfx_resp_tg "1." 429 '{"ok":false,"error_code":429,"description":"Too Many Requests: retry after 2","parameters":{"retry_after":2}}'
  local out; out=$(in_notify sc_tg_send 2>&1)
  assert_eq "$(results_of "$out")" "ok|1" || return 1
  assert_eq "$(tg_calls)" 2 || return 1
  rm -f "$CFX"/.tg.* "$CFX"/tg.* "$SANDBOX/mock.log"
  cfx_resp_tg "1." 500 '{"ok":false}'; cfx_resp_tg "2." 502 '{"ok":false}'
  out=$(in_notify sc_tg_send 2>&1)
  assert_eq "$(results_of "$out")" "ok|1" && assert_eq "$(tg_calls)" 3
}

test_a_persistent_server_error_gives_up_after_three_attempts() {
  printf 'Hello\n' >"$SANDBOX/report.txt"
  cfx_resp_tg "" 503 '{"ok":false,"description":"Service Unavailable"}'
  local out; out=$(in_notify sc_tg_send 2>&1)
  [[ $(results_of "$out") == "err|Telegram rejected the message (HTTP 503: Service Unavailable); gave up after 3 attempt(s)" ]] || { fail "got: $out"; return 1; }
  assert_eq "$(tg_calls)" 3
}

test_network_failures_are_retried_and_then_reported() {
  printf 'Hello\n' >"$SANDBOX/report.txt"
  echo 7 >"$CFX/tg.rc"
  local out; out=$(in_notify sc_tg_send 2>&1)
  [[ $(results_of "$out") == "err|the Telegram request failed (curl exit status 7): "*"gave up after 3 attempt(s)" ]] || { fail "got: $out"; return 1; }
  assert_eq "$(tg_calls)" 3 || return 1
  rm -f "$CFX"/.tg.* "$CFX"/tg.* "$SANDBOX/mock.log"
  echo 60 >"$CFX/tg.rc"                                         # a certificate problem is not retried
  out=$(in_notify sc_tg_send 2>&1)
  assert_eq "$(tg_calls)" 1
}

test_an_answer_that_does_not_confirm_the_message_is_a_failure() {
  printf 'Hello\n' >"$SANDBOX/report.txt"
  local body out
  for body in '{"ok":false}' 'not json at all' '{"result":{}}'; do
    rm -f "$CFX"/.tg.* "$CFX"/tg.* "$SANDBOX/mock.log"
    cfx_resp_tg "" 200 "$body"
    out=$(in_notify sc_tg_send 2>&1)
    [[ $(results_of "$out") == "err|Telegram answered HTTP 200 but did not confirm the message" ]] || { fail "body [$body] -> $out"; return 1; }
  done
}

test_a_long_report_is_sent_as_ordered_parts_and_a_failed_part_is_reported() {
  mk_report "$SANDBOX/report.txt" 40
  local out i parts n
  out=$(in_notify sc_tg_send 2>&1)
  parts=$(results_of "$out")
  [[ $parts == ok\|[3-9] ]] || { fail "got: $out"; return 1; }
  n=${parts#ok|}
  assert_eq "$(tg_calls)" "$n" || return 1
  for i in $(seq 1 "$n"); do
    assert_eq "$(sed -n '1p' "$(tg_text "$i")")" "[$i/$n]" || return 1
  done
  [[ $(sed -n '2p' "$(tg_text 1)") == "[docker-image-check] testhost: 3 updates available" ]] || { fail "no subject in part 1"; return 1; }
  rm -f "$CFX"/.tg.* "$CFX"/tg.* "$SANDBOX/mock.log"
  tg_bad "2." 400 "Bad Request: message is too long"
  out=$(in_notify sc_tg_send 2>&1)
  [[ $(results_of "$out") == "err|Telegram rejected the message (HTTP 400: Bad Request: message is too long) (sent 1 of $n parts)" ]] || { fail "got: $out"; return 1; }
}

test_the_token_is_removed_even_if_a_tool_echoes_it() {
  printf 'Hello\n' >"$SANDBOX/report.txt"
  echo 3 >"$CFX/tg.rc"
  echo "curl: (3) bad URL https://api.telegram.org/bot$TG_TOKEN/sendMessage and bot123456_$TG_SECRET_HALF" >"$CFX/tg.err"
  local out; out=$(in_notify sc_tg_send 2>&1)
  [[ $out != *"$TG_SECRET_HALF"* && $out != *"$TG_TOKEN"* ]] || { fail "the token leaked: $out"; return 1; }
  [[ $out == *"<token>"* ]] || { fail "nothing was redacted: $out"; return 1; }
}

test_the_token_is_only_sent_to_telegram() {
  printf 'Hello\n' >"$SANDBOX/report.txt"
  T_TG_API=https://evil.example.net
  local out; out=$(in_notify sc_tg_send 2>&1)
  [[ $(results_of "$out") == "err|refusing to send the Telegram token to https://evil.example.net (only api.telegram.org is allowed)" ]] || { fail "got: $out"; return 1; }
  assert_eq "$(tg_calls)" 0 || return 1
  T_TG_API=https://localhost:8443                                # loopback is accepted (for tests)
  out=$(in_notify sc_tg_send 2>&1)
  assert_eq "$(results_of "$out")" "ok|1" && assert_eq "$(tg_calls)" 1
}

test_the_message_text_keeps_newlines_and_utf8() {
  printf 'Docker Image Update Report\nProject: caf\xc3\xa9 \xe2\x82\xac & 100%% + more\n' >"$SANDBOX/report.txt"
  local out; out=$(in_notify sc_tg_send 2>&1)
  assert_eq "$(results_of "$out")" "ok|1" || return 1
  assert_eq "$(<"$(tg_text 1)")" "$(printf '[docker-image-check] testhost: 3 updates available\n\nDocker Image Update Report\nProject: caf\xc3\xa9 \xe2\x82\xac & 100%% + more')"
}

test_the_telegram_timeout_is_validated() {
  local line
  for line in 'TELEGRAM_TIMEOUT=0' 'TELEGRAM_TIMEOUT=301' 'TELEGRAM_TIMEOUT=abc'; do
    { base_config; echo "$line"; } | write_config
    run_script
    assert_rc 2 || { fail "not rejected: $line"; return 1; }
  done
}

# =============================================================================
# Runner
# =============================================================================

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  filter=${1:-}
  if jq_path=$(command -v jq 2>/dev/null); then
    printf 'jq: real jq (%s) at %s\n\n' "$("$jq_path" --version 2>&1)" "$jq_path"
  else
    printf 'jq: not installed - using the Python stand-in (jq filters are NOT validated against real jq)\n\n'
  fi
  for t in $(compgen -A function test_); do
    [[ -z $filter || $t == *"$filter"* ]] || continue
    setup
    "$t"
    trc=$?
    if (( trc == 0 )); then
      PASS=$((PASS + 1))
      printf 'ok   %s\n' "$t"
    elif (( trc == 77 )); then
      SKIP=$((SKIP + 1))
      printf 'skip %s\n' "$t"
    else
      FAIL=$((FAIL + 1))
      FAILED_TESTS+=("$t")
      printf 'FAIL %s\n' "$t"
    fi
    teardown
  done

  printf '\n%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
  (( FAIL == 0 ))
fi

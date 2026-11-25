#!/usr/bin/env bash
# Validate the shipped systemd units with systemd's own parser.
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$(cd -- "$HERE/.." && pwd -P)
command -v systemd-analyze >/dev/null 2>&1 || {
  echo "integration_systemd: systemd-analyze is required" >&2
  exit 2
}

TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
mkdir -p "$TMP/etc/systemd/system" "$TMP/usr/lib/systemd/system" "$TMP/usr/local/bin"
# systemd-analyze resolves the default dependency on sysinit.target. A minimal
# stub keeps this validation isolated from the host systemd installation.
cat >"$TMP/usr/lib/systemd/system/sysinit.target" <<'UNIT'
[Unit]
Description=Test sysinit target
UNIT
install -m 0755 "$ROOT/docker-image-check.sh" "$TMP/usr/local/bin/docker-image-check.sh"
install -m 0644 "$ROOT/systemd/docker-image-check.service" "$TMP/etc/systemd/system/"
install -m 0644 "$ROOT/systemd/docker-image-check.timer" "$TMP/etc/systemd/system/"

systemd-analyze verify --root="$TMP" \
  "$TMP/etc/systemd/system/docker-image-check.service" \
  "$TMP/etc/systemd/system/docker-image-check.timer"
systemd-analyze calendar '*-*-* 06:00:00' >/dev/null

grep -Fqx 'Type=oneshot' "$ROOT/systemd/docker-image-check.service"
grep -Fqx 'Environment=HOME=/home/coder' "$ROOT/systemd/docker-image-check.service"
grep -Fqx 'User=coder' "$ROOT/systemd/docker-image-check.service"
grep -Fqx 'RuntimeDirectory=docker-image-check' "$ROOT/systemd/docker-image-check.service"
grep -Fqx 'ProtectSystem=strict' "$ROOT/systemd/docker-image-check.service"
grep -Fqx 'ProtectHome=read-only' "$ROOT/systemd/docker-image-check.service"
! grep -Fq 'SuccessExitStatus=3' "$ROOT/systemd/docker-image-check.service"
grep -Fqx 'Persistent=true' "$ROOT/systemd/docker-image-check.timer"
grep -Fqx 'RandomizedDelaySec=10m' "$ROOT/systemd/docker-image-check.timer"

echo "integration_systemd: service and timer units are valid"

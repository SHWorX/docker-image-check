#!/usr/bin/env bash
# Installer/uninstaller command-line and source-tree smoke tests.
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
ROOT=$(cd -- "$HERE/.." && pwd -P)

bash -n "$ROOT/install.sh" "$ROOT/uninstall.sh"
"$ROOT/install.sh" --help >/dev/null
"$ROOT/uninstall.sh" --help >/dev/null

for path in \
  "$ROOT/docker-image-check.sh" \
  "$ROOT/config.example" \
  "$ROOT/systemd/docker-image-check.service" \
  "$ROOT/systemd/docker-image-check.timer"; do
  [[ -f $path ]] || { echo "integration_installer: missing $path" >&2; exit 1; }
done

if (( EUID != 0 )); then
  if "$ROOT/install.sh" >/dev/null 2>&1; then
    echo "integration_installer: installer unexpectedly accepted an unprivileged invocation" >&2
    exit 1
  fi
  if "$ROOT/uninstall.sh" >/dev/null 2>&1; then
    echo "integration_installer: uninstaller unexpectedly accepted an unprivileged invocation" >&2
    exit 1
  fi
fi

echo "integration_installer: CLI, privilege guards, and installation inputs are valid"

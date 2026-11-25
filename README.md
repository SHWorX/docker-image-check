# Docker Image Update Checker

A lightweight Bash utility that checks running Docker containers for newer
images in their registries and sends a consolidated report by email and,
optionally, Telegram.

**Monitoring only:** the checker never pulls images, updates or restarts
containers, or modifies Docker resources. Updates remain a manual operation.

## Requirements

- Linux with systemd
- Bash, Docker CLI, `curl`, `jq`, and `flock`
- `sha256sum` and standard GNU utilities
- A Linux user named `coder`, with access to Docker (normally via the `docker`
  group)

## Installation

Extract the project archive and enter its directory:

```bash
tar -xzf Docker_Update_Checker_Implemented.tar.gz
cd Docker_Update_Checker
```

Run the installer as root:

```bash
sudo ./install.sh
```

On a fresh installation, the installer places the example configuration at
`/etc/docker-image-check/config.conf` and deliberately leaves the timer
disabled. Edit the configuration:

```bash
sudo nano /etc/docker-image-check/config.conf
```

At minimum, configure `SMTP_HOST`, `EMAIL_FROM`, and `EMAIL_TO`. Configure
SMTP security and credentials as required. Telegram is optional; enable it
with `TELEGRAM_ENABLED=true` and provide the bot token and chat ID.

Then run the installer again to enable and start the daily timer:

```bash
sudo ./install.sh
```

You can provide your own initial configuration instead of the example:

```bash
sudo ./install.sh --config /path/to/config.conf
```

The configuration is installed with owner `coder:coder` and permissions
`0600`. Re-running the installer preserves an existing configuration and
enforces those permissions; it does not overwrite credentials or local
settings.

The installer expects the `coder` account and `docker` group to exist. Ensure
that `coder` has Docker access before relying on scheduled checks.

## Usage

Run a check manually:

```bash
sudo -u coder /usr/local/bin/docker-image-check.sh
```

Run checks without sending notifications:

```bash
sudo -u coder /usr/local/bin/docker-image-check.sh --dry-run
```

Show command-line help:

```bash
/usr/local/bin/docker-image-check.sh --help
```

The systemd timer runs the checker daily at **06:00**, with a randomized delay
of up to 10 minutes. `Persistent=true` causes a missed run to be triggered
when the timer becomes active again.

Check timer and service status:

```bash
systemctl status docker-image-check.timer
systemctl list-timers docker-image-check.timer
systemctl status docker-image-check.service
```

View service logs:

```bash
journalctl -u docker-image-check.service
```

The notification policy is controlled by `NOTIFICATION_POLICY`:

- `always` — send a report on every run.
- `updates` — notify only when updates are available.
- `updates-or-errors` — notify when updates are available or a check fails
  (the default).

## Uninstallation

Run the uninstaller as root:

```bash
sudo ./uninstall.sh
```

This stops and disables the timer and removes the installed script and
systemd unit files. **The configuration and credentials are retained** at
`/etc/docker-image-check/config.conf`.

To also permanently remove the configuration and credentials:

```bash
sudo ./uninstall.sh --purge-config
```

## Exit codes

| Code | Meaning |
|---:|---|
| `0` | Checks completed successfully |
| `1` | One or more image or registry checks failed |
| `2` | Configuration or dependency error |
| `3` | Another execution is already running |
| `4` | Required email notification delivery failed |

An available update is not itself an execution failure. Optional Telegram
delivery failures are logged as warnings and do not change the exit code.

## Project files

- `docker-image-check.sh` — main checker
- `config.example` — initial configuration template
- `install.sh`, `uninstall.sh` — installation and removal
- `systemd/` — systemd service and timer units
- `tests/` — test suite
- `Architecture_and_Technical_Specifications.md` — detailed design and behavior

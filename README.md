# Docker Image Check
 
A lightweight, non-intrusive Bash utility designed to audit running Docker containers against their upstream registries. Stay informed about available updates without the risk of automatic pulls or service restarts.
 
## Overview
This tool bridges the gap between manual checks and automated "watchdog" services. It provides administrators with a consolidated report of which containers are running outdated images, while strictly adhering to a **monitoring-only** policy. It never modifies your Docker environment, ensuring that updates remain a deliberate, manual operation.
 
## Key Features
- **Non-Intrusive Auditing**: Never pulls images, restarts containers, or modifies Docker resources.
- **Advanced Manifest Resolution**: Handles complex registry interactions, including image indexes, platform selection, and digest verification.
- **Automatic Container Discovery**: Scans all running containers, including those managed by Docker Compose.
- **Granular Exclusions**: Easily skip specific containers or image patterns via configuration.
- **Consolidated Reporting**: Receive detailed audit results via SMTP Email and/or Telegram Bot notifications.
- **Optional Scheduling**: Use a systemd timer, a classic cron job, or schedule it yourself. The tool itself does not depend on systemd.
 
## System Requirements
- **Operating System**: Linux. `systemd` is optional; `cron` (or any other scheduler) works equally well.
- **Shell**: Bash 5.0 or newer.
- **Dependencies**: `docker`, `curl`, `jq`, `flock`, `sha256sum`, and standard GNU utilities.
- **Permissions**: A designated service account (non-root recommended) with access to the `docker` group.
 
## Installation
 
### 1. Preparation
Extract the archive and enter the project directory:
```bash
tar -xzf docker-image-check.tar.gz
cd docker-image-check
```
 
### 2. Deployment
Run the installer as root. You must specify the system user account that will perform the checks (e.g., `coder` or your own username), and you can choose how the check is scheduled:
```bash
sudo ./install.sh --user <username> --scheduler systemd   # systemd service + daily timer
sudo ./install.sh --user <username> --scheduler cron      # /etc/cron.d job
sudo ./install.sh --user <username> --scheduler none      # no schedule; you run it yourself
```
Without `--scheduler`, systemd is used if it is the running init system, otherwise cron if `/etc/cron.d` exists, otherwise none. Your choice is remembered, so later runs of `./install.sh` need no `--scheduler`. Passing a different one switches over and removes the old integration.

The installer copies the script to `/usr/local/bin` and creates the configuration directory. With `systemd` it also installs the service and timer units; with `cron` it installs `/etc/cron.d/docker-image-check`.

### 3. Configuration
The installer places a template at `/etc/docker-image-check/config.conf`. Edit this file to provide your SMTP credentials and notification preferences:
```bash
sudo nano /etc/docker-image-check/config.conf
```
*Note: The tool requires valid SMTP settings before the installer creates the schedule (systemd timer or cron job).*

### 4. Activation
After configuring your credentials, run the installer one more time to enable the schedule:
```bash
sudo ./install.sh
```
With `cron`, the default schedule is daily at 06:00. Choose another with `--cron-schedule`, for example every Monday at 07:30:
```bash
sudo ./install.sh --scheduler cron --cron-schedule "30 7 * * 1"
```
With `none`, the installer prints a crontab line you can add yourself with `crontab -e`.

## Usage
 
### Manual Audit
Trigger an immediate check using your service account:
```bash
sudo -u <username> /usr/local/bin/docker-image-check.sh
```
 
### Dry Run
Verify container discovery and registry connectivity without sending notifications:
```bash
/usr/local/bin/docker-image-check.sh --dry-run
```
 
### Maintenance and Monitoring
**systemd:**
```bash
# Check the status of the daily timer
systemctl status docker-image-check.timer

# View the execution history and logs
journalctl -u docker-image-check.service
```
If `systemctl status docker-image-check.timer` shows this output:
```bash
○ docker-image-check.timer - Daily Docker Image Update Check
     Loaded: loaded (/etc/systemd/system/docker-image-check.timer; disabled; preset: enabled)
     Active: inactive (dead)
    Trigger: n/a
   Triggers: ● docker-image-check.service
```
Then the timer is not enabled. To enable the timer, execute this command:
```bash
systemctl enable --now docker-image-check.timer
```
**cron:**
```bash
# The installed job
cat /etc/cron.d/docker-image-check

# Output of every scheduled run (rotated weekly if logrotate is installed)
tail /var/log/docker-image-check.log
```

### Runtime directory and lock
The checker takes a lock so two runs never overlap. With systemd the lock lives in `/run/docker-image-check`; otherwise (cron, manual runs) it uses a private per-user directory `/tmp/docker-image-check-<uid>`. No manual setup is required.

## Notification example
Notifications in both ways (email and Telegram) will look like the example below.
```plain
Docker Image Update Report
==========================

Date: 2026-12-02 10:16:19
Host: rpi41

UPDATE_AVAILABLE
----------------

Container: fail2ban-ui
Project: fail2ban-ui
Service: fail2ban-ui
Image: swissmakers/fail2ban-ui:latest
Reason: a different image is published for this platform
Compared: platform image manifest (linux/arm64/v8)

Local digest:
sha256:857c073dd703ee608536f6dec99350e4667f95a5b3869c8ad734f899669086ef

Remote digest:
sha256:e0daf1a12a80d7ab3b1e0850956362fab71e9fb5a8c26771918cdebf8fdb4470

Project directory:
/var/Docker/fail2ban-ui

Compose file(s):
/var/Docker/fail2ban-ui/docker-compose.yml

UP_TO_DATE
----------

Container: pihole
Project: pi-hole
Service: pihole
Image: pihole/pihole:latest

Summary
=======

Updates available: 1
Up to date: 1
Failed checks: 0
Skipped: 0
```

## Troubleshooting (Exit Codes)
The utility communicates its status via the following exit codes:
- **0**: Check completed successfully (regardless of update status).
- **1**: Audit failure (one or more registries returned errors).
- **2**: Configuration or dependency error.
- **3**: Resource lock (another instance is currently running).
- **4**: Notification failure (the report could not be delivered).
 
## Uninstallation
To remove the script and its scheduler integration (systemd units and/or cron job) while preserving your configuration:
```bash
sudo ./uninstall.sh
```
To perform a complete cleanup, including credentials and the cron log:
```bash
sudo ./uninstall.sh --purge-config
```
## License
Docker Image Check is open-sourced software licensed under the [MIT License](./LICENSE.md).
 
---
*Built for reliability and manual oversight in Docker environments.*
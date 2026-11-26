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
- **Systemd Integration**: Reliable scheduling via native systemd timers with randomized delays and persistence.
 
## System Requirements
- **Operating System**: Linux with `systemd`.
- **Shell**: Bash 5.0 or newer.
- **Dependencies**: `docker`, `curl`, `jq`, `flock`, `sha256sum`, and standard GNU utilities.
- **Permissions**: A designated service account (non-root recommended) with access to the `docker` group.

## Example Email Notification
This is an example of how the notification via email looks like:
```plain  
Docker Image Update Report
==========================

Date: 2026-11-25 21:52:34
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
sha256:8e008489b67c5b4fcb7bdcc6c75eb543d122c0c50a53928f9c785a9ab84d369d

Remote digest:
sha256:857c073dd703ee608536f6dec99350e4667f95a5b3869c8ad734f899669086ef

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
 
## Installation
 
### 1. Preparation
Extract the archive and enter the project directory:
```bash
tar -xzf docker-image-check.tar.gz
cd docker-image-check
```
 
### 2. Deployment
Run the installer as root. You must specify the system user account that will perform the checks (e.g., `coder` or your own username):
```bash
sudo ./install.sh --user <username>
```
This command installs the script to `/usr/local/bin`, creates the configuration directory, and sets up the systemd service units.
 
### 3. Configuration
The installer places a template at `/etc/docker-image-check/config.conf`. Edit this file to provide your SMTP credentials and notification preferences:
```bash
sudo nano /etc/docker-image-check/config.conf
```
*Note: The tool requires valid SMTP settings to enable automated scheduling.*
 
### 4. Activation
After configuring your credentials, run the installer one more time to enable and start the daily systemd timer:
```bash
sudo ./install.sh
```
 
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
Manage the automated schedule and view logs using standard systemd tools:
```bash
# Check the status of the daily timer
systemctl status docker-image-check.timer
 
# View the execution history and logs
journalctl -u docker-image-check.service
```
 
## Troubleshooting (Exit Codes)
The utility communicates its status via the following exit codes:
- **0**: Check completed successfully (regardless of update status).
- **1**: Audit failure (one or more registries returned errors).
- **2**: Configuration or dependency error.
- **3**: Resource lock (another instance is currently running).
- **4**: Notification failure (the report could not be delivered).
 
## Uninstallation
To remove the script and systemd units while preserving your configuration:
```bash
sudo ./uninstall.sh
```
To perform a complete cleanup, including credentials and logs:
```bash
sudo ./uninstall.sh --purge-config
```
 
---
*Built for reliability and manual oversight in Docker environments.*
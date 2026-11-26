#!/usr/bin/env bash
# Install everything the testbed needs. Run once, as root, inside WSL Ubuntu 22.04
# (systemd must be enabled in WSL: /etc/wsl.conf contains "[boot]" and "systemd=true").
#
#   sudo bash testbed/setup/install.sh
#
# - BIND 9 (named, rndc, dig), tcpdump, iproute2 (tc netem), python3 from Ubuntu
# - Rspamd from the official Rspamd apt repository (Ubuntu's own package is 2.7 from 2021)
# The services are disabled afterwards: tb.sh starts named and Rspamd itself.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "run as root"; exit 1; }
grep -q 'Ubuntu 22.04' /etc/os-release || echo "warning: tested on Ubuntu 22.04 only"
[[ -d /run/systemd/system ]] || { echo "systemd is not running (enable it in /etc/wsl.conf)"; exit 1; }

apt-get update -qq
apt-get install -y -q --no-install-recommends \
  bind9 bind9-utils bind9-dnsutils tcpdump iproute2 python3 curl wget gnupg lsb-release ca-certificates
systemctl disable --now named 2>/dev/null || true

mkdir -p /etc/apt/keyrings
wget -q -O- https://rspamd.com/apt-stable/gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/rspamd.gpg
echo "deb [signed-by=/etc/apt/keyrings/rspamd.gpg] http://rspamd.com/apt-stable/ $(lsb_release -c -s) main" \
  > /etc/apt/sources.list.d/rspamd.list
apt-get update -qq
apt-get install -y -q --no-install-recommends rspamd
systemctl disable --now rspamd 2>/dev/null || true

echo "--- installed versions"
named -v
rspamd --version 2>/dev/null | grep -m1 -i version || true
python3 --version
tcpdump --version 2>&1 | head -1

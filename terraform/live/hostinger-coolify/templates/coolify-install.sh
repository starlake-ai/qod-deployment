#!/usr/bin/env bash
# Hostinger post-install script: runs once as root after the OS template is
# provisioned. Installs Coolify (the installer brings its own Docker engine).
set -euo pipefail
exec > >(tee -a /var/log/qod-coolify-init.log) 2>&1

echo "== qod coolify install: $(date -Is) =="
export DEBIAN_FRONTEND=noninteractive

# First boot may still hold the apt lock (unattended-upgrades).
for i in $(seq 1 60); do
  if ! fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; then break; fi
  echo "waiting for apt lock ($i/60)..."
  sleep 5
done

curl -fsSL https://cdn.coollabs.io/coolify/install.sh | bash

echo "== qod coolify install done: $(date -Is) =="

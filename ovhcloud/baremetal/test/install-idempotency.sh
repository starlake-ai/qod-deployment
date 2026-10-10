#!/usr/bin/env bash
# Runs install.sh twice in a clean ubuntu:24.04 container. The first run must
# change things, the second must report "changed: 0". Live steps (systemctl
# start, nft -f, netplan apply) are skipped: there is no systemd in the
# container. Needs network (apt, uv, PyPI).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
docker run --rm -v "$ROOT:/src:ro" ubuntu:24.04 bash -c '
  set -euo pipefail
  apt-get update -qq >/dev/null
  cp -r /src /tmp/bm
  # (a) fresh host, no env file: install.sh installs the example and stops
  if /tmp/bm/install.sh > /tmp/fresh.log 2>&1; then echo "fresh run should fail"; exit 1; fi
  grep -q "change-me" /tmp/fresh.log || { echo "fresh run did not mention change-me"; cat /tmp/fresh.log; exit 1; }
  test "$(stat -c "%a %U:%G" /etc/qod/qod.env)" = "600 qod:qod"
  if /tmp/bm/install.sh > /tmp/example.log 2>&1; then echo "untouched example should fail"; exit 1; fi
  grep -q "^ERROR: " /tmp/example.log || { echo "no ERROR lines for the example"; cat /tmp/example.log; exit 1; }
  ! grep -Eq "ducklake|s3\.gra\.io|/etc/qod/tls/privkey" /tmp/example.log || { echo "example value leaked"; cat /tmp/example.log; exit 1; }
  install -m 600 /tmp/bm/test/fixtures/qod.env.valid /etc/qod/qod.env
  # A bare metal host has no policy-rc.d (the docker image does): install.sh must bring its
  # own around the package install and remove it, and keep one it did not create.
  rm -f /usr/sbin/policy-rc.d
  /tmp/bm/install.sh > /tmp/run1.log 2>&1 || { cat /tmp/run1.log; exit 1; }
  test ! -e /usr/sbin/policy-rc.d || { echo "install.sh left its policy-rc.d behind"; exit 1; }
  printf "#!/bin/sh\n# sentinel\nexit 101\n" >/usr/sbin/policy-rc.d; chmod 755 /usr/sbin/policy-rc.d
  /tmp/bm/install.sh > /tmp/run2.log 2>&1 || { cat /tmp/run2.log; exit 1; }
  grep -q sentinel /usr/sbin/policy-rc.d || { echo "install.sh removed a policy-rc.d it did not create"; exit 1; }
  command -v caddy >/dev/null || { echo "caddy not installed"; exit 1; }
  grep "changed:" /tmp/run1.log
  tail -1 /tmp/run1.log; tail -1 /tmp/run2.log
  grep -q "install.sh: done, changed: 0$" /tmp/run2.log || { echo "second run changed something:"; grep "changed:" /tmp/run2.log; exit 1; }
  ! tail -1 /tmp/run1.log | grep -q "changed: 0$" || { echo "first run changed nothing"; exit 1; }
  test -x /usr/local/bin/qod
  UV_TOOL_DIR=/opt/qod/tools /usr/local/bin/uv tool list | grep -q "^qod v0.9.11$"
  test "$(stat -c "%a %U" /etc/qod/qod.env)" = "600 qod"
  test "$(stat -c "%a %U" /fastdisk/duckdb-tmp)" = "700 qod"
  grep -q "Environment=QOD_VERSION=0.9.11" /etc/systemd/system/qod-manager.service.d/10-version.conf
  test "$(stat -c "%a" /opt/qod-deploy/caddy-cert-hook.sh)" = 755
  setpriv --reuid=qod --regid=qod --clear-groups /usr/local/bin/qod --help >/dev/null
  test -L /etc/systemd/system/multi-user.target.wants/qod-manager.service
  echo IDEMPOTENT_OK'

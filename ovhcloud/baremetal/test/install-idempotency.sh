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
  mkdir -p /etc/qod
  install -m 600 /tmp/bm/test/fixtures/qod.env.valid /etc/qod/qod.env
  /tmp/bm/install.sh > /tmp/run1.log 2>&1 || { cat /tmp/run1.log; exit 1; }
  /tmp/bm/install.sh > /tmp/run2.log 2>&1 || { cat /tmp/run2.log; exit 1; }
  grep "changed:" /tmp/run1.log
  tail -1 /tmp/run1.log; tail -1 /tmp/run2.log
  grep -q "install.sh: done, changed: 0$" /tmp/run2.log || { echo "second run changed something:"; grep "changed:" /tmp/run2.log; exit 1; }
  ! tail -1 /tmp/run1.log | grep -q "changed: 0$" || { echo "first run changed nothing"; exit 1; }
  test -x /usr/local/bin/qod
  UV_TOOL_DIR=/opt/qod/tools /usr/local/bin/uv tool list | grep -q "^qod v0.9.11$"
  test "$(stat -c "%a %U" /etc/qod/qod.env)" = "600 qod"
  test "$(stat -c "%a %U" /fastdisk/duckdb-tmp)" = "700 qod"
  grep -q "Environment=QOD_VERSION=0.9.11" /etc/systemd/system/qod-manager.service.d/10-version.conf
  test -L /etc/systemd/system/multi-user.target.wants/qod-manager.service
  echo IDEMPOTENT_OK'

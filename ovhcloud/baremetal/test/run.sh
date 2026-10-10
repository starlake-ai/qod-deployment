#!/usr/bin/env bash
# Offline test suite: shellcheck, bats unit tests, static config validation,
# install idempotency. Needs shellcheck and docker on the workstation.
#   ./test/run.sh [unit|static|idempotency|all]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
what="${1:-all}"

run_shellcheck() {
  find "$ROOT" -name '*.sh' -print0 | xargs -0 shellcheck -S warning -x -P SCRIPTDIR
}
run_unit() {
  # On a macOS workstation /bin/bash is 3.2: exercise the smoke trap paths under it first.
  "$ROOT/test/bash32.sh"
  docker build -q -t qod-bm-bats -f "$ROOT/test/Dockerfile.bats" "$ROOT/test" >/dev/null
  docker run --rm -v "$ROOT:/code:ro" -w /code qod-bm-bats -r test/unit
}
case "$what" in
  unit) run_shellcheck; run_unit ;;
  static) "$ROOT/test/static.sh" ;;
  idempotency) "$ROOT/test/install-idempotency.sh" ;;
  all) run_shellcheck; run_unit; "$ROOT/test/static.sh"; "$ROOT/test/install-idempotency.sh" ;;
  *) echo "usage: run.sh [unit|static|idempotency|all]" >&2; exit 2 ;;
esac

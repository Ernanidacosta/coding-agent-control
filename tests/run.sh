#!/bin/bash
# tests/run.sh — run the bats suite with bounded parallelism.
#
# bats exits 0 after executing nothing when GNU parallel is missing, so a
# plain `bats --jobs N` in the verification contract would let the required
# test check report success without running a single test. This runner
# refuses to report success unless every collected test reported a result,
# and it never falls back to a serial run on its own.

set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd) || exit 1
cd "$ROOT" || exit 1

# In a receipt run bubblewrap creates /etc as a runner-owned directory on
# its read-only root. Nested authority fixtures also check the mode of each
# system trust parent. Remount the exposed files under non-writable parents.
if [ "$ROOT" = /workspace ] && [ "${TMPDIR:-}" = /runtime/tmp ]; then
  test_etc=(--tmpfs /etc)
  for path in /etc/ld.so.cache /etc/nsswitch.conf /etc/passwd /etc/group \
    /etc/resolv.conf /etc/hosts /etc/localtime /etc/ssl/certs /etc/ssl/cert.pem; do
    [ ! -e "$path" ] || test_etc+=(--ro-bind "$path" "$path")
  done
  # Use the same scratch mount at /tmp. The inner fixtures may bind their
  # tool directories from there, and reserve /runtime for their own scratch.
  # TLS fixtures supply their own certificate parameters; the host config is absent.
  exec bwrap --unshare-user --unshare-pid --cap-drop ALL --die-with-parent \
    --ro-bind / / --proc /proc --dev /dev --bind /runtime /runtime --bind /tmp /tmp \
    --bind /dev/shm /dev/shm "${test_etc[@]}" --chmod 0555 /etc/ssl --chmod 0555 /etc --remount-ro /etc \
    --setenv TMPDIR /tmp --setenv OPENSSL_CONF /dev/null -- bash "$ROOT/tests/run.sh"
fi

# The verification caller can be a Git hook with a different index and gitdir.
# shellcheck source=tests/helpers.bash
. "$ROOT/tests/helpers.bash" || exit 1
clear_fixture_git_environment || exit 1

# A host Stop wrapper exports its identity for the shared handler, and the
# verification that runs this suite inherits it. Tests set their own host.
unset CODING_AGENT_CONTROL_HOST

# Six, not four. The suite outgrew the required-check budget at four jobs once
# the authority's crash and receipt coverage landed: a full run measured 360s at
# four against a 360-second limit, and 322-333s at six across three repeated
# runs on an idle twelve-core machine. The budget itself is unchanged.
#
# That margin is real but not generous, and it is machine-dependent: the figures
# above are one host. A slower or busier machine should set BATS_JOBS explicitly
# rather than assume this default fits.
#
# This is a default, not a policy. Any value still wins over it, and BATS_JOBS=1
# remains the serial path that needs no GNU parallel.
JOBS=${BATS_JOBS:-6}
case "$JOBS" in
  ''|*[!0-9]*|0)
    printf 'BATS_JOBS must be a positive integer; got %s\n' "$JOBS" >&2
    exit 2
    ;;
esac

if [ "$JOBS" -gt 1 ] && ! command -v parallel >/dev/null 2>&1; then
  printf 'GNU parallel is required for BATS_JOBS=%s. Install it, or set BATS_JOBS=1.\n' "$JOBS" >&2
  exit 127
fi

expected=$(bats --count tests/) || exit 1
case "$expected" in
  ''|*[!0-9]*|0)
    printf 'Could not determine the expected test count (got %s).\n' "$expected" >&2
    exit 1
    ;;
esac

log=$(mktemp "${TMPDIR:-/tmp}/agent-md-bats.XXXXXX") || exit 1
trap 'rm -f "$log"' EXIT

if [ "$JOBS" -gt 1 ]; then
  bats --jobs "$JOBS" tests/ 2>&1 | tee "$log"
else
  bats tests/ 2>&1 | tee "$log"
fi
status=${PIPESTATUS[0]}

executed=$(grep -cE '^(ok|not ok) ' "$log")
if [ "$executed" -ne "$expected" ]; then
  printf 'Suite reported %s of %s collected tests; an incomplete run is not success.\n' \
    "$executed" "$expected" >&2
  exit 1
fi

exit "$status"

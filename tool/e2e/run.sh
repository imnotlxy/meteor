#!/usr/bin/env bash
# Runs the end-to-end scenarios in integration_test/ whose file name contains
# the optional filter. They run in a bubblewrap sandbox with its own PID and
# network namespaces and its own /tmp. The kernel tears all of that down when
# the sandbox ends or this script dies, however it dies, so no trap has to
# clean up. Screenshots and logs end up in E2E_OUT, by default a new directory
# under build/e2e. A second run in the same checkout fails at once, because
# runs share .dart_tool and the build directory.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
cd "$repo"
export E2E_FILTER=${1:-}

for tool in bwrap flock sway dbus-run-session dbus-monitor curl; do
  command -v "$tool" >/dev/null || {
    echo "$tool not found; see \"End-to-end tests\" in README.md" >&2
    exit 1
  }
done

# The lock is on the checkout itself because `flutter clean` can delete any
# lock file inside it while a run holds that file. Only this script holds it:
# a daemon such as sccache would inherit it and keep it past the end of the
# run, and a sandbox still being torn down would turn away the next run.
exec 9<"$repo"
flock --nonblock 9 || {
  echo "another end-to-end run is using $repo" >&2
  exit 1
}

if [ -z "${E2E_OUT:-}" ]; then
  mkdir -p build/e2e
  E2E_OUT=$(mktemp -d "build/e2e/$(date +%Y%m%d-%H%M%S).XXXXXX")
fi
mkdir -p "$E2E_OUT"
E2E_OUT=$(cd "$E2E_OUT" && pwd)
export E2E_OUT

# What needs the network happens here, because the sandbox has none.
{
  METEOR_E2E_CONTINUWUITY=$(tool/e2e/homeservers/continuwuity.sh)
  flutter pub get >/dev/null
  flutter build linux --debug --no-pub >"$E2E_OUT/build.log" 2>&1 || {
    echo "the build failed, see $E2E_OUT/build.log" >&2
    exit 1
  }
  cargo build -p hub --example e2e_device >>"$E2E_OUT/build.log" 2>&1 || {
    echo "the build failed, see $E2E_OUT/build.log" >&2
    exit 1
  }
  METEOR_E2E_SDK_DEVICE=$(cargo metadata --no-deps --format-version 1 |
    sed -n 's/.*"target_directory":"\([^"]*\)".*/\1/p')/debug/examples/e2e_device
} 9<&-
export METEOR_E2E_CONTINUWUITY METEOR_E2E_SDK_DEVICE

# The binds come after the tmpfs so that they stay visible if they are in /tmp.
# The D-Bus daemon and what it activates are noisy, so only session.sh gets
# the terminal, as file descriptor 3.
bwrap \
  --die-with-parent --new-session --unshare-pid --unshare-net \
  --dev-bind / / --proc /proc --tmpfs /tmp \
  --bind "$repo" "$repo" --bind "$E2E_OUT" "$E2E_OUT" \
  --setenv TMPDIR /tmp \
  bash -c 'exec dbus-run-session -- tool/e2e/session.sh \
    3>&1 >"$E2E_OUT/session.log" 2>&1' 9<&-

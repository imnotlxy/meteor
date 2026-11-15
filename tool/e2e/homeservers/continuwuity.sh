#!/usr/bin/env bash
# Prints the path of the pinned continuwuity binary for this machine,
# downloading and verifying it into the cache on first use.
set -euo pipefail

version=26.11.0-alpha.2
case "$(uname -m)" in
  aarch64)
    arch=arm64
    sha256=20889aa933055e0f24fdc13f9f728ac2d386de9bd517437780353b8e0ae12539
    ;;
  x86_64)
    arch=amd64
    sha256=478bc4fe23db0bca5729e8777555f9127a820cf3d484454e79ffe60805b01a7f
    ;;
  *)
    echo "no continuwuity release for $(uname -m)" >&2
    exit 1
    ;;
esac

cache=$HOME/.cache/meteor-e2e
binary=$cache/continuwuity-$version-$arch
if [ ! -x "$binary" ]; then
  mkdir -p "$cache"
  download=$(mktemp "$binary.XXXXXX")
  trap 'rm -f "$download"' EXIT
  curl -fsSL --output "$download" \
    "https://forgejo.ellis.link/continuwuation/continuwuity/releases/download/v$version/conduwuit-linux-static-$arch"
  echo "$sha256  $download" | sha256sum --check --quiet
  chmod +x "$download"
  mv "$download" "$binary"
fi
echo "$binary"

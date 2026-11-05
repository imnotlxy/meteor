#!/usr/bin/env bash
# Prints the path of the pinned continuwuity binary for this machine,
# downloading and verifying it into the cache on first use.
set -euo pipefail

version=26.9.1
case "$(uname -m)" in
  aarch64)
    arch=arm64
    sha256=f70e20f17a3032b37db3f00eee3814b125dd0f9ab8c5dc72812c8264dc2548c5
    ;;
  x86_64)
    arch=amd64
    sha256=7beff208482cf9c7bb35c4a393cb7a7b2f241d2e2c0c7fe3c0b6a8d4add6b2d7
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

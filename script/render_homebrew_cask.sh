#!/usr/bin/env bash
set -euo pipefail

if [[ "$#" -ne 3 ]]; then
  echo "usage: $0 <version> <sha256> <output-path>" >&2
  exit 2
fi

VERSION="$1"
SHA256="$2"
OUTPUT_PATH="$3"

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  echo "version must use major.minor or major.minor.patch format, like 0.1.0" >&2
  exit 2
fi

if [[ ! "$SHA256" =~ ^[0-9a-f]{64}$ ]]; then
  echo "sha256 must be 64 lowercase hexadecimal characters" >&2
  exit 2
fi

mkdir -p "$(dirname "$OUTPUT_PATH")"

cat >"$OUTPUT_PATH" <<CASK
cask "myterm" do
  version "$VERSION"
  sha256 "$SHA256"

  url "https://github.com/GordonBeeming/myterm/releases/download/v#{version}/myterm-#{version}-aarch64.dmg"
  name "MyTerm"
  desc "Native macOS workspaces for terminal and browser tabs"
  homepage "https://github.com/GordonBeeming/myterm"

  depends_on macos: :tahoe
  depends_on arch: :arm64

  app "myterm.app"

  caveats do
    <<~EOS
      Uninstalling the app keeps your MyTerm configuration and local server data.
      For standalone server setup, see https://github.com/GordonBeeming/myterm/blob/main/docs/MAC_SERVER.md
    EOS
  end
end
CASK

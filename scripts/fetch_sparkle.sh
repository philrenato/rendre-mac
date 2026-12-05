#!/bin/zsh
# Fetches Sparkle 2.10.0 (framework + bin/ tools: generate_keys, sign_update, generate_appcast) into vendor/sparkle.
set -euo pipefail
cd "${0:A:h}/.."
V=2.10.0
T=$(mktemp -d)
curl -fsSLo "$T/s.tar.xz" "https://github.com/sparkle-project/Sparkle/releases/download/$V/Sparkle-$V.tar.xz"
# the archive this repo was built and signed with; a release signs what is inside it with the Developer ID
echo "c2bf58aa8387266ac179357b1415d6f2635f044da8be41042af32425dae6da0c  $T/s.tar.xz" | shasum -a 256 -c - >/dev/null || { echo "Sparkle-$V.tar.xz is not the expected archive"; exit 1; }
mkdir -p "$T/x" vendor/sparkle && tar -xJf "$T/s.tar.xz" -C "$T/x"
rm -rf vendor/sparkle/Sparkle.framework vendor/sparkle/bin
ditto "$T/x/Sparkle.framework" vendor/sparkle/Sparkle.framework
ditto "$T/x/bin" vendor/sparkle/bin
cp "$T/x/LICENSE" vendor/sparkle/LICENSE
rm -rf "$T"
echo "Sparkle $V in vendor/sparkle"

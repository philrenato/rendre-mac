#!/bin/zsh
# Fetches Open Image Denoise 2.5.1 into vendor/oidn (arm64, Metal device) or, for x86_64, into vendor/oidn-x86_64; the argument
# (arm64 or x86_64) defaults to this Mac's architecture. The Intel release has the CPU device only; it is built with its own
# ISPC kernels, nothing to compile here.
set -euo pipefail
cd "${0:A:h}/../vendor"
V=2.5.1
ARCH=${1:-$(uname -m)}
case $ARCH in
  arm64)  SHA=98e0aca8e7ab69e9f4f0191582a500fd8b0d9085d68662f18ab6469e934a6efd; DEST=oidn;;
  x86_64) SHA=a4341639005a33ce0d944bd7c771ce34de1465be7eb3189b7c3b5b0064429832; DEST=oidn-x86_64;;
  *) echo "arch is arm64 or x86_64"; exit 2;;
esac
T=$(mktemp -d)
curl -fsSLo "$T/o.tar.gz" "https://github.com/RenderKit/oidn/releases/download/v$V/oidn-$V.$ARCH.macos.tar.gz"
echo "$SHA  $T/o.tar.gz" | shasum -a 256 -c - >/dev/null || { echo "oidn-$V ($ARCH) is not the expected archive"; exit 1; }
tar xzf "$T/o.tar.gz" -C "$T"
rm -rf $DEST/lib $DEST/bin; mkdir -p $DEST
cp -R "$T/oidn-$V.$ARCH.macos/lib" $DEST/; cp -R "$T/oidn-$V.$ARCH.macos/include" $DEST/; cp -R "$T/oidn-$V.$ARCH.macos/doc" $DEST/
rm -rf "$T"

#!/bin/zsh
# Builds the openNURBS and OpenCascade slices Rendre links, each at macOS 14, into vendor/universal/<lib>-<arch>/.
# scripts/build_universal.sh then puts them in place. Needs cmake and a network connection (the sources are cloned).
#   ARCHS   architectures to build, space separated; default this Mac's (uname -m). ARCHS="arm64 x86_64" builds both.
# OpenCascade is a long build; an Intel Mac builds x86_64 only by default.
set -e
V="${0:A:h}/../vendor"
ARCHS=(${=ARCHS:-$(uname -m)})
mkdir -p $V/universal
for A in $ARCHS; do
  [[ -f $V/universal/opennurbs-$A/lib/libopennurbsStatic.a ]] || ARCH=$A MINOS=14.0 OUT=$V/universal/opennurbs-$A $V/opennurbs/build.sh
  [[ -x $V/universal/occt-$A/bin/rendre-occt ]] || ARCH=$A MINOS=14.0 OUT=$V/universal/occt-$A JOBS=8 zsh $V/occt/build.sh
done
echo "vendor slices done: $ARCHS"

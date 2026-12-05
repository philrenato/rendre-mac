#!/bin/zsh
# Puts the vendored libraries into vendor/universal/ (what Package.swift links when it is there and what make_app.sh bundles):
# openNURBS (static), OpenCascade's toolkits and rendre-occt, and OpenImageDenoise with its oneTBB.
#   ARCHS   architectures, space separated; default this Mac's (uname -m). Two are joined with lipo, one is copied.
# Run scripts/build_vendor_slices.sh first (same ARCHS), then scripts/fetch_oidn.sh for each architecture (arm64 goes to
# vendor/oidn, x86_64 to vendor/oidn-x86_64). OIDN's Metal device is arm64-only: an x86_64 slice denoises on the CPU.
set -euo pipefail
V="${0:A:h}/../vendor"
U=$V/universal
ARCHS=(${=ARCHS:-$(uname -m)})
oidn_dir() { [[ $1 == arm64 ]] && print $V/oidn || print $V/oidn-$1; }
fat() {  # out, then the inputs: one input is copied, several are joined with lipo
  local out=$1; shift
  if (( $# == 1 )); then cp $1 $out; else lipo -create "$@" -output $out; fi
}
join_dir() {  # out dir, glob, then the per-architecture dirs
  local o=$1 pat=$2; shift 2
  local -a dirs=($@)
  mkdir -p $o
  for f in $dirs[1]/${~pat}(N); do
    local n=${f:t}
    if [[ -L $f ]]; then rm -f $o/$n; cp -P $f $o/$n; continue; fi
    local -a ins=($f)
    for d in $dirs[2,-1]; do [[ -f $d/$n && ! -L $d/$n ]] && ins+=($d/$n); done
    fat $o/$n $ins
  done
  # a library only a later slice has (OIDN's per-architecture devices) is carried over
  for d in $dirs[2,-1]; do for f in $d/${~pat}(N); do [[ -e $o/${f:t} ]] || cp -P $f $o/; done; done
}
# openNURBS
rm -rf $U/opennurbs; mkdir -p $U/opennurbs/lib
for l in libopennurbsStatic.a librnmath.a libzlib.a; do
  ins=(); for A in $ARCHS; do ins+=($U/opennurbs-$A/lib/$l); done
  fat $U/opennurbs/lib/$l $ins
done
# OpenCascade
rm -rf $U/occt; mkdir -p $U/occt/bin $U/occt/lib
lib_dirs=(); bin_ins=(); oidn_dirs=()
for A in $ARCHS; do lib_dirs+=($U/occt-$A/lib); bin_ins+=($U/occt-$A/bin/rendre-occt); oidn_dirs+=($(oidn_dir $A)/lib); done
join_dir $U/occt/lib 'libTK*.dylib' $lib_dirs
fat $U/occt/bin/rendre-occt $bin_ins
# OpenImageDenoise
rm -rf $U/oidn; mkdir -p $U/oidn/lib
join_dir $U/oidn/lib '*.dylib' $oidn_dirs
for f in $U/occt/lib/*.dylib(N) $U/occt/bin/rendre-occt $U/oidn/lib/*.dylib(N) $U/opennurbs/lib/*.a; do [[ -L $f ]] || print "${f:t}: $(lipo -archs $f)"; done | sort | uniq -c | sort -rn | awk '{ $1=""; print }' | head -80 > $U/archs.txt
echo "vendor/universal built: $ARCHS"

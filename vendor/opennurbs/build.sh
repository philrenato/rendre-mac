#!/bin/zsh
# Fetches openNURBS at a release tag into src/ and builds the static library + its zlib into lib/.
# Needs cmake (brew) and Command Line Tools clang.
#
# Built so a Brep's mirror is byte-equal to the web's (rhino3dm wasm): no fused multiply-adds
# (-ffp-contract=off), and openNURBS's sin/cos/tan/asin/acos/atan/atan2/pow/exp/log come from musl's
# generic C (the libm emscripten compiles into the wasm) as rn_* in lib/librnmath.a, through rn_libm.h.
#
# ARCH (arm64 or x86_64), MINOS (deployment target) and OUT (a directory for lib/, the CMake build and the musl objects,
# default: here) build a slice for scripts/build_universal.sh; with none of them it builds the arm64 library in place.
set -e
cd "${0:A:h}"
ARCH=${ARCH:-arm64}; MINOS=${MINOS:-15.0}
[[ $ARCH == arm64 ]] && MARCH=aarch64 || MARCH=$ARCH
if [[ -n ${OUT:-} ]]; then MO=$OUT/musl-obj; BD=$OUT/_build; LIBD=$OUT/lib; else MO=musl/obj; BD=src/_build; LIBD=lib; fi
TAG=v8.35.26251.13001
MUSL=v1.2.3
[[ -d src ]] || git clone --depth 1 --branch $TAG https://github.com/mcneel/opennurbs src
[[ -d musl ]] || git clone --depth 1 --branch $MUSL https://git.musl-libc.org/git/musl musl

# musl's math, renamed
mkdir -p $MO/include/bits $MO/rn
sed -f musl/tools/mkalltypes.sed musl/arch/$MARCH/bits/alltypes.h.in musl/include/alltypes.h.in > $MO/include/bits/alltypes.h
for f in musl/arch/$MARCH/bits/*.h(N) musl/arch/generic/bits/*.h(N); do [[ -f $MO/include/bits/${f:t} ]] || cp $f $MO/include/bits/; done
syms=(sin cos tan asin acos atan atan2 pow exp log __sin __cos __tan __rem_pio2 __rem_pio2_large __exp_data __log_data __pow_log_data
      __math_oflow __math_uflow __math_xflow __math_invalid __math_divzero scalbn)
srcs=(sin cos tan asin acos atan atan2 pow exp log __sin __cos __tan __rem_pio2 __rem_pio2_large exp_data log_data pow_data
      __math_oflow __math_uflow __math_xflow __math_invalid __math_divzero scalbn)
defs=(); for s in $syms; do defs+=(-D$s=rn_$s); done
rm -f $MO/rn/*.o(N)
for s in $srcs; do
  xcrun clang -c -arch $ARCH -O2 -std=c99 -mmacosx-version-min=$MINOS -ffp-contract=off -U__FP_FAST_FMA -nostdinc -w \
    -Imusl/arch/$MARCH -Imusl/arch/generic -I$MO/include -Imusl/src/include -Imusl/src/internal -Imusl/include \
    $defs musl/src/math/$s.c -o $MO/rn/$s.o
done
mkdir -p $LIBD
rm -f $LIBD/librnmath.a
xcrun ar rcs $LIBD/librnmath.a $MO/rn/*.o

cmake -S src -B $BD -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=$MINOS -DCMAKE_OSX_ARCHITECTURES=$ARCH \
  "-DCMAKE_C_FLAGS=-ffp-contract=off" "-DCMAKE_CXX_FLAGS=-ffp-contract=off -include $PWD/rn_libm.h"
cmake --build $BD --target opennurbsStatic zlib -j 8
cp $BD/libopennurbsStatic.a $BD/zlib/libzlib.a $LIBD/
# nothing in openNURBS may still call the system's
if nm $LIBD/libopennurbsStatic.a 2>/dev/null | grep -qE " U _(sin|cos|tan|asin|acos|atan|atan2|pow|exp|log)$"; then
  echo "openNURBS still calls a system libm function"; exit 1
fi

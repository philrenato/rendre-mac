#!/bin/zsh
# Fetches OpenCascade (LGPL-2.1 with the Open CASCADE exception) at a release tag into src/, builds the shared
# toolkits the STEP/IGES reader needs into lib/, and the reader itself, rendre_occt_exact.cpp, into bin/rendre-occt.
# The app runs bin/rendre-occt as a subprocess (make_app.sh copies it to Contents/Helpers and the dylibs to
# Contents/Frameworks). Needs cmake (brew) and Command Line Tools clang. About 25 minutes on 6 cores the first time.
#
# Built so a body's mirror is byte-equal to the web's (build_wasm.sh): no fused multiply-adds (-ffp-contract=off), no
# math builtins (clang folds and fuses sin/cos/pow calls differently per target: __sincos_stret, __exp10), and every
# libm call answered by musl 1.2.6's C (the libm emscripten 6.0.9 compiles into the wasm), linked hidden into each
# toolkit and the reader ahead of the system's.
#
# ARCH (arm64 or x86_64), MINOS (deployment target) and OUT (a directory for the CMake build, musl objects, lib/ and bin/;
# default: here) build one slice for scripts/build_universal.sh; with none of them it builds the arm64 toolkits in place.
set -e
cd "${0:A:h}"
ARCH=${ARCH:-arm64}; MINOS=${MINOS:-15.0}
[[ $ARCH == arm64 ]] && MARCH=aarch64 || MARCH=$ARCH
if [[ -n ${OUT:-} ]]; then MO=$OUT/musl-obj; ML=$OUT/musl-lib; BD=$OUT/_build; LIBD=$OUT/lib; BIND=$OUT/bin
else MO=musl/obj; ML=musl/lib; BD=src/_build; LIBD=lib; BIND=bin; fi
TAG=V7_9_3
MUSL=v1.2.6
[[ -d src ]] || git clone --depth 1 --branch $TAG https://github.com/Open-Cascade-SAS/OCCT src
[[ -d musl ]] || git clone --depth 1 --branch $MUSL https://git.musl-libc.org/git/musl musl
source ./mathflags.sh

# musl's math (the double and float functions; long double is 64-bit here and 128-bit in wasm, and nothing reads it)
mkdir -p $MO/include/bits $MO/o $ML
sed -f musl/tools/mkalltypes.sed musl/arch/$MARCH/bits/alltypes.h.in musl/include/alltypes.h.in > $MO/include/bits/alltypes.h
for f in musl/arch/$MARCH/bits/*.h(N) musl/arch/generic/bits/*.h(N); do [[ -f $MO/include/bits/${f:t} ]] || cp $f $MO/include/bits/; done
rm -f $MO/o/*.o(N) $ML/libmuslm.a
for f in musl/src/math/*.c; do
  [[ ${f:t:r} == *l || ${f:t:r} == *l_* || ${f:t:r} == *lgamma* || ${f:t:r} == signgam ]] && continue   # long double; lgamma needs libc
  xcrun clang -c -arch $ARCH -O2 -std=c99 -mmacosx-version-min=$MINOS -ffp-contract=off -fno-builtin -U__FP_FAST_FMA -fvisibility=hidden -D_GNU_SOURCE -nostdinc -w \
    -Imusl/arch/$MARCH -Imusl/arch/generic -I$MO/include -Imusl/src/include -Imusl/src/internal -Imusl/include \
    $f -o $MO/o/${f:t:r}.o 2>/dev/null || true
done
xcrun ar rcs $ML/libmuslm.a $MO/o/*.o
MUSLM="-Wl,-force_load,${ML:A}/libmuslm.a"   # hidden objects: each image keeps its own
[[ -f $BD/CMakeCache.txt ]] || cmake -S src -B $BD -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=$MINOS \
  -DCMAKE_OSX_ARCHITECTURES=$ARCH -DBUILD_LIBRARY_TYPE=Shared -DBUILD_MODULE_Draw=OFF -DBUILD_MODULE_DETools=OFF \
  -DBUILD_DOC_Overview=OFF -DBUILD_SAMPLES_QT=OFF -DUSE_TCL=OFF -DUSE_TK=OFF -DUSE_FREETYPE=OFF -DUSE_OPENGL=OFF \
  -DUSE_GLES2=OFF -DUSE_FREEIMAGE=OFF -DUSE_FFMPEG=OFF -DUSE_TBB=OFF -DUSE_VTK=OFF -DUSE_OPENVR=OFF -DUSE_RAPIDJSON=OFF \
  -DUSE_DRACO=OFF -DUSE_XLIB=OFF -DINSTALL_DIR=$PWD/out \
  -DCMAKE_C_FLAGS="$MATHFLAGS" -DCMAKE_CXX_FLAGS="$MATHFLAGS" -DCMAKE_SHARED_LINKER_FLAGS="$MUSLM"
TKS=(TKDESTEP TKDEIGES TKXCAF TKMesh TKBool TKShHealing)
# make does not see the musl archive: a toolkit linked before it changed is linked again
for f in $BD/**/libTK*.dylib(N); do [[ $ML/libmuslm.a -nt $f ]] && rm -f $f; done
nice -n 10 cmake --build $BD --target $TKS -j ${JOBS:-6}

# the toolkits the reader links, and every TK dylib they load
L=$(dirname $(find $BD -name libTKernel.dylib -not -path "*/CMakeFiles/*" | head -1))
mkdir -p $LIBD $BIND
rm -f $LIBD/*.dylib(N)
for f in $L/libTK*.dylib; do cp -P $f $LIBD/; done
INC=$BD/include/opencascade
LIBS=(-lTKDESTEP -lTKDEIGES -lTKDE -lTKXCAF -lTKXSBase -lTKCAF -lTKLCAF -lTKCDF -lTKVCAF -lTKV3d -lTKService -lTKMesh
      -lTKBool -lTKBO -lTKPrim -lTKShHealing -lTKTopAlgo -lTKGeomAlgo -lTKGeomBase -lTKBRep -lTKG3d -lTKG2d -lTKMath -lTKernel)
xcrun clang++ -arch $ARCH -std=c++17 -O2 -mmacosx-version-min=$MINOS $=MATHFLAGS -w -I$INC rendre_occt_exact.cpp -L$LIBD $LIBS $=MUSLM \
  -Wl,-rpath,@executable_path/../lib -Wl,-rpath,@executable_path/../Frameworks -o $BIND/rendre-occt
# nothing may still call the system's libm
if nm -u $LIBD/*.dylib $BIND/rendre-occt 2>/dev/null | grep -qE "^_(a?sinh?|a?cosh?|a?tanh?|atan2|exp2?|exp10|expm1|log(10|2|1p)?|pow|cbrt|hypot|__sincos_stret|__exp10)f?$"; then
  echo "a toolkit still calls the system's libm"; nm -u $LIBD/*.dylib $BIND/rendre-occt | grep -E "^_(sin|cos|pow|exp|log|__sincos)" | sort -u | head; exit 1
fi
echo "built $BIND/rendre-occt ($(du -sh $LIBD | cut -f1) of toolkits in $LIBD/)"

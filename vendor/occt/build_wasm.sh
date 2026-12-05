#!/bin/zsh
# The web's STEP/IGES reader: the same OpenCascade tag as build.sh (src/), built static with emscripten into
# src/_wasm, and rendre_occt_exact.cpp with RENDRE_OCCT_WASM linked into wasm/rendre_occt.js + .wasm, a modularized
# factory (RendreOCCT) whose `read(path)` takes a file written to its MEMFS and returns the same JSON as the helper.
# Needs emscripten (brew) with python ≥ 3.10 (EMSDK_PYTHON). About 40 minutes on 6 cores the first time.
set -e
cd "${0:A:h}"
export EMSDK_PYTHON=${EMSDK_PYTHON:-/opt/homebrew/bin/python3}
TAG=V7_9_3
[[ -d src ]] || git clone --depth 1 --branch $TAG https://github.com/Open-Cascade-SAS/OCCT src
source ./mathflags.sh
FLAGS="-fwasm-exceptions -O3 $MATHFLAGS"
# OCC_CONVERT_SIGNALS (set on every non-Windows build) wraps each OCC_CATCH_SIGNALS in setjmp, and setjmp beside wasm
# exceptions came out as invalid wasm (br_table arity, ShapeUpgrade_ShapeDivide::Perform); wasm has no signals to convert.
NOSIG="-UOCC_CONVERT_SIGNALS"
[[ -f src/_wasm/CMakeCache.txt ]] || emcmake cmake -S src -B src/_wasm -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_FLAGS="$FLAGS" -DCMAKE_CXX_FLAGS="$FLAGS $NOSIG" -DBUILD_LIBRARY_TYPE=Static -DBUILD_MODULE_Draw=OFF \
  -DBUILD_MODULE_DETools=OFF -DBUILD_DOC_Overview=OFF -DBUILD_SAMPLES_QT=OFF \
  -DUSE_TCL=OFF -DUSE_TK=OFF -DUSE_FREETYPE=OFF -DUSE_OPENGL=OFF -DUSE_GLES2=OFF -DUSE_FREEIMAGE=OFF -DUSE_FFMPEG=OFF \
  -DUSE_TBB=OFF -DUSE_VTK=OFF -DUSE_OPENVR=OFF -DUSE_RAPIDJSON=OFF -DUSE_DRACO=OFF -DUSE_XLIB=OFF \
  -DBUILD_ADDITIONAL_TOOLKITS="" -DINSTALL_DIR=$PWD/out-wasm
TKS=(TKDESTEP TKDEIGES TKXCAF TKMesh TKBool TKShHealing TKHLR)
nice -n 10 cmake --build src/_wasm --target $TKS -j ${JOBS:-6}

L=$(dirname $(find src/_wasm -name libTKernel.a -not -path "*/CMakeFiles/*" | head -1))
INC=src/_wasm/include/opencascade
# every toolkit built (wasm-ld takes archives in any order; only what is reached is linked)
LIBS=(${(@f)"$(cd $L && ls libTK*.a | sed 's/^lib/-l/; s/\.a$//')"})
mkdir -p wasm
em++ -std=c++17 $=FLAGS $NOSIG -w -DRENDRE_OCCT_WASM -I$INC rendre_occt_exact.cpp -L$L $LIBS -lembind \
  -sMODULARIZE=1 -sEXPORT_NAME=RendreOCCT -sFORCE_FILESYSTEM=1 -sEXPORTED_RUNTIME_METHODS=FS \
  -sALLOW_MEMORY_GROWTH=1 -sMAXIMUM_MEMORY=4GB -sSTACK_SIZE=4MB -sENVIRONMENT=web,worker,node \
  -o wasm/rendre_occt.js
echo "built wasm/rendre_occt.js + .wasm ($(du -h wasm/rendre_occt.wasm | cut -f1))"

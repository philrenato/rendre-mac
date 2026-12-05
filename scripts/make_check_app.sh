#!/bin/zsh
# Usage: scripts/make_check_app.sh
# Builds build/check/"Rendre Intel Check 2.app": the Intel check (Sources/RendreCheck), macOS 14, ad-hoc signed, with the kernels,
# the test scenes, the CAD files, the STEP reader and the denoiser inside, and build/check/Rendre-Intel-Check-2.zip of it.
# ARCHS is the architectures to build (default this Mac's); needs vendor/universal for them (scripts/build_vendor_slices.sh,
# scripts/fetch_oidn.sh, scripts/build_universal.sh, same ARCHS). Nothing is uploaded.
# tools/intel_check_report.py turns the report the app writes into a pass/fail summary against tools/intel_check_reference.zip.
set -euo pipefail
ROOT="${0:A:h}/.."
cd "$ROOT"
MINOS="${MINOS:-14.0}"
ARCHS=(${=ARCHS:-$(uname -m)})
for a in "$@"; do echo "unknown $a"; exit 2; done
WEB="${RENDRE_WEB_DIR:-$ROOT/assets}"
[[ -d vendor/universal/occt ]] || { echo "vendor/universal missing"; exit 1; }
OIDN=vendor/universal/oidn; OCCT=vendor/universal/occt

for A in $ARCHS; do
  swift build --build-system native --arch $A --scratch-path .build-app-$A -c release --product RendreCheck 2>&1 | grep -v "build-system native' has been deprecated" | grep -E "error|warning: unre" || true
done
OUT=build/check; APP="$OUT/Rendre Intel Check 2.app"
rm -rf "$OUT"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/kernels/msl" "$APP/Contents/Resources/kernels/native" "$APP/Contents/Resources/shared" \
  "$APP/Contents/Resources/scenes" "$APP/Contents/Resources/cad" "$APP/Contents/Resources/centina" "$APP/Contents/Resources/licenses" \
  "$APP/Contents/Frameworks" "$APP/Contents/Helpers"
# each slice carries its own build-machine rpaths: out of the slice before the join
for A in $ARCHS; do
  cp .build-app-$A/$A-apple-macosx/release/RendreCheck "$OUT/RendreCheck.$A"
  for R in $(otool -l "$OUT/RendreCheck.$A" | awk '/LC_RPATH/ {getline; getline; print $2}'); do
    [[ $R == @* || $R == /usr/lib* ]] || install_name_tool -delete_rpath "$R" "$OUT/RendreCheck.$A"
  done
done
if (( ${#ARCHS} > 1 )); then lipo -create "$OUT"/RendreCheck.*(N) -output "$APP/Contents/MacOS/RendreCheck"; else cp "$OUT/RendreCheck.${ARCHS[1]}" "$APP/Contents/MacOS/RendreCheck"; fi
rm -f "$OUT"/RendreCheck.*(N)
cp kernels/msl/trace.metal "$APP/Contents/Resources/kernels/msl/"
cp kernels/native/trace_lean.metal "$APP/Contents/Resources/kernels/native/"
cp shared/*.json "$APP/Contents/Resources/shared/"
cp centina/centina_exact.js "$APP/Contents/Resources/centina/"
# a file that is not in assets/ is left out; the check skips the scene that needs it
for F in default_object.glb; do [[ -f "$WEB/$F" ]] && cp "$WEB/$F" "$APP/Contents/Resources/" || echo "note: $F not bundled"; done
for F in scene_meter.rendre scene_torch.rendre; do [[ -f "$WEB/$F" ]] && cp "$WEB/$F" "$APP/Contents/Resources/scenes/" || echo "note: $F not bundled"; done
cp fixtures/exact_five_solids.3dm fixtures/step/block_ap214.step "$APP/Contents/Resources/cad/"
cp NOTICES.txt "$APP/Contents/Resources/"
cp licenses/musl-COPYRIGHT.txt "$APP/Contents/Resources/licenses/"
cp vendor/oidn/doc/LICENSE.txt "$APP/Contents/Resources/licenses/OIDN-LICENSE.txt"
cp vendor/occt/src/LICENSE_LGPL_21.txt "$APP/Contents/Resources/licenses/OpenCascade-LICENSE_LGPL_21.txt"
cp vendor/occt/src/OCCT_LGPL_EXCEPTION.txt "$APP/Contents/Resources/licenses/OpenCascade-LGPL_EXCEPTION.txt"
cp vendor/opennurbs/src/LICENSE "$APP/Contents/Resources/licenses/openNURBS-LICENSE.txt"
cp -P $OIDN/lib/*.dylib "$APP/Contents/Frameworks/"
cp $OCCT/bin/rendre-occt "$APP/Contents/Helpers/"
need=(); todo=("$APP/Contents/Helpers/rendre-occt")
while (( ${#todo} )); do
  f=${todo[1]}; todo=(${todo[2,-1]})
  for d in $(otool -L "$f" | awk '/@rpath\/libTK/ {print $1}'); do
    n=${d#@rpath/}
    (( ${need[(Ie)$n]} )) && continue
    need+=($n); todo+=($OCCT/lib/$n)
  done
done
for n in $need; do cp -L $OCCT/lib/$n "$APP/Contents/Frameworks/$n"; done
# the bundle's own libraries, never the build machine's
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/RendreCheck"
# the icon: the Rendre master at every size
ICONSET="$OUT/AppIcon.iconset"; mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$WEB/rendre_icon_master.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "$WEB/rendre_icon_master.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"; rm -rf "$ICONSET"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Rendre Intel Check 2</string>
  <key>CFBundleDisplayName</key><string>Rendre Intel Check 2</string>
  <key>CFBundleIdentifier</key><string>design.renato.rendre.intelcheck</string>
  <key>CFBundleExecutable</key><string>RendreCheck</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>2</string>
  <key>CFBundleVersion</key><string>$(date +%Y%m%d%H%M)</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>$MINOS</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key><false/>
  <key>NSDesktopFolderUsageDescription</key><string>The check writes its report zip to the Desktop.</string>
</dict>
</plist>
EOF
plutil -lint "$APP/Contents/Info.plist" >/dev/null
xattr -cr "$APP"
# the JIT entitlement the exact-surface cutter's JavaScriptCore needs
for L in "$APP"/Contents/Frameworks/*.dylib(N); do [[ -L "$L" ]] || codesign --force --sign - "$L"; done
codesign --force --sign - "$APP/Contents/Helpers/rendre-occt"
codesign --force --sign - --entitlements Rendre.entitlements "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
echo "signed $APP ($(du -sh "$APP" | cut -f1)); slices: $(lipo -archs "$APP/Contents/MacOS/RendreCheck")"
ditto -c -k --keepParent "$APP" "$OUT/Rendre-Intel-Check-2.zip"
echo "zip $OUT/Rendre-Intel-Check-2.zip ($(du -sh "$OUT/Rendre-Intel-Check-2.zip" | cut -f1)); a downloaded copy may need: xattr -cr \"$APP\""

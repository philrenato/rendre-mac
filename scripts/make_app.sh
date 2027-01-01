#!/bin/zsh
# Usage: scripts/make_app.sh   — release build, assembled as build/Rendre.app, ad-hoc signed.
# ARCHS is the architecture(s) to build, space separated (default: this Mac's, from uname -m); UNIVERSAL=1 is ARCHS="arm64 x86_64".
# Two architectures are joined with lipo. The vendored libraries come from vendor/universal (scripts/build_universal.sh, with the
# same ARCHS) when it exists.
# The bundle carries no update feed. RENDRE_UPDATE_FEED=1 adds one (RENDRE_FEED_URL and RENDRE_FEED_KEY, the feed's EdDSA public key,
# override the defaults; a build for Sparkle needs both to be the feed's own).
# MINOS is the deployment target (14.0).
# RENDRE_WEB_DIR names a web-edition checkout to take the boot object, scenes, environments, font and icon from instead of assets/.
# Command Line Tools only: no Xcode, no asset catalogs; the bundle is put together here.
# The app reads its kernels, shared data and environments from Contents/Resources (AppPaths).
set -euo pipefail
ROOT="${0:A:h}/.."
cd "$ROOT"
WEB="${RENDRE_WEB_DIR:-$ROOT/assets}"
# the web edition's folder names differ from assets/: its font sits in vendor/font, the build stamp in rendre.html
FONT="$WEB/fonts/syne-700.woff2"; [[ -f "$FONT" ]] || FONT="$WEB/vendor/font/syne-700.woff2"

MINOS="${MINOS:-14.0}"
HOST="$(uname -m)"
if [[ "${UNIVERSAL:-0}" == 1 ]]; then ARCHS=(arm64 x86_64); else ARCHS=(${=ARCHS:-$HOST}); fi
mkdir -p .build-app
# the app links Sparkle (Updates.swift): fetched before the first compile
[[ -d vendor/sparkle/Sparkle.framework ]] || scripts/fetch_sparkle.sh
if (( ${#ARCHS} > 1 )) || [[ ${ARCHS[1]} != $HOST ]]; then
  [[ -d vendor/universal/occt ]] || { echo "vendor/universal missing: scripts/build_vendor_slices.sh, scripts/fetch_oidn.sh, scripts/build_universal.sh (ARCHS=\"$ARCHS\")"; exit 1; }
  for A in $ARCHS; do
    if ! swift build --build-system native --arch $A --scratch-path .build-app-$A -c release --product Rendre > .build-app/make_app_$A.log 2>&1; then
      grep -v "build-system native' has been deprecated" .build-app/make_app_$A.log | tail -40; echo "release build ($A) failed"; exit 1
    fi
  done
  mkdir -p .build-app/universal
  # each slice carries its own build-machine rpaths (the toolchain's, the vendor folders'): out of the slice before the join
  for A in $ARCHS; do
    cp .build-app-$A/$A-apple-macosx/release/Rendre .build-app/universal/Rendre.$A
    for R in $(otool -l .build-app/universal/Rendre.$A | awk '/LC_RPATH/ {getline; getline; print $2}'); do
      [[ $R == @* || $R == /usr/lib* ]] || install_name_tool -delete_rpath "$R" .build-app/universal/Rendre.$A
    done
  done
  if (( ${#ARCHS} > 1 )); then
    lipo -create .build-app/universal/Rendre.arm64 .build-app/universal/Rendre.x86_64 -output .build-app/universal/Rendre
  else
    cp .build-app/universal/Rendre.${ARCHS[1]} .build-app/universal/Rendre
  fi
  BIN=".build-app/universal/Rendre"
else
  if ! swift build --build-system native --scratch-path .build-app -c release --product Rendre > .build-app/make_app.log 2>&1; then
    grep -v "build-system native' has been deprecated" .build-app/make_app.log; echo "release build failed"; exit 1
  fi
  grep -v "build-system native' has been deprecated" .build-app/make_app.log || true
  BIN=".build-app/release/Rendre"
fi
[[ -x "$BIN" ]] || { echo "no $BIN"; exit 1; }
# the vendored libraries: vendor/universal when scripts/build_universal.sh has made it, else the arm64 ones in vendor/
if [[ -d vendor/universal/occt ]]; then OIDN=vendor/universal/oidn; OCCT=vendor/universal/occt; else OIDN=vendor/oidn; OCCT=vendor/occt; fi

APP="build/Rendre.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/kernels/native" "$APP/Contents/Resources/kernels/msl" \
         "$APP/Contents/Resources/shared" "$APP/Contents/Resources/env"
cp "$BIN" "$APP/Contents/MacOS/Rendre"
cp kernels/native/trace_lean.metal kernels/native/trace_photo_lean.metal "$APP/Contents/Resources/kernels/native/"
cp kernels/msl/trace.metal kernels/msl/present.metal kernels/msl/present_alpha.metal kernels/msl/present_ca.metal kernels/msl/present_alpha_ca.metal kernels/msl/aov_mix.metal kernels/msl/trace_photo.metal kernels/msl/present_photo.metal "$APP/Contents/Resources/kernels/msl/"
cp shared/*.json "$APP/Contents/Resources/shared/"
mkdir -p "$APP/Contents/Resources/centina" && cp centina/centina_exact.js "$APP/Contents/Resources/centina/"
[[ -f "$WEB/default_object.glb" ]] && cp "$WEB/default_object.glb" "$APP/Contents/Resources/" || echo "warning: $WEB/default_object.glb missing; a new window opens empty"
mkdir -p "$APP/Contents/Resources/scenes"
for S in scene_torch scene_meter; do [[ -f "$WEB/$S.rendre" ]] && cp "$WEB/$S.rendre" "$APP/Contents/Resources/scenes/" || echo "note: $S.rendre not bundled; its entry in Preferences stays unavailable"; done
mkdir -p "$APP/Contents/Resources/fonts" && cp licenses/OFL-Syne.txt "$APP/Contents/Resources/fonts/"
[[ -f "$FONT" ]] && cp "$FONT" "$APP/Contents/Resources/fonts/" || echo "warning: syne-700.woff2 missing; the wordmark falls back to the system font"
cp NOTICES.txt "$APP/Contents/Resources/"
# Wriggler (Send to Wriggler…): vendor/wriggler/web, at the tag vendor/wriggler/VERSION names; its page,
# scripts and three.js only (Wriggler.swift serves the folder to its window)
[[ -f vendor/wriggler/web/index.html && -f vendor/wriggler/VERSION ]] || { echo "vendor/wriggler is incomplete"; exit 1; }
ditto vendor/wriggler/web "$APP/Contents/Resources/wriggler"
cp vendor/wriggler/VERSION "$APP/Contents/Resources/wriggler/VERSION"
mkdir -p "$APP/Contents/Resources/licenses"
cp vendor/sparkle/LICENSE "$APP/Contents/Resources/licenses/Sparkle-LICENSE.txt"
cp licenses/musl-COPYRIGHT.txt licenses/zstd-LICENSE.txt "$APP/Contents/Resources/licenses/"
cp vendor/oidn/doc/LICENSE.txt "$APP/Contents/Resources/licenses/OIDN-LICENSE.txt"
for f in vendor/oidn/doc/third-party-programs*.txt; do cp "$f" "$APP/Contents/Resources/licenses/OIDN-${f:t}"; done
if [[ -d "$WEB/env" ]]; then cp "$WEB"/env/*.hdr "$APP/Contents/Resources/env/"; mkdir -p "$APP/Contents/Resources/env/thumbs"; cp "$WEB"/env/thumbs/*.jpg "$APP/Contents/Resources/env/thumbs/"; else echo "warning: $WEB/env missing; only the built-in studio environment will load"; fi

# Sparkle (Updates.swift): the framework beside the binary, found through @executable_path/../Frameworks
[[ -d vendor/sparkle/Sparkle.framework ]] || scripts/fetch_sparkle.sh
mkdir -p "$APP/Contents/Frameworks"
ditto vendor/sparkle/Sparkle.framework "$APP/Contents/Frameworks/Sparkle.framework"
# the bundle's own copies, never the build machine's (Package.swift's vendor rpaths for `swift run`, the toolchain's)
for R in $(otool -l "$APP/Contents/MacOS/Rendre" | awk '/LC_RPATH/ {getline; getline; print $2}'); do
  [[ $R == @* || $R == /usr/lib* ]] || install_name_tool -delete_rpath "$R" "$APP/Contents/MacOS/Rendre"
done
install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/Rendre"
codesign --force -s - "$APP/Contents/Frameworks/Sparkle.framework"

# OIDN's dylibs beside Sparkle, found through the same rpath
if otool -L "$BIN" | grep -q libOpenImageDenoise; then
  mkdir -p "$APP/Contents/Frameworks"
  cp -P $OIDN/lib/*.dylib "$APP/Contents/Frameworks/"
fi

# The STEP/IGES reader (vendor/occt/build.sh): rendre-occt in Helpers, OpenCascade's toolkits (LGPL-2.1 with the
# Open CASCADE exception, dynamic so they can be replaced) beside the others, only the ones it loads.
[[ -x $OCCT/bin/rendre-occt ]] || vendor/occt/build.sh
mkdir -p "$APP/Contents/Helpers"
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
for n in $need; do cp -L $OCCT/lib/$n "$APP/Contents/Frameworks/$n"; codesign --force -s - "$APP/Contents/Frameworks/$n"; done
codesign --force -s - "$APP/Contents/Helpers/rendre-occt"
cp vendor/occt/src/LICENSE_LGPL_21.txt "$APP/Contents/Resources/licenses/OpenCascade-LICENSE_LGPL_21.txt"
cp vendor/occt/src/OCCT_LGPL_EXCEPTION.txt "$APP/Contents/Resources/licenses/OpenCascade-LGPL_EXCEPTION.txt"
cp vendor/occt/rendre_occt_exact.cpp vendor/occt/build.sh vendor/occt/mathflags.sh "$APP/Contents/Resources/licenses/"
cp vendor/opennurbs/src/LICENSE "$APP/Contents/Resources/licenses/openNURBS-LICENSE.txt"
cp vendor/opennurbs/src/android_uuid/COPYING "$APP/Contents/Resources/licenses/android_uuid-COPYING.txt"
# About › Open-source licenses: the list is built from NOTICES.txt and the texts copied above (fails if they disagree)
cp LICENSE "$APP/Contents/Resources/licenses/Rendre-LICENSE.txt"
cp DISCLAIMER.txt "$APP/Contents/Resources/licenses/Rendre-DISCLAIMER.txt"
cp licenses/PolyHaven-CREDITS.txt "$APP/Contents/Resources/licenses/"
python3 scripts/make_licenses_bundle.py --bundle "$APP/Contents/Resources" --out "$APP/Contents/Resources/OpenSourceLicenses.json" || exit 1

# The icon: the 1024² master (assets/rendre_icon_master.png) at every iconset size.
ICON="$WEB/rendre_icon_master.png"
ICONSET=".build-app/AppIcon.iconset"
rm -rf "$ICONSET" && mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$ICON" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "$ICON" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# Quick Look: a thumbnail extension (Finder icons) and a preview extension (the space bar), each a sandboxed .appex
# built from QuickLook/*.swift; both show the picture a saved .rendre carries (scene key `thumb`). launchd keeps an
# extension's service per Quick Look agent by bundle id, pinned to the first path it launched, so two bundles sharing an
# id run whichever binary launched first. A dev build names them design.renato.rendre.dev<8 hex of the bundle's path>.<name>
# (a release build sets design.renato.rendre.<name>): with one id for every dev build, a copy in /private/tmp whose idle
# files the system's temporary-file cleanup had deleted (Info.plist and signature gone, the often-launched binary kept)
# was launched for every other build's thumbnail and died in sandbox init on its invalid signature (OSStatus -67030).
# A dev extension shows only design.renato.rendre.dev (a .rendredev file, a type only a dev app declares), never a
# person's .rendre: Quick Look picks one extension per type, and it picked a dev build's over the installed app's.
DEVID="dev$(print -rn -- "${ROOT:A}/build/Rendre.app" | shasum | cut -c1-8)"
appex() {  # name, principal class, extension point, frameworks, sources...
  local name=$1 cls=$2 point=$3 fw=$4; shift 4
  local X="$APP/Contents/PlugIns/$name.appex"
  mkdir -p "$X/Contents/MacOS"
  local -a fws=()
  for f in ${=fw}; do fws+=(-framework $f); done
  local -a slices=()
  for A in $ARCHS; do
    swiftc -O -parse-as-library -module-name "$name" -target $A-apple-macos$MINOS -Xlinker -e -Xlinker _NSExtensionMain \
      "${fws[@]}" "$@" -o "$X/Contents/MacOS/$name.$A"
    slices+=("$X/Contents/MacOS/$name.$A")
  done
  lipo -create $slices -output "$X/Contents/MacOS/$name"
  rm -f $slices
  local extra=""
  if [[ $point == com.apple.quicklook.preview ]]; then extra="<key>QLIsDataBasedPreview</key><true/>"; fi
  if [[ $point == com.apple.quicklook.thumbnail ]]; then extra="<key>QLThumbnailMinimumDimension</key><integer>0</integer>"; fi
  cat > "$X/Contents/Info.plist" <<XEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundleDisplayName</key><string>Rendre</string>
  <key>CFBundleIdentifier</key><string>design.renato.rendre.$DEVID.$name</string>
  <key>CFBundleExecutable</key><string>$name</string>
  <key>CFBundlePackageType</key><string>XPC!</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>LSMinimumSystemVersion</key><string>$MINOS</string>
  <key>NSExtension</key>
  <dict>
    <key>NSExtensionPointIdentifier</key><string>$point</string>
    <key>NSExtensionPrincipalClass</key><string>$name.$cls</string>
    <key>NSExtensionAttributes</key><dict><key>QLSupportedContentTypes</key><array><string>design.renato.rendre.dev</string></array>$extra</dict>
  </dict>
</dict>
</plist>
XEOF
  plutil -lint "$X/Contents/Info.plist" >/dev/null
  codesign --force -s - --entitlements QuickLook/extension.entitlements "$X"
}

doctype() {  # name, role, rank, UTI...  (a dev build claims nothing: rank None)
  local name=$1 role=$2 rank=$3; shift 3
  print "    <dict><key>CFBundleTypeName</key><string>$name</string><key>CFBundleTypeRole</key><string>$role</string>"
  print "      <key>LSHandlerRank</key><string>${RANK:-$rank}</string><key>NSDocumentClass</key><string>RendreApp.Document</string>"
  if [[ $role == Editor ]]; then print "      <key>CFBundleTypeIconSystemGenerated</key><integer>1</integer>"; fi
  print -n "      <key>LSItemContentTypes</key><array>"; for u in "$@"; do print -n "<string>$u</string>"; done; print "</array></dict>"
}

# The version is the web build this app is in parity with (r00000-NNN): assets/VERSION, or the #ver stamp of a web checkout's rendre.html.
# CFBundleVersion is the Mac's own build number, shown second (About's "Version r00000-NNN (build)").
if [[ -f "$WEB/VERSION" ]]; then VERSION="$(head -1 "$WEB/VERSION" | tr -d ' \n')"
else VERSION="$(grep -o '<div id="ver"[^>]*>r[0-9]\{5\}-[0-9]\{3,\}' "$WEB/rendre.html" | grep -o 'r[0-9]\{5\}-[0-9]\{3,\}$' | head -1)"; fi
[[ -n "$VERSION" ]] || { echo "no version: put it in $WEB/VERSION (r00000-NNN)"; exit 1; }
BUILD="$(date +%Y%m%d%H%M)"
# A dev build opens no file type from Finder (rank None): LaunchServices prefers the highest build among apps sharing
# a claim, so a build in a worktree or a temporary folder would otherwise open a person's files. It keeps the release's
# bundle id (Help Viewer finds no book for an id only a dev build carries) and is marked RendreDevBuild, which the
# test script and RENDRE_* overrides require. build/Info.release.plist is the same bundle without that mark.
infoplist() {  # dev (true/false), file
  local DEV=$1
cat > "$2" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Rendre</string>
  <key>CFBundleDisplayName</key><string>Rendre</string>
  <key>CFBundleIdentifier</key><string>design.renato.rendre</string>
  <key>CFBundleExecutable</key><string>Rendre</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>$MINOS</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.graphics-design</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
$([[ ${RENDRE_UPDATE_FEED:-0} == 1 ]] && print "  <key>SUFeedURL</key><string>${RENDRE_FEED_URL:-https://renato.design/rendre/mac/appcast.xml}</string>
  <key>SUPublicEDKey</key><string>${RENDRE_FEED_KEY:-m7JVfrHC700M56YSKgimKWHJxvmHVhVCMDzwcbszTdE=}</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUVerifyUpdateBeforeExtraction</key><true/>
  <key>SURequireSignedFeed</key><true/>")
  <key>CFBundleHelpBookFolder</key><string>Rendre.help</string>
  <key>CFBundleHelpBookName</key><string>design.renato.rendre.help</string>
$([[ $DEV == true ]] && print "  <key>RendreDevBuild</key><true/>")
  <key>CFBundleURLTypes</key>
  <array><dict><key>CFBundleURLName</key><string>design.renato.rendre.help-link</string>
    <key>CFBundleURLSchemes</key><array><string>rendre-help</string></array></dict></array>
  <key>CFBundleDocumentTypes</key>
  <array>
$(doctype "Rendre Scene" Editor Owner design.renato.rendre)
$(doctype "STL Model" Viewer Alternate public.standard-tesselated-geometry-format)
$(doctype "OBJ Model" Viewer Alternate public.geometry-definition-format)
$(doctype "Alembic Clip" Viewer Alternate public.alembic)
$(doctype "glTF Model" Viewer Alternate org.khronos.glb org.khronos.gltf)
$(doctype "Rhino Model" Viewer Alternate com.mcneel.rhinoceros.3dm)
$(doctype "3MF Model" Viewer Alternate org.3mf.3mf)
$(doctype "STEP Model" Viewer Alternate org.iso.step)
$(doctype "IGES Model" Viewer Alternate gov.nist.iges)
$(doctype "USD Model" Viewer Alternate com.pixar.universal-scene-description-mobile com.pixar.universal-scene-description)
$(doctype "AfterImage PNG" Viewer Alternate public.png)
$(doctype "Rendre Link from Rhino" Viewer Owner design.renato.rendre.link)
  </array>
  <key>UTExportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key><string>design.renato.rendre</string>
      <key>UTTypeDescription</key><string>Rendre Scene</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string><string>public.content</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>rendre</string></array></dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>design.renato.rendre.link</string>
      <key>UTTypeDescription</key><string>Rendre Link from Rhino</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string><string>public.json</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>rendrelink</string></array></dict>
    </dict>
$([[ $DEV == true ]] && print "    <dict><key>UTTypeIdentifier</key><string>design.renato.rendre.dev</string><key>UTTypeDescription</key><string>Rendre Scene (dev build)</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string><string>public.content</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>rendredev</string></array></dict></dict>")
  </array>
  <key>UTImportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key><string>com.mcneel.rhinoceros.3dm</string>
      <key>UTTypeDescription</key><string>Rhino Model</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string><string>public.content</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>3dm</string></array></dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>org.3mf.3mf</string>
      <key>UTTypeDescription</key><string>3MF Model</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string><string>public.content</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>3mf</string></array></dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>org.iso.step</string>
      <key>UTTypeDescription</key><string>STEP Model</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string><string>public.content</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>step</string><string>stp</string></array></dict>
    </dict>
    <dict>
      <key>UTTypeIdentifier</key><string>gov.nist.iges</string>
      <key>UTTypeDescription</key><string>IGES Model</string>
      <key>UTTypeConformsTo</key><array><string>public.data</string><string>public.content</string></array>
      <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>iges</string><string>igs</string></array></dict>
    </dict>
  </array>
</dict>
</plist>
EOF
plutil -lint "$2" >/dev/null
}
RANK=None infoplist true "$APP/Contents/Info.plist"
RANK= infoplist false build/Info.release.plist

# Rendre Help: an Apple Help Book written by the app from HelpTopics (one page per topic + index.html), indexed by
# hiutil (Command Line Tools) for the Help menu's search: .cshelpindex (Core Spotlight) and .helpindex (LSM).
BOOK="$APP/Contents/Resources/Rendre.help"
LPROJ="$BOOK/Contents/Resources/en.lproj"
"$APP/Contents/MacOS/Rendre" --write-help-book "$LPROJ"
bookplist() {  # bundle id, file
cat > "$2" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$1</string>
  <key>CFBundleName</key><string>Rendre Help</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundlePackageType</key><string>BNDL</string>
  <key>CFBundleSignature</key><string>hbwr</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>HPDBookAccessPath</key><string>index.html</string>
  <key>HPDBookIndexPath</key><string>Rendre.helpindex</string>
  <key>HPDBookCSIndexPath</key><string>Rendre.cshelpindex</string>
  <key>HPDBookTitle</key><string>Rendre Help</string>
  <key>HPDBookType</key><string>3</string>
</dict>
</plist>
EOF
plutil -lint "$2" >/dev/null
}
bookplist design.renato.rendre.help "$BOOK/Contents/Info.plist"
hiutil -I corespotlight -Caf "$LPROJ/Rendre.cshelpindex" -l en "$LPROJ"
hiutil -I lsm -Caf "$LPROJ/Rendre.helpindex" -s en "$LPROJ"
[[ -s "$LPROJ/Rendre.helpindex" && -s "$LPROJ/Rendre.cshelpindex" ]] || { echo "help book not indexed"; exit 1; }

# The library's swatches, pre-rendered by the app itself into a cache kept between builds (only keys missing
# under the current kernels and materials are traced; stale ones are removed), then copied in whole.
SWATCHES=".build-app/swatches"
mkdir -p "$SWATCHES"
"$APP/Contents/MacOS/Rendre" --bake-swatches "$SWATCHES" || { echo "swatch bake failed"; exit 1; }
rm -rf "$APP/Contents/Resources/swatches" && cp -R "$SWATCHES" "$APP/Contents/Resources/swatches"

appex RendreThumbnail ThumbnailProvider com.apple.quicklook.thumbnail "QuickLookThumbnailing AppKit" Sources/RendreDoc/Gzip.swift QuickLook/RendreThumb.swift QuickLook/Thumbnail.swift
appex RendrePreview PreviewProvider com.apple.quicklook.preview "QuickLookUI AppKit" Sources/RendreDoc/Gzip.swift QuickLook/RendreThumb.swift QuickLook/Preview.swift

# the extensions are signed with their sandbox entitlement above; the app around them without --deep, which would
# re-sign them bare. Rendre.entitlements carries allow-jit: JavaScriptCore compiles the exact .3dm cutter only with it.
codesign --force -s - --entitlements Rendre.entitlements "$APP"
codesign --verify --deep --strict "$APP"
echo "built $APP ($(du -sh "$APP" | cut -f1))"

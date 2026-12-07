#!/usr/bin/env bash
# builds build/PrismHDR.app from the swift package:
#   swift build -> .app layout -> offline default.metallib -> AppIcon.icns -> Info.plist -> ad-hoc sign
#   everything is assembled + signed in a staging bundle first, verified, then swapped into place, so a
#   failed build never leaves a half written (or unsigned) build/PrismHDR.app behind
#
# usage: ./scripts/build-app.sh [release|debug]     (release is the default)
#
# the metal toolchain is a separate download on xcode 26+. if it's missing we still ship the .app, just
# w/o the precompiled metallib - the renderer then compiles Resources/HDRShaders.metal at launch instead
set -euo pipefail

CONFIG="${1:-release}"
case "$CONFIG" in
  release|debug) ;;
  -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
  *) echo "usage: $0 [release|debug]" >&2; exit 64 ;;
esac

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP_NAME="PrismHDR"
BUNDLE_ID="com.prismhdr.PrismHDR"
VERSION="1.0.0"
MIN_MACOS="27.0"
BUILD_DIR="$ROOT/build"
APP="$BUILD_DIR/$APP_NAME.app"
# the bundle keeps its real name while it's built + signed, only the folder around it is temporary
STAGING_DIR="$BUILD_DIR/.staging"
STAGED_APP="$STAGING_DIR/$APP_NAME.app"
CONTENTS="$STAGED_APP/Contents"
RESOURCES="$CONTENTS/Resources"
INTERMEDIATES="$BUILD_DIR/intermediates/$CONFIG"
SHADER_SRC="$ROOT/Sources/PrismHDR/Shaders/HDRShaders.metal"
# swiftui [[ stitchable ]] standby backdrop, metallib only (it needs the swiftui metal header)
OPTICS_SRC="$ROOT/Sources/PrismHDR/Shaders/StandbyOptics.metal"
ICON_BUNDLE="$ROOT/Resources/AppIcon.icon"
ICON_GEN="$ROOT/scripts/AppIconGenerator.swift"
ICON_CACHE="$BUILD_DIR/icon"

# bump per commit when there's history, plain 1 for a fresh checkout
BUILD_NUMBER="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"

step() { printf '\n\033[1;35m==>\033[0m \033[1m%s\033[0m\n' "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# whatever happens, never leave a stale staging bundle around
cleanup() { rm -rf "$STAGING_DIR"; }
trap cleanup EXIT

# swaps the staged bundle w/ the live one in a single renamex_np(RENAME_SWAP) when python3 is around,
# else two quick renames (the old bundle is only moved aside, never deleted, until the new one is in)
swap_into_place() {
  local staged="$1" dest="$2"
  if [[ -e "$dest" ]] && command -v python3 >/dev/null 2>&1 && python3 -I - "$staged" "$dest" <<'PY' 2>/dev/null
import ctypes, sys
libc = ctypes.CDLL(None, use_errno=True)
RENAME_SWAP = 0x2
sys.exit(0 if libc.renamex_np(sys.argv[1].encode(), sys.argv[2].encode(), RENAME_SWAP) == 0 else 1)
PY
  then
    # the staging path now holds the previous build
    rm -rf "$staged"
    return 0
  fi
  local previous="$dest.previous"
  rm -rf "$previous"
  if [[ -e "$dest" ]]; then
    mv "$dest" "$previous" || return 1
  fi
  if ! mv "$staged" "$dest"; then
    [[ -e "$previous" ]] && mv "$previous" "$dest"
    return 1
  fi
  rm -rf "$previous"
}

command -v xcrun >/dev/null || die "xcrun not found - install xcode 26 or the command line tools"

# ---------------------------------------------------------------------------------------------
step "swift build ($CONFIG)"
# ---------------------------------------------------------------------------------------------
SWIFT_LOG="$INTERMEDIATES/swift-build.log"
mkdir -p "$INTERMEDIATES"
if ! swift build -c "$CONFIG" --product "$APP_NAME" 2>&1 | tee "$SWIFT_LOG"; then
  die "swift build failed (log: $SWIFT_LOG)"
fi
# surface warnings loudly even on incremental builds, the goal is a zero warning tree
if grep -q "warning:" "$SWIFT_LOG"; then
  warn "swift build produced warnings:"
  grep "warning:" "$SWIFT_LOG" >&2
fi
BIN_DIR="$(swift build -c "$CONFIG" --product "$APP_NAME" --show-bin-path)"
EXECUTABLE="$BIN_DIR/$APP_NAME"
[[ -x "$EXECUTABLE" ]] || die "built executable missing at $EXECUTABLE"

# ---------------------------------------------------------------------------------------------
step "assembling $APP_NAME.app"
# ---------------------------------------------------------------------------------------------
rm -rf "$STAGING_DIR"
mkdir -p "$CONTENTS/MacOS" "$RESOURCES"
cp "$EXECUTABLE" "$CONTENTS/MacOS/$APP_NAME"
# shader source rides along as the runtime fallback (+ so you can read what's running)
cp "$SHADER_SRC" "$RESOURCES/HDRShaders.metal"
printf 'APPL????' > "$CONTENTS/PkgInfo"
note "executable  $(du -h "$CONTENTS/MacOS/$APP_NAME" | cut -f1 | tr -d ' ')  ($(lipo -archs "$CONTENTS/MacOS/$APP_NAME" 2>/dev/null || uname -m))"

# ---------------------------------------------------------------------------------------------
step "compiling metal shaders -> default.metallib"
# ---------------------------------------------------------------------------------------------
METAL_FLAGS=(-mmacosx-version-min="$MIN_MACOS" -Wall -Wextra -Werror)
if [[ "$CONFIG" == "debug" ]]; then
  # keeps source + line info in the library so the gpu debugger / frame capture can show the shader
  METAL_FLAGS+=(-gline-tables-only -frecord-sources)
fi

if xcrun -sdk macosx metal -v >/dev/null 2>&1 && xcrun -sdk macosx -f metallib >/dev/null 2>&1; then
  AIR="$INTERMEDIATES/HDRShaders.air"
  OPTICS_AIR="$INTERMEDIATES/StandbyOptics.air"
  METAL_LOG="$INTERMEDIATES/metal.log"
  : > "$METAL_LOG"
  if ! xcrun -sdk macosx metal "${METAL_FLAGS[@]}" -c "$SHADER_SRC" -o "$AIR" 2>>"$METAL_LOG"; then
    cat "$METAL_LOG" >&2
    die "metal shader compilation failed (HDRShaders.metal)"
  fi
  if ! xcrun -sdk macosx metal "${METAL_FLAGS[@]}" -c "$OPTICS_SRC" -o "$OPTICS_AIR" 2>>"$METAL_LOG"; then
    cat "$METAL_LOG" >&2
    die "metal shader compilation failed (StandbyOptics.metal)"
  fi
  # -Werror already fails on warnings, this just catches remarks / notes worth seeing
  [[ -s "$METAL_LOG" ]] && cat "$METAL_LOG"
  xcrun -sdk macosx metallib "$AIR" "$OPTICS_AIR" -o "$RESOURCES/default.metallib"
  note "default.metallib  $(du -h "$RESOURCES/default.metallib" | cut -f1 | tr -d ' ')  (HDRShaders + StandbyOptics)"
else
  warn "metal toolchain not installed, skipping the offline metallib"
  warn "the app will compile HDRShaders.metal at launch instead (slower first frame)"
  warn "the standby screen falls back to its static backdrop w/o the StandbyOptics shader"
  warn "to fix: xcodebuild -downloadComponent MetalToolchain"
fi

# ---------------------------------------------------------------------------------------------
step "app icon"
# ---------------------------------------------------------------------------------------------
ICNS="$ICON_CACHE/AppIcon.icns"
ASSETS_CAR="$ICON_CACHE/Assets.car"
ICON_STAMP="$ICON_CACHE/icon.sha256"

if [[ -d "$ICON_BUNDLE" ]] && xcrun -f actool >/dev/null 2>&1; then
  # hash every file inside the icon composer bundle + actool version so Xcode upgrades rebuild Assets.car
  ACTOOL_VER="$(xcrun actool --version 2>/dev/null | tr '\n' ' ' || true)"
  ICON_HASH="$({ printf '%s\n' "$ACTOOL_VER"; find "$ICON_BUNDLE" -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256; } | shasum -a 256 | cut -d' ' -f1)"
  if [[ ! -f "$ASSETS_CAR" || ! -f "$ICNS" || "$0" -nt "$ASSETS_CAR" \
        || "$(cat "$ICON_STAMP" 2>/dev/null || true)" != "$ICON_HASH" ]]; then
    rm -rf "$ICON_CACHE"
    mkdir -p "$ICON_CACHE"
    if ! xcrun actool --compile "$ICON_CACHE" \
         --platform macosx --minimum-deployment-target "$MIN_MACOS" \
         --app-icon AppIcon --output-partial-info-plist "$ICON_CACHE/partial.plist" \
         "$ICON_BUNDLE" >"$ICON_CACHE/actool.log" 2>&1; then
      cat "$ICON_CACHE/actool.log" >&2
      die "actool failed on $ICON_BUNDLE"
    fi
    [[ -f "$ASSETS_CAR" && -f "$ICNS" ]] || die "actool didn't emit Assets.car + AppIcon.icns"
    printf '%s\n' "$ICON_HASH" > "$ICON_STAMP"
    note "compiled AppIcon.icon -> Assets.car ($(du -h "$ASSETS_CAR" | cut -f1 | tr -d ' ')) + AppIcon.icns (${ICON_HASH:0:12})"
  else
    note "using cached Assets.car + AppIcon.icns"
  fi
  cp "$ASSETS_CAR" "$RESOURCES/Assets.car"
  cp "$ICNS" "$RESOURCES/AppIcon.icns"
else
  # fallback when full xcode / actool isn't around: render a flat icns via AppIconGenerator.swift
  ICON_HASH="$(shasum -a 256 "$ICON_GEN" | cut -d' ' -f1)"
  if [[ ! -f "$ICNS" || "$ICON_GEN" -nt "$ICNS" || "$0" -nt "$ICNS" \
        || "$(cat "$ICON_STAMP" 2>/dev/null || true)" != "$ICON_HASH" ]]; then
    rm -rf "$ICON_CACHE"
    mkdir -p "$ICON_CACHE"
    ICONSET="$ICON_CACHE/AppIcon.iconset"
    MASTER="$ICON_CACHE/icon-1024.png"
    mkdir -p "$ICONSET"
    xcrun -sdk macosx swiftc -O -swift-version 6 "$ICON_GEN" -o "$ICON_CACHE/AppIconGenerator" \
      || die "couldn't compile the icon generator"
    "$ICON_CACHE/AppIconGenerator" "$MASTER" || die "icon generator failed"
    for size in 16 32 128 256 512; do
      sips -z "$size" "$size" "$MASTER" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
      double=$((size * 2))
      sips -z "$double" "$double" "$MASTER" --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$ICNS" || die "iconutil failed"
    printf '%s\n' "$ICON_HASH" > "$ICON_STAMP"
    note "generated $(basename "$ICNS") (generator ${ICON_HASH:0:12})"
  else
    note "using cached $(basename "$ICNS")"
  fi
  cp "$ICNS" "$RESOURCES/AppIcon.icns"
fi

# ---------------------------------------------------------------------------------------------
step "Info.plist"
# ---------------------------------------------------------------------------------------------
SDK_VERSION="$(xcrun --show-sdk-version --sdk macosx 2>/dev/null || echo "$MIN_MACOS")"
SDK_BUILD="$(xcrun --show-sdk-build-version --sdk macosx 2>/dev/null || echo "")"
cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIconName</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleSupportedPlatforms</key>
    <array>
        <string>MacOSX</string>
    </array>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>DTPlatformName</key>
    <string>macosx</string>
    <key>DTPlatformVersion</key>
    <string>${SDK_VERSION}</string>
    <key>DTSDKBuild</key>
    <string>${SDK_BUILD}</string>
    <key>DTSDKName</key>
    <string>macosx${SDK_VERSION}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.video</string>
    <key>LSMinimumSystemVersion</key>
    <string>${MIN_MACOS}</string>
    <key>NSCameraUsageDescription</key>
    <string>PrismHDR shows the live HDMI video from your capture card (like the Elgato 4K X), which macOS treats as a camera.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>PrismHDR plays the HDMI audio from your capture card through your speakers and shows live audio levels.</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <false/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSHumanReadableCopyright</key>
    <string>PrismHDR</string>
</dict>
</plist>
PLIST
plutil -lint "$CONTENTS/Info.plist" >/dev/null || die "Info.plist didn't lint"
note "$BUNDLE_ID $VERSION ($BUILD_NUMBER), macOS $MIN_MACOS+"

# ---------------------------------------------------------------------------------------------
step "ad-hoc code signing"
# ---------------------------------------------------------------------------------------------
# no hardened runtime + no sandbox, so camera / mic only need the usage strings above
# heads up: tcc keys ad-hoc apps by cdhash, so a rebuild can re-ask for camera access
codesign --force --deep --sign - "$STAGED_APP"
codesign --verify --deep --strict "$STAGED_APP" || die "staged signature didn't verify, $APP left untouched"
note "$(codesign -dv "$STAGED_APP" 2>&1 | grep -E '^(Identifier|Signature)=' | tr '\n' ' ')"

# ---------------------------------------------------------------------------------------------
step "installing build/$APP_NAME.app"
# ---------------------------------------------------------------------------------------------
swap_into_place "$STAGED_APP" "$APP" || die "couldn't move the new bundle into place"
codesign --verify --deep --strict "$APP" || die "signature didn't verify after the swap"
note "verified $(basename "$APP")"

step "done"
note "$APP"
note "run it:  open \"$APP\""
note "probe the card (read-only):  \"$APP/Contents/MacOS/$APP_NAME\" --probe-elgato"

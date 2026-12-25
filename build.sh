#!/usr/bin/env bash
# Builds a native-Linux Darkglass Suite AppImage from Darkglass's own
# published Windows installer.
#
# Usage: ./build.sh [--installer path-to-exe] [output-path]
#   --installer   use this installer file directly instead of fetching one -
#                 e.g. an installer previously downloaded into cache/, or
#                 one that isn't in the mirror at all. The version is still
#                 validated against patches/ as usual.
#   output-path   defaults to ./Darkglass-Suite-<version>-x86_64.AppImage,
#                 relative to the directory this script is invoked FROM
#                 (not this script's own location).
set -euo pipefail

INSTALLER_OVERRIDE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --installer)
      INSTALLER_OVERRIDE="$2"
      shift 2
      ;;
    --installer=*)
      INSTALLER_OVERRIDE="${1#--installer=}"
      shift
      ;;
    *)
      break
      ;;
  esac
done

ORIGINAL_PWD="$(pwd)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCHES_DIR="$SCRIPT_DIR/patches"
TEMPLATES_DIR="$SCRIPT_DIR/templates"
DOWNLOAD_DIR="$SCRIPT_DIR/cache"
TOOLS_DIR="$DOWNLOAD_DIR/tools"
# Darkglass's own "latest" endpoint only ever serves the current release, so
# fetching from it directly means the script becomes unusable the moment
# Darkglass ships a version newer than whatever we've last patched. Instead,
# fetch LATEST_VERSION (below) by name from our own mirror (populated by
# mirror/mirror.sh), which keeps installers around after Darkglass moves on.
MIRROR_URL="https://www.accum.se/~ericj/darkglass-suite-linux/mirror/archive"

PRETTIER_VERSION="3.4.2"
NODE_GYP_VERSION="10"
NODE_ADDON_API_VERSION="8.9.1"
APPIMAGETOOL_VERSION="1.9.1"
APPIMAGETOOL="$TOOLS_DIR/appimagetool-$APPIMAGETOOL_VERSION-x86_64.AppImage"
TYPE2_RUNTIME_VERSION="20251108"
TYPE2_RUNTIME="$TOOLS_DIR/type2-runtime-$TYPE2_RUNTIME_VERSION-x86_64"

electron_version_for() {
  case "$1" in
    6.8.0-rc10|6.8.1-rc1|6.8.2-rc4|6.8.3-rc3|6.8.4-rc1|6.8.6-rc1|6.8.7-rc2|6.9.1-rc1|6.9.2-rc1|6.10.0-rc2|6.11.0-rc3|6.11.1-rc1|6.11.3-rc1|6.11.4-rc1|6.13.3-rc2|6.14.3-rc1|6.14.4-rc4|6.15.2-rc1|6.15.4-rc1) echo "35.7.5" ;;
    *) echo "" ;;
  esac
}

# The newest version we have patches for - bump this alongside
# electron_version_for() and patches/ whenever support for a new Darkglass
# Suite version is added. Used to fetch that exact file from the mirror
# (see MIRROR_URL below) without needing to ask it what it has.
LATEST_VERSION="6.15.4-rc1"

for cmd in curl 7z npx node gcc dos2unix; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "error: required command '$cmd' not found" >&2; exit 1; }
done

if [ ! -f "$APPIMAGETOOL" ]; then
  echo "==> Downloading appimagetool $APPIMAGETOOL_VERSION (cached under cache/tools/ from now on) ..."
  mkdir -p "$TOOLS_DIR"
  curl -L -o "$APPIMAGETOOL.partial" \
    "https://github.com/AppImage/appimagetool/releases/download/$APPIMAGETOOL_VERSION/appimagetool-x86_64.AppImage"
  mv "$APPIMAGETOOL.partial" "$APPIMAGETOOL"
  chmod +x "$APPIMAGETOOL"
fi

if [ ! -f "$TYPE2_RUNTIME" ]; then
  echo "==> Downloading AppImage type2-runtime $TYPE2_RUNTIME_VERSION (cached under cache/tools/ from now on) ..."
  mkdir -p "$TOOLS_DIR"
  curl -L -o "$TYPE2_RUNTIME.partial" \
    "https://github.com/AppImage/type2-runtime/releases/download/$TYPE2_RUNTIME_VERSION/runtime-x86_64"
  mv "$TYPE2_RUNTIME.partial" "$TYPE2_RUNTIME"
  chmod +x "$TYPE2_RUNTIME"
fi

# Step 1+2: figure out which version we're building and check it's one
# we support, before downloading anything

if [ -n "$INSTALLER_OVERRIDE" ]; then
  if [ ! -f "$INSTALLER_OVERRIDE" ]; then
    echo "error: --installer file not found: $INSTALLER_OVERRIDE" >&2
    exit 1
  fi
  echo "==> Using provided installer: $INSTALLER_OVERRIDE"
  FILENAME="$(basename "$INSTALLER_OVERRIDE")"
else
  FILENAME="Darkglass Suite-$LATEST_VERSION-x64.exe"
  MIRROR_HREF="${FILENAME// /%20}"
  echo "==> Newest supported version: $LATEST_VERSION"
fi

VERSION="$(echo "$FILENAME" | sed -E 's/^Darkglass Suite-(.+)-x64\.exe$/\1/')"
echo "    version: $VERSION (installer: $FILENAME)"

ELECTRON_VERSION="$(electron_version_for "$VERSION")"
VERSION_DIR="$PATCHES_DIR/$VERSION"
PATCH_MAIN="$VERSION_DIR/main.js.patch"
PATCH_RENDERER="$VERSION_DIR/renderer.prod.js.patch"
PATCH_FIOS="$VERSION_DIR/libfios-serial.c.patch"

if [ -z "$ELECTRON_VERSION" ] || [ ! -f "$PATCH_MAIN" ] || [ ! -f "$PATCH_RENDERER" ] || [ ! -f "$PATCH_FIOS" ]; then
  echo "error: Darkglass Suite $VERSION has not been validated against this script." >&2
  echo "       Refusing to proceed automatically - patches are hand-verified per" >&2
  echo "       version and may not apply cleanly (or could silently misapply) against" >&2
  echo "       an untested release. Versions currently supported:" >&2
  for d in "$PATCHES_DIR"/*/; do
    [ -f "$d/main.js.patch" ] || continue
    echo "         $(basename "$d")" >&2
  done
  echo "       See README.md for how to add support for a new version." >&2
  exit 1
fi
echo "    supported - pinned Electron version: $ELECTRON_VERSION"

# Step 3: obtain the installer (reusing an existing download, or the
# --installer override, if present) and extract it directly with 7z.

mkdir -p "$DOWNLOAD_DIR"

if [ -n "$INSTALLER_OVERRIDE" ]; then
  INSTALLER_PATH="$INSTALLER_OVERRIDE"
else
  INSTALLER_PATH="$DOWNLOAD_DIR/$FILENAME"
  if [ -f "$INSTALLER_PATH" ]; then
    echo "==> Reusing already-downloaded installer at $INSTALLER_PATH"
  else
    echo "==> Downloading $FILENAME from mirror ..."
    if ! curl -fL -o "$INSTALLER_PATH.partial" "$MIRROR_URL/$MIRROR_HREF"; then
      rm -f "$INSTALLER_PATH.partial"
      echo "error: $FILENAME isn't available at $MIRROR_URL/ yet." >&2
      echo "       mirror/mirror.sh may not have synced this version yet - try again later," >&2
      echo "       or use --installer if you already have it downloaded some other way." >&2
      exit 1
    fi
    mv "$INSTALLER_PATH.partial" "$INSTALLER_PATH"
  fi
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "==> Extracting installer (NSIS outer layer) ..."
7z x "$INSTALLER_PATH" -o"$WORK/nsis" -y > /dev/null

echo "==> Extracting app payload (nested 7z) ..."
7z x "$WORK/nsis/\$PLUGINSDIR/app-64.7z" -o"$WORK/payload" -y > /dev/null

ASAR="$WORK/payload/resources/app.asar"
if [ ! -f "$ASAR" ]; then
  echo "error: expected $ASAR after extraction, not found. Installer layout may have changed." >&2
  exit 1
fi

# Step 4: extract the asar.
echo "==> Extracting app.asar ..."
npx --yes asar extract "$ASAR" "$WORK/app" > /dev/null

# Step 5: apply our patches

echo "==> Patching main.js ..."
npx --yes prettier@"$PRETTIER_VERSION" --parser babel "$WORK/app/main.js" > "$WORK/main.js.pretty"
( cd "$WORK" && patch -p1 < "$PATCH_MAIN" )
mv "$WORK/main.js.pretty" "$WORK/app/main.js"
node --check "$WORK/app/main.js"

echo "==> Patching renderer.prod.js ..."
npx --yes prettier@"$PRETTIER_VERSION" --parser babel "$WORK/app/dist/renderer.prod.js" > "$WORK/renderer.prod.js.pretty"
( cd "$WORK" && patch -p1 < "$PATCH_RENDERER" )
mv "$WORK/renderer.prod.js.pretty" "$WORK/app/dist/renderer.prod.js"
node --check "$WORK/app/dist/renderer.prod.js"

echo "==> Patching fios's serial code ..."
dos2unix -q "$WORK/app/node_modules/fios/src/libfios-serial.c"
( cd "$WORK/app" && patch -p1 < "$PATCH_FIOS" )
cp "$TEMPLATES_DIR/fios-binding.gyp" "$WORK/app/node_modules/fios/binding.gyp"

# Step 6: compile fios.node for Linux, against the pinned Electron ABI

echo "==> Compiling fios.node for Linux (Electron $ELECTRON_VERSION ABI) ..."
( cd "$WORK/app/node_modules/fios" && \
  npm install node-addon-api@"$NODE_ADDON_API_VERSION" --no-save --silent && \
  npx --yes node-gyp@"$NODE_GYP_VERSION" rebuild \
    --target="$ELECTRON_VERSION" --arch=x64 \
    --dist-url=https://electronjs.org/headers )

FIOS_NODE="$WORK/app/node_modules/fios/build/Release/fios.node"
if ! file "$FIOS_NODE" | grep -q "ELF"; then
  echo "error: fios.node did not build as a Linux ELF binary" >&2
  exit 1
fi

# usb's native binding ships as a per-platform optional dependency
# (@node-usb/usb-<platform>) as of its node-usb-rs rewrite, instead of
# bundling every platform's binary together the way node-hid and serialport
# still do - and since Darkglass only builds on Windows, only the Windows one
# is ever present here. Detect this by actually trying to load it (NAPI's
# ABI is the same under plain node as under Electron) and fetch the missing
# Linux binding from npm, at whatever version actually shipped, if needed.
if [ -f "$WORK/app/node_modules/usb/package.json" ] && \
   ! ( cd "$WORK/app" && node -e "require('usb')" ) >/dev/null 2>&1; then
  USB_VERSION="$(node -p "require('$WORK/app/node_modules/usb/package.json').version")"
  echo "==> usb@$USB_VERSION is missing its Linux native binding - fetching @node-usb/usb-linux-x64-gnu ..."
  # A plain `npm install` here would try to reconcile $WORK/app's whole
  # dependency tree (it has its own package.json) - that drags node-hid and
  # friends into an unwanted node-gyp rebuild. Fetch just the one tarball
  # instead, following npm's registry URL convention for scoped packages.
  USB_BINDING_DIR="$WORK/app/node_modules/@node-usb/usb-linux-x64-gnu"
  mkdir -p "$USB_BINDING_DIR"
  curl -fsSL "https://registry.npmjs.org/@node-usb/usb-linux-x64-gnu/-/usb-linux-x64-gnu-$USB_VERSION.tgz" \
    | tar xz -C "$USB_BINDING_DIR" --strip-components=1
  ( cd "$WORK/app" && node -e "require('usb')" ) || {
    echo "error: usb still fails to load after fetching @node-usb/usb-linux-x64-gnu@$USB_VERSION" >&2
    exit 1
  }
fi

# Step 7: assemble an AppDir

APP="$WORK/AppDir/usr"
echo "==> Assembling AppDir ..."
mkdir -p "$APP/resources"
cp -r "$WORK/app" "$APP/resources/app"
cp -r "$WORK/payload/resources/assets" "$APP/resources/assets"
cp "$WORK/payload/resources/app-update.yml" "$APP/resources/app-update.yml"
if [ -d "$WORK/nsis/resources/assets" ]; then
  cp -rn "$WORK/nsis/resources/assets/." "$APP/resources/assets/"
fi

cat > "$APP/package.json" <<EOF
{
  "name": "darkglass-suite-linux",
  "version": "$VERSION",
  "private": true,
  "description": "Unofficial Linux build of Darkglass Suite $VERSION. Not for redistribution.",
  "main": "boot.js",
  "devDependencies": {
    "electron": "$ELECTRON_VERSION"
  }
}
EOF

cp "$TEMPLATES_DIR/boot.js" "$APP/boot.js"

echo "==> Installing Electron $ELECTRON_VERSION ..."
( cd "$APP" && npm install --silent )

# Step 8: package as a single-file AppImage

echo "==> Packaging AppImage ..."
cp "$TEMPLATES_DIR/AppRun" "$WORK/AppDir/AppRun"
chmod +x "$WORK/AppDir/AppRun"
cp "$TEMPLATES_DIR/darkglass-suite.desktop" "$WORK/AppDir/darkglass-suite.desktop"
cp "$APP/resources/assets/icons/icon-512x512.png" "$WORK/AppDir/darkglass-suite.png"

OUTPUT_PATH="${1:-$ORIGINAL_PWD/Darkglass-Suite-$VERSION-x86_64.AppImage}"
ARCH=x86_64 "$APPIMAGETOOL" --runtime-file "$TYPE2_RUNTIME" "$WORK/AppDir" "$OUTPUT_PATH"

echo
echo "Build complete: $OUTPUT_PATH"

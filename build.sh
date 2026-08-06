#!/usr/bin/env bash
#
# Build Linux packages for Ara Connect from the shipped macOS (or Windows) build.
#
# Ara Connect is an Electron 20.0.2 app. Its JavaScript is portable; only three
# things are platform-bound:
#   1. the Electron runtime itself      -> swapped for the official Linux build
#   2. a native "send Ctrl+C" addon     -> replaced with an xdotool/wtype shim
#   3. darwin/win32-only branches       -> patched (see src/patch-main.py)
#
# Produces: .deb (amd64, arm64) and an AUR PKGBUILD + source tarball.
#
# Usage: ./build.sh [--arch x64|arm64|all]

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD="$HERE/build"
DIST="$HERE/dist"
SRC="$HERE/src"

ELECTRON_VERSION="20.0.2"
APP_VERSION="1.0.1"
PKGNAME="ara-connect"
MAINTAINER="Ara Connect <support@araconnect.co.uk>"
HOMEPAGE="https://araconnect.co.uk"

ARCHES="x64 arm64"
if [[ "${1:-}" == "--arch" && -n "${2:-}" ]]; then
  [[ "$2" == "all" ]] || ARCHES="$2"
fi

log() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "missing required tool: $1 ($2)"; }
need npx "install Node.js"
need python3 "install Python 3"
command -v dpkg-deb >/dev/null 2>&1 || die "missing dpkg-deb (macOS: brew install dpkg)"

mkdir -p "$BUILD" "$DIST"

# ---------------------------------------------------------------------------
# 0. Locate the Ara Connect payload
# ---------------------------------------------------------------------------
# This repository carries no application payload -- only the Linux recipe. Point
# it at a released build via one of (checked in order):
#
#   ARA_RESOURCES=/path/to/resources   already-extracted resources/ directory
#   ARA_EXE=/path/to/"Ara Connect.exe" Windows installer (works on Linux -- this
#                                      is what CI uses, no macOS host needed)
#   ARA_APP=/path/to/"Ara Connect.app" macOS bundle (default on macOS)
#
# The macOS and Windows builds carry a byte-identical main-process bundle, so
# either source produces the same Linux package.
RESDIR="$BUILD/resources"

resolve_resources() {
  if [[ -n "${ARA_RESOURCES:-}" ]]; then
    [[ -f "$ARA_RESOURCES/app.asar" ]] || die "no app.asar in ARA_RESOURCES=$ARA_RESOURCES"
    log "Using pre-extracted resources: $ARA_RESOURCES"
    RESDIR="$ARA_RESOURCES"
    return
  fi

  if [[ -n "${ARA_EXE:-}" ]]; then
    [[ -f "$ARA_EXE" ]] || die "cannot find ARA_EXE=$ARA_EXE"
    local SEVENZ
    SEVENZ=$(command -v 7zz || command -v 7z || command -v 7za || true)
    [[ -n "$SEVENZ" ]] || die "extracting the .exe needs 7-Zip (apt: p7zip-full, brew: sevenzip)"
    log "Extracting resources from Windows installer: $ARA_EXE"
    rm -rf "$RESDIR" "$BUILD/nsis"
    # electron-builder NSIS: payload is an inner 7z holding the whole app dir.
    "$SEVENZ" x "$ARA_EXE" -o"$BUILD/nsis" -y '$PLUGINSDIR/app-32.7z' >/dev/null
    "$SEVENZ" x "$BUILD/nsis/\$PLUGINSDIR/app-32.7z" -o"$BUILD/nsis/app" -y >/dev/null
    [[ -f "$BUILD/nsis/app/resources/app.asar" ]] || die "no app.asar inside $ARA_EXE"
    cp -R "$BUILD/nsis/app/resources" "$RESDIR"
    return
  fi

  local APP="${ARA_APP:-/Applications/Ara Connect.app}"
  [[ -d "$APP" ]] || die "no payload source found -- set ARA_EXE, ARA_APP or ARA_RESOURCES"
  log "Using macOS bundle: $APP"
  RESDIR="$APP/Contents/Resources"
}

resolve_resources
for R in app.asar assets crt; do
  [[ -e "$RESDIR/$R" ]] || die "payload is missing '$R' -- is this really an Ara Connect build?"
done

# ---------------------------------------------------------------------------
# 1. Extract the app payload and patch it for Linux (arch-independent)
# ---------------------------------------------------------------------------
PAYLOAD="$BUILD/payload"
if [[ ! -d "$PAYLOAD/app" ]]; then
  log "Extracting app.asar"
  rm -rf "$PAYLOAD"; mkdir -p "$PAYLOAD"
  npx --yes @electron/asar extract "$RESDIR/app.asar" "$PAYLOAD/app"

  log "Patching main process for Linux"
  python3 "$SRC/patch-main.py" "$PAYLOAD/app/dist/main/main.js"

  log "Replacing native copy-keystroke addon with xdotool/wtype shim"
  cp "$SRC/54.js" "$PAYLOAD/app/dist/main/54.js"
  # 432.js is the macOS half of the same feature; both dlopen non-ELF binaries.
  rm -f "$PAYLOAD/app/dist/main/432.js" "$PAYLOAD/app/dist/main"/*.node

  log "Stripping build-time signing credentials from package.json"
  # The shipped package.json carries a "certificate" block holding a code-signing
  # certificate thumbprint and its password in plaintext. It is a build-time
  # artifact with no runtime consumer, so it does not travel into Linux packages.
  python3 - "$PAYLOAD/app/package.json" <<'PY'
import json, sys, pathlib
p = pathlib.Path(sys.argv[1])
d = json.loads(p.read_text())
if d.pop("certificate", None) is not None:
    p.write_text(json.dumps(d, indent=2) + "\n")
    print("  removed 'certificate' block")
else:
    print("  no 'certificate' block present")
PY

  log "Stripping macOS/Windows native binaries from node_modules"
  # node-gyp-build probes build/Release and build/Debug *before* prebuilds/, and
  # Ara Connect's build/Release holds Mach-O objects. Left in place they would
  # shadow the correct Linux prebuilds and fail with "invalid ELF header".
  # bin/<platform>-<arch>-<abi>/ is electron-rebuild output for macOS -- same issue.
  find "$PAYLOAD/app/node_modules" -type d -name build -prune -exec rm -rf {} + 2>/dev/null || true
  find "$PAYLOAD/app/node_modules" -type d \( -name 'darwin-*' -o -name 'win32-*' \) \
       -prune -exec rm -rf {} + 2>/dev/null || true
  # Both Linux prebuild tuples stay: the payload is shared by all architectures
  # and node-gyp-build selects on os.arch() at runtime.
  for M in ffi-napi ref-napi; do
    for T in linux-x64 linux-arm64; do
      [[ -d "$PAYLOAD/app/node_modules/$M/prebuilds/$T" ]] \
        || die "$M lost its $T prebuild -- cannot build for Linux"
    done
  done
  if find "$PAYLOAD/app/node_modules" -name '*.node' -exec file -b {} \; | grep -qiE 'mach-o|PE32'; then
    die "non-ELF native binaries still present in node_modules"
  fi

  log "Repacking app.asar"
  # ffi-napi/ref-napi must stay outside the archive: node-gyp-build resolves
  # their prebuilds from the real filesystem. Upstream unpacks exactly these two.
  ( cd "$PAYLOAD" && npx --yes @electron/asar pack app app.asar \
      --unpack-dir "node_modules/{ffi-napi,ref-napi}" )
  [[ -d "$PAYLOAD/app.asar.unpacked/node_modules/ffi-napi" ]] \
    || die "asar repack lost the unpacked native modules"
else
  log "Reusing patched payload in $PAYLOAD (rm -rf build/payload to rebuild)"
fi

# ---------------------------------------------------------------------------
# 2. Per-architecture staging + packaging
# ---------------------------------------------------------------------------
for ARCH in $ARCHES; do
  case "$ARCH" in
    x64)   DEB_ARCH=amd64 ;;
    arm64) DEB_ARCH=arm64 ;;
    *) die "unsupported arch: $ARCH" ;;
  esac

  ZIP="$BUILD/electron-$ARCH.zip"
  if [[ ! -f "$ZIP" ]]; then
    log "Downloading Electron $ELECTRON_VERSION ($ARCH)"
    curl -fL --retry 3 -o "$ZIP" \
      "https://github.com/electron/electron/releases/download/v$ELECTRON_VERSION/electron-v$ELECTRON_VERSION-linux-$ARCH.zip"
  fi

  STAGE="$BUILD/stage-$ARCH"
  APPDIR="$STAGE/opt/$PKGNAME"
  log "Staging $ARCH tree"
  rm -rf "$STAGE"
  mkdir -p "$APPDIR"
  if command -v unzip >/dev/null 2>&1; then unzip -q "$ZIP" -d "$APPDIR"
  else bsdtar -xf "$ZIP" -C "$APPDIR"; fi
  chmod +x "$APPDIR/electron" "$APPDIR/chrome_crashpad_handler" 2>/dev/null || true

  # The Electron launcher becomes the app binary. Electron derives the app name
  # (and thus ~/.config/<name>) from package.json, so no rename side effects.
  mv "$APPDIR/electron" "$APPDIR/$PKGNAME"
  rm -rf "$APPDIR/resources/default_app.asar"

  cp "$PAYLOAD/app.asar" "$APPDIR/resources/"
  cp -R "$PAYLOAD/app.asar.unpacked" "$APPDIR/resources/"

  # assets/ is read via process.resourcesPath; crt/ holds the TLS keypair the
  # local integration server binds with. outlookResource/ is Win32-only.
  cp -R "$RESDIR/assets" "$APPDIR/resources/"
  cp -R "$RESDIR/crt"    "$APPDIR/resources/"

  # Electron's setuid sandbox helper.
  chmod 4755 "$APPDIR/chrome-sandbox" 2>/dev/null || true

  # --- launcher -----------------------------------------------------------
  mkdir -p "$STAGE/usr/bin"
  cat > "$STAGE/usr/bin/$PKGNAME" <<EOF
#!/bin/sh
# Ara Connect launcher.
# Electron 20 predates the Chromium fix for kernels/distros that restrict
# unprivileged user namespaces (Ubuntu 24.04+, hardened kernels). If the setuid
# sandbox helper is unusable we fall back rather than refusing to start.
APP=/opt/$PKGNAME/$PKGNAME
# --class sets the X11 WM_CLASS and the Wayland xdg app_id to "$PKGNAME" so the
# desktop environment matches the window (and its tray/SNI item) to
# $PKGNAME.desktop and shows the app icon. Electron otherwise derives the id
# from the app's internal name ("ara"), which matches nothing we ship.
if [ -u /opt/$PKGNAME/chrome-sandbox ] 2>/dev/null; then
  exec "\$APP" --class=$PKGNAME "\$@"
fi
exec "\$APP" --no-sandbox --class=$PKGNAME "\$@"
EOF
  chmod 755 "$STAGE/usr/bin/$PKGNAME"

  # --- desktop entry ------------------------------------------------------
  mkdir -p "$STAGE/usr/share/applications"
  cat > "$STAGE/usr/share/applications/$PKGNAME.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Ara Connect
Comment=Ara Connect softphone
Exec=$PKGNAME %u
Icon=$PKGNAME
Terminal=false
Categories=Network;Telephony;InstantMessaging;
Keywords=voip;sip;pbx;softphone;telephony;
StartupWMClass=$PKGNAME
MimeType=x-scheme-handler/ara;x-scheme-handler/tel;x-scheme-handler/callto;
EOF

  # --- icons --------------------------------------------------------------
  for SIZE in 16 24 32 48 64 96 128 256 512 1024; do
    ICON="$RESDIR/assets/icons/${SIZE}x${SIZE}.png"
    [[ -f "$ICON" ]] || continue
    DEST="$STAGE/usr/share/icons/hicolor/${SIZE}x${SIZE}/apps"
    mkdir -p "$DEST"
    cp "$ICON" "$DEST/$PKGNAME.png"
  done

  # --- AppArmor (Ubuntu 24.04+ userns restriction) ------------------------
  mkdir -p "$STAGE/etc/apparmor.d"
  cat > "$STAGE/etc/apparmor.d/$PKGNAME" <<EOF
# Allows Ara Connect's bundled Chromium to create the user namespaces its
# sandbox needs on systems with kernel.apparmor_restrict_unprivileged_userns=1.
abi <abi/4.0>,
include <tunables/global>

profile $PKGNAME /opt/$PKGNAME/$PKGNAME flags=(unconfined) {
  userns,
  include if exists <local/$PKGNAME>
}
EOF

  log "Building .deb ($DEB_ARCH)"
  mkdir -p "$STAGE/DEBIAN"
  INSTALLED_KB=$(du -sk "$STAGE" | cut -f1)
  cat > "$STAGE/DEBIAN/control" <<EOF
Package: $PKGNAME
Version: $APP_VERSION
Section: net
Priority: optional
Architecture: $DEB_ARCH
Maintainer: $MAINTAINER
Homepage: $HOMEPAGE
Installed-Size: $INSTALLED_KB
Depends: libgtk-3-0, libnotify4, libnss3, libxss1, libxtst6, xdg-utils, libatspi2.0-0, libsecret-1-0, libasound2 | libasound2t64
Recommends: libappindicator3-1 | libayatana-appindicator3-1, xdotool
Description: Ara Connect softphone
 Ara Connect is a desktop softphone for the Ara Connect PBX platform, providing
 calls, chat, voicemail and presence.
 .
 Official Ara Connect Linux build.
EOF

  cat > "$STAGE/DEBIAN/postinst" <<EOF
#!/bin/sh
set -e
# The Chromium sandbox helper must be setuid root.
chmod 4755 /opt/$PKGNAME/chrome-sandbox || true
if command -v apparmor_parser >/dev/null 2>&1 && [ -d /sys/kernel/security/apparmor ]; then
  apparmor_parser -r -T -W /etc/apparmor.d/$PKGNAME 2>/dev/null || true
fi
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database -q /usr/share/applications || true
command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -q -f /usr/share/icons/hicolor || true
exit 0
EOF
  cat > "$STAGE/DEBIAN/postrm" <<EOF
#!/bin/sh
set -e
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database -q /usr/share/applications || true
command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -q -f /usr/share/icons/hicolor || true
exit 0
EOF
  chmod 755 "$STAGE/DEBIAN/postinst" "$STAGE/DEBIAN/postrm"

  DEB="$DIST/${PKGNAME}_${APP_VERSION}_${DEB_ARCH}.deb"
  # --root-owner-group keeps root:root without needing fakeroot on macOS.
  dpkg-deb --root-owner-group -Zxz --build "$STAGE" "$DEB" >/dev/null
  log "  -> $DEB"

  # --- tarball for AUR / manual install ------------------------------------
  TAR="$DIST/${PKGNAME}-${APP_VERSION}-linux-${ARCH}.tar.gz"
  log "Building tarball ($ARCH)"
  # Reproducible tarball, so the AUR sha256sums stay valid across rebuilds and
  # only change when the payload really changes. Three sources of nondeterminism:
  # file mtimes (build time), archive member order (directory walk order), and
  # the gzip header timestamp.
  # bsdtar (macOS) and GNU tar (Linux) spell these differently, so pick per host.
  # ustar format on both sides keeps the output identical wherever it is built:
  # no pax extended headers, no xattrs.
  if tar --version 2>/dev/null | grep -qi 'gnu tar'; then
    TAR_FLAGS=(--format=ustar --owner=root:0 --group=root:0 --no-recursion
               --no-xattrs --no-acls)
  else
    TAR_FLAGS=(--format ustar --uid 0 --gid 0 --uname root --gname root -n
               --no-xattrs --no-mac-metadata --no-acls)
  fi
  ( cd "$STAGE" \
    && find opt usr etc -exec touch -h -t 200001010000 {} + \
    && find opt usr etc -print | LC_ALL=C sort > "$BUILD/filelist-$ARCH" \
    && COPYFILE_DISABLE=1 tar -cf - "${TAR_FLAGS[@]}" -T "$BUILD/filelist-$ARCH" \
       | gzip -n -9 > "$TAR" )
  log "  -> $TAR"
done

# ---------------------------------------------------------------------------
# 3. AUR package (ara-connect-bin)
# ---------------------------------------------------------------------------
# The AUR package consumes the release tarballs produced above rather than
# compiling from source. Point AUR_URL_BASE at wherever you host them.
AUR_URL_BASE="${AUR_URL_BASE:-https://github.com/Vela-Networks/ara-connect-linux/releases/download/v$APP_VERSION}"

if [[ "$ARCHES" == "x64 arm64" ]]; then
  log "Generating AUR package"
  AUR="$DIST/aur/$PKGNAME-bin"
  mkdir -p "$AUR"

  SHA_X64=$(shasum -a256 "$DIST/$PKGNAME-$APP_VERSION-linux-x64.tar.gz" | cut -d' ' -f1)
  SHA_A64=$(shasum -a256 "$DIST/$PKGNAME-$APP_VERSION-linux-arm64.tar.gz" | cut -d' ' -f1)

  cat > "$AUR/PKGBUILD" <<EOF
# Maintainer: $MAINTAINER
pkgname=$PKGNAME-bin
pkgver=$APP_VERSION
pkgrel=1
pkgdesc="Ara Connect softphone"
arch=('x86_64' 'aarch64')
url="$HOMEPAGE"
license=('custom:proprietary')
depends=('gtk3' 'nss' 'alsa-lib' 'libxss' 'libxtst' 'libsecret' 'libnotify'
         'at-spi2-core' 'xdg-utils')
optdepends=('libappindicator-gtk3: system tray icon'
            'xdotool: dial-selected-number hotkey on X11'
            'wtype: dial-selected-number hotkey on Wayland'
            'ydotool: dial-selected-number hotkey on Wayland (alternative)')
provides=('$PKGNAME')
conflicts=('$PKGNAME')
options=('!strip' '!debug' 'emptydirs')
source_x86_64=("\$pkgname-\$pkgver-x86_64.tar.gz::$AUR_URL_BASE/$PKGNAME-$APP_VERSION-linux-x64.tar.gz")
source_aarch64=("\$pkgname-\$pkgver-aarch64.tar.gz::$AUR_URL_BASE/$PKGNAME-$APP_VERSION-linux-arm64.tar.gz")
sha256sums_x86_64=('$SHA_X64')
sha256sums_aarch64=('$SHA_A64')

package() {
  install -dm755 "\$pkgdir/opt" "\$pkgdir/usr"
  cp -a "\$srcdir/opt/$PKGNAME" "\$pkgdir/opt/$PKGNAME"
  cp -a "\$srcdir/usr/bin" "\$srcdir/usr/share" "\$pkgdir/usr/"

  # Chromium's setuid sandbox helper, as Arch's own electron packages ship it.
  chmod 4755 "\$pkgdir/opt/$PKGNAME/chrome-sandbox"

  # Arch kernels allow unprivileged user namespaces, so the AppArmor profile
  # shipped for Debian/Ubuntu is not installed here.
}
EOF

  cat > "$AUR/.SRCINFO" <<EOF
pkgbase = $PKGNAME-bin
	pkgdesc = Ara Connect softphone
	pkgver = $APP_VERSION
	pkgrel = 1
	url = $HOMEPAGE
	arch = x86_64
	arch = aarch64
	license = custom:proprietary
	depends = gtk3
	depends = nss
	depends = alsa-lib
	depends = libxss
	depends = libxtst
	depends = libsecret
	depends = libnotify
	depends = at-spi2-core
	depends = xdg-utils
	optdepends = libappindicator-gtk3: system tray icon
	optdepends = xdotool: dial-selected-number hotkey on X11
	optdepends = wtype: dial-selected-number hotkey on Wayland
	optdepends = ydotool: dial-selected-number hotkey on Wayland (alternative)
	provides = $PKGNAME
	conflicts = $PKGNAME
	options = !strip
	options = !debug
	options = emptydirs
	source_x86_64 = $PKGNAME-bin-$APP_VERSION-x86_64.tar.gz::$AUR_URL_BASE/$PKGNAME-$APP_VERSION-linux-x64.tar.gz
	sha256sums_x86_64 = $SHA_X64
	source_aarch64 = $PKGNAME-bin-$APP_VERSION-aarch64.tar.gz::$AUR_URL_BASE/$PKGNAME-$APP_VERSION-linux-arm64.tar.gz
	sha256sums_aarch64 = $SHA_A64

pkgname = $PKGNAME-bin
EOF
  log "  -> $AUR/PKGBUILD"
fi

log "Done. Artifacts in $DIST"
ls -lh "$DIST"

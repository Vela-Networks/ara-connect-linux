#!/usr/bin/env bash
#
# Build a real .pkg.tar.zst from the generated PKGBUILD, using a throwaway Arch
# container. Useful for verifying the AUR recipe before publishing it -- makepkg
# only runs on Arch, and this machine is macOS.
#
# There is no official arm64 Arch image, so this always builds x86_64 under
# emulation. That is slow but adequate: the package() step is just tar + copy.
#
# Usage: ./build-arch-pkg.sh [--run]     (--run also launches the app under Xvfb)

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIST="$HERE/dist"
RUN=0
[[ "${1:-}" == "--run" ]] && RUN=1

command -v docker >/dev/null 2>&1 || { echo "docker is required" >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "docker is not running" >&2; exit 1; }
[[ -f "$DIST/aur/ara-connect-bin/PKGBUILD" ]] || { echo "run ./build.sh first" >&2; exit 1; }

SCRIPT=$(mktemp)
trap 'rm -f "$SCRIPT"' EXIT
cat > "$SCRIPT" <<'INNER'
set -e
# pacman's alpm sandbox uses seccomp/landlock, which cannot initialise under
# qemu user emulation. Only affects this throwaway build container.
echo 'DisableSandbox' >> /etc/pacman.conf
PKGS="base-devel"
[ "$DO_RUN" = "1" ] && PKGS="$PKGS xorg-server-xvfb gtk3 nss alsa-lib libxss libxtst libsecret libnotify at-spi2-core"
pacman -Sy --noconfirm --quiet $PKGS >/dev/null 2>&1

useradd -m build 2>/dev/null || true
mkdir -p /home/build/pkg && cd /home/build/pkg
cp /pkg/ara-connect-1.0.1-linux-x64.tar.gz .

# Same PKGBUILD, but sourcing the local tarball instead of the release URL.
sed -e 's|^source_x86_64=.*|source_x86_64=("ara-connect-1.0.1-linux-x64.tar.gz")|' \
    -e "s|^sha256sums_x86_64=.*|sha256sums_x86_64=('SKIP')|" \
    -e '/^source_aarch64=/d' -e '/^sha256sums_aarch64=/d' \
    -e "s|^arch=.*|arch=('x86_64')|" \
    /pkg/aur/ara-connect-bin/PKGBUILD > PKGBUILD
chown -R build:build /home/build/pkg

# Stamp the package's Packager field from the PKGBUILD's Maintainer comment
# (makepkg otherwise records "Unknown Packager").
PACKAGER=$(sed -n 's/^# Maintainer: //p' PKGBUILD | head -1)
su build -c "cd /home/build/pkg && PACKAGER='$PACKAGER' makepkg --nodeps --noconfirm" 2>&1 | tail -6
cp /home/build/pkg/*.pkg.tar.zst /out/

pacman -U --noconfirm --nodeps /home/build/pkg/*.pkg.tar.zst >/dev/null 2>&1
echo "pacman -U: OK"
stat -c 'chrome-sandbox mode: %a' /opt/ara-connect/chrome-sandbox

if [ "$DO_RUN" = "1" ]; then
  xvfb-run -a /usr/bin/ara-connect --no-sandbox > /tmp/o.log 2>&1 &
  sleep 90
  pgrep -f '/opt/ara-connect/ara-connect --no-sandbox' >/dev/null \
    && echo "app running: OK" || echo "app running: FAIL"
  grep -q 'App component ready' /tmp/o.log \
    && echo "UI rendered: OK" || echo "UI rendered: FAIL"
  grep -q 'HTTPS Server is running' /tmp/o.log \
    && echo "integration server: OK" || echo "integration server: FAIL"
fi
INNER

mkdir -p "$DIST/arch"
docker run --rm --platform linux/amd64 --security-opt seccomp=unconfined \
  -e DO_RUN="$RUN" \
  -v "$DIST:/pkg:ro" -v "$DIST/arch:/out" -v "$SCRIPT:/build.sh:ro" \
  archlinux:latest bash /build.sh

echo
echo "Package written to $DIST/arch:"
ls -lh "$DIST/arch"

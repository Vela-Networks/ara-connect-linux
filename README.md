# Ara Connect for Linux

Builds Linux packages for Ara Connect: `.deb` and Arch, amd64 and arm64.

No app payload is committed here. You supply a released build and this repacks it.

## Build

```sh
ARA_EXE="/path/to/Ara Connect.exe" ./build.sh      # Windows installer
ARA_APP="/Applications/Ara Connect.app" ./build.sh # macOS bundle
./build.sh --arch x64                              # single arch
```

Needs node, python3 and `dpkg-deb`. The `.exe` path also needs 7-Zip
(`p7zip-full` / `sevenzip`) and works fine on Linux, so CI uses that one.

Output lands in `dist/`:

- `ara-connect_1.0.1_{amd64,arm64}.deb`
- `ara-connect-1.0.1-linux-{x64,arm64}.tar.gz`
- `aur/ara-connect-bin/PKGBUILD`

`./build-arch-pkg.sh` runs `makepkg` in a container if you want the actual
`.pkg.tar.zst` without an Arch machine.

## Install

```sh
sudo apt install ./ara-connect_1.0.1_amd64.deb
```

Arch — drop the tarball next to the PKGBUILD and build it:

```sh
cd dist/aur/ara-connect-bin
cp ../../ara-connect-1.0.1-linux-x64.tar.gz .
sed -i 's|^source_x86_64=.*|source_x86_64=("ara-connect-1.0.1-linux-x64.tar.gz")|;s|^sha256sums_x86_64=.*|sha256sums_x86_64=("SKIP")|' PKGBUILD
makepkg -si
```

The URL in the PKGBUILD only matters if you publish to the AUR, where other
people's machines have to fetch the payload from somewhere.

## CI

`.github/workflows/build.yml`, run manually from the Actions tab. Set the
installer URL first:

```sh
gh secret set ARA_INSTALLER_URL
```

It builds both debs, checks `chrome-sandbox` came out setuid, builds and installs
the Arch package, and generates `.SRCINFO`.

## Notes

The app only branches on darwin and win32, so every `else` was the macOS path.
`src/patch-main.py` fixes the ones that matter on Linux: the tray had no context
menu, the unread-count path called macOS-only dock APIs and would throw, and the
local HTTPS server behind CRM click-to-dial was switched off. Each patch asserts
how many times it should match, so a new release that moves this code fails the
build instead of shipping something broken.

`src/54.js` replaces a native addon that synthesised Ctrl+C for the
dial-selected-number hotkey. Install `xdotool`, or `wtype`/`ydotool` on Wayland.

Auto-update doesn't work — there's no Linux release channel. Rebuild to ship a
new version.

Tested on Debian 12 and Arch (KDE Plasma Wayland). Calls, audio and the tray all
work. Not tested: deep links and the hotkey.

## Security

The build strips a plaintext code-signing password from `package.json`, and CI
fails if it turns up in a package. It's still in the macOS and Windows
installers, so rotate it.

`resources/crt/private.pem` can't be stripped — the app reads it at startup to
bind the local server. It's the same key in every install and anyone with a
package has it. Proper fix is generating one per install on first run.

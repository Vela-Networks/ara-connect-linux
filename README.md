# Ara Connect — Linux port

Official Linux packages for Ara Connect 1.0.1. Ara Connect also ships macOS and
Windows builds.

## About this build

Ara Connect is an **Electron 20.0.2** application. The macOS and Windows builds
share a byte-identical main-process bundle — they differ only in webpack module
ordering — so the Linux build reuses the same application logic (portable
JavaScript) on the Linux Electron runtime.

Three things were platform-bound and had to be handled:

| Concern | Upstream | Here |
|---|---|---|
| Electron runtime | macOS `.app` / Windows `.exe` | Official `electron-v20.0.2-linux-{x64,arm64}` |
| "Send Ctrl+C" native addon | Mach-O + PE32 `.node` for the dial-selected-number hotkey | Pure-JS shim over `xdotool` / `wtype` / `ydotool` (`src/54.js`) |
| `darwin` / `win32` branches | every `else` is the macOS path | 10 targeted patches (`src/patch-main.py`) |

## Why the source needed patching

The app only ever branches on `darwin` and `win32`, so on Linux it fell into macOS
paths that call APIs which don't exist there:

- **`app.dock.getBadge()` / `setBadge()` and `Tray#setTitle()`** are macOS-only.
  These sit on the unread-count path, so the app would throw on the first missed
  call or unread message.
- **The tray context menu** was gated behind `isWindows`. Linux tray icons
  (libappindicator) show no menu unless `setContextMenu()` is called, and the
  `right-click` → `popUpContextMenu()` fallback used elsewhere is a no-op on Linux.
- **The local HTTPS + WebSocket integration server** (port 9884+, the endpoint CRM
  click-to-dial and screen-pop talk to) was gated behind `isWindows`, despite being
  plain express/ws that runs anywhere. Verified live on Linux at
  `https://localhost:9885`.
- **`tel:` / `callto:` / `ara:` deep-link argv handling** was likewise Windows-gated.

Genuinely Win32-only machinery — the registry writes, the TAPI service provider,
and the Outlook add-in — is deliberately left disabled, exactly as on macOS.

`patch-main.py` asserts an exact match count for every patch, so a future Ara
Connect update fails the build loudly rather than silently shipping a broken package.

## Build

**This repository contains no application payload** — only the Linux packaging
recipe (build scripts, the source patches, the hotkey shim). The Ara Connect
application itself is a product, not source, and is supplied at build time. That
is what allows this repo to be public.

Point the build at a released build via one of:

```sh
ARA_EXE="/path/to/Ara Connect.exe"        ./build.sh   # Windows installer (works on Linux)
ARA_APP="/Applications/Ara Connect.app"   ./build.sh   # macOS bundle (default on macOS)
ARA_RESOURCES=/path/to/resources          ./build.sh   # already-extracted resources/
```

```sh
./build.sh                 # both architectures
./build.sh --arch x64      # one
```

Requires `node`/`npx`, `python3`, and `dpkg-deb` (`brew install dpkg` on macOS).
The `ARA_EXE` path additionally needs 7-Zip (`apt install p7zip-full`,
`brew install sevenzip`) and needs no macOS host, which is why CI uses it.

Artifacts land in `dist/`:

- `ara-connect_1.0.1_amd64.deb`, `ara-connect_1.0.1_arm64.deb`
- `ara-connect-1.0.1-linux-{x64,arm64}.tar.gz`
- `aur/ara-connect-bin/{PKGBUILD,.SRCINFO}`

`./build-arch-pkg.sh` additionally produces a real
`dist/arch/ara-connect-bin-1.0.1-1-x86_64.pkg.tar.zst` by running `makepkg` in a
throwaway Arch container — useful for checking the AUR recipe before publishing,
since `makepkg` won't run on macOS. Pass `--run` to also launch the result under
Xvfb. There is no official arm64 Arch image, so this path is x86_64-only and runs
under emulation.

Tarballs are gzip-reproducible (`gzip -n`) so the AUR checksums stay valid across
rebuilds.

## Install

**Debian / Ubuntu**

```sh
sudo apt install ./ara-connect_1.0.1_amd64.deb
```

**Arch**

Upload the tarballs to the release URL referenced in the PKGBUILD (override with
`AUR_URL_BASE=...` at build time), then:

```sh
cd dist/aur/ara-connect-bin && makepkg -si
```

## Packaging notes

- **Sandbox.** `chrome-sandbox` is installed setuid root. Electron 20 predates the
  Chromium fix for distros that restrict unprivileged user namespaces, so the deb
  also ships an AppArmor profile for Ubuntu 24.04+. `/usr/bin/ara-connect` falls
  back to `--no-sandbox` only if the setuid helper is missing.
- **Native modules.** Ara Connect's `node_modules` carry Mach-O objects in
  `build/Release/`, which `node-gyp-build` probes *before* `prebuilds/`. Left in
  place they shadow the correct Linux prebuilds and fail with "invalid ELF header",
  so the build strips them and asserts no non-ELF `.node` survives.
- **Auto-update is not wired up.** `app-update.yml` still points at the upstream
  `electron-react-boilerplate` GitHub repo and there is no Linux release channel,
  so the updater will find nothing. Ship new versions by rebuilding.
- **Harmless startup noise.** The app shells out to `reg query` on start to locate
  the Windows TAPI config. It fails, is caught and logged, and nothing depends on it.

## Verified

| | Debian 12 arm64 (Xvfb) | Arch x86_64 (emulated, Xvfb) | Arch x86_64 (real hardware, KDE Plasma Wayland) |
|---|---|---|---|
| package installs | `apt install` OK | `makepkg` + `pacman -U` OK | run from tarball |
| app process stays up | OK | OK | OK |
| renderer reaches "App component ready" | OK | OK | OK |
| local HTTPS integration server binds | OK | OK | OK (`:9885`) |
| native-module load errors | none | none | none |
| **tray registers with the desktop** | n/a (no D-Bus) | n/a | **OK** — appears in KDE's `StatusNotifierWatcher` as `org/ayatana/NotificationItem/ara1` |
| unhandled promise rejections | — | — | none |

The real-hardware run is the meaningful one for the tray: containers have no
D-Bus, so libappindicator never initialises and the `setContextMenu()` fix cannot
be exercised there.

Electron 20 runs fine on current Arch (glibc 2.44, kernel 7.1). An earlier
segfault on that host turned out to be a missing `XAUTHORITY` in the SSH shell,
not a glibc incompatibility — worth knowing before concluding the old runtime
needs replacing.

**Calls and audio confirmed working** against a live PBX on the Arch host
(KDE Plasma Wayland, PipeWire) — no audio configuration was needed.

Still unexercised:

- the unread-count path, which is where the patched macOS-only `app.dock` calls
  used to throw — needs a real missed call or unread message to arrive while the
  app is running
- `tel:` / `callto:` / `ara:` deep links via `xdg-open` (needs the `.desktop` file
  installed, i.e. the packaged install rather than running from a tarball)
- the dial-selected-number hotkey (needs `xdotool`, or `wtype`/`ydotool` on Wayland;
  none were installed on the test host)

## Security findings (pre-existing)

Both the macOS and Windows builds ship these — flagged, not introduced here:

- `package.json` contains a code-signing certificate password in plaintext.
  **The Linux build strips this** — it is a build-time artifact with no runtime
  consumer — and CI fails the build if the value reaches any package. It is still
  present in the macOS and Windows installers, so the credential should be treated
  as compromised and rotated.
- `resources/crt/` ships `private.pem`, the private key for the local HTTPS server,
  identical in every install. This one **cannot** be stripped: the app reads it at
  startup to bind the integration server. Fixing it properly means generating a
  keypair per install on first run.
- The app sets `ignore-certificate-errors` globally and accepts every certificate
  in its `certificate-error` handler.

Note that any published package — deb, Arch, or a CI artifact on a public repo —
makes `private.pem` downloadable by anyone. That is already true of the macOS and
Windows installers, but distribution widens the audience.

#!/usr/bin/env python3
"""
Patch Ara Connect's minified main-process bundle for Linux.

The Ara Connect app (Electron 20.0.2) only ever branches on darwin/win32. Every
"else" path is therefore the macOS path,
which calls macOS-only APIs (app.dock.*, Tray#setTitle) that are undefined on Linux
and throw. It also gates the local HTTPS/WebSocket integration server -- the thing
CRM click-to-dial talks to -- behind isWindows.

We do targeted rewrites rather than flipping isWindows globally, because the
isWindows flag also guards Win32-only machinery (registry, TAPI, Outlook add-in)
that must stay off.

Each patch is asserted to match exactly once, so a future app update fails loudly
here instead of silently shipping a broken package.
"""

import sys
import pathlib

LINUX = '"linux"===process.platform'

# The expression above occurs naturally in the bundle (electron-updater), so it
# cannot double as an "already patched" marker. Use an explicit sentinel.
SENTINEL = "/*ara-linux-patched*/"

# (name, needle, replacement, expected occurrences)
PATCHES = [
    (
        "tray-context-menu",
        # Linux tray (libappindicator) shows no menu unless setContextMenu is
        # called; the right-click/popUpContextMenu path used elsewhere is a no-op.
        '$u.setImage(t),$u.setToolTip(Ju.message("common.appName"))}if(C.qB){',
        '$u.setImage(t),$u.setToolTip(Ju.message("common.appName"))}'
        'if(C.qB||' + LINUX + '){',
        1,
    ),
    (
        "tray-tooltip-not-dock-badge",
        # else-branch is app.dock.getBadge()/setBadge() + Tray#setTitle -> macOS only.
        'if(p>0)if(C.qB){let e=[];n>0&&e.push(Ju.message("tray.missed_call")',
        'if(p>0)if(C.qB||' + LINUX + '){let e=[];n>0&&e.push(Ju.message("tray.missed_call")',
        1,
    ),
    (
        "tray-clear-tooltip-not-dock",
        'else C.qB?$u.setToolTip(""):(i.app.dock.setBadge(""),$u.setTitle(""));',
        'else (C.qB||' + LINUX + ')?$u.setToolTip(""):(i.app.dock.setBadge(""),$u.setTitle(""));',
        1,
    ),
    (
        "tray-flash",
        'isFocused()}`),!C.qB)return;',
        'isFocused()}`),!(C.qB||' + LINUX + '))return;',
        1,
    ),
    (
        "tray-flash-ipc",
        'i.ipcMain.on(Cp,((e,t)=>{C.qB&&setTimeout(',
        'i.ipcMain.on(Cp,((e,t)=>{(C.qB||' + LINUX + ')&&setTimeout(',
        1,
    ),
    (
        "integration-https-server",
        # The local HTTPS + /communication WebSocket server on 9884+ that CRM
        # connectors and click-to-dial drive. Pure Node/express/ws -- portable.
        'const Pr=C.qB?new class{constructor(){Sr.set(this,{key:"",cert:""})',
        'const Pr=(C.qB||' + LINUX + ')?new class{constructor(){Sr.set(this,{key:"",cert:""})',
        1,
    ),
    (
        "server-skip-outlook-registry",
        # Enabling the server above also runs its listen callback, which calls
        # kn.updateServerPort() -- an Outlook add-in registry probe -- with no
        # await and no .catch(). Off Windows it spawns reg.exe, gets ENOENT, and
        # surfaces as an unhandled promise rejection (fatal under Node's future
        # default). It is Win32-only work, so skip it rather than swallow it.
        "n.listen(e,(()=>{kn.updateServerPort(),",
        "n.listen(e,(()=>{C.qB&&kn.updateServerPort(),",
        1,
    ),
    (
        "server-skip-tapi-port-write",
        # Same callback: hr() writes the port into the Windows TAPI config found
        # via `reg query`. Harmless (it catches) but pure noise on Linux.
        "HTTPS Server is running on: https://localhost:${e}`),hr(e)",
        "HTTPS Server is running on: https://localhost:${e}`),C.qB&&hr(e)",
        1,
    ),
    (
        "call-status-websocket",
        # Pairs with the server above: relays call state to integration clients.
        'const jp=C.qB?new class{constructor(){Tp.set(this,(()=>{i.ipcMain.on(Zn,',
        'const jp=(C.qB||' + LINUX + ')?new class{constructor(){Tp.set(this,(()=>{i.ipcMain.on(Zn,',
        1,
    ),
    (
        "deeplink-second-instance",
        # tel:/callto: deep links arrive as argv on Linux exactly as on Windows.
        'C.Mw&&C.qB&&t.length>1&&(global.appArgs=t[t.length-1]',
        'C.Mw&&(C.qB||' + LINUX + ')&&t.length>1&&(global.appArgs=t[t.length-1]',
        1,
    ),
    (
        "deeplink-first-instance",
        'C.Mw&&C.qB){const e=process.argv.slice();',
        'C.Mw&&(C.qB||' + LINUX + ')){const e=process.argv.slice();',
        1,
    ),
    (
        "minimize-to-tray",
        # 3 sites (settings/login/webrtc windows) share this exact expression.
        'C.qB&&!t.showOnTaskbar&&this.showWindow(!1)',
        '(C.qB||' + LINUX + ')&&!t.showOnTaskbar&&this.showWindow(!1)',
        3,
    ),
]


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: patch-main.py <path/to/dist/main/main.js>", file=sys.stderr)
        return 2

    path = pathlib.Path(sys.argv[1])
    src = path.read_text(encoding="utf-8", errors="surrogateescape")

    if SENTINEL in src:
        print("main.js already patched for Linux; refusing to double-patch", file=sys.stderr)
        return 1

    failures = []
    for name, needle, repl, expected in PATCHES:
        found = src.count(needle)
        if found != expected:
            failures.append(f"  {name}: expected {expected} match(es), found {found}")
            continue
        src = src.replace(needle, repl)
        print(f"  ok  {name} ({expected}x)")

    if failures:
        print("\nPATCH FAILED -- upstream bundle changed:", file=sys.stderr)
        print("\n".join(failures), file=sys.stderr)
        return 1

    path.write_text(SENTINEL + src, encoding="utf-8", errors="surrogateescape")
    print(f"patched {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

// Linux replacement for webpack chunk 54.
//
// Upstream, chunk 54 is the non-macOS "send a copy keystroke" helper: it dlopen()s
// a prebuilt Windows DLL that synthesises Ctrl+C, so that the global "dial the
// number I've selected" hotkey can read the selection out of the clipboard.
// main.js awaits winSendCopyCmd(cb) for every non-darwin platform, so on Linux it
// would try to dlopen a PE32 DLL and throw.
//
// We keep the same chunk id, module id and exported name so main.js is untouched,
// and synthesise the keystroke with whatever the session provides:
//   X11      -> xdotool
//   Wayland  -> wtype, else ydotool (needs the ydotoold daemon + uinput access)
//
// If no tool is installed we still invoke the callback. main.js has its own 500ms
// timeout and simply logs a failure, so the app degrades to "hotkey does nothing"
// instead of crashing -- everything else keeps working.

exports.id = 54;
exports.ids = [54];
exports.modules = {
  7054: (module, exports, __webpack_require__) => {
    "use strict";
    __webpack_require__.r(exports);
    __webpack_require__.d(exports, { winSendCopyCmd: () => winSendCopyCmd });

    const { execFile } = require("child_process");

    const isWayland = () =>
      (process.env.XDG_SESSION_TYPE || "").toLowerCase() === "wayland" ||
      !!process.env.WAYLAND_DISPLAY;

    // Each entry: [binary, [args...]] sending Ctrl+C to the focused window.
    const X11 = [["xdotool", ["key", "--clearmodifiers", "ctrl+c"]]];
    const WAYLAND = [
      ["wtype", ["-M", "ctrl", "-k", "c", "-m", "ctrl"]],
      ["ydotool", ["key", "29:1", "46:1", "46:0", "29:0"]], // ctrl down, c down/up, ctrl up
    ];

    // Try candidates in order; resolve as soon as one exits 0.
    function trySend(candidates, index, done) {
      if (index >= candidates.length) return done();
      const [bin, args] = candidates[index];
      execFile(bin, args, { timeout: 400 }, (err) => {
        if (err) return trySend(candidates, index + 1, done);
        done();
      });
    }

    async function winSendCopyCmd(callback) {
      const candidates = isWayland() ? WAYLAND.concat(X11) : X11.concat(WAYLAND);
      trySend(candidates, 0, () => {
        // Give the focused app a moment to actually put the selection on the
        // clipboard before main.js reads it back.
        setTimeout(() => {
          try {
            callback();
          } catch (e) {
            /* main.js guards this itself */
          }
        }, 120);
      });
    }
  },
};

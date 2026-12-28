# dbgpPlugin.macos

Native macOS port of the **DBGp plugin** for Notepad++ — a PHP/Xdebug
debugger client — for [Nextpad++](https://github.com/nextpad-plus-plus/nextpad-plus-plus-macos).

Original Windows plugin (Delphi) by Damjan Zobo Cvetko, maintained by
[Robert Di Pardo](https://github.com/rdipardo/dbgpPlugin). This port is a
from-scratch rewrite in Objective-C++ against the Nextpad++ macOS plugin API.
Licensed under the GNU GPL (see LICENSE; original sources are GPL-2.0-or-later).

## What it does

The editor **listens** (DBGp is engine-initiated): point Xdebug at
`xdebug.client_host=127.0.0.1`, `xdebug.client_port=9003` (configurable) and
start a debug session. The docked **DBGp Debugger** panel shows:

- **Stack** — double-click a frame to jump; context menu fetches that frame's
  locals.
- **Local / Global context** — lazy-expanding variable trees; values that
  changed since the last break are red.
- **Watches** — expressions re-evaluated on every break.
- **Eval** — results of ad-hoc `eval` (prefilled with the word at the caret).
- **Breakpoints** — line / call / return / exception / conditional / watch,
  with hit counts, conditions and temporary breakpoints.

Breakpoints toggle from the menu (⌃F9), from the panel, or by clicking the
plugin's own breakpoint margin. While broken in a PHP/HTML file, hovering a
variable shows its value in a calltip.

Multiple simultaneous sessions are supported (session picker in the panel).
Path mappings (per server IP / IDE key) translate remote `file://` URIs to
local paths; unmappable files are fetched read-only through the DBGp `source`
command. Settings live in `plugins/Config/dbgp.ini` (same format as the
Windows plugin).

## Differences from the Windows plugin (deliberate)

- Every protocol call is **asynchronous** — the Windows plugin pumped the
  message loop inside editor notifications (`WaitForAsyncAnswer`), which
  would re-enter the host here.
- Breakpoint margin: the plugin adds its **own margin** instead of sharing
  the bookmark margin, and toggles on plain click (no Ctrl needed).
- POSIX path mapping; Windows drive-letter/UNC handling is gone.
- Source-fetched breakpoint addressing uses the file's original remote URI
  (upstream sent the local temp path — a bug).
- The listener binds 127.0.0.1 only (no firewall prompt; use an SSH tunnel
  for remote engines, e.g. `ssh -R 9003:127.0.0.1:9003 host`).
- No menu graying (commands are guarded in code); default shortcuts use
  ⌘F7/⌘F8/⇧⌘F8/⌘F9 for stepping (the host only wires Cmd/Ctrl chords),
  ⌃F7 Eval and ⌃F9 Toggle Breakpoint as on Windows.

## Build

```sh
cmake -S . -B build-rel -DCMAKE_BUILD_TYPE=Release
cmake --build build-rel                     # dbgpPlugin.dylib (universal, minOS 11)
cmake --build build-rel --target dbgp_test  # offline protocol tests
./build-rel/dbgp_test                       # 50 checks
cmake --install build-rel                   # → ~/Library/Application Support/Nextpad++/plugins/dbgpPlugin
```

In-app test package: see `probe/PROBE.md`.

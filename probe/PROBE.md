# DbgProbe — in-app test package for dbgpPlugin.macos

Offline protocol tests already green: `cmake --build build-rel --target
dbgp_test && ./build-rel/dbgp_test` → **50 checks, 0 failures** (framing with
chunked TCP, path mapping, ini round-trip, breakpoint args, property XML,
full loopback session against the scripted MockEngine).

## Run (orchestrator only)

1. Install the plugin: `cmake --install build-rel` (dylib + toolbar png pair).
2. Seed `plugins/Config/dbgp.ini` — the probe talks to port 9099:
   ```ini
   [Misc]
   listen_port=9099
   local_setup=1
   start_closed=0
   break_first_line=0
   [Features]
   max_depth=3
   max_children=15
   max_data=512
   ```
3. Install `probe/DbgProbe.dylib` to `plugins/DbgProbe/DbgProbe.dylib`.
   (The probe embeds the MockEngine from `test/` — a scripted fake Xdebug
   that CONNECTS to the plugin's listener, DBGp being engine-initiated.)
4. Launch with a keeper tab; wait for
   `/tmp/claude-502/g09b-probe/dbg-probe-done` (~15 s), read `dbg-probe.log`.

Self-driving: verifies menu, opens its own PHP fixture, invokes "Debugger"
(panel + listener on 127.0.0.1:9099), connects the fake engine → init →
features → run → break at line 3 → checks the fixture became the current
file with the caret and current-line marker on line 3; toggles a breakpoint
on line 1 via the menu (engine receives `breakpoint_set -n 1`, marker drawn);
Step Over round-trip; Stop → engine acknowledges and disconnects. Closes its
tab.

No modals appear at any point (eval/config dialogs are not exercised in-app —
the eval path is covered by the offline loopback test).

## Expected PASS list (22) — orchestrator fills in the result after the run

- menu 'Debugger' / 'Toggle Breakpoint' / 'Config' present (3)
- DOOPEN fixture
- menu 'Debugger' invoked (panel + listener)
- mock engine connected to 127.0.0.1:9099
- plugin negotiated features / listed breakpoints / sent run / asked for stack (4)
- break opened the fixture file
- caret on break line 3
- current-line marker drawn on line 3
- menu 'Toggle Breakpoint' invoked
- engine received breakpoint_set (+ addressed fixture line 1)
- breakpoint marker drawn on line 1
- menu 'Step Over' invoked + engine received step_over
- menu 'Stop' invoked + engine received stop + connection closed

## Cleanup

Remove `plugins/DbgProbe/`, `/tmp/claude-502/g09b-probe/dbg-*` and
`probe_fixture.php`, and the seeded `plugins/Config/dbgp.ini` (the plugin
rewrites it at NPPN_SHUTDOWN with the probe port 9099 — remove AFTER quit).

## Manual checks for the visual pass

Panel layout (button bar, session picker, six tabs), Config dialog with the
path-mapping table, Breakpoint editor, Eval prompt + Eval tab, Raw console,
string Inspector (double-click a string variable), hover calltip on a PHP
variable while broken (requires real Xdebug), dark mode.

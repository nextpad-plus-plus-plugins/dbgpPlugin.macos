// dbgpPlugin.macos — DebugPanel.h: the docked debugger panel + controller.
// C entry points used by PluginEntry.mm (all main-thread).

#import <Cocoa/Cocoa.h>
#import "DbgpTypes.h"

/// One-time wiring (setInfo time). cfg stays owned by PluginEntry.
void dbgPanelInit(DbgpConfig *cfg, NSString *configIniPath);

/// The panel's root view (created lazily).
NSView *dbgPanelView(void);
BOOL dbgPanelExists(void);

/// Called right after the panel was registered and shown the first time, and
/// again on later "Debugger" invocations: applies config and, unless
/// start_closed, turns the listener on (Windows FuncDebugger parity).
void dbgPanelOpened(void);

// Menu commands (guarded in code — no menu graying on this host).
void dbgPanelDoResume(DbgpRun run);
void dbgPanelRunToCursor(void);
void dbgPanelToggleBreakpointAtCaret(void);
void dbgPanelDoEval(void);
void dbgPanelShowRaw(void);
/// Select a tab: 0 stack, 1 local, 2 global, 3 watches, 4 eval, 5 breakpoints.
void dbgPanelShowTab(NSInteger tab);

// Notifications from PluginEntry.
void dbgPanelOnBufferActivated(void);
void dbgPanelOnMarginClick(intptr_t position, int margin);
void dbgPanelOnDwellStart(uintptr_t sciHandle, intptr_t position);
void dbgPanelShutdown(void);

/// Re-apply config after the Config dialog (listener port note, mappings).
void dbgPanelConfigChanged(void);

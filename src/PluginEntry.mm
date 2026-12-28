// dbgpPlugin.macos — macOS port of the DBGp plugin for Notepad++
// (original Windows plugin by Damjan Zobo Cvetko, maintained by Robert
// Di Pardo, https://github.com/rdipardo/dbgpPlugin — Delphi/VCL; this port
// is a native rewrite against the Nextpad++ macOS plugin API). GPL.
//
// PluginEntry.mm — plugin contract: the menu (1:1 with the Windows plugin),
// marker allocation, docked-panel registration, notification routing.
//
// Deliberate differences from Windows, all plugin-side:
//  • No menu graying (no HMENU here) — commands are guarded in code instead.
//  • Breakpoints toggle on the plugin's OWN margin (the host's margin 1
//    toggles bookmarks on any click), via plain click, no Ctrl needed.
//  • All protocol calls are asynchronous — no message-loop pumping.
//  • The version gate ("requires Notepad++ 8.3") is dropped; the host is
//    always modern enough and reports a fixed version anyway.

#import <Cocoa/Cocoa.h>

#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"

#import "DbgDialogs.h"
#import "DbgNpp.h"
#import "DebugPanel.h"
#import "DbgpTypes.h"

#include <cstring>

#define PLUGIN_NAME "DBGp"
static const int NB_FUNC = 21;

NppData g_nppData;
int g_markerArrow = 0;
int g_markerBreak = 0;

static FuncItem funcItem[NB_FUNC];
static uint64_t gPanelHandle = 0;
static DbgpConfig *gConfig = nil;
static NSString *gIniPath = nil;

static ShortcutKey kStepInto = {false, false, false, true, 0x76};   // ⌘F7
static ShortcutKey kStepOver = {false, false, false, true, 0x77};   // ⌘F8
static ShortcutKey kStepOut  = {false, false, true,  true, 0x77};   // ⇧⌘F8
static ShortcutKey kRun      = {false, false, false, true, 0x78};   // ⌘F9
static ShortcutKey kEval     = {true,  false, false, false, 0x76};  // ⌃F7 (Windows parity)
static ShortcutKey kToggleBp = {true,  false, false, false, 0x78};  // ⌃F9 (Windows parity)

static NSString *iniPath(void) {
    char dir[4096] = {0};
    dbgNpp(NPPM_GETPLUGINSCONFIGDIR, sizeof(dir), (intptr_t)dir);
    return [[NSString stringWithUTF8String:dir]
        stringByAppendingPathComponent:@"dbgp.ini"];
}

// ── docked panel ────────────────────────────────────────────────────────────

static void showDebuggerPanel(void) {
    if (gPanelHandle == 0) {
        NSView *view = dbgPanelView();
        if (!view) return;
        intptr_t h = dbgNpp(NPPM_DMM_REGISTERPANEL,
                            (uintptr_t)(__bridge void *)view,
                            (intptr_t)"DBGp Debugger");
        if (h > 0) {
            gPanelHandle = (uint64_t)h;
            NppPanelInfo info = {PLUGIN_NAME, 0};
            dbgNpp(NPPM_DMM_SETPANELINFO, (uintptr_t)gPanelHandle, (intptr_t)&info);
        }
        if (gPanelHandle == 0) return;
    }
    dbgNpp(NPPM_DMM_SHOWPANEL, (uintptr_t)gPanelHandle, 0);
    dbgNpp(NPPM_SETMENUITEMCHECK, (uintptr_t)funcItem[0]._cmdID, 1);
    dbgPanelOpened();
}

// ── menu commands (FuncArray order mirrors the Windows plugin) ─────────────

static void cmdDebugger(void) { showDebuggerPanel(); }
static void cmdStepInto(void) { dbgPanelDoResume(DbgpRunStepInto); }
static void cmdStepOver(void) { dbgPanelDoResume(DbgpRunStepOver); }
static void cmdStepOut(void) { dbgPanelDoResume(DbgpRunStepOut); }
static void cmdRunTo(void) { dbgPanelRunToCursor(); }
static void cmdRun(void) { dbgPanelDoResume(DbgpRunRun); }
static void cmdStop(void) { dbgPanelDoResume(DbgpRunStop); }
static void cmdEval(void) { dbgPanelDoEval(); }
static void cmdToggleBreakpoint(void) {
    // Windows parity: only active once the Debugger has been opened (keeps a
    // bare breakpoint toggle from silently starting the network listener).
    dbgPanelToggleBreakpointAtCaret();
}
static void cmdLocalContext(void) { showDebuggerPanel(); dbgPanelShowTab(1); }
static void cmdGlobalContext(void) { showDebuggerPanel(); dbgPanelShowTab(2); }
static void cmdStack(void) { showDebuggerPanel(); dbgPanelShowTab(0); }
static void cmdBreakpoints(void) { showDebuggerPanel(); dbgPanelShowTab(5); }
static void cmdWatches(void) { showDebuggerPanel(); dbgPanelShowTab(3); }
static void cmdConfig(void) {
    if (dbgRunConfigDialog(gConfig)) {
        [gConfig writeToIniFile:gIniPath];
        dbgPanelConfigChanged();
    }
}
static void cmdAbout(void) { dbgShowAbout(); }

// ── plugin contract ─────────────────────────────────────────────────────────

extern "C" NPP_EXPORT void setInfo(NppData data) {
    g_nppData = data;

    gIniPath = iniPath();
    gConfig = [DbgpConfig configFromIniFile:gIniPath];
    dbgPanelInit(gConfig, gIniPath);

    // Two markers: current-line arrow + breakpoint dot. Never hardcode
    // numbers — the plugin range is shared (NPPM_ALLOCATEMARKER).
    int start = 0;
    if (dbgNpp(NPPM_ALLOCATEMARKER, 2, (intptr_t)&start) && start > 0) {
        g_markerArrow = start;
        g_markerBreak = start + 1;
    }

    int idx = 0;
    auto addItem = [&](const char *name, PFUNCPLUGINCMD func,
                       ShortcutKey *shortcut = nullptr) {
        strlcpy(funcItem[idx]._itemName, name, NPP_MENU_ITEM_SIZE);
        funcItem[idx]._pFunc = func;
        funcItem[idx]._init2Check = false;
        funcItem[idx]._pShKey = shortcut;
        idx++;
    };

    addItem("Debugger", cmdDebugger);                  // 0
    addItem("", nullptr);                              // 1 ─
    addItem("Step Into", cmdStepInto, &kStepInto);     // 2
    addItem("Step Over", cmdStepOver, &kStepOver);     // 3
    addItem("Step Out", cmdStepOut, &kStepOut);        // 4
    addItem("Run to", cmdRunTo);                       // 5
    addItem("Run", cmdRun, &kRun);                     // 6
    addItem("Stop", cmdStop);                          // 7
    addItem("", nullptr);                              // 8 ─
    addItem("Eval", cmdEval, &kEval);                  // 9
    addItem("Toggle Breakpoint", cmdToggleBreakpoint, &kToggleBp); // 10
    addItem("", nullptr);                              // 11 ─
    addItem("Local Context", cmdLocalContext);         // 12
    addItem("Global Context", cmdGlobalContext);       // 13
    addItem("Stack", cmdStack);                        // 14
    addItem("Breakpoints", cmdBreakpoints);            // 15
    addItem("Watches", cmdWatches);                    // 16
    addItem("", nullptr);                              // 17 ─
    addItem("Config", cmdConfig);                      // 18
    addItem("", nullptr);                              // 19 ─
    addItem("About...", cmdAbout);                     // 20
}

extern "C" NPP_EXPORT const char *getName() {
    return PLUGIN_NAME;
}

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) {
    *nbF = NB_FUNC;
    return funcItem;
}

extern "C" NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n) return;
    switch (n->nmhdr.code) {
        case NPPN_TBMODIFICATION:
            dbgNpp(NPPM_ADDTOOLBARICON_FORDARKMODE, (uintptr_t)funcItem[0]._cmdID,
                   (intptr_t)"toolbar.png");
            break;

        case NPPN_BUFFERACTIVATED:
            dbgPanelOnBufferActivated();
            break;

        case NPPN_SHUTDOWN:
            dbgPanelShutdown();
            if (gPanelHandle > 0) {
                dbgNpp(NPPM_DMM_UNREGISTERPANEL, (uintptr_t)gPanelHandle, 0);
                gPanelHandle = 0;
            }
            break;

        case SCN_MARGINCLICK:
            dbgPanelOnMarginClick((intptr_t)n->position, (int)n->margin);
            break;

        case SCN_DWELLSTART:
            dbgPanelOnDwellStart((uintptr_t)n->nmhdr.hwndFrom, (intptr_t)n->position);
            break;

        default:
            break;
    }
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) {
    return 1;
}

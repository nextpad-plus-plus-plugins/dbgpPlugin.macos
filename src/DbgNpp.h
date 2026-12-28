// dbgpPlugin.macos — DbgNpp.h: host access shared by PluginEntry and the
// panel. Scintilla.h must be included before the plugin interface header
// (SCNotification is otherwise incomplete).

#pragma once

#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"

extern NppData g_nppData;

static inline intptr_t dbgNpp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return g_nppData._sendMessage(g_nppData._nppHandle, msg, w, l);
}

/// Current-view Scintilla handle (NPPM_GETCURRENTSCINTILLA each call — the
/// handles route to the CURRENT editor of each pane on this host).
static inline uintptr_t dbgCurrentSci(void) {
    int view = 0;
    dbgNpp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&view);
    return view == 1 ? g_nppData._scintillaSecondHandle : g_nppData._scintillaMainHandle;
}

static inline intptr_t dbgSci(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return g_nppData._sendMessage(dbgCurrentSci(), msg, w, l);
}

/// Allocated marker numbers (0 = allocation refused; markers disabled).
extern int g_markerArrow;   // current debug line (green short arrow)
extern int g_markerBreak;   // breakpoint (red circle)

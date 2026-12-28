// DbgProbe — in-app probe for dbgpPlugin.macos. NOT part of the plugin.
// Embeds the test suite's MockEngine as a fake Xdebug: connects to the
// plugin's listener (port 9099, seeded via dbgp.ini BEFORE launch — see
// PROBE.md), drives a scripted session and verifies the visible results.
// Writes /tmp/claude-502/g09b-probe/dbg-probe.log + dbg-probe-done.
//
// Compile (from the repo root; MockEngine.mm is compiled in):
//   clang++ -std=c++17 -fobjc-arc -ObjC++ -dynamiclib -O2 \
//     -arch arm64 -arch x86_64 \
//     -I ../../notepad-plus-plus-macos/src \
//     -I ../../notepad-plus-plus-macos/scintilla/include -I test \
//     -framework Cocoa probe/DbgProbe.mm test/MockEngine.mm \
//     -o probe/DbgProbe.dylib

#import <Cocoa/Cocoa.h>
#include <sys/stat.h>
#include <cstdio>
#include <cstring>
#include <string>
#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"
#import "MockEngine.h"

#define IDM_FILE_CLOSE 41003
static const char *kDir = "/tmp/claude-502/g09b-probe";
static const char *kFixture = "/tmp/claude-502/g09b-probe/probe_fixture.php";
static const uint16_t kPort = 9099;

static NppData g_npp;
static FuncItem g_item[1];
static FILE *g_log = nullptr;
static int g_pass = 0, g_fail = 0;
static NSTimer *g_pump = nil;
static int g_pending = -1;
static CFAbsoluteTime g_due = 0;
static bool g_inPump = false;
static MockEngine *g_engine = nil;
static bool g_engineClosed = false;

static intptr_t npp(uint32_t m, uintptr_t w = 0, intptr_t l = 0) {
    return g_npp._sendMessage(g_npp._nppHandle, m, w, l);
}
static uintptr_t curSci(void) {
    int view = 0;
    npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&view);
    return view == 1 ? g_npp._scintillaSecondHandle : g_npp._scintillaMainHandle;
}
static intptr_t sci(uint32_t m, uintptr_t w = 0, intptr_t l = 0) {
    return g_npp._sendMessage(curSci(), m, w, l);
}
static void logf(const char *fmt, ...) {
    if (!g_log) return;
    va_list a; va_start(a, fmt); vfprintf(g_log, fmt, a); va_end(a);
    fputc('\n', g_log); fflush(g_log);
}
static void check(bool ok, const char *what) {
    (ok ? g_pass : g_fail)++;
    logf("[%s] %s", ok ? "PASS" : "FAIL", what);
}
static void next(int s, double d) { g_pending = s; g_due = CFAbsoluteTimeGetCurrent() + d; }
static void finish() {
    logf("RESULT: %s (%d pass, %d fail)", g_fail ? "FAILURES" : "ALL PASS", g_pass, g_fail);
    if (g_log) fclose(g_log); g_log = nullptr;
    char p[256]; snprintf(p, sizeof(p), "%s/dbg-probe-done", kDir);
    FILE *f = fopen(p, "w"); if (f) fclose(f);
    [g_pump invalidate]; g_pump = nil;
}

static bool invokeMenu(const char *plugin, const char *item) {
    for (NSMenuItem *top in NSApp.mainMenu.itemArray) {
        if (![top.submenu.title isEqualToString:@"Plugins"]) continue;
        for (NSMenuItem *p in top.submenu.itemArray) {
            if (![p.title isEqualToString:@(plugin)]) continue;
            NSMenu *sub = p.submenu;
            for (NSInteger i = 0; i < (NSInteger)sub.itemArray.count; ++i)
                if ([sub.itemArray[(NSUInteger)i].title isEqualToString:@(item)]) {
                    [sub performActionForItemAtIndex:i];
                    return true;
                }
        }
    }
    return false;
}
static bool menuItemExists(const char *plugin, const char *item) {
    for (NSMenuItem *top in NSApp.mainMenu.itemArray) {
        if (![top.submenu.title isEqualToString:@"Plugins"]) continue;
        for (NSMenuItem *p in top.submenu.itemArray) {
            if (![p.title isEqualToString:@(plugin)]) continue;
            for (NSMenuItem *c in p.submenu.itemArray)
                if ([c.title isEqualToString:@(item)]) return true;
        }
    }
    return false;
}
static bool engineSaw(const char *cmd) {
    return [g_engine.receivedCommands containsObject:@(cmd)];
}
static std::string currentPath() {
    char buf[4096] = {0};
    npp(NPPM_GETFULLCURRENTPATH, sizeof(buf), (intptr_t)buf);
    return buf;
}
/// Any plugin-range marker (1-14) on a 0-based line?
static bool pluginMarkerOnLine(intptr_t line) {
    intptr_t mask = sci(SCI_MARKERGET, (uintptr_t)line, 0);
    return (mask & 0x7FFE) != 0;
}

static void step(int s) {
    switch (s) {
    case 0: {
        check(menuItemExists("DBGp", "Debugger"), "menu 'Debugger' present");
        check(menuItemExists("DBGp", "Toggle Breakpoint"), "menu 'Toggle Breakpoint' present");
        check(menuItemExists("DBGp", "Config"), "menu 'Config' present");
        // fixture
        FILE *f = fopen(kFixture, "w");
        if (f) {
            fputs("<?php\n$greeting = 'hello';\necho $greeting;\n$x = 1;\n", f);
            fclose(f);
        }
        check(npp(NPPM_DOOPEN, 0, (intptr_t)kFixture) != 0, "DOOPEN fixture");
        check(invokeMenu("DBGp", "Debugger"), "menu 'Debugger' invoked (panel + listener)");
        next(1, 1.5);
        break;
    }
    case 1: {
        // Connect the fake engine; it sends <init> and the plugin should
        // negotiate features, list breakpoints and run.
        g_engine = [[MockEngine alloc] init];
        g_engine.fileURI = [NSString stringWithFormat:@"file://%@", @(kFixture)];
        g_engine.breakLine = 3;
        g_engine.onClosed = ^{ g_engineClosed = true; };
        check([g_engine connectToPort:kPort], "mock engine connected to 127.0.0.1:9099");
        next(2, 2.5);
        break;
    }
    case 2: {
        check(engineSaw("feature_set"), "plugin negotiated features");
        check(engineSaw("breakpoint_list"), "plugin listed breakpoints");
        check(engineSaw("run"), "plugin sent run");
        check(engineSaw("stack_get"), "plugin asked for the stack on break");
        check(currentPath() == kFixture, "break opened the fixture file");
        intptr_t line = sci(SCI_LINEFROMPOSITION,
                            (uintptr_t)sci(SCI_GETCURRENTPOS), 0);
        char buf[128];
        snprintf(buf, sizeof(buf), "caret on break line 3 (got %ld)", (long)line + 1);
        check(line == 2, buf);
        check(pluginMarkerOnLine(2), "current-line marker drawn on line 3");
        // Toggle a breakpoint on line 1 via the menu.
        sci(SCI_GOTOLINE, 0, 0);
        check(invokeMenu("DBGp", "Toggle Breakpoint"), "menu 'Toggle Breakpoint' invoked");
        next(3, 1.5);
        break;
    }
    case 3: {
        check(engineSaw("breakpoint_set"), "engine received breakpoint_set");
        NSString *args = [g_engine lastArgsForCommand:@"breakpoint_set"];
        check([args containsString:@"-n 1"] &&
                  [args containsString:@"probe_fixture.php"],
              "breakpoint_set addressed fixture line 1");
        check(pluginMarkerOnLine(0), "breakpoint marker drawn on line 1");
        check(invokeMenu("DBGp", "Step Over"), "menu 'Step Over' invoked");
        next(4, 1.5);
        break;
    }
    case 4: {
        check(engineSaw("step_over"), "engine received step_over");
        check(invokeMenu("DBGp", "Stop"), "menu 'Stop' invoked");
        next(5, 2.0);
        break;
    }
    case 5: {
        check(engineSaw("stop"), "engine received stop");
        check(g_engineClosed, "engine connection closed after stop");
        // cleanup: close the fixture tab
        npp(NPPM_DOOPEN, 0, (intptr_t)kFixture);
        sci(SCI_SETSAVEPOINT);
        npp(NPPM_MENUCOMMAND, 0, IDM_FILE_CLOSE);
        next(6, 1.0);
        break;
    }
    case 6:
        finish();
        break;
    }
}

static void pump() {
    if (g_inPump) return;
    g_inPump = true;
    if (g_pending >= 0 && CFAbsoluteTimeGetCurrent() >= g_due) {
        int s = g_pending; g_pending = -1; step(s);
    }
    g_inPump = false;
}

extern "C" {
NPP_EXPORT void setInfo(struct NppData d) { g_npp = d; }
NPP_EXPORT const char *getName() { return "DbgProbe"; }
static void noop() {}
NPP_EXPORT FuncItem *getFuncsArray(int *n) {
    strncpy(g_item[0]._itemName, "DbgProbe (no-op)", sizeof(g_item[0]._itemName) - 1);
    g_item[0]._pFunc = &noop;
    *n = 1;
    return g_item;
}
NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n || n->nmhdr.code != NPPN_READY) return;
    mkdir("/tmp/claude-502", 0755); mkdir(kDir, 0755);
    char p[256]; snprintf(p, sizeof(p), "%s/dbg-probe.log", kDir);
    g_log = fopen(p, "w");
    logf("DbgProbe start");
    g_pump = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *) { pump(); }];
    [NSRunLoop.mainRunLoop addTimer:g_pump forMode:NSRunLoopCommonModes];
    next(0, 3.0);   // menu built after READY
}
NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) { return 1; }
NPP_EXPORT int isUnicode() { return 1; }
}

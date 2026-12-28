// dbgpPlugin.macos — DebugPanel.mm: the docked debugger panel.
// Native rewrite of MainForm.pas + the Debug*Form family. One panel holds the
// button bar, the session picker and six tabs (Stack, Local, Global, Watches,
// Eval, Breakpoints). Everything runs on the main thread; session callbacks
// already arrive there.

#import "DebugPanel.h"
#import "DbgDialogs.h"
#import "DbgNpp.h"
#import "DbgpListener.h"
#import "DbgpSession.h"

// Tab indices (dbgPanelShowTab contract).
enum { kTabStack = 0, kTabLocal, kTabGlobal, kTabWatches, kTabEval, kTabBreakpoints };

static NSString *currentFilePath(void) {
    char buf[4096] = {0};
    dbgNpp(NPPM_GETFULLCURRENTPATH, sizeof(buf), (intptr_t)buf);
    return [NSString stringWithUTF8String:buf] ?: @"";
}

@interface DbgController : NSObject <DbgpListenerDelegate, DbgpSessionDelegate,
                                     NSTableViewDataSource, NSTableViewDelegate,
                                     NSOutlineViewDataSource, NSOutlineViewDelegate>
@property(nonatomic, strong) DbgpConfig *config;
@property(nonatomic, copy) NSString *iniPath;
@property(nonatomic, strong) NSView *rootView;
@end

static DbgController *g_ctl;

@implementation DbgController {
    DbgpListener *_listener;
    NSMutableArray<DbgpSession *> *_sessions;   // accepted, pre-init included
    DbgpSession *_current;
    NSMapTable<DbgpSession *, NSNumber *> *_finalRunSent;

    NSMutableArray<DbgpBreakpoint *> *_breakpoints;
    NSMutableArray<NSString *> *_watches;       // fullnames
    NSMutableArray<NSString *> *_evalHistory;

    NSArray<DbgpStackFrame *> *_stackRows;
    NSArray<DbgpProperty *> *_localProps, *_globalProps, *_watchProps, *_evalProps;
    NSMutableDictionary<NSString *, NSString *> *_localSnap, *_globalSnap, *_watchSnap;

    // UI
    NSButton *_listenBtn, *_runBtn, *_stepInBtn, *_stepOverBtn, *_stepOutBtn,
        *_runToBtn, *_stopBtn, *_evalBtn, *_rawBtn;
    NSPopUpButton *_sessionPopup;
    NSTabView *_tabView;
    NSTableView *_stackTable, *_bpTable;
    NSOutlineView *_localOutline, *_globalOutline, *_watchOutline, *_evalOutline;
    DbgRawConsole *_rawConsole;
    BOOL _dwellArmed;
}

- (instancetype)initWithConfig:(DbgpConfig *)cfg iniPath:(NSString *)iniPath {
    if ((self = [super init])) {
        _config = cfg;
        _iniPath = [iniPath copy];
        _sessions = [NSMutableArray array];
        _finalRunSent = [NSMapTable weakToStrongObjectsMapTable];
        _breakpoints = [NSMutableArray array];
        _watches = [NSMutableArray array];
        _evalHistory = [NSMutableArray array];
        _localSnap = [NSMutableDictionary dictionary];
        _globalSnap = [NSMutableDictionary dictionary];
        _watchSnap = [NSMutableDictionary dictionary];
        _listener = [[DbgpListener alloc] initWithDelegateQueue:dispatch_get_main_queue()];
        _listener.delegate = self;
        _rawConsole = [[DbgRawConsole alloc] init];
        __weak DbgController *weakSelf = self;
        _rawConsole.onSendRaw = ^(NSString *line) {
            [weakSelf sendRaw:line];
        };
    }
    return self;
}

- (void)sendRaw:(NSString *)line {
    if (_current) [_current sendRawUserCommand:line];
    else [_rawConsole appendLine:@"(no session)"];
}

// ── markers & margin ────────────────────────────────────────────────────────

/// Define our two markers and make sure the current editor has the plugin's
/// own sensitive breakpoint margin (per-tab editors: re-applied at every
/// buffer activation). The host's margin 1 is NOT used — it bookmark-toggles
/// on any click. Returns the margin index, or -1 when markers are unavailable.
- (int)ensureMarginOnCurrentEditor {
    if (!g_markerArrow || !g_markerBreak) return -1;
    uintptr_t sci = dbgCurrentSci();
    intptr_t mask = (1 << g_markerArrow) | (1 << g_markerBreak);

    #define SCI(m, w, l) g_nppData._sendMessage(sci, (m), (uintptr_t)(w), (intptr_t)(l))
    // Marker appearance (cheap to re-apply; per-editor state).
    SCI(SCI_MARKERDEFINE, g_markerArrow, SC_MARK_SHORTARROW);
    SCI(SCI_MARKERSETFORE, g_markerArrow, 0x000000);
    SCI(SCI_MARKERSETBACK, g_markerArrow, 0x00ff00);   // BGR green
    SCI(SCI_MARKERSETALPHA, g_markerArrow, 90);
    SCI(SCI_MARKERDEFINE, g_markerBreak, SC_MARK_CIRCLE);
    SCI(SCI_MARKERSETFORE, g_markerBreak, 0x000000);
    SCI(SCI_MARKERSETBACK, g_markerBreak, 0x0000ff);   // BGR red
    int n = (int)SCI(SCI_GETMARGINS, 0, 0);
    for (int i = 0; i < n; i++) {
        if ((intptr_t)SCI(SCI_GETMARGINMASKN, i, 0) == mask) {
            SCI(SCI_SETMARGINWIDTHN, i, 16);
            SCI(SCI_SETMARGINSENSITIVEN, i, 1);
            #undef SCI
            return i;
        }
    }
    g_nppData._sendMessage(sci, SCI_SETMARGINS, (uintptr_t)(n + 1), 0);
    #define SCI(m, w, l) g_nppData._sendMessage(sci, (m), (uintptr_t)(w), (intptr_t)(l))
    SCI(SCI_SETMARGINTYPEN, n, SC_MARGIN_SYMBOL);
    SCI(SCI_SETMARGINMASKN, n, mask);
    SCI(SCI_SETMARGINWIDTHN, n, 16);
    SCI(SCI_SETMARGINSENSITIVEN, n, 1);
    #undef SCI
    return n;
}

- (void)resyncHandlesForCurrentFile {
    NSString *file = currentFilePath();
    if (file.length == 0) return;
    for (DbgpBreakpoint *bp in _breakpoints) {
        if (bp.type != DbgpBreakpointLine || bp.markerHandle == 0) continue;
        if (![bp.filename isEqualToString:file]) continue;
        intptr_t line = dbgSci(SCI_MARKERLINEFROMHANDLE, (uintptr_t)bp.markerHandle, 0);
        if (line >= 0) bp.lineno = line + 1;
    }
}

- (void)redrawBreakMarkersForCurrentFile {
    if (!g_markerBreak) return;
    NSString *file = currentFilePath();
    dbgSci(SCI_MARKERDELETEALL, (uintptr_t)g_markerBreak, 0);
    for (DbgpBreakpoint *bp in _breakpoints) {
        if (bp.type != DbgpBreakpointLine) continue;
        if (![bp.filename isEqualToString:file]) continue;
        bp.markerHandle =
            dbgSci(SCI_MARKERADD, (uintptr_t)(bp.lineno - 1), g_markerBreak);
    }
}

- (void)gotoFile:(NSString *)file line:(NSInteger)line {
    if (!file.length) return;
    [self ensureMarginOnCurrentEditor];
    if (g_markerArrow) dbgSci(SCI_MARKERDELETEALL, (uintptr_t)g_markerArrow, 0);
    if (!dbgNpp(NPPM_DOOPEN, 0, (intptr_t)file.UTF8String)) return;
    [self ensureMarginOnCurrentEditor];
    if (g_markerArrow) {
        dbgSci(SCI_MARKERDELETEALL, (uintptr_t)g_markerArrow, 0);
        dbgSci(SCI_MARKERADD, (uintptr_t)(line - 1), g_markerArrow);
    }
    dbgSci(SCI_GOTOLINE, (uintptr_t)(line - 1), 0);
    [self redrawBreakMarkersForCurrentFile];
}

// ── listener ────────────────────────────────────────────────────────────────

- (void)toggleListener {
    if (_listener.active) {
        [_listener stop];
        _listenBtn.title = @"Turn ON";
        _listenBtn.toolTip = @"Start listening for debugger connections";
        if (_current) [_current close];
    } else {
        NSString *err = nil;
        if (![_listener startOnPort:(uint16_t)self.config.listenPort error:&err]) {
            [self warnModal:err ?: @"Cannot start the DBGp listener"];
            return;
        }
        _listenBtn.title = @"Turn OFF";
        _listenBtn.toolTip = [NSString
            stringWithFormat:@"Listening on 127.0.0.1:%u", _listener.port];
    }
    [self updateButtons];
}

- (void)listener:(DbgpListener *)listener didAcceptSocket:(int)fd peer:(NSString *)peer {
    DbgpSession *s = [[DbgpSession alloc] initWithSocket:fd
                                                    peer:peer
                                           delegateQueue:dispatch_get_main_queue()];
    s.delegate = self;
    s.mapper.maps = self.config.maps;
    s.mapper.useSource = self.config.useSource;
    s.mapper.localSetup = self.config.localSetup;
    [_sessions addObject:s];
    [s start];
    [_rawConsole appendLine:[@"Accept: " stringByAppendingString:peer]];
    [NSApp requestUserAttention:NSInformationalRequest];   // FlashWindow parity
}

// ── session delegate ────────────────────────────────────────────────────────

- (void)sessionDidInit:(DbgpSession *)session {
    // feature limits (UpdateConfig parity)
    [session setFeature:@"max_depth" value:[@(self.config.maxDepth) stringValue]];
    [session setFeature:@"max_children" value:[@(self.config.maxChildren) stringValue]];
    [session setFeature:@"max_data" value:[@(self.config.maxData) stringValue]];

    // session picker entry: "filename (server idekey)"
    NSString *title = [NSString stringWithFormat:@"%@ (%@ %@)",
        session.engineInit.filename.lastPathComponent.length
            ? session.engineInit.filename.lastPathComponent
            : session.engineInit.filename,
        session.engineInit.server, session.engineInit.idekey];
    [_sessionPopup addItemWithTitle:title.length ? title : @"session"];
    _sessionPopup.lastItem.representedObject = session;
    [_sessionPopup selectItem:_sessionPopup.lastItem];
    [self setupSession:session];

    // Push stored breakpoints to the engine (markers in the current file get
    // their line numbers refreshed from marker handles first — markers track
    // edits inside a document).
    [self resyncHandlesForCurrentFile];
    for (DbgpBreakpoint *bp in _breakpoints)
        [session setBreakpoint:bp];
    [session getBreakpoints];
    [session resume:self.config.breakFirstLine ? DbgpRunStepInto : DbgpRunRun];
}

- (void)session:(DbgpSession *)session didChangeState:(DbgpState)state stopped:(BOOL)stopped {
    if (!stopped) {   // break
        [session getStack];
        [session getBreakpoints];
        if (self.config.refreshLocal) [session getContext:0];
        if (self.config.refreshGlobal) [session getContext:1];
        [self refreshWatches:session];
    } else {
        if (g_markerArrow && session == _current)
            dbgSci(SCI_MARKERDELETEALL, (uintptr_t)g_markerArrow, 0);
        // "send one last run so we can die" (Windows parity) — once per session.
        if (![_finalRunSent objectForKey:session]) {
            [_finalRunSent setObject:@YES forKey:session];
            [session resume:DbgpRunRun];
        }
    }
    if (session == _current) [self updateButtons];
}

- (void)session:(DbgpSession *)session didReceiveStack:(NSArray<DbgpStackFrame *> *)stack {
    if (session != _current) return;
    _stackRows = stack;
    [_stackTable reloadData];
    if (stack.count) {
        DbgpStackFrame *top = stack.firstObject;
        if ([[NSFileManager defaultManager] fileExistsAtPath:top.filename]) {
            session.stackReentrant = NO;
            [self gotoFile:top.filename line:top.lineno];
        } else if (!session.stackReentrant) {
            // The file is being fetched with `source`; ask for the stack again
            // shortly (Windows re-asked immediately; the fetch is async here).
            session.stackReentrant = YES;
            __weak DbgpSession *weakSession = session;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSession getStack];
            });
        }
    }
    // Arm hover evaluation while broken (host leaves dwell unset by default).
    dbgSci(SCI_SETMOUSEDWELLTIME, 1000, 0);
    _dwellArmed = YES;
}

- (void)session:(DbgpSession *)session didReceiveContext:(NSInteger)context
     properties:(NSArray<DbgpProperty *> *)props {
    if (session != _current) return;
    if (context == 0) {
        _localSnap = [self snapshotOf:_localProps];
        _localProps = props;
        [_localOutline reloadData];
    } else {
        _globalSnap = [self snapshotOf:_globalProps];
        _globalProps = props;
        [_globalOutline reloadData];
    }
}

- (void)session:(DbgpSession *)session didReceiveEval:(NSArray<DbgpProperty *> *)props {
    if (session != _current) return;
    _evalProps = props;
    [_evalOutline reloadData];
    [_tabView selectTabViewItemAtIndex:kTabEval];
}

- (void)session:(DbgpSession *)session didReceiveBreakpoints:(NSArray<DbgpBreakpoint *> *)bps {
    if (session != _current) return;
    // Preserve marker handles across the engine refresh (by id, then by
    // file+line — the engine assigns fresh ids to breakpoints we pushed).
    for (DbgpBreakpoint *incoming in bps) {
        for (DbgpBreakpoint *old in _breakpoints) {
            BOOL sameId = old.bpId.length && [old.bpId isEqualToString:incoming.bpId];
            BOOL samePlace = old.type == DbgpBreakpointLine &&
                             incoming.type == DbgpBreakpointLine &&
                             old.lineno == incoming.lineno &&
                             [old.filename isEqualToString:incoming.filename];
            if (sameId || samePlace) {
                incoming.markerHandle = old.markerHandle;
                break;
            }
        }
    }
    [_breakpoints setArray:bps];
    [_bpTable reloadData];
    [self redrawBreakMarkersForCurrentFile];
}

- (void)session:(DbgpSession *)session didReceiveStream:(NSString *)type data:(NSString *)data {
    [_rawConsole appendLine:[NSString stringWithFormat:@"%@: %@", type, data]];
}

- (void)session:(DbgpSession *)session didLogRaw:(NSString *)line {
    [_rawConsole appendLine:line];
    [_rawConsole appendLine:@"----"];
}

- (void)session:(DbgpSession *)session didWarn:(NSString *)message {
    [self warnModal:message];
}

- (void)warnModal:(NSString *)message {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"DBGp";
    alert.informativeText = message ?: @"";
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}

- (void)sessionDidDisconnect:(DbgpSession *)session {
    [_rawConsole appendLine:[@"Disconnect: " stringByAppendingString:
                                session.engineInit.server ?: @""]];
    [_sessions removeObject:session];
    for (NSMenuItem *item in _sessionPopup.itemArray.copy)
        if (item.representedObject == session) [_sessionPopup.menu removeItem:item];
    if (session == _current) {
        DbgpSession *next = nil;
        if (_sessionPopup.numberOfItems > 0) {
            [_sessionPopup selectItemAtIndex:_sessionPopup.numberOfItems - 1];
            next = _sessionPopup.selectedItem.representedObject;
        }
        [self setupSession:next];
    }
}

/// Switch the "current" session (nil = none). Mirrors SetupSession.
- (void)setupSession:(DbgpSession *)session {
    _current = session;
    if (!session) {
        _stackRows = @[];
        _localProps = @[];
        _globalProps = @[];
        _evalProps = @[];
        [_stackTable reloadData];
        [_localOutline reloadData];
        [_globalOutline reloadData];
        [_evalOutline reloadData];
        if (g_markerArrow) dbgSci(SCI_MARKERDELETEALL, (uintptr_t)g_markerArrow, 0);
        if (_dwellArmed) {
            dbgSci(SCI_SETMOUSEDWELLTIME, SC_TIME_FOREVER, 0);
            dbgSci(SCI_CALLTIPCANCEL, 0, 0);
            _dwellArmed = NO;
        }
    } else {
        session.mapper.maps = self.config.maps;
        session.mapper.useSource = self.config.useSource;
        session.mapper.localSetup = self.config.localSetup;
        _stackRows = session.stack;
        [_stackTable reloadData];
    }
    [self updateButtons];
}

- (void)refreshWatches:(DbgpSession *)session {
    if (_watches.count == 0) {
        _watchProps = @[];
        [_watchOutline reloadData];
        return;
    }
    if (!session || session.state != DbgpStateBreak) {
        // Show bare names (Windows parity: SetVars(watches) with no data).
        NSMutableArray<DbgpProperty *> *bare = [NSMutableArray array];
        for (NSString *w in _watches) {
            DbgpProperty *p = [[DbgpProperty alloc] init];
            p.name = w;
            p.fullname = w;
            [bare addObject:p];
        }
        _watchSnap = [self snapshotOf:_watchProps];
        _watchProps = bare;
        [_watchOutline reloadData];
        return;
    }
    NSMutableArray<DbgpProperty *> *results = [NSMutableArray array];
    for (NSUInteger i = 0; i < _watches.count; i++) [results addObject:[DbgpProperty new]];
    __block NSUInteger pending = _watches.count;
    __weak DbgController *weakSelf = self;
    for (NSUInteger i = 0; i < _watches.count; i++) {
        NSString *expr = _watches[i];
        [session getProperty:expr
                  completion:^(NSString *error, NSArray<DbgpProperty *> *props) {
            DbgController *self2 = weakSelf;
            if (!self2) return;
            DbgpProperty *p;
            if (!error && props.count) {
                p = props.firstObject;
            } else {
                p = [[DbgpProperty alloc] init];
                p.dataType = @"Error";
                p.data = error ?: @"Error in request.";
            }
            p.fullname = expr;
            if (p.name.length == 0) p.name = expr;
            results[i] = p;
            if (--pending == 0) {
                self2->_watchSnap = [self2 snapshotOf:self2->_watchProps];
                self2->_watchProps = results;
                [self2->_watchOutline reloadData];
            }
        }];
    }
}

// Flatten a property tree into fullname→data (for changed-value highlighting).
- (NSMutableDictionary<NSString *, NSString *> *)snapshotOf:(NSArray<DbgpProperty *> *)props {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    __block __weak void (^weakWalk)(NSArray<DbgpProperty *> *);
    void (^walk)(NSArray<DbgpProperty *> *);
    weakWalk = walk = ^(NSArray<DbgpProperty *> *list) {
        for (DbgpProperty *p in list) {
            if (p.fullname.length) d[p.fullname] = p.data ?: @"";
            if (p.children) weakWalk(p.children);
        }
    };
    walk(props ?: @[]);
    return d;
}

// ── commands ────────────────────────────────────────────────────────────────

- (void)doResume:(DbgpRun)run {
    if (!_current) return;
    if (run != DbgpRunStop &&
        !(_current.state == DbgpStateBreak || _current.state == DbgpStateStarting ||
          _current.state == DbgpStateStopping))
        return;
    [_current resume:run];
    [self updateButtons];
}

- (void)runToCursor {
    if (!_current) return;   // upstream dereferenced unchecked; guarded here
    NSString *file = currentFilePath();
    NSInteger line =
        dbgSci(SCI_LINEFROMPOSITION, (uintptr_t)dbgSci(SCI_GETCURRENTPOS, 0, 0), 0) + 1;
    DbgpBreakpoint *bp = [[DbgpBreakpoint alloc] init];
    bp.type = DbgpBreakpointLine;
    bp.filename = file;
    bp.lineno = line;
    bp.temporary = YES;
    [_current setBreakpoint:bp];
    [self doResume:DbgpRunRun];
}

- (void)toggleBreakpointAtFile:(NSString *)file line:(NSInteger)line {
    if (!file.length) return;
    DbgpBreakpoint *existing = nil;
    for (DbgpBreakpoint *bp in _breakpoints) {
        if (bp.type == DbgpBreakpointLine && bp.lineno == line &&
            [bp.filename isEqualToString:file]) {
            existing = bp;
            break;
        }
    }
    BOOL isCurrentFile = [currentFilePath() isEqualToString:file];
    if (existing) {
        if (isCurrentFile && g_markerBreak)
            dbgSci(SCI_MARKERDELETE, (uintptr_t)(line - 1), g_markerBreak);
        [_breakpoints removeObject:existing];
        if (_current && (_current.state == DbgpStateStarting ||
                         _current.state == DbgpStateBreak)) {
            if (existing.bpId.length) [_current removeBreakpoint:existing];
            [_current getBreakpoints];
        }
    } else {
        DbgpBreakpoint *bp = [[DbgpBreakpoint alloc] init];
        bp.type = DbgpBreakpointLine;
        bp.filename = file;
        bp.lineno = line;
        if (isCurrentFile && g_markerBreak) {
            [self ensureMarginOnCurrentEditor];
            bp.markerHandle = dbgSci(SCI_MARKERADD, (uintptr_t)(line - 1), g_markerBreak);
        }
        [_breakpoints addObject:bp];
        if (_current && (_current.state == DbgpStateStarting ||
                         _current.state == DbgpStateBreak)) {
            [_current setLineBreakpointAtFile:file line:line];
            [_current getBreakpoints];
        }
    }
    [_bpTable reloadData];
}

- (void)toggleBreakpointAtCaret {
    NSInteger line =
        dbgSci(SCI_LINEFROMPOSITION, (uintptr_t)dbgSci(SCI_GETCURRENTPOS, 0, 0), 0) + 1;
    [self toggleBreakpointAtFile:currentFilePath() line:line];
}

- (NSString *)wordAtCaret {
    intptr_t pos = dbgSci(SCI_GETCURRENTPOS, 0, 0);
    intptr_t start = dbgSci(SCI_WORDSTARTPOSITION, (uintptr_t)pos, 1);
    intptr_t end = dbgSci(SCI_WORDENDPOSITION, (uintptr_t)pos, 1);
    if (end <= start) return @"";
    return [self textRangeFrom:start to:end sci:dbgCurrentSci()];
}

- (NSString *)textRangeFrom:(intptr_t)start to:(intptr_t)end sci:(uintptr_t)sci {
    if (end <= start || end - start > 4096) return @"";
    NSMutableData *buf = [NSMutableData dataWithLength:(NSUInteger)(end - start) + 1];
    Sci_TextRangeFull tr;
    tr.chrg.cpMin = start;
    tr.chrg.cpMax = end;
    tr.lpstrText = (char *)buf.mutableBytes;
    g_nppData._sendMessage(sci, SCI_GETTEXTRANGEFULL, 0, (intptr_t)&tr);
    return [NSString stringWithUTF8String:(const char *)buf.bytes] ?: @"";
}

- (void)doEval {
    if (!_current || _current.state != DbgpStateBreak) return;
    NSString *expr = dbgRunEvalPrompt(_evalHistory, [self wordAtCaret]);
    if (expr) [_current sendEval:expr];
}

// Hover evaluation (SCN_DWELLSTART → async property_get → calltip).
- (void)dwellStartAtSci:(uintptr_t)sci position:(intptr_t)pos {
    if (!_current || _current.state != DbgpStateBreak || pos < 0) return;
    int lang = 0;
    dbgNpp(NPPM_GETCURRENTLANGTYPE, 0, (intptr_t)&lang);
    if (!(lang == 1 /*PHP*/ || lang == 8 /*HTML*/ || lang == 16 /*ASP*/ ||
          lang == 55 /*JSP*/))
        return;

    #define XSCI(m, w, l) g_nppData._sendMessage(sci, (m), (uintptr_t)(w), (intptr_t)(l))
    // PHP-ish word: include $ and -> for the start, plain word for the end.
    XSCI(SCI_SETWORDCHARS, 0,
         "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_$->");
    intptr_t start = XSCI(SCI_WORDSTARTPOSITION, pos, 0);
    XSCI(SCI_SETCHARSDEFAULT, 0, 0);
    intptr_t end = XSCI(SCI_WORDENDPOSITION, pos, 0);
    #undef XSCI
    if (start < 0 || end - start <= 0) return;
    NSString *word = [self textRangeFrom:start to:end sci:sci];
    if (word.length == 0) return;

    NSString *waiting = [word stringByAppendingString:@" = Getting..."];
    g_nppData._sendMessage(sci, SCI_CALLTIPSHOW, (uintptr_t)pos,
                           (intptr_t)waiting.UTF8String);
    DbgpSession *session = _current;
    __weak DbgController *weakSelf = self;
    [session getProperty:word
              completion:^(NSString *error, NSArray<DbgpProperty *> *props) {
        DbgController *self2 = weakSelf;
        if (!self2 || self2->_current != session ||
            session.state != DbgpStateBreak)
            return;
        NSString *text;
        if (!error && props.count) {
            DbgpProperty *p = props.firstObject;
            text = [NSString stringWithFormat:@"%@ = %@: %@", word, p.dataType,
                                              p.displayValue];
        } else {
            text = [NSString stringWithFormat:@"%@ = %@", word,
                                              error ?: @"Error..."];
        }
        g_nppData._sendMessage(sci, SCI_CALLTIPSHOW, (uintptr_t)pos,
                               (intptr_t)text.UTF8String);
    }];
}

- (void)onBufferActivated {
    [self ensureMarginOnCurrentEditor];
    [self resyncHandlesForCurrentFile];
    [self redrawBreakMarkersForCurrentFile];
    if (_dwellArmed) dbgSci(SCI_SETMOUSEDWELLTIME, 1000, 0);
}

- (void)onMarginClick:(intptr_t)position margin:(int)margin {
    if (!g_markerBreak) return;
    // Only react to clicks on OUR margin (identified by its marker mask).
    intptr_t mask = (1 << g_markerArrow) | (1 << g_markerBreak);
    if (dbgSci(SCI_GETMARGINMASKN, (uintptr_t)margin, 0) != mask) return;
    NSInteger line = dbgSci(SCI_LINEFROMPOSITION, (uintptr_t)position, 0) + 1;
    [self toggleBreakpointAtFile:currentFilePath() line:line];
}

// ── button state (SetState parity) ──────────────────────────────────────────

- (void)updateButtons {
    BOOL stepping = NO, evaling = NO;
    if (_current) {
        switch (_current.state) {
            case DbgpStateStarting: stepping = YES; break;
            case DbgpStateStopping: stepping = YES; break;
            case DbgpStateBreak:    stepping = YES; evaling = YES; break;
            default: break;
        }
    }
    _runBtn.enabled = stepping;
    _stepInBtn.enabled = stepping;
    _stepOverBtn.enabled = stepping;
    _stepOutBtn.enabled = stepping;
    _runToBtn.enabled = stepping;
    _stopBtn.enabled = stepping;
    _evalBtn.enabled = evaling;
}

// ── UI construction ─────────────────────────────────────────────────────────

- (NSButton *)barButton:(NSString *)title tip:(NSString *)tip action:(SEL)sel {
    NSButton *b = [NSButton buttonWithTitle:title target:self action:sel];
    b.bezelStyle = NSBezelStyleTexturedRounded;
    b.controlSize = NSControlSizeSmall;
    b.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    b.toolTip = tip;
    return b;
}

- (NSTableView *)makeTable:(NSArray<NSArray *> *)columns {   // [[id, title, width]]
    NSTableView *t = [[NSTableView alloc] init];
    for (NSArray *c in columns) {
        NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:c[0]];
        col.title = c[1];
        col.width = [c[2] doubleValue];
        [t addTableColumn:col];
    }
    t.dataSource = self;
    t.delegate = self;
    t.usesAlternatingRowBackgroundColors = YES;
    t.allowsColumnReordering = NO;
    return t;
}

- (NSOutlineView *)makeOutline {
    NSOutlineView *o = [[NSOutlineView alloc] init];
    NSArray<NSArray *> *cols = @[
        @[ @"name", @"Name", @160 ], @[ @"value", @"Value", @220 ],
        @[ @"type", @"Type", @70 ]
    ];
    for (NSArray *c in cols) {
        NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:c[0]];
        col.title = c[1];
        col.width = [c[2] doubleValue];
        [o addTableColumn:col];
    }
    o.outlineTableColumn = o.tableColumns.firstObject;
    o.dataSource = self;
    o.delegate = self;
    o.usesAlternatingRowBackgroundColors = YES;
    return o;
}

- (NSScrollView *)wrap:(NSView *)doc {
    NSScrollView *s = [[NSScrollView alloc] init];
    s.documentView = doc;
    s.hasVerticalScroller = YES;
    s.hasHorizontalScroller = YES;
    s.borderType = NSNoBorder;
    return s;
}

- (NSView *)buildView {
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 640, 420)];

    _listenBtn = [self barButton:@"Turn ON"
                             tip:@"Start listening for debugger connections"
                          action:@selector(listenClicked:)];
    _runBtn = [self barButton:@"▶︎" tip:@"Run (continue)" action:@selector(runClicked:)];
    _stepInBtn = [self barButton:@"⤓" tip:@"Step into" action:@selector(stepInClicked:)];
    _stepOverBtn = [self barButton:@"⤼" tip:@"Step over" action:@selector(stepOverClicked:)];
    _stepOutBtn = [self barButton:@"⤒" tip:@"Step out" action:@selector(stepOutClicked:)];
    _runToBtn = [self barButton:@"⇥" tip:@"Run to cursor" action:@selector(runToClicked:)];
    _stopBtn = [self barButton:@"◼︎" tip:@"Stop" action:@selector(stopClicked:)];
    _evalBtn = [self barButton:@"ƒx" tip:@"Eval…" action:@selector(evalClicked:)];
    _rawBtn = [self barButton:@"Raw" tip:@"Raw protocol console" action:@selector(rawClicked:)];

    _sessionPopup = [[NSPopUpButton alloc] init];
    _sessionPopup.controlSize = NSControlSizeSmall;
    _sessionPopup.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    _sessionPopup.target = self;
    _sessionPopup.action = @selector(sessionSelected:);

    NSStackView *bar = [NSStackView stackViewWithViews:@[
        _listenBtn, _runBtn, _stepInBtn, _stepOverBtn, _stepOutBtn, _runToBtn,
        _stopBtn, _evalBtn, _rawBtn, _sessionPopup
    ]];
    bar.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    bar.spacing = 4;
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    [bar setHuggingPriority:NSLayoutPriorityDefaultHigh
             forOrientation:NSLayoutConstraintOrientationVertical];

    _tabView = [[NSTabView alloc] init];
    _tabView.translatesAutoresizingMaskIntoConstraints = NO;
    _tabView.controlSize = NSControlSizeSmall;
    _tabView.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];

    _stackTable = [self makeTable:@[
        @[ @"level", @"Level", @44 ], @[ @"file", @"File", @240 ],
        @[ @"line", @"Line", @48 ], @[ @"where", @"Where", @140 ],
        @[ @"type", @"Type", @50 ]
    ]];
    _stackTable.target = self;
    _stackTable.doubleAction = @selector(stackDoubleClicked:);
    NSMenu *stackMenu = [[NSMenu alloc] init];
    [stackMenu addItemWithTitle:@"Get context"
                         action:@selector(stackGetContext:)
                  keyEquivalent:@""].target = self;
    _stackTable.menu = stackMenu;

    _localOutline = [self makeOutline];
    _globalOutline = [self makeOutline];
    _watchOutline = [self makeOutline];
    _evalOutline = [self makeOutline];
    for (NSOutlineView *o in @[ _localOutline, _globalOutline, _watchOutline, _evalOutline ]) {
        o.target = self;
        o.doubleAction = @selector(outlineDoubleClicked:);
        NSMenu *menu = [[NSMenu alloc] init];
        [menu addItemWithTitle:@"Copy value" action:@selector(copyValueClicked:)
                 keyEquivalent:@""].target = self;
        if (o == _localOutline || o == _globalOutline) {
            [menu addItemWithTitle:@"Refresh" action:@selector(refreshContextClicked:)
                     keyEquivalent:@""].target = self;
        }
        o.menu = menu;
    }

    _bpTable = [self makeTable:@[
        @[ @"flags", @"", @36 ], @[ @"type", @"Type", @80 ],
        @[ @"where", @"Where", @300 ], @[ @"hits", @"Hits", @44 ]
    ]];
    _bpTable.target = self;
    _bpTable.doubleAction = @selector(bpEditClicked:);

    NSButton *bpAdd = [self barButton:@"Add…" tip:@"Add breakpoint"
                               action:@selector(bpAddClicked:)];
    NSButton *bpEdit = [self barButton:@"Edit…" tip:@"Edit breakpoint"
                                action:@selector(bpEditClicked:)];
    NSButton *bpRemove = [self barButton:@"Remove" tip:@"Remove breakpoint"
                                  action:@selector(bpRemoveClicked:)];
    NSButton *bpRemoveAll = [self barButton:@"Remove all" tip:@"Remove all breakpoints"
                                     action:@selector(bpRemoveAllClicked:)];
    NSStackView *bpBar = [NSStackView stackViewWithViews:@[ bpAdd, bpEdit, bpRemove, bpRemoveAll ]];
    bpBar.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    NSStackView *bpStack = [NSStackView stackViewWithViews:@[ bpBar, [self wrap:_bpTable] ]];
    bpStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    bpStack.alignment = NSLayoutAttributeLeading;

    NSButton *watchAdd = [self barButton:@"Add…" tip:@"Add watch"
                                  action:@selector(watchAddClicked:)];
    NSButton *watchDel = [self barButton:@"Delete" tip:@"Delete selected watch"
                                  action:@selector(watchDelClicked:)];
    NSStackView *watchBar = [NSStackView stackViewWithViews:@[ watchAdd, watchDel ]];
    watchBar.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    NSStackView *watchStack =
        [NSStackView stackViewWithViews:@[ watchBar, [self wrap:_watchOutline] ]];
    watchStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    watchStack.alignment = NSLayoutAttributeLeading;

    void (^addTab)(NSString *, NSView *) = ^(NSString *label, NSView *view) {
        NSTabViewItem *item = [[NSTabViewItem alloc] initWithIdentifier:label];
        item.label = label;
        item.view = view;
        [self->_tabView addTabViewItem:item];
    };
    addTab(@"Stack", [self wrap:_stackTable]);
    addTab(@"Local", [self wrap:_localOutline]);
    addTab(@"Global", [self wrap:_globalOutline]);
    addTab(@"Watches", watchStack);
    addTab(@"Eval", [self wrap:_evalOutline]);
    addTab(@"Breakpoints", bpStack);

    [root addSubview:bar];
    [root addSubview:_tabView];
    [NSLayoutConstraint activateConstraints:@[
        [bar.topAnchor constraintEqualToAnchor:root.topAnchor constant:4],
        [bar.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:6],
        [bar.trailingAnchor constraintLessThanOrEqualToAnchor:root.trailingAnchor constant:-6],
        [_tabView.topAnchor constraintEqualToAnchor:bar.bottomAnchor constant:4],
        [_tabView.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:2],
        [_tabView.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-2],
        [_tabView.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-2],
    ]];
    [self updateButtons];
    return root;
}

// ── button actions ──────────────────────────────────────────────────────────

- (void)listenClicked:(id)s { [self toggleListener]; }
- (void)runClicked:(id)s { [self doResume:DbgpRunRun]; }
- (void)stepInClicked:(id)s { [self doResume:DbgpRunStepInto]; }
- (void)stepOverClicked:(id)s { [self doResume:DbgpRunStepOver]; }
- (void)stepOutClicked:(id)s { [self doResume:DbgpRunStepOut]; }
- (void)runToClicked:(id)s { [self runToCursor]; }
- (void)stopClicked:(id)s { [self doResume:DbgpRunStop]; }
- (void)evalClicked:(id)s { [self doEval]; }
- (void)rawClicked:(id)s { [_rawConsole show]; }

- (void)sessionSelected:(id)sender {
    DbgpSession *s = _sessionPopup.selectedItem.representedObject;
    [self setupSession:s];
    if (s) {
        // Pull state back from the session (Windows SessionSelect parity).
        [self session:s
            didChangeState:s.state
                   stopped:(s.state == DbgpStateStopping || s.state == DbgpStateStopped)];
    }
}

- (void)stackDoubleClicked:(id)sender {
    NSInteger row = _stackTable.clickedRow >= 0 ? _stackTable.clickedRow
                                                : _stackTable.selectedRow;
    if (row < 0 || (NSUInteger)row >= _stackRows.count) return;
    DbgpStackFrame *f = _stackRows[(NSUInteger)row];
    [self gotoFile:f.filename line:f.lineno];
}

- (void)stackGetContext:(id)sender {
    NSInteger row = _stackTable.clickedRow >= 0 ? _stackTable.clickedRow
                                                : _stackTable.selectedRow;
    if (row < 0 || (NSUInteger)row >= _stackRows.count || !_current) return;
    [_current getContext:0 depth:_stackRows[(NSUInteger)row].level];
    [_tabView selectTabViewItemAtIndex:kTabLocal];
}

- (NSOutlineView *)activeOutline {
    NSInteger i = [_tabView indexOfTabViewItem:_tabView.selectedTabViewItem];
    switch (i) {
        case kTabLocal:   return _localOutline;
        case kTabGlobal:  return _globalOutline;
        case kTabWatches: return _watchOutline;
        case kTabEval:    return _evalOutline;
        default:          return nil;
    }
}

- (void)outlineDoubleClicked:(id)sender {
    NSOutlineView *o = (NSOutlineView *)sender;
    NSInteger row = o.clickedRow >= 0 ? o.clickedRow : o.selectedRow;
    if (row < 0) return;
    DbgpProperty *p = [o itemAtRow:row];
    if (!p) return;
    if ([p.dataType isEqualToString:@"array"] || [p.dataType isEqualToString:@"object"]) {
        if (_current && _current.state == DbgpStateBreak && p.fullname.length)
            [_current sendEval:p.fullname];
    } else if ([p.dataType isEqualToString:@"string"]) {
        dbgShowInspector(p.fullname.length ? p.fullname : p.name, p.data);
    }
}

- (void)copyValueClicked:(id)sender {
    NSOutlineView *o = [self activeOutline];
    NSInteger row = o.clickedRow >= 0 ? o.clickedRow : o.selectedRow;
    if (row < 0) return;
    DbgpProperty *p = [o itemAtRow:row];
    if (!p || p.data.length == 0) return;
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:p.data forType:NSPasteboardTypeString];
}

- (void)refreshContextClicked:(id)sender {
    if (!_current) return;
    NSOutlineView *o = [self activeOutline];
    [_current getContext:(o == _globalOutline) ? 1 : 0];
}

- (void)bpAddClicked:(id)sender {
    DbgpBreakpoint *bp = [[DbgpBreakpoint alloc] init];
    bp.filename = currentFilePath();
    bp.lineno =
        dbgSci(SCI_LINEFROMPOSITION, (uintptr_t)dbgSci(SCI_GETCURRENTPOS, 0, 0), 0) + 1;
    if (!dbgRunBreakpointEditor(bp)) return;
    [_breakpoints addObject:bp];
    if (_current && _current.state != DbgpStateStopped) {
        [_current setBreakpoint:bp];
        [_current getBreakpoints];
    }
    [_bpTable reloadData];
    [self redrawBreakMarkersForCurrentFile];
}

- (void)bpEditClicked:(id)sender {
    NSInteger row = _bpTable.clickedRow >= 0 ? _bpTable.clickedRow : _bpTable.selectedRow;
    if (row < 0 || (NSUInteger)row >= _breakpoints.count) return;
    DbgpBreakpoint *bp = _breakpoints[(NSUInteger)row];
    if (!dbgRunBreakpointEditor(bp)) return;
    if (_current && _current.state != DbgpStateStopped && bp.bpId.length) {
        [_current updateBreakpoint:bp];
        [_current getBreakpoints];
    }
    [_bpTable reloadData];
    [self redrawBreakMarkersForCurrentFile];
}

- (void)bpRemoveClicked:(id)sender {
    NSInteger row = _bpTable.clickedRow >= 0 ? _bpTable.clickedRow : _bpTable.selectedRow;
    if (row < 0 || (NSUInteger)row >= _breakpoints.count) return;
    DbgpBreakpoint *bp = _breakpoints[(NSUInteger)row];
    if (bp.markerHandle && [currentFilePath() isEqualToString:bp.filename])
        dbgSci(SCI_MARKERDELETEHANDLE, (uintptr_t)bp.markerHandle, 0);
    [_breakpoints removeObject:bp];
    if (_current && _current.state != DbgpStateStopped && bp.bpId.length) {
        [_current removeBreakpoint:bp];
        [_current getBreakpoints];
    }
    [_bpTable reloadData];
}

- (void)bpRemoveAllClicked:(id)sender {
    for (DbgpBreakpoint *bp in _breakpoints.copy) {
        if (bp.markerHandle && [currentFilePath() isEqualToString:bp.filename])
            dbgSci(SCI_MARKERDELETEHANDLE, (uintptr_t)bp.markerHandle, 0);
        if (_current && _current.state != DbgpStateStopped && bp.bpId.length)
            [_current removeBreakpoint:bp];
    }
    [_breakpoints removeAllObjects];
    if (_current && _current.state != DbgpStateStopped) [_current getBreakpoints];
    [_bpTable reloadData];
    [self redrawBreakMarkersForCurrentFile];
}

- (void)watchAddClicked:(id)sender {
    NSString *expr = dbgRunEvalPrompt([NSMutableArray array], @"");
    if (!expr.length) return;
    [_watches addObject:expr];
    [self refreshWatches:_current];
}

- (void)watchDelClicked:(id)sender {
    NSInteger row = _watchOutline.selectedRow;
    if (row < 0) return;
    DbgpProperty *p = [_watchOutline itemAtRow:row];
    // Only top-level rows are watches.
    if ([_watchOutline levelForRow:row] != 0) return;
    NSUInteger idx = (NSUInteger)[_watchProps indexOfObject:p];
    if (idx == NSNotFound || idx >= _watches.count) return;
    [_watches removeObjectAtIndex:idx];
    [self refreshWatches:_current];
}

// ── NSTableView data ────────────────────────────────────────────────────────

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv {
    if (tv == _stackTable) return (NSInteger)_stackRows.count;
    if (tv == _bpTable) return (NSInteger)_breakpoints.count;
    return 0;
}

- (NSView *)tableView:(NSTableView *)tv
    viewForTableColumn:(NSTableColumn *)col
                   row:(NSInteger)row {
    NSTextField *f = [tv makeViewWithIdentifier:col.identifier owner:self];
    if (!f) {
        f = [NSTextField labelWithString:@""];
        f.identifier = col.identifier;
        f.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        f.lineBreakMode = NSLineBreakByTruncatingMiddle;
    }
    NSString *text = @"";
    if (tv == _stackTable && (NSUInteger)row < _stackRows.count) {
        DbgpStackFrame *s = _stackRows[(NSUInteger)row];
        if ([col.identifier isEqualToString:@"level"]) text = [@(s.level) stringValue];
        else if ([col.identifier isEqualToString:@"file"]) text = s.filename;
        else if ([col.identifier isEqualToString:@"line"]) text = [@(s.lineno) stringValue];
        else if ([col.identifier isEqualToString:@"where"]) text = s.where;
        else text = s.stackType;
    } else if (tv == _bpTable && (NSUInteger)row < _breakpoints.count) {
        DbgpBreakpoint *bp = _breakpoints[(NSUInteger)row];
        if ([col.identifier isEqualToString:@"flags"]) {
            text = [NSString stringWithFormat:@"%@%@", bp.temporary ? @"T" : @"",
                                              bp.enabled ? @"E" : @"D"];
        } else if ([col.identifier isEqualToString:@"type"]) {
            text = bp.typeString.capitalizedString;
        } else if ([col.identifier isEqualToString:@"where"]) {
            switch (bp.type) {
                case DbgpBreakpointLine:
                    text = [NSString stringWithFormat:@"%@:%ld", bp.filename,
                                                      (long)bp.lineno];
                    break;
                case DbgpBreakpointCall:
                case DbgpBreakpointReturn:
                    text = [NSString stringWithFormat:@"%@::%@", bp.className,
                                                      bp.functionName];
                    break;
                case DbgpBreakpointException: text = bp.exceptionName; break;
                default: text = bp.expression; break;
            }
        } else {
            text = [@(bp.hitCount) stringValue];
        }
    }
    f.stringValue = text ?: @"";
    return f;
}

// ── NSOutlineView data (property trees) ─────────────────────────────────────

- (NSArray<DbgpProperty *> *)rootsFor:(NSOutlineView *)o {
    if (o == _localOutline) return _localProps ?: @[];
    if (o == _globalOutline) return _globalProps ?: @[];
    if (o == _watchOutline) return _watchProps ?: @[];
    return _evalProps ?: @[];
}

- (NSMutableDictionary<NSString *, NSString *> *)snapFor:(NSOutlineView *)o {
    if (o == _globalOutline) return _globalSnap;
    if (o == _watchOutline) return _watchSnap;
    return _localSnap;
}

- (NSInteger)outlineView:(NSOutlineView *)o numberOfChildrenOfItem:(id)item {
    if (!item) return (NSInteger)[self rootsFor:o].count;
    DbgpProperty *p = item;
    return (NSInteger)p.children.count;
}

- (id)outlineView:(NSOutlineView *)o child:(NSInteger)index ofItem:(id)item {
    if (!item) return [self rootsFor:o][(NSUInteger)index];
    return ((DbgpProperty *)item).children[(NSUInteger)index];
}

- (BOOL)outlineView:(NSOutlineView *)o isItemExpandable:(id)item {
    DbgpProperty *p = item;
    return p.hasChildren;
}

- (void)outlineViewItemWillExpand:(NSNotification *)note {
    NSOutlineView *o = note.object;
    DbgpProperty *p = note.userInfo[@"NSObject"];
    if (!p || p.children || !p.hasChildren) return;
    if (!_current || _current.state != DbgpStateBreak || p.fullname.length == 0) return;
    __weak DbgController *weakSelf = self;
    __weak NSOutlineView *weakO = o;
    [_current getProperty:p.fullname
               completion:^(NSString *error, NSArray<DbgpProperty *> *props) {
        DbgController *self2 = weakSelf;
        if (!self2) return;
        if (!error && props.count && props.firstObject.children) {
            p.children = props.firstObject.children;
        } else {
            p.children = [NSMutableArray array];
        }
        [weakO reloadItem:p reloadChildren:YES];
        [weakO expandItem:p];
    }];
}

- (NSView *)outlineView:(NSOutlineView *)o
     viewForTableColumn:(NSTableColumn *)col
                   item:(id)item {
    DbgpProperty *p = item;
    NSTextField *f = [o makeViewWithIdentifier:col.identifier owner:self];
    if (!f) {
        f = [NSTextField labelWithString:@""];
        f.identifier = col.identifier;
        f.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        f.lineBreakMode = NSLineBreakByTruncatingTail;
    }
    NSString *text;
    if ([col.identifier isEqualToString:@"name"]) {
        text = ([o parentForItem:p] == nil && p.fullname.length) ? p.fullname : p.name;
    } else if ([col.identifier isEqualToString:@"value"]) {
        text = p.displayValue;
    } else {
        text = p.dataType;
    }
    f.stringValue = text ?: @"";
    // Changed-value highlighting (red), Windows parity.
    NSMutableDictionary *snap = [self snapFor:o];
    BOOL changed = NO;
    if (p.fullname.length) {
        NSString *old = snap[p.fullname];
        changed = (old == nil) || ![old isEqualToString:p.data ?: @""];
    }
    f.textColor = changed ? NSColor.systemRedColor : NSColor.labelColor;
    return f;
}

// ── lifecycle ───────────────────────────────────────────────────────────────

- (void)panelOpened {
    if (!_listener.active && !self.config.startClosed) [self toggleListener];
}

- (void)shutdown {
    [_listener stop];
    for (DbgpSession *s in _sessions.copy) [s close];
    [_sessions removeAllObjects];
    [self.config writeToIniFile:self.iniPath];
}

- (void)configChanged {
    [self.config writeToIniFile:self.iniPath];
    if (_current) {
        _current.mapper.maps = self.config.maps;
        _current.mapper.useSource = self.config.useSource;
        _current.mapper.localSetup = self.config.localSetup;
        [_current setFeature:@"max_depth" value:[@(self.config.maxDepth) stringValue]];
        [_current setFeature:@"max_children" value:[@(self.config.maxChildren) stringValue]];
        [_current setFeature:@"max_data" value:[@(self.config.maxData) stringValue]];
    }
    if (_listener.active && _listener.port != self.config.listenPort) {
        [self warnModal:[NSString stringWithFormat:
            @"Restart the debugger (Turn OFF / Turn ON) to use port %ld",
            (long)self.config.listenPort]];
    }
}

@end

// ── C interface ─────────────────────────────────────────────────────────────

void dbgPanelInit(DbgpConfig *cfg, NSString *configIniPath) {
    if (!g_ctl) g_ctl = [[DbgController alloc] initWithConfig:cfg iniPath:configIniPath];
}

NSView *dbgPanelView(void) {
    if (!g_ctl) return nil;
    if (!g_ctl.rootView) g_ctl.rootView = [g_ctl buildView];
    return g_ctl.rootView;
}

BOOL dbgPanelExists(void) { return g_ctl && g_ctl.rootView != nil; }

void dbgPanelOpened(void) { [g_ctl panelOpened]; }
void dbgPanelDoResume(DbgpRun run) { if (dbgPanelExists()) [g_ctl doResume:run]; }
void dbgPanelRunToCursor(void) { if (dbgPanelExists()) [g_ctl runToCursor]; }
void dbgPanelToggleBreakpointAtCaret(void) {
    if (dbgPanelExists()) [g_ctl toggleBreakpointAtCaret];
}
void dbgPanelDoEval(void) { if (dbgPanelExists()) [g_ctl doEval]; }
void dbgPanelShowRaw(void) { if (dbgPanelExists()) [g_ctl rawClicked:nil]; }
void dbgPanelShowTab(NSInteger tab) {
    if (!dbgPanelExists()) return;
    NSTabView *tv = [g_ctl valueForKey:@"tabView"];
    if (tab >= 0 && tab < tv.numberOfTabViewItems)
        [tv selectTabViewItemAtIndex:tab];
}
void dbgPanelOnBufferActivated(void) { if (dbgPanelExists()) [g_ctl onBufferActivated]; }
void dbgPanelOnMarginClick(intptr_t position, int margin) {
    if (dbgPanelExists()) [g_ctl onMarginClick:position margin:margin];
}
void dbgPanelOnDwellStart(uintptr_t sciHandle, intptr_t position) {
    if (dbgPanelExists()) [g_ctl dwellStartAtSci:sciHandle position:position];
}
void dbgPanelShutdown(void) { [g_ctl shutdown]; }
void dbgPanelConfigChanged(void) { [g_ctl configChanged]; }

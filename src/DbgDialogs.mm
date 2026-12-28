// dbgpPlugin.macos — DbgDialogs.mm. See header.

#import "DbgDialogs.h"

// ── small helpers ───────────────────────────────────────────────────────────

static NSTextField *dbgLabel(NSString *text) {
    NSTextField *l = [NSTextField labelWithString:text];
    l.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    return l;
}

static NSTextField *dbgField(NSString *value, CGFloat width) {
    NSTextField *f = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, width, 22)];
    f.stringValue = value ?: @"";
    [f.widthAnchor constraintGreaterThanOrEqualToConstant:width].active = YES;
    return f;
}

// ── Eval prompt ─────────────────────────────────────────────────────────────

NSString *dbgRunEvalPrompt(NSMutableArray<NSString *> *history, NSString *initialText) {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Eval";
    alert.informativeText = @"Expression to evaluate in the current stack frame:";
    [alert addButtonWithTitle:@"Eval"];
    [alert addButtonWithTitle:@"Cancel"];

    NSComboBox *combo = [[NSComboBox alloc] initWithFrame:NSMakeRect(0, 0, 360, 25)];
    [combo addItemsWithObjectValues:history ?: @[]];
    combo.stringValue = initialText ?: @"";
    combo.completes = YES;
    alert.accessoryView = combo;
    alert.window.initialFirstResponder = combo;

    if ([alert runModal] != NSAlertFirstButtonReturn) return nil;
    NSString *expr = combo.stringValue;
    if (expr.length && history && ![history containsObject:expr])
        [history addObject:expr];
    return expr.length ? expr : nil;
}

// ── Breakpoint editor ───────────────────────────────────────────────────────

BOOL dbgRunBreakpointEditor(DbgpBreakpoint *bp) {
    BOOL isNew = (bp.bpId.length == 0);

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = isNew ? @"Add breakpoint" : @"Edit breakpoint";
    [alert addButtonWithTitle:@"OK"];
    [alert addButtonWithTitle:@"Cancel"];

    NSPopUpButton *typePopup = [[NSPopUpButton alloc] init];
    [typePopup addItemsWithTitles:@[ @"line", @"call", @"return", @"exception",
                                     @"conditional", @"watch" ]];
    [typePopup selectItemAtIndex:(NSInteger)bp.type];
    typePopup.enabled = isNew;

    NSPopUpButton *statePopup = [[NSPopUpButton alloc] init];
    [statePopup addItemsWithTitles:@[ @"Enabled", @"Disabled" ]];
    [statePopup selectItemAtIndex:bp.enabled ? 0 : 1];

    NSTextField *fileField = dbgField(bp.filename, 280);
    NSTextField *lineField = dbgField([@(bp.lineno) stringValue], 80);
    NSTextField *funcField = dbgField(bp.functionName, 280);
    NSTextField *classField = dbgField(bp.className, 280);
    NSTextField *excField = dbgField(bp.exceptionName, 280);
    NSTextField *hitField = dbgField([@(bp.hitValue) stringValue], 80);
    NSPopUpButton *condPopup = [[NSPopUpButton alloc] init];
    [condPopup addItemsWithTitles:@[ @">=", @"==", @"%" ]];
    [condPopup selectItemWithTitle:bp.hitCondition.length ? bp.hitCondition : @">="];
    NSTextField *exprField = dbgField(bp.expression, 280);
    NSButton *tempCheck = [NSButton checkboxWithTitle:@"Temporary (hit once)"
                                               target:nil action:nil];
    tempCheck.state = bp.temporary ? NSControlStateValueOn : NSControlStateValueOff;
    tempCheck.enabled = isNew;

    NSGridView *grid = [NSGridView gridViewWithViews:@[
        @[ dbgLabel(@"Type"), typePopup ],
        @[ dbgLabel(@"State"), statePopup ],
        @[ dbgLabel(@"File (local path)"), fileField ],
        @[ dbgLabel(@"Line"), lineField ],
        @[ dbgLabel(@"Function"), funcField ],
        @[ dbgLabel(@"Class"), classField ],
        @[ dbgLabel(@"Exception"), excField ],
        @[ dbgLabel(@"Hit value"), hitField ],
        @[ dbgLabel(@"Hit condition"), condPopup ],
        @[ dbgLabel(@"Expression"), exprField ],
        @[ dbgLabel(@""), tempCheck ],
    ]];
    grid.rowSpacing = 6;
    grid.columnSpacing = 8;
    [grid setFrameSize:grid.fittingSize];
    alert.accessoryView = grid;

    // Enable fields per type, as TDebugBreakpointEditForm1.ComboBox1Change.
    void (^applyMask)(void) = ^{
        NSString *t = typePopup.titleOfSelectedItem;
        BOOL lineLike = [t isEqualToString:@"line"] || [t isEqualToString:@"conditional"];
        BOOL callLike = [t isEqualToString:@"call"] || [t isEqualToString:@"return"];
        fileField.enabled = lineLike;
        lineField.enabled = lineLike;
        exprField.enabled = lineLike || [t isEqualToString:@"watch"];
        funcField.enabled = callLike;
        classField.enabled = callLike;
        excField.enabled = [t isEqualToString:@"exception"];
    };
    applyMask();
    // Re-mask live while runModal spins the main loop: observe the popup menu.
    id observer = [NSNotificationCenter.defaultCenter
        addObserverForName:NSMenuDidSendActionNotification
                    object:typePopup.menu
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) { applyMask(); }];

    NSModalResponse r = [alert runModal];
    [NSNotificationCenter.defaultCenter removeObserver:observer];
    if (r != NSAlertFirstButtonReturn) return NO;

    bp.type = (DbgpBreakpointType)typePopup.indexOfSelectedItem;
    bp.enabled = (statePopup.indexOfSelectedItem == 0);
    bp.filename = fileField.stringValue;
    bp.lineno = lineField.integerValue;
    bp.functionName = funcField.stringValue;
    bp.className = classField.stringValue;
    bp.exceptionName = excField.stringValue;
    bp.hitValue = hitField.integerValue;
    bp.hitCondition = condPopup.titleOfSelectedItem ?: @">=";
    bp.expression = exprField.stringValue;
    bp.temporary = (tempCheck.state == NSControlStateValueOn);
    return YES;
}

// ── Config dialog ───────────────────────────────────────────────────────────

@interface DbgMapsTableSource : NSObject <NSTableViewDataSource, NSTableViewDelegate>
@property(nonatomic, strong) NSMutableArray<NSMutableArray<NSString *> *> *rows;
@end
@implementation DbgMapsTableSource
- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv { return (NSInteger)self.rows.count; }
- (NSView *)tableView:(NSTableView *)tv viewForTableColumn:(NSTableColumn *)col row:(NSInteger)row {
    NSTextField *f = [tv makeViewWithIdentifier:col.identifier owner:self];
    if (!f) {
        f = [[NSTextField alloc] init];
        f.identifier = col.identifier;
        f.bordered = NO;
        f.drawsBackground = NO;
        f.editable = YES;
        f.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        f.target = self;
        f.action = @selector(cellEdited:);
    }
    NSInteger c = col.identifier.integerValue;
    f.stringValue = self.rows[(NSUInteger)row][(NSUInteger)c] ?: @"";
    f.tag = row * 10 + c;
    return f;
}
- (void)cellEdited:(NSTextField *)sender {
    NSInteger row = sender.tag / 10, c = sender.tag % 10;
    if (row >= 0 && (NSUInteger)row < self.rows.count && c < 4)
        self.rows[(NSUInteger)row][(NSUInteger)c] = sender.stringValue;
}
- (void)controlTextDidEndEditing:(NSNotification *)n {
    [self cellEdited:(NSTextField *)n.object];
}
@end

BOOL dbgRunConfigDialog(DbgpConfig *cfg) {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"DBGp configuration";
    [alert addButtonWithTitle:@"OK"];
    [alert addButtonWithTitle:@"Cancel"];

    NSTextField *portField = dbgField([@(cfg.listenPort) stringValue], 80);
    NSButton *localSetup = [NSButton checkboxWithTitle:@"Local setup (engine runs on this Mac)"
                                                target:nil action:nil];
    localSetup.state = cfg.localSetup ? NSControlStateValueOn : NSControlStateValueOff;
    NSButton *useSource = [NSButton checkboxWithTitle:@"Always fetch sources via the debugger (use_source)"
                                               target:nil action:nil];
    useSource.state = cfg.useSource ? NSControlStateValueOn : NSControlStateValueOff;
    NSButton *breakFirst = [NSButton checkboxWithTitle:@"Break on first line"
                                                target:nil action:nil];
    breakFirst.state = cfg.breakFirstLine ? NSControlStateValueOn : NSControlStateValueOff;
    NSButton *refreshLocal = [NSButton checkboxWithTitle:@"Refresh local context on break"
                                                  target:nil action:nil];
    refreshLocal.state = cfg.refreshLocal ? NSControlStateValueOn : NSControlStateValueOff;
    NSButton *refreshGlobal = [NSButton checkboxWithTitle:@"Refresh global context on break"
                                                   target:nil action:nil];
    refreshGlobal.state = cfg.refreshGlobal ? NSControlStateValueOn : NSControlStateValueOff;
    NSButton *startClosed = [NSButton checkboxWithTitle:@"Start with the listener off"
                                                 target:nil action:nil];
    startClosed.state = cfg.startClosed ? NSControlStateValueOn : NSControlStateValueOff;
    NSTextField *depthField = dbgField([@(cfg.maxDepth) stringValue], 60);
    NSTextField *childrenField = dbgField([@(cfg.maxChildren) stringValue], 60);
    NSTextField *dataField = dbgField([@(cfg.maxData) stringValue], 60);

    // Path-mapping table
    DbgMapsTableSource *source = [[DbgMapsTableSource alloc] init];
    source.rows = [NSMutableArray array];
    for (NSArray<NSString *> *m in cfg.maps)
        [source.rows addObject:[m mutableCopy]];

    NSTableView *table = [[NSTableView alloc] init];
    NSArray<NSString *> *titles = @[ @"Server IP", @"IDE key", @"Remote prefix (URI)",
                                     @"Local prefix (path)" ];
    for (NSInteger c = 0; c < 4; c++) {
        NSTableColumn *col = [[NSTableColumn alloc]
            initWithIdentifier:[@(c) stringValue]];
        col.title = titles[(NSUInteger)c];
        col.width = c < 2 ? 90 : 170;
        [table addTableColumn:col];
    }
    table.dataSource = source;
    table.delegate = source;
    table.usesAlternatingRowBackgroundColors = YES;
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 560, 120)];
    scroll.documentView = table;
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;

    NSButton *addRow = [NSButton buttonWithTitle:@"+" target:nil action:nil];
    NSButton *delRow = [NSButton buttonWithTitle:@"−" target:nil action:nil];
    NSStackView *rowButtons = [NSStackView stackViewWithViews:@[ addRow, delRow ]];
    rowButtons.orientation = NSUserInterfaceLayoutOrientationHorizontal;

    NSGridView *grid = [NSGridView gridViewWithViews:@[
        @[ dbgLabel(@"Listener port (127.0.0.1)"), portField ],
        @[ dbgLabel(@""), localSetup ],
        @[ dbgLabel(@""), useSource ],
        @[ dbgLabel(@""), breakFirst ],
        @[ dbgLabel(@""), refreshLocal ],
        @[ dbgLabel(@""), refreshGlobal ],
        @[ dbgLabel(@""), startClosed ],
        @[ dbgLabel(@"max_depth"), depthField ],
        @[ dbgLabel(@"max_children"), childrenField ],
        @[ dbgLabel(@"max_data"), dataField ],
        @[ dbgLabel(@"Path mappings"), scroll ],
        @[ dbgLabel(@""), rowButtons ],
    ]];
    grid.rowSpacing = 5;
    grid.columnSpacing = 8;
    [grid setFrameSize:grid.fittingSize];
    alert.accessoryView = grid;

    // Row add/remove handlers (DbgConfigRowButtonHandler, defined below).
    extern void dbgConfigWireRowButtons(NSButton *add, NSButton *del,
                                        NSTableView *tv, DbgMapsTableSource *src);
    dbgConfigWireRowButtons(addRow, delRow, table, source);

    if ([alert runModal] != NSAlertFirstButtonReturn) return NO;
    [alert.window makeFirstResponder:nil];  // commit in-progress cell edits

    cfg.listenPort = portField.integerValue ?: 9003;
    cfg.localSetup = (localSetup.state == NSControlStateValueOn);
    cfg.useSource = (useSource.state == NSControlStateValueOn);
    cfg.breakFirstLine = (breakFirst.state == NSControlStateValueOn);
    cfg.refreshLocal = (refreshLocal.state == NSControlStateValueOn);
    cfg.refreshGlobal = (refreshGlobal.state == NSControlStateValueOn);
    cfg.startClosed = (startClosed.state == NSControlStateValueOn);
    cfg.maxDepth = depthField.integerValue ?: 3;
    cfg.maxChildren = childrenField.integerValue ?: 15;
    cfg.maxData = dataField.integerValue ?: 512;
    [cfg.maps removeAllObjects];
    for (NSMutableArray<NSString *> *row in source.rows) {
        BOOL empty = YES;
        for (NSString *f in row) if (f.length) { empty = NO; break; }
        if (!empty) [cfg.maps addObject:[row copy]];
    }
    return YES;
}

// Target object for the +/- buttons of the maps table.
@interface DbgConfigRowButtonHandler : NSObject
@property(nonatomic, weak) NSTableView *table;
@property(nonatomic, strong) DbgMapsTableSource *source;
- (void)add:(id)sender;
- (void)del:(id)sender;
@end
@implementation DbgConfigRowButtonHandler
- (void)add:(id)sender {
    [self.source.rows addObject:[@[ @"", @"", @"", @"" ] mutableCopy]];
    [self.table reloadData];
}
- (void)del:(id)sender {
    NSInteger row = self.table.selectedRow;
    if (row >= 0 && (NSUInteger)row < self.source.rows.count) {
        [self.source.rows removeObjectAtIndex:(NSUInteger)row];
        [self.table reloadData];
    }
}
@end

static DbgConfigRowButtonHandler *g_rowHandler;   // alive while dialog runs

void dbgConfigWireRowButtons(NSButton *add, NSButton *del,
                             NSTableView *tv, DbgMapsTableSource *src) {
    g_rowHandler = [[DbgConfigRowButtonHandler alloc] init];
    g_rowHandler.table = tv;
    g_rowHandler.source = src;
    add.target = g_rowHandler;
    add.action = @selector(add:);
    del.target = g_rowHandler;
    del.action = @selector(del:);
}

// ── About ───────────────────────────────────────────────────────────────────

void dbgShowAbout(void) {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"DBGp plugin for Nextpad++";
    alert.informativeText =
        @"PHP/Xdebug debugger client (DBGp protocol).\n\n"
        @"Original Windows plugin by Damjan Zobo Cvetko,\n"
        @"maintained by Robert Di Pardo (github.com/rdipardo/dbgpPlugin).\n"
        @"macOS port by Andrew Letov.\n\n"
        @"The editor LISTENS and the engine connects: point Xdebug at\n"
        @"xdebug.client_host=127.0.0.1, xdebug.client_port=<listener port>.\n"
        @"Licensed under the GNU GPL.";
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}

// ── Raw console ─────────────────────────────────────────────────────────────

@interface DbgRawConsole () <NSWindowDelegate>
@end

@implementation DbgRawConsole {
    NSPanel *_panel;
    NSTextView *_textView;
    NSComboBox *_input;
}

- (void)buildIfNeeded {
    if (_panel) return;
    _panel = [[NSPanel alloc]
        initWithContentRect:NSMakeRect(0, 0, 560, 360)
                  styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                             NSWindowStyleMaskResizable | NSWindowStyleMaskUtilityWindow)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    _panel.title = @"DBGp raw protocol";
    _panel.releasedWhenClosed = NO;
    _panel.floatingPanel = YES;

    NSScrollView *scroll = [[NSScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSNoBorder;
    _textView = [[NSTextView alloc] init];
    _textView.editable = NO;
    _textView.richText = NO;
    _textView.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    _textView.autoresizingMask = NSViewWidthSizable;
    _textView.verticallyResizable = YES;
    _textView.horizontallyResizable = NO;
    _textView.textContainer.widthTracksTextView = YES;
    scroll.documentView = _textView;

    _input = [[NSComboBox alloc] init];
    _input.translatesAutoresizingMaskIntoConstraints = NO;
    _input.usesDataSource = NO;
    _input.completes = YES;
    _input.placeholderString = @"raw DBGp command (sent verbatim + \\0)";
    _input.target = self;
    _input.action = @selector(sendClicked:);   // Enter in combo

    NSButton *send = [NSButton buttonWithTitle:@"Send" target:self
                                        action:@selector(sendClicked:)];
    send.translatesAutoresizingMaskIntoConstraints = NO;
    NSButton *clear = [NSButton buttonWithTitle:@"Clear" target:self
                                         action:@selector(clearClicked:)];
    clear.translatesAutoresizingMaskIntoConstraints = NO;
    NSButton *save = [NSButton buttonWithTitle:@"Save…" target:self
                                        action:@selector(saveClicked:)];
    save.translatesAutoresizingMaskIntoConstraints = NO;

    NSView *content = _panel.contentView;
    [content addSubview:scroll];
    [content addSubview:_input];
    [content addSubview:send];
    [content addSubview:clear];
    [content addSubview:save];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:content.topAnchor constant:6],
        [scroll.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:6],
        [scroll.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-6],
        [scroll.bottomAnchor constraintEqualToAnchor:_input.topAnchor constant:-6],
        [_input.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:6],
        [_input.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-6],
        [_input.trailingAnchor constraintEqualToAnchor:send.leadingAnchor constant:-6],
        [send.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-6],
        [send.trailingAnchor constraintEqualToAnchor:clear.leadingAnchor constant:-4],
        [clear.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-6],
        [clear.trailingAnchor constraintEqualToAnchor:save.leadingAnchor constant:-4],
        [save.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-6],
        [save.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-6],
    ]];
    [_panel center];
}

- (void)show {
    [self buildIfNeeded];
    [_panel makeKeyAndOrderFront:nil];
    [_textView scrollToEndOfDocument:nil];
}

- (void)appendLine:(NSString *)line {
    [self buildIfNeeded];
    NSDictionary *attrs = @{
        NSFontAttributeName : [NSFont monospacedSystemFontOfSize:11
                                                          weight:NSFontWeightRegular],
        NSForegroundColorAttributeName : NSColor.labelColor,
    };
    NSAttributedString *s = [[NSAttributedString alloc]
        initWithString:[line stringByAppendingString:@"\n"] attributes:attrs];
    [_textView.textStorage appendAttributedString:s];
    // Trim very long logs (keep the last ~200 KB).
    if (_textView.textStorage.length > 300000)
        [_textView.textStorage deleteCharactersInRange:
            NSMakeRange(0, _textView.textStorage.length - 200000)];
    if (_panel.visible) [_textView scrollToEndOfDocument:nil];
}

- (void)sendClicked:(id)sender {
    NSString *line = _input.stringValue;
    if (line.length == 0) return;
    if (![_input.objectValues containsObject:line]) [_input addItemWithObjectValue:line];
    if (self.onSendRaw) self.onSendRaw(line);
    _input.stringValue = @"";
}

- (void)clearClicked:(id)sender {
    [_textView.textStorage deleteCharactersInRange:NSMakeRange(0, _textView.textStorage.length)];
}

- (void)saveClicked:(id)sender {
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.nameFieldStringValue = @"dbgp.log";
    if ([panel runModal] != NSModalResponseOK || !panel.URL) return;
    [_textView.string writeToURL:panel.URL atomically:YES
                        encoding:NSUTF8StringEncoding error:NULL];
}

@end

// ── Inspector ───────────────────────────────────────────────────────────────

static NSMutableArray<NSPanel *> *g_inspectors;

void dbgShowInspector(NSString *title, NSString *data) {
    NSPanel *panel = [[NSPanel alloc]
        initWithContentRect:NSMakeRect(0, 0, 480, 320)
                  styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                             NSWindowStyleMaskResizable | NSWindowStyleMaskUtilityWindow)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    panel.title = title.length ? title : @"Inspector";
    panel.releasedWhenClosed = NO;
    panel.floatingPanel = YES;

    NSScrollView *scroll = [[NSScrollView alloc]
        initWithFrame:((NSView *)panel.contentView).bounds];
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    scroll.hasVerticalScroller = YES;
    NSTextView *tv = [[NSTextView alloc] initWithFrame:scroll.bounds];
    tv.editable = NO;
    tv.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
    tv.string = data ?: @"";
    tv.autoresizingMask = NSViewWidthSizable;
    tv.verticallyResizable = YES;
    tv.textContainer.widthTracksTextView = YES;
    scroll.documentView = tv;
    [panel.contentView addSubview:scroll];
    [panel center];
    [panel makeKeyAndOrderFront:nil];

    if (!g_inspectors) g_inspectors = [NSMutableArray array];
    [g_inspectors addObject:panel];   // keep alive; closed panels stay cached
}

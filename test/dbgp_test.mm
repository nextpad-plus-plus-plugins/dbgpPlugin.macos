// dbgpPlugin.macos — dbgp_test.mm: offline tests for the protocol core.
// Build & run: cmake --build build-rel --target dbgp_test && ./build-rel/dbgp_test
// No app, no AppKit. Exit code = number of failures.

#import <Foundation/Foundation.h>
#import "DbgpListener.h"
#import "DbgpSession.h"
#import "DbgpTypes.h"
#import "MockEngine.h"
#import "PathMapper.h"

static int g_pass = 0, g_fail = 0;
#define CHECK(cond, what)                                                     \
    do {                                                                      \
        if (cond) {                                                           \
            g_pass++;                                                         \
        } else {                                                              \
            g_fail++;                                                         \
            printf("[FAIL] %s (line %d)\n", what, __LINE__);                  \
        }                                                                     \
    } while (0)

// ── PathMapper ──────────────────────────────────────────────────────────────

static void testPathMapper(void) {
    CHECK([[PathMapper uriToFile:@"file:///var/www/a.php"] isEqualToString:@"/var/www/a.php"],
          "uriToFile posix");
    CHECK([[PathMapper uriToFile:@"file:///tmp/a%20b.php"] isEqualToString:@"/tmp/a b.php"],
          "uriToFile percent-decodes");
    CHECK([[PathMapper uriToFile:@"file://remotehost/x.php"] isEqualToString:@""],
          "uriToFile rejects remote authority");
    CHECK([[PathMapper uriToFile:@"dbgp:eval123"] isEqualToString:@""],
          "uriToFile rejects dbgp:");

    NSString *uri = [PathMapper fileURIForPath:@"/tmp/a b/x.php"];
    CHECK([uri isEqualToString:@"file:///tmp/a%20b/x.php"], "fileURIForPath encodes space");

    // local_setup: direct decode
    PathMapper *m = [[PathMapper alloc] init];
    m.localSetup = YES;
    BOOL needsSource = NO;
    NSString *warning = nil;
    NSString *local = [m mapRemoteToLocal:@"file:///tmp/x.php"
                              needsSource:&needsSource warning:&warning];
    CHECK([local isEqualToString:@"/tmp/x.php"], "localSetup direct map");
    CHECK(!needsSource && !warning, "localSetup no fallback");
    CHECK([[m mapLocalToRemote:@"/tmp/x.php"] isEqualToString:@"file:///tmp/x.php"],
          "localSetup reverse map");

    // mapping rules
    PathMapper *m2 = [[PathMapper alloc] init];
    m2.localSetup = NO;
    m2.server = @"10.0.0.5";
    m2.ideKey = @"k1";
    m2.maps = @[
        @[ @"10.0.0.9", @"", @"file:///other/", @"/nope/" ],         // wrong server
        @[ @"10.0.0.5", @"k1", @"file:///var/www/", @"/Users/leto/site/" ],
    ];
    local = [m2 mapRemoteToLocal:@"file:///var/www/sub/i.php"
                     needsSource:&needsSource warning:&warning];
    CHECK([local isEqualToString:@"/Users/leto/site/sub/i.php"], "rule maps remote→local");
    CHECK([[m2 mapLocalToRemote:@"/Users/leto/site/sub/i.php"]
              isEqualToString:@"file:///var/www/sub/i.php"], "rule maps local→remote");

    // unmapped remote, file doesn't exist → source fallback (stable temp path)
    needsSource = NO;
    warning = nil;
    NSString *t1 = [m2 mapRemoteToLocal:@"file:///no/rule/here.php"
                            needsSource:&needsSource warning:&warning];
    CHECK(needsSource, "fallback requests source");
    CHECK(warning != nil, "fallback warns");
    BOOL needs2 = NO;
    NSString *t2 = [m2 mapRemoteToLocal:@"file:///no/rule/here.php"
                            needsSource:&needs2 warning:NULL];
    CHECK([t1 isEqualToString:t2] && !needs2, "source temp path is stable, fetched once");
    CHECK([[m2 mapLocalToRemote:t1] isEqualToString:@"file:///no/rule/here.php"],
          "source file reverse-maps to its remote URI");

    // dbgp: URIs always go through source
    needsSource = NO;
    NSString *t3 = [m2 mapRemoteToLocal:@"dbgp:12abc" needsSource:&needsSource warning:NULL];
    CHECK(needsSource && [t3 containsString:@"dbgp_"], "dbgp: maps through source");
}

// ── DbgpConfig ini round trip ───────────────────────────────────────────────

static void testConfig(void) {
    DbgpConfig *c = [[DbgpConfig alloc] init];
    CHECK(c.listenPort == 9003 && c.maxDepth == 3 && c.maxChildren == 15 &&
          c.maxData == 512 && c.localSetup,
          "config defaults match Windows");
    c.listenPort = 9099;
    c.useSource = YES;
    c.breakFirstLine = YES;
    c.maxDepth = 5;
    [c.maps addObject:@[ @"10.1.1.1", @"key", @"file:///srv/", @"/Users/x/srv/" ]];

    NSString *path = [NSTemporaryDirectory()
        stringByAppendingPathComponent:@"dbgp-test/dbgp.ini"];
    CHECK([c writeToIniFile:path], "ini writes");
    DbgpConfig *r = [DbgpConfig configFromIniFile:path];
    CHECK(r.listenPort == 9099 && r.useSource && r.breakFirstLine && r.maxDepth == 5,
          "ini round-trips scalars");
    CHECK(r.maps.count == 1 && [r.maps[0][2] isEqualToString:@"file:///srv/"] &&
          [r.maps[0][3] isEqualToString:@"/Users/x/srv/"],
          "ini round-trips mapping rules");
    [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
}

// ── breakpoint args ─────────────────────────────────────────────────────────

static void testBreakpointArgs(void) {
    DbgpBreakpoint *bp = [[DbgpBreakpoint alloc] init];
    bp.type = DbgpBreakpointLine;
    bp.lineno = 12;
    NSString *args = [bp setArgsWithRemotePath:@"file:///tmp/a.php"];
    CHECK([args isEqualToString:
              @"-t line -f file:///tmp/a.php -n 12 -s enabled -h 0 -o >="],
          "line breakpoint args");

    DbgpBreakpoint *bp2 = [[DbgpBreakpoint alloc] init];
    bp2.type = DbgpBreakpointCall;
    bp2.functionName = @"work";
    bp2.className = @"Job";
    bp2.temporary = YES;
    bp2.enabled = NO;
    bp2.hitValue = 4;
    bp2.hitCondition = @"==";
    NSString *args2 = [bp2 setArgsWithRemotePath:@""];
    CHECK([args2 isEqualToString:@"-t call -s disabled -m work -a Job -r 1 -h 4 -o =="],
          "call breakpoint args");
    CHECK([DbgpBreakpoint typeFromString:@"conditional"] == DbgpBreakpointConditional,
          "type parse");
}

// ── property XML parsing ────────────────────────────────────────────────────

static void testPropertyParse(void) {
    NSString *xml =
        @"<response command=\"context_get\" context=\"0\" transaction_id=\"7\">"
        @"<property name=\"omg\" fullname=\"$omg\" type=\"string\" size=\"3\" "
        @"encoding=\"base64\"><![CDATA[ZGRz]]></property>"
        @"<property name=\"a\" fullname=\"$a\" type=\"array\" children=\"1\" "
        @"numchildren=\"2\">"
        @"<property name=\"2\" type=\"string\" encoding=\"base64\"><![CDATA[ZGRk]]></property>"
        @"<property name=\"f\" fullname=\"$a['f']\" type=\"string\" "
        @"encoding=\"base64\"><![CDATA[Zw==]]></property>"
        @"</property>"
        @"<property name=\"big\" fullname=\"$big\" type=\"array\" children=\"1\" "
        @"numchildren=\"50\"></property>"
        @"</response>";
    NSXMLDocument *doc = [[NSXMLDocument alloc]
        initWithData:[xml dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
    NSArray<DbgpProperty *> *props =
        [DbgpSession propertiesFromElement:doc.rootElement parentItem:nil lastEval:nil];
    CHECK(props.count == 3, "three top properties");
    CHECK([props[0].data isEqualToString:@"dds"], "base64 CDATA decoded");
    CHECK(props[1].hasChildren && props[1].children.count == 2, "nested children parsed");
    CHECK([props[1].children[0].fullname isEqualToString:@"$a[\"2\"]"],
          "missing fullname compensated from array parent");
    CHECK([props[1].children[1].data isEqualToString:@"g"], "nested base64 decoded");
    CHECK(props[2].hasChildren && props[2].children == nil,
          "childless haschildren stays unloaded (lazy)");
}

// ── loopback integration (listener + session + mock engine) ────────────────

@interface TestDriver : NSObject <DbgpListenerDelegate, DbgpSessionDelegate>
@property(nonatomic, strong) DbgpSession *session;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) NSCondition *cond;
@property(nonatomic, strong) NSMutableArray<NSString *> *events;
@property(nonatomic, strong) NSArray<DbgpStackFrame *> *lastStack;
@property(nonatomic, strong) NSArray<DbgpProperty *> *lastContext;
@property(nonatomic, strong) NSArray<DbgpProperty *> *lastEval;
@property(nonatomic, strong) NSArray<DbgpBreakpoint *> *lastBreakpoints;
@property(nonatomic, copy) NSString *scriptPath;
@end

@implementation TestDriver
- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("test.delegate", DISPATCH_QUEUE_SERIAL);
        _cond = [[NSCondition alloc] init];
        _events = [NSMutableArray array];
    }
    return self;
}
- (void)record:(NSString *)e {
    [self.cond lock];
    [self.events addObject:e];
    [self.cond broadcast];
    [self.cond unlock];
}
- (BOOL)waitForEvent:(NSString *)e timeout:(NSTimeInterval)t {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:t];
    [self.cond lock];
    while (![self.events containsObject:e]) {
        if (![self.cond waitUntilDate:deadline]) break;
        if (deadline.timeIntervalSinceNow <= 0) break;
    }
    BOOL ok = [self.events containsObject:e];
    [self.cond unlock];
    return ok;
}

- (void)listener:(DbgpListener *)listener didAcceptSocket:(int)fd peer:(NSString *)peer {
    self.session = [[DbgpSession alloc] initWithSocket:fd peer:peer delegateQueue:self.queue];
    self.session.delegate = self;
    self.session.mapper.localSetup = YES;
    [self.session start];
    [self record:@"accept"];
}
- (void)sessionDidInit:(DbgpSession *)session {
    // Windows sockDbgpInit parity: features, breakpoints, then run.
    [session setFeature:@"max_depth" value:@"3"];
    [session setLineBreakpointAtFile:self.scriptPath line:3];
    [session getBreakpoints];
    [session resume:DbgpRunRun];
    [self record:@"init"];
}
- (void)session:(DbgpSession *)session didChangeState:(DbgpState)state stopped:(BOOL)stopped {
    if (state == DbgpStateBreak) {
        [session getStack];
        [self record:@"break"];
    } else if (stopped) {
        [self record:@"stopped"];
    }
}
- (void)session:(DbgpSession *)session didReceiveStack:(NSArray<DbgpStackFrame *> *)stack {
    self.lastStack = stack;
    [session getContext:0];
    [self record:@"stack"];
}
- (void)session:(DbgpSession *)session didReceiveContext:(NSInteger)context
     properties:(NSArray<DbgpProperty *> *)props {
    self.lastContext = props;
    [session sendEval:@"$greeting . \"!\""];
    [self record:@"context"];
}
- (void)session:(DbgpSession *)session didReceiveEval:(NSArray<DbgpProperty *> *)props {
    self.lastEval = props;
    [self record:@"eval"];
}
- (void)session:(DbgpSession *)session didReceiveBreakpoints:(NSArray<DbgpBreakpoint *> *)bps {
    self.lastBreakpoints = bps;
    [self record:@"breakpoints"];
}
- (void)session:(DbgpSession *)session didReceiveStream:(NSString *)type data:(NSString *)data {}
- (void)session:(DbgpSession *)session didLogRaw:(NSString *)line {}
- (void)session:(DbgpSession *)session didWarn:(NSString *)message {
    [self record:[@"warn:" stringByAppendingString:message]];
}
- (void)sessionDidDisconnect:(DbgpSession *)session {
    [self record:@"disconnect"];
}
@end

static void testLoopback(void) {
    NSString *script = [NSTemporaryDirectory()
        stringByAppendingPathComponent:@"dbgp-test-mock.php"];
    [@"<?php\n$greeting='hello';\necho $greeting;\n" writeToFile:script
        atomically:YES encoding:NSUTF8StringEncoding error:NULL];

    TestDriver *driver = [[TestDriver alloc] init];
    driver.scriptPath = script;
    DbgpListener *listener = [[DbgpListener alloc] initWithDelegateQueue:driver.queue];
    listener.delegate = driver;
    NSString *err = nil;
    CHECK([listener startOnPort:0 error:&err], "listener starts on ephemeral port");
    CHECK(listener.port != 0, "listener reports real port");

    MockEngine *engine = [[MockEngine alloc] init];
    engine.fileURI = [PathMapper fileURIForPath:script];
    engine.chunkedInit = YES;              // exercise frame reassembly
    CHECK([engine connectToPort:listener.port], "engine connects");

    CHECK([driver waitForEvent:@"init" timeout:5], "init received (chunked frame)");
    CHECK([driver waitForEvent:@"break" timeout:5], "run → break status");
    CHECK([driver waitForEvent:@"stack" timeout:5], "stack arrived");
    CHECK([driver waitForEvent:@"context" timeout:5], "context arrived");
    CHECK([driver waitForEvent:@"eval" timeout:5], "eval arrived");
    CHECK([driver waitForEvent:@"breakpoints" timeout:5], "breakpoint_list arrived");

    CHECK([engine waitForCommand:@"breakpoint_set" timeout:5], "engine saw breakpoint_set");
    NSString *bpArgs = [engine lastArgsForCommand:@"breakpoint_set"];
    CHECK([bpArgs containsString:@"-t line"] &&
              [bpArgs containsString:[PathMapper fileURIForPath:script]] &&
              [bpArgs containsString:@"-n 3"],
          "breakpoint_set addressed the mapped file URI");

    // model assertions
    CHECK(driver.session.engineInit != nil &&
              [driver.session.engineInit.idekey isEqualToString:@"mocksession"],
          "init idekey parsed");
    CHECK([driver.session.engineInit.filename isEqualToString:script],
          "init fileuri mapped to local script");
    CHECK(driver.lastStack.count == 1 &&
              [driver.lastStack[0].filename isEqualToString:script] &&
              driver.lastStack[0].lineno == 3,
          "stack frame mapped + line parsed");
    CHECK(driver.lastContext.count == 2 &&
              [driver.lastContext[0].data isEqualToString:@"hello"],
          "context property decoded");
    CHECK(driver.lastContext.count == 2 && driver.lastContext[1].children.count == 2,
          "context array children inline");
    CHECK(driver.lastEval.count == 1 &&
              [driver.lastEval[0].data isEqualToString:@"evaluated"],
          "eval result decoded");
    CHECK(driver.lastBreakpoints.count == 1 &&
              driver.lastBreakpoints[0].lineno == 3 &&
              [driver.lastBreakpoints[0].filename isEqualToString:script],
          "breakpoint list mapped back to local path");

    // async property_get completion
    __block NSArray<DbgpProperty *> *gotProps = nil;
    __block BOOL done = NO;
    NSCondition *cond = [[NSCondition alloc] init];
    dispatch_async(driver.queue, ^{
        [driver.session getProperty:@"$greeting"
                         completion:^(NSString *error, NSArray<DbgpProperty *> *props) {
            [cond lock];
            gotProps = props;
            done = YES;
            [cond broadcast];
            [cond unlock];
        }];
    });
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    [cond lock];
    while (!done && [cond waitUntilDate:deadline] && deadline.timeIntervalSinceNow > 0) {}
    [cond unlock];
    CHECK(done && gotProps.count == 1 && [gotProps[0].data isEqualToString:@"propvalue"],
          "property_get completion delivers parsed value");

    // step → second break; then step again → stopped + engine disconnect
    dispatch_async(driver.queue, ^{ [driver.session resume:DbgpRunStepOver]; });
    CHECK([engine waitForCommand:@"step_over" timeout:5], "engine saw step_over");
    dispatch_async(driver.queue, ^{ [driver.session resume:DbgpRunStepInto]; });
    CHECK([driver waitForEvent:@"stopped" timeout:5], "stopped status routed");
    CHECK([driver waitForEvent:@"disconnect" timeout:5], "disconnect delivered");

    [listener stop];
    [[NSFileManager defaultManager] removeItemAtPath:script error:NULL];
}

int main(void) {
    @autoreleasepool {
        testPathMapper();
        testConfig();
        testBreakpointArgs();
        testPropertyParse();
        testLoopback();
        printf("RESULT: %s (%d pass, %d fail)\n",
               g_fail ? "FAILURES" : "ALL PASS", g_pass, g_fail);
    }
    return g_fail;
}

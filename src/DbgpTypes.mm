// dbgpPlugin.macos — DbgpTypes.mm: value types + dbgp.ini round-trip.
// Ini format is byte-compatible with the Windows plugin's dbgp.ini
// ([Mapping] MapN=server;idekey;remote;local, [Misc], [Features]).

#import "DbgpTypes.h"

@implementation DbgpInit
- (instancetype)init {
    if ((self = [super init])) {
        _filename = @""; _language = @""; _appid = @""; _idekey = @""; _server = @"";
    }
    return self;
}
@end

@implementation DbgpStackFrame
- (instancetype)init {
    if ((self = [super init])) { _stackType = @""; _filename = @""; _where = @""; }
    return self;
}
@end

@implementation DbgpProperty
- (instancetype)init {
    if ((self = [super init])) {
        _name = @""; _fullname = @""; _dataType = @""; _className = @"";
        _size = @""; _numChildren = @""; _data = @"";
    }
    return self;
}
- (NSString *)displayValue {
    if ([_dataType isEqualToString:@"object"]) return _className;
    return _data;
}
@end

@implementation DbgpBreakpoint
- (instancetype)init {
    if ((self = [super init])) {
        _bpId = @""; _filename = @""; _functionName = @""; _className = @"";
        _hitCondition = @">="; _exceptionName = @""; _expression = @"";
        _enabled = YES;
    }
    return self;
}
- (NSString *)typeString {
    switch (self.type) {
        case DbgpBreakpointLine:        return @"line";
        case DbgpBreakpointCall:        return @"call";
        case DbgpBreakpointReturn:      return @"return";
        case DbgpBreakpointException:   return @"exception";
        case DbgpBreakpointConditional: return @"conditional";
        case DbgpBreakpointWatch:       return @"watch";
    }
    return @"line";
}
+ (DbgpBreakpointType)typeFromString:(NSString *)s {
    if ([s isEqualToString:@"call"]) return DbgpBreakpointCall;
    if ([s isEqualToString:@"return"]) return DbgpBreakpointReturn;
    if ([s isEqualToString:@"exception"]) return DbgpBreakpointException;
    if ([s isEqualToString:@"conditional"]) return DbgpBreakpointConditional;
    if ([s isEqualToString:@"watch"]) return DbgpBreakpointWatch;
    return DbgpBreakpointLine;
}
- (NSString *)setArgsWithRemotePath:(NSString *)remotePath {
    // Mirrors TDbgpWinSocket.SetBreakpoint(bp) argument building.
    NSMutableString *cmd = [NSMutableString string];
    switch (self.type) {
        case DbgpBreakpointLine:        [cmd appendString:@"-t line"]; break;
        case DbgpBreakpointCall:        [cmd appendString:@"-t call"]; break;
        case DbgpBreakpointReturn:      [cmd appendString:@"-t return"]; break;
        case DbgpBreakpointException:   [cmd appendString:@"-t exception"]; break;
        case DbgpBreakpointConditional: [cmd appendString:@"-t conditional"]; break;
        case DbgpBreakpointWatch:       [cmd appendString:@"-t watch"]; break;
    }
    if (remotePath.length) {
        [cmd appendFormat:@" -f %@", remotePath];
        [cmd appendFormat:@" -n %ld", (long)self.lineno];
    }
    [cmd appendString:self.enabled ? @" -s enabled" : @" -s disabled"];
    if (self.functionName.length) [cmd appendFormat:@" -m %@", self.functionName];
    if (self.className.length)    [cmd appendFormat:@" -a %@", self.className];
    if (self.temporary)           [cmd appendString:@" -r 1"];
    [cmd appendFormat:@" -h %ld -o %@", (long)self.hitValue, self.hitCondition];
    if (self.exceptionName.length) [cmd appendFormat:@" -x %@", self.exceptionName];
    return cmd;
}
@end

// ── dbgp.ini ────────────────────────────────────────────────────────────────

@implementation DbgpConfig

- (instancetype)init {
    if ((self = [super init])) {
        _maps = [NSMutableArray array];
        _refreshLocal = NO;
        _refreshGlobal = NO;
        _useSource = NO;
        _localSetup = YES;      // Windows default local_setup=1
        _startClosed = NO;
        _breakFirstLine = NO;
        _maxDepth = 3;
        _maxChildren = 15;
        _maxData = 512;
        _listenPort = 9003;
    }
    return self;
}

+ (instancetype)configFromIniFile:(NSString *)path {
    DbgpConfig *c = [[DbgpConfig alloc] init];
    NSString *text = [NSString stringWithContentsOfFile:path
                                               encoding:NSUTF8StringEncoding
                                                  error:NULL];
    if (!text) return c;

    NSString *section = @"";
    for (NSString *rawLine in [text componentsSeparatedByString:@"\n"]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:
                            NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (line.length == 0 || [line hasPrefix:@";"] || [line hasPrefix:@"#"]) continue;
        if ([line hasPrefix:@"["] && [line hasSuffix:@"]"]) {
            section = [line substringWithRange:NSMakeRange(1, line.length - 2)];
            continue;
        }
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *key = [[line substringToIndex:eq.location] stringByTrimmingCharactersInSet:
                            NSCharacterSet.whitespaceCharacterSet];
        NSString *val = [[line substringFromIndex:eq.location + 1] stringByTrimmingCharactersInSet:
                            NSCharacterSet.whitespaceCharacterSet];

        if ([section isEqualToString:@"Mapping"]) {
            // server;idekey;remotePrefix;localPrefix — pad to 4 fields.
            NSMutableArray *parts =
                [[val componentsSeparatedByString:@";"] mutableCopy];
            while (parts.count < 4) [parts addObject:@""];
            [c.maps addObject:[parts subarrayWithRange:NSMakeRange(0, 4)]];
        } else if ([section isEqualToString:@"Misc"]) {
            if ([key isEqualToString:@"refresh_local"])    c.refreshLocal   = [val isEqualToString:@"1"];
            else if ([key isEqualToString:@"refresh_global"]) c.refreshGlobal = [val isEqualToString:@"1"];
            else if ([key isEqualToString:@"use_source"])   c.useSource      = [val isEqualToString:@"1"];
            else if ([key isEqualToString:@"start_closed"]) c.startClosed    = [val isEqualToString:@"1"];
            else if ([key isEqualToString:@"break_first_line"]) c.breakFirstLine = [val isEqualToString:@"1"];
            else if ([key isEqualToString:@"local_setup"])  c.localSetup     = [val isEqualToString:@"1"];
            else if ([key isEqualToString:@"listen_port"])  c.listenPort     = val.integerValue ?: 9003;
        } else if ([section isEqualToString:@"Features"]) {
            if ([key isEqualToString:@"max_depth"])         c.maxDepth    = val.integerValue ?: 3;
            else if ([key isEqualToString:@"max_children"]) c.maxChildren = val.integerValue ?: 15;
            else if ([key isEqualToString:@"max_data"])     c.maxData     = val.integerValue ?: 512;
        }
    }
    return c;
}

- (BOOL)writeToIniFile:(NSString *)path {
    NSMutableString *out = [NSMutableString string];
    [out appendString:@"[Mapping]\n"];
    NSUInteger n = 0;
    for (NSArray<NSString *> *m in self.maps) {
        if (m.count < 4) continue;
        BOOL empty = YES;
        for (NSString *f in m) if (f.length) { empty = NO; break; }
        if (empty) continue;
        [out appendFormat:@"Map%lu=%@;%@;%@;%@\n", (unsigned long)n++,
                          m[0], m[1], m[2], m[3]];
    }
    [out appendFormat:@"[Misc]\n"
                      @"refresh_local=%d\nrefresh_global=%d\nuse_source=%d\n"
                      @"start_closed=%d\nbreak_first_line=%d\nlocal_setup=%d\n"
                      @"listen_port=%ld\n",
                      self.refreshLocal, self.refreshGlobal, self.useSource,
                      self.startClosed, self.breakFirstLine, self.localSetup,
                      (long)self.listenPort];
    [out appendFormat:@"[Features]\nmax_depth=%ld\nmax_children=%ld\nmax_data=%ld\n",
                      (long)self.maxDepth, (long)self.maxChildren, (long)self.maxData];

    [[NSFileManager defaultManager]
        createDirectoryAtPath:path.stringByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:nil error:NULL];
    return [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

@end

// dbgpPlugin.macos — DbgpSession.mm. See DbgpSession.h.
// Socket I/O runs on a shared serial "net" queue; parsing and all delegate
// callbacks hop to the delegate queue. XML is parsed with NSXMLDocument from
// the raw frame bytes (honouring the declared encoding — Xdebug often sends
// iso-8859-1), reading elements from rootElement, never by child index (the
// Windows code's ChildNodes[1] was an MSXML artifact that counted the
// <?xml?> declaration as child 0).

#import "DbgpSession.h"

#include <sys/socket.h>
#include <unistd.h>
#include <string>
#include <sys/stat.h>

static dispatch_queue_t dbgpNetQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("org.nextpadplusplus.dbgp.net", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static NSString *attr(NSXMLElement *el, NSString *name) {
    return [el attributeForName:name].stringValue ?: @"";
}

static NSString *decode64(NSString *s) {
    NSData *d = [[NSData alloc] initWithBase64EncodedString:s
                   options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (!d) return s;
    NSString *out = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (!out)  // binary / non-UTF-8 payload: show it latin1-decoded rather than drop it
        out = [[NSString alloc] initWithData:d encoding:NSISOLatin1StringEncoding];
    return out ?: @"";
}

/// Text content of an element (first text/CDATA children, concatenated).
static NSString *elementText(NSXMLElement *el) {
    NSMutableString *s = [NSMutableString string];
    for (NSXMLNode *child in el.children) {
        if (child.kind == NSXMLTextKind) [s appendString:child.stringValue ?: @""];
    }
    return s;
}

@implementation DbgpSession {
    int _fd;
    NSString *_peer;
    dispatch_queue_t _delegateQueue;
    dispatch_source_t _readSource;
    std::string _buffer;                 // net-queue only
    NSInteger _transId;                  // delegate-queue only
    NSString *_lastEval;
    NSString *_lastSourceRequest;
    NSMutableDictionary<NSString *, DbgpResponseBlock> *_completions;
    BOOL _closed;
    NSMutableArray<DbgpStackFrame *> *_stack;
    DbgpInit *_engineInit;
    PathMapper *_mapper;
}

- (instancetype)initWithSocket:(int)fd
                          peer:(NSString *)peer
                 delegateQueue:(dispatch_queue_t)delegateQueue {
    if ((self = [super init])) {
        _fd = fd;
        _peer = [peer copy] ?: @"";
        _delegateQueue = delegateQueue ?: dispatch_get_main_queue();
        _transId = 1;
        _lastEval = @"";
        _lastSourceRequest = @"";
        _completions = [NSMutableDictionary dictionary];
        _stack = [NSMutableArray array];
        _engineInit = [[DbgpInit alloc] init];
        _mapper = [[PathMapper alloc] init];
        _state = DbgpStateStopped;
        int one = 1;
        setsockopt(_fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    }
    return self;
}

- (DbgpInit *)engineInit { return _engineInit; }
- (PathMapper *)mapper { return _mapper; }
- (NSArray<DbgpStackFrame *> *)stack { return _stack; }
- (BOOL)connected { return !_closed; }

- (void)start {
    __weak DbgpSession *weakSelf = self;
    _readSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)_fd, 0,
                                         dbgpNetQueue());
    int fd = _fd;
    dispatch_source_set_event_handler(_readSource, ^{
        DbgpSession *self2 = weakSelf;
        if (!self2) return;
        char buf[16384];
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n <= 0) {
            [self2 netDidClose];
            return;
        }
        [self2 netAppendBytes:buf length:(size_t)n];
    });
    dispatch_source_set_cancel_handler(_readSource, ^{ close(fd); });
    dispatch_resume(_readSource);
}

- (void)close {
    if (_closed) return;
    _closed = YES;
    dispatch_source_t src = _readSource;
    _readSource = nil;
    if (src) dispatch_source_cancel(src);     // cancel handler closes the fd
    // Source-fetched temp files: make writable again (Windows parity) so the
    // user can save over them; files are left on disk.
    for (NSString *f in [_mapper allSourceTempFiles])
        chmod(f.fileSystemRepresentation, 0644);
    id<DbgpSessionDelegate> d = self.delegate;
    dispatch_async(_delegateQueue, ^{ [d sessionDidDisconnect:self]; });
}

// net queue: EOF / error
- (void)netDidClose {
    dispatch_async(_delegateQueue, ^{ [self close]; });
}

// ── framing (net queue) ─────────────────────────────────────────────────────

- (void)netAppendBytes:(const char *)bytes length:(size_t)len {
    _buffer.append(bytes, len);
    // Extract complete "<len>\0<xml>\0" frames.
    for (;;) {
        size_t z1 = _buffer.find('\0');
        if (z1 == std::string::npos) return;
        long frameLen = strtol(_buffer.c_str(), NULL, 10);
        if (frameLen < 0) frameLen = 0;
        size_t need = z1 + 1 + (size_t)frameLen + 1;
        if (_buffer.size() < need) return;
        NSData *xml = [NSData dataWithBytes:_buffer.data() + z1 + 1
                                     length:(NSUInteger)frameLen];
        _buffer.erase(0, need);
        dispatch_async(_delegateQueue, ^{ [self processFrame:xml]; });
    }
}

// ── outgoing (API on delegate queue; I/O on net queue) ─────────────────────

- (void)netSendBytes:(NSData *)data {
    int fd = _fd;
    dispatch_async(dbgpNetQueue(), ^{
        const char *p = (const char *)data.bytes;
        size_t left = data.length;
        while (left > 0) {
            ssize_t n = send(fd, p, left, 0);
            if (n <= 0) break;
            p += n;
            left -= (size_t)n;
        }
    });
}

- (NSInteger)sendCommand:(NSString *)cmd
                    args:(NSString *)args
                    data:(NSString *)data
              completion:(DbgpResponseBlock)completion {
    if (_closed) {
        if (completion)
            dispatch_async(_delegateQueue, ^{ completion(nil, @"not connected"); });
        return -1;
    }
    NSInteger txid = _transId++;
    NSMutableString *d = [NSMutableString stringWithFormat:@"%@ -i %ld", cmd, (long)txid];
    if (args.length) [d appendFormat:@" %@", args];
    if (data.length) {
        NSString *b64 = [[data dataUsingEncoding:NSUTF8StringEncoding]
                            base64EncodedStringWithOptions:0];
        [d appendFormat:@" -- %@", b64];
    }
    if (completion) _completions[[@(txid) stringValue]] = [completion copy];

    NSMutableData *wire = [[d dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    [wire appendBytes:"\0" length:1];
    [self netSendBytes:wire];
    [self log:[NSString stringWithFormat:@"Send: %@", d]];
    return txid;
}

- (void)sendRawUserCommand:(NSString *)line {
    NSMutableData *wire = [[line dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    [wire appendBytes:"\0" length:1];
    [self netSendBytes:wire];
    [self log:[NSString stringWithFormat:@"User: %@", line]];
}

// ── convenience commands ────────────────────────────────────────────────────

- (void)resume:(DbgpRun)run {
    NSString *cmd = nil;
    switch (run) {
        case DbgpRunRun:      cmd = @"run"; break;
        case DbgpRunStepInto: cmd = @"step_into"; break;
        case DbgpRunStepOver: cmd = @"step_over"; break;
        case DbgpRunStepOut:  cmd = @"step_out"; break;
        case DbgpRunStop:     cmd = @"stop"; break;
    }
    _state = DbgpStateRunning;
    [self sendCommand:cmd args:nil data:nil completion:nil];
}

- (void)getStack { [self sendCommand:@"stack_get" args:nil data:nil completion:nil]; }
- (void)getContext:(NSInteger)context {
    [self sendCommand:@"context_get"
                 args:[NSString stringWithFormat:@"-c %ld", (long)context]
                 data:nil completion:nil];
}
- (void)getContext:(NSInteger)context depth:(NSInteger)depth {
    [self sendCommand:@"context_get"
                 args:[NSString stringWithFormat:@"-c %ld -d %ld", (long)context, (long)depth]
                 data:nil completion:nil];
}
- (void)getBreakpoints { [self sendCommand:@"breakpoint_list" args:nil data:nil completion:nil]; }
- (void)sendEval:(NSString *)expression {
    _lastEval = [expression copy] ?: @"";
    [self sendCommand:@"eval" args:nil data:expression completion:nil];
}
- (void)setFeature:(NSString *)name value:(NSString *)value {
    [self sendCommand:@"feature_set"
                 args:[NSString stringWithFormat:@"-n %@ -v %@", name, value]
                 data:nil completion:nil];
}
- (void)setBreakpoint:(DbgpBreakpoint *)bp {
    NSString *remote = @"";
    if (bp.filename.length) {
        remote = [_mapper mapLocalToRemote:bp.filename];
        if (remote.length == 0) {
            [self warn:[NSString stringWithFormat:@"Unable to map filename: %@ "
                        @"(ip: %@ idekey: %@)", bp.filename,
                        _engineInit.server, _engineInit.idekey]];
            return;   // do not map (Windows parity)
        }
    }
    [self sendCommand:@"breakpoint_set"
                 args:[bp setArgsWithRemotePath:remote]
                 data:bp.expression.length ? bp.expression : nil
           completion:nil];
}
- (void)setLineBreakpointAtFile:(NSString *)localPath line:(NSInteger)line {
    NSString *remote = [_mapper mapLocalToRemote:localPath];
    if (remote.length == 0) return;
    [self sendCommand:@"breakpoint_set"
                 args:[NSString stringWithFormat:@"-t line -f %@ -n %ld", remote, (long)line]
                 data:nil completion:nil];
}
- (void)removeBreakpoint:(DbgpBreakpoint *)bp {
    [self sendCommand:@"breakpoint_remove"
                 args:[NSString stringWithFormat:@"-d %@", bp.bpId]
                 data:nil completion:nil];
}
- (void)updateBreakpoint:(DbgpBreakpoint *)bp {
    NSString *args = [NSString stringWithFormat:@"-d %@ -s %@ -n %ld -h %ld -o %@",
        bp.bpId, bp.enabled ? @"enabled" : @"disabled",
        (long)bp.lineno, (long)bp.hitValue, bp.hitCondition];
    [self sendCommand:@"breakpoint_update" args:args data:nil completion:nil];
}

- (void)getProperty:(NSString *)fullname
         completion:(void (^)(NSString *, NSArray<DbgpProperty *> *))completion {
    NSString *lastEval = _lastEval;
    [self sendCommand:@"property_get"
                 args:[NSString stringWithFormat:@"-n %@", fullname]
                 data:nil
           completion:^(NSXMLElement *response, NSString *errorMessage) {
        if (!response || errorMessage) {
            completion(errorMessage ?: @"no response", @[]);
            return;
        }
        NSArray<DbgpProperty *> *props =
            [DbgpSession propertiesFromElement:response parentItem:nil lastEval:lastEval];
        // Compensate for a missing fullname on the root item (Windows parity).
        if (props.count && props[0].fullname.length == 0) props[0].fullname = fullname;
        completion(nil, props);
    }];
}

- (void)requestSource:(NSString *)remoteURI {
    _lastSourceRequest = [remoteURI copy];
    [self sendCommand:@"source"
                 args:[NSString stringWithFormat:@"-f %@", remoteURI]
                 data:nil completion:nil];
}

// ── incoming (delegate queue) ───────────────────────────────────────────────

- (void)processFrame:(NSData *)xmlData {
    NSString *pretty = [[NSString alloc] initWithData:xmlData encoding:NSUTF8StringEncoding]
        ?: [[NSString alloc] initWithData:xmlData encoding:NSISOLatin1StringEncoding]
        ?: @"<binary>";
    [self log:[NSString stringWithFormat:@"Recv: %@", pretty]];

    NSError *err = nil;
    NSXMLDocument *doc = [[NSXMLDocument alloc] initWithData:xmlData options:0 error:&err];
    NSXMLElement *root = doc.rootElement;
    if (!root) {
        [self log:[NSString stringWithFormat:@"XML parse error: %@",
                   err.localizedDescription ?: @"unknown"]];
        return;
    }
    NSString *kind = root.localName ?: root.name;

    if ([kind isEqualToString:@"init"]) {
        [self processInit:root];
    } else if ([kind isEqualToString:@"response"]) {
        [self processResponse:root];
    } else if ([kind isEqualToString:@"stream"]) {
        NSString *type = attr(root, @"type");
        NSString *data = elementText(root);
        if ([attr(root, @"encoding") isEqualToString:@"base64"]) data = decode64(data);
        [self.delegate session:self didReceiveStream:type data:data];
    }
    // "notify" is accepted and ignored (Windows parity).
}

- (void)processInit:(NSXMLElement *)root {
    _state = DbgpStateStarting;
    _engineInit.language = attr(root, @"language");
    _engineInit.appid = attr(root, @"appid");
    _engineInit.idekey = attr(root, @"idekey");
    _engineInit.server = attr(root, @"proxied");
    if (_engineInit.server.length == 0) _engineInit.server = _peer;

    _mapper.server = _engineInit.server;
    _mapper.ideKey = _engineInit.idekey;

    BOOL needsSource = NO;
    NSString *warning = nil;
    _engineInit.filename = [_mapper mapRemoteToLocal:attr(root, @"fileuri")
                                       needsSource:&needsSource
                                           warning:&warning];
    if (warning) [self warn:warning];
    if (needsSource) [self requestSource:attr(root, @"fileuri")];

    [self.delegate sessionDidInit:self];
}

/// DBGp error codes that are expected in normal operation (Windows parity:
/// CheckForError ignores 200,202,203,205,300).
- (BOOL)reportError:(NSXMLElement *)errorEl ofResponse:(NSXMLElement *)response {
    NSInteger code = attr(errorEl, @"code").integerValue;
    if (code == 200 || code == 202 || code == 203 || code == 205 || code == 300)
        return NO;
    NSString *msg = @"";
    for (NSXMLElement *child in errorEl.children) {
        if (child.kind == NSXMLElementKind &&
            [(child.localName ?: child.name) isEqualToString:@"message"]) {
            msg = elementText((NSXMLElement *)child);
            break;
        }
    }
    [self warn:[NSString stringWithFormat:
        @"DBGP Error\nCommand: %@\nTransaction: %@\nError (%ld): \"%@\"",
        attr(response, @"command"), attr(response, @"transaction_id"), (long)code, msg]];
    return YES;
}

- (void)processResponse:(NSXMLElement *)root {
    NSString *cmd = attr(root, @"command");
    NSString *txid = attr(root, @"transaction_id");

    NSXMLElement *errorEl = nil;
    for (NSXMLNode *child in root.children) {
        if (child.kind == NSXMLElementKind &&
            [(child.localName ?: child.name) isEqualToString:@"error"]) {
            errorEl = (NSXMLElement *)child;
            break;
        }
    }

    DbgpResponseBlock completion = _completions[txid];
    if (completion) {
        [_completions removeObjectForKey:txid];
        NSString *errMsg = nil;
        if (errorEl) {
            errMsg = [NSString stringWithFormat:@"Error (%@)", attr(errorEl, @"code")];
            [self reportError:errorEl ofResponse:root];
        }
        completion(root, errMsg);
        return;
    }

    if (errorEl) {
        [self reportError:errorEl ofResponse:root];
        return;
    }

    if ([cmd isEqualToString:@"stack_get"])            [self processStack:root];
    else if ([cmd isEqualToString:@"eval"])            [self processEval:root];
    else if ([cmd isEqualToString:@"context_get"])     [self processContext:root];
    else if ([cmd isEqualToString:@"breakpoint_list"]) [self processBreakpointList:root];
    else if ([cmd isEqualToString:@"source"])          [self processSource:root];
    else if ([cmd isEqualToString:@"breakpoint_set"] ||
             [cmd isEqualToString:@"breakpoint_remove"] ||
             [cmd isEqualToString:@"breakpoint_update"] ||
             [cmd isEqualToString:@"property_get"] ||
             [cmd isEqualToString:@"feature_get"] ||
             [cmd isEqualToString:@"feature_set"]) {
        // acknowledged; nothing to route (Windows parity)
    } else {
        [self processStatus:root];   // run / step_* / stop / unknown
    }
    // run/step responses also carry status; make sure it is honoured even
    // though they were routed above only via the else branch.
}

- (void)processStatus:(NSXMLElement *)root {
    NSString *status = attr(root, @"status");
    if ([status isEqualToString:@"break"]) {
        _state = DbgpStateBreak;
        [self.delegate session:self didChangeState:_state stopped:NO];
    } else if ([status isEqualToString:@"stopped"]) {
        _state = DbgpStateStopped;
        [self.delegate session:self didChangeState:_state stopped:YES];
    } else if ([status isEqualToString:@"stopping"]) {
        _state = DbgpStateStopping;
        [self.delegate session:self didChangeState:_state stopped:YES];
    }
}

- (void)processStack:(NSXMLElement *)root {
    NSMutableArray<DbgpStackFrame *> *stack = [NSMutableArray array];
    for (NSXMLNode *child in root.children) {
        if (child.kind != NSXMLElementKind) continue;
        NSXMLElement *el = (NSXMLElement *)child;
        if (![(el.localName ?: el.name) isEqualToString:@"stack"]) continue;
        DbgpStackFrame *f = [[DbgpStackFrame alloc] init];
        f.level = attr(el, @"level").integerValue;
        f.stackType = attr(el, @"type");
        BOOL needsSource = NO;
        NSString *warning = nil;
        f.filename = [_mapper mapRemoteToLocal:attr(el, @"filename")
                                   needsSource:&needsSource
                                       warning:&warning];
        if (warning) [self warn:warning];
        if (needsSource) [self requestSource:attr(el, @"filename")];
        f.lineno = attr(el, @"lineno").integerValue;
        f.where = attr(el, @"where");
        [stack addObject:f];
    }
    _stack = stack;
    [self.delegate session:self didReceiveStack:stack];
}

- (void)processEval:(NSXMLElement *)root {
    NSArray<DbgpProperty *> *props =
        [DbgpSession propertiesFromElement:root parentItem:nil lastEval:_lastEval];
    if (props.count && _lastEval.length) props[0].fullname = _lastEval;
    [self.delegate session:self didReceiveEval:props];
}

- (void)processContext:(NSXMLElement *)root {
    NSInteger ctx = attr(root, @"context").integerValue;
    NSArray<DbgpProperty *> *props =
        [DbgpSession propertiesFromElement:root parentItem:nil lastEval:_lastEval];
    [self.delegate session:self didReceiveContext:ctx properties:props];
}

- (void)processBreakpointList:(NSXMLElement *)root {
    NSMutableArray<DbgpBreakpoint *> *bps = [NSMutableArray array];
    for (NSXMLNode *child in root.children) {
        if (child.kind != NSXMLElementKind) continue;
        NSXMLElement *el = (NSXMLElement *)child;
        if (![(el.localName ?: el.name) isEqualToString:@"breakpoint"]) continue;
        DbgpBreakpoint *bp = [[DbgpBreakpoint alloc] init];
        bp.bpId = attr(el, @"id");
        bp.type = [DbgpBreakpoint typeFromString:attr(el, @"type")];
        NSString *fileuri = attr(el, @"filename");
        if (fileuri.length) {
            BOOL needsSource = NO;
            bp.filename = [_mapper mapRemoteToLocal:fileuri
                                        needsSource:&needsSource
                                            warning:NULL];
        }
        bp.lineno = attr(el, @"lineno").integerValue;
        NSString *state = attr(el, @"state");
        bp.enabled = ![state isEqualToString:@"disabled"];
        bp.temporary = [state isEqualToString:@"temporary"];
        bp.functionName = attr(el, @"function");
        bp.className = attr(el, @"class");
        bp.hitCount = attr(el, @"hit_count").integerValue;
        bp.hitValue = attr(el, @"hit_value").integerValue;
        bp.hitCondition = attr(el, @"hit_condition").length ?
                              attr(el, @"hit_condition") : @">=";
        bp.exceptionName = attr(el, @"exception");
        for (NSXMLNode *sub in el.children) {
            if (sub.kind == NSXMLElementKind &&
                [((NSXMLElement *)sub).name isEqualToString:@"expression"])
                bp.expression = elementText((NSXMLElement *)sub);
        }
        [bps addObject:bp];
    }
    [self.delegate session:self didReceiveBreakpoints:bps];
}

- (void)processSource:(NSXMLElement *)root {
    if (_lastSourceRequest.length == 0) return;
    NSString *content = elementText(root);
    if ([attr(root, @"encoding") isEqualToString:@"base64"]) content = decode64(content);
    if ([_lastSourceRequest.lowercaseString hasPrefix:@"dbgp:"])
        content = [self phpUnescape:content];

    BOOL needsSource = NO;
    NSString *local = [_mapper mapRemoteToLocal:_lastSourceRequest
                                    needsSource:&needsSource
                                        warning:NULL];
    _lastSourceRequest = @"";

    // Skip rewrite when unchanged (Windows parity).
    NSString *old = [NSString stringWithContentsOfFile:local
                                              encoding:NSUTF8StringEncoding
                                                 error:NULL];
    if (old && [old isEqualToString:content]) return;
    chmod(local.fileSystemRepresentation, 0644);
    [content writeToFile:local atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    chmod(local.fileSystemRepresentation, 0444);   // engine's copy is read-only
}

- (NSString *)phpUnescape:(NSString *)s {
    NSMutableString *r = [NSMutableString string];
    BOOL esc = NO;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (esc) {
            if (c == 'n') [r appendString:@"\n"];
            else if (c == 'r') [r appendString:@"\r"];
            else if (c == '\\') [r appendString:@"\\"];
            else { [r appendFormat:@"\\%C", c]; }
            esc = NO;
        } else if (c == '\\') {
            esc = YES;
        } else {
            [r appendFormat:@"%C", c];
        }
    }
    return r;
}

+ (NSArray<DbgpProperty *> *)propertiesFromElement:(NSXMLElement *)parent
                                        parentItem:(DbgpProperty *)parentItem
                                          lastEval:(NSString *)lastEval {
    NSMutableArray<DbgpProperty *> *list = [NSMutableArray array];
    for (NSXMLNode *child in parent.children) {
        if (child.kind != NSXMLElementKind) continue;
        NSXMLElement *el = (NSXMLElement *)child;
        if (![(el.localName ?: el.name) isEqualToString:@"property"]) continue;

        DbgpProperty *p = [[DbgpProperty alloc] init];
        p.name = attr(el, @"name").length ? attr(el, @"name") : @"?";
        p.fullname = attr(el, @"fullname");
        p.dataType = attr(el, @"type");
        p.className = attr(el, @"classname");
        p.constant = [attr(el, @"constant") isEqualToString:@"1"];
        p.hasChildren = [attr(el, @"children") isEqualToString:@"1"];
        p.size = attr(el, @"size");
        p.numChildren = attr(el, @"numchildren");

        // Compensate for missing fullname (Windows parity).
        if (p.fullname.length == 0 && parentItem) {
            if ([parentItem.dataType isEqualToString:@"array"])
                p.fullname = [NSString stringWithFormat:@"%@[\"%@\"]",
                                 parentItem.fullname, p.name];
            else if ([parentItem.dataType isEqualToString:@"object"])
                p.fullname = [NSString stringWithFormat:@"%@->%@",
                                 parentItem.fullname, p.name];
        } else if (p.fullname.length == 0 && lastEval.length && [lastEval hasPrefix:@"$"]) {
            p.fullname = lastEval;
        }

        NSString *text = elementText(el);
        if (text.length) {
            p.data = [attr(el, @"encoding") isEqualToString:@"base64"]
                         ? decode64(text) : text;
        }

        if (p.hasChildren) {
            NSArray<DbgpProperty *> *kids =
                [self propertiesFromElement:el parentItem:p lastEval:lastEval];
            if (kids.count) p.children = [kids mutableCopy];
            // else: children = nil → lazy fetch via property_get on expand
        }
        [list addObject:p];
    }
    return list;
}

// ── misc ────────────────────────────────────────────────────────────────────

- (void)log:(NSString *)line {
    id<DbgpSessionDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(session:didLogRaw:)])
        [d session:self didLogRaw:line];
}
- (void)warn:(NSString *)msg {
    id<DbgpSessionDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(session:didWarn:)])
        [d session:self didWarn:msg];
}

@end

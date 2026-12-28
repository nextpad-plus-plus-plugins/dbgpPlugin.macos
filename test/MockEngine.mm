// dbgpPlugin.macos — MockEngine.mm. See header.

#import "MockEngine.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
#include <string>

static NSString *b64(NSString *s) {
    return [[s dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
}

@implementation MockEngine {
    int _fd;
    dispatch_queue_t _queue;
    dispatch_source_t _readSource;
    std::string _buffer;
    NSMutableArray<NSString *> *_received;      // command names (synchronized)
    NSMutableDictionary<NSString *, NSString *> *_lastArgs;
    NSMutableArray<NSDictionary *> *_breakpoints;
    NSInteger _nextBpId;
    NSInteger _runCount;
    NSCondition *_cond;
}

- (instancetype)init {
    if ((self = [super init])) {
        _fd = -1;
        _queue = dispatch_queue_create("mock.engine", DISPATCH_QUEUE_SERIAL);
        _received = [NSMutableArray array];
        _lastArgs = [NSMutableDictionary dictionary];
        _breakpoints = [NSMutableArray array];
        _nextBpId = 27980001;
        _cond = [[NSCondition alloc] init];
        _fileURI = @"file:///tmp/mock.php";
        _ideKey = @"mocksession";
        _breakLine = 3;
    }
    return self;
}

- (NSArray<NSString *> *)receivedCommands {
    [_cond lock];
    NSArray *r = [_received copy];
    [_cond unlock];
    return r;
}

- (BOOL)connectToPort:(uint16_t)port {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return NO;
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    _fd = fd;

    __weak MockEngine *weakSelf = self;
    _readSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, _queue);
    dispatch_source_set_event_handler(_readSource, ^{
        MockEngine *self2 = weakSelf;
        if (!self2) return;
        char buf[8192];
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n <= 0) { [self2 engineClosed]; return; }
        [self2 consume:buf length:(size_t)n];
    });
    dispatch_source_set_cancel_handler(_readSource, ^{ close(fd); });
    dispatch_resume(_readSource);

    // <init> — optionally split across two TCP segments to test reassembly.
    NSString *init = [NSString stringWithFormat:
        @"<?xml version=\"1.0\" encoding=\"iso-8859-1\"?>\n"
        @"<init fileuri=\"%@\" language=\"PHP\" protocol_version=\"1.0\" "
        @"appid=\"4242\" idekey=\"%@\"><engine version=\"3.2.0\">"
        @"<![CDATA[Xdebug]]></engine></init>", _fileURI, _ideKey];
    [self sendFrame:init split:self.chunkedInit];
    return YES;
}

- (void)disconnect {
    dispatch_source_t s = _readSource;
    _readSource = nil;
    if (s) dispatch_source_cancel(s);
}

- (void)engineClosed {
    [self disconnect];
    if (self.onClosed) self.onClosed();
}

- (void)sendFrame:(NSString *)xml split:(BOOL)split {
    NSData *payload = [xml dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableData *wire = [NSMutableData data];
    NSString *len = [NSString stringWithFormat:@"%lu", (unsigned long)payload.length];
    [wire appendData:[len dataUsingEncoding:NSUTF8StringEncoding]];
    [wire appendBytes:"\0" length:1];
    [wire appendData:payload];
    [wire appendBytes:"\0" length:1];
    int fd = _fd;
    dispatch_async(_queue, ^{
        const char *p = (const char *)wire.bytes;
        size_t total = wire.length;
        size_t first = split ? total / 2 : total;
        send(fd, p, first, 0);
        if (split) {
            usleep(30000);
            send(fd, p + first, total - first, 0);
        }
    });
}

// queue: parse NUL-terminated commands
- (void)consume:(const char *)bytes length:(size_t)len {
    _buffer.append(bytes, len);
    for (;;) {
        size_t z = _buffer.find('\0');
        if (z == std::string::npos) return;
        std::string cmdline = _buffer.substr(0, z);
        _buffer.erase(0, z + 1);
        NSString *line = [NSString stringWithUTF8String:cmdline.c_str()] ?: @"";
        [self handleCommandLine:line];
    }
}

- (void)handleCommandLine:(NSString *)line {
    NSArray<NSString *> *parts = [line componentsSeparatedByString:@" "];
    if (parts.count == 0) return;
    NSString *cmd = parts[0];
    NSString *txid = @"0";
    for (NSUInteger i = 1; i + 1 < parts.count; i++)
        if ([parts[i] isEqualToString:@"-i"]) { txid = parts[i + 1]; break; }
    NSString *args = parts.count > 1
        ? [[parts subarrayWithRange:NSMakeRange(1, parts.count - 1)]
              componentsJoinedByString:@" "] : @"";

    [_cond lock];
    [_received addObject:cmd];
    _lastArgs[cmd] = args;
    [_cond broadcast];
    [_cond unlock];

    NSString *(^resp)(NSString *) = ^NSString *(NSString *body) {
        return [NSString stringWithFormat:
            @"<?xml version=\"1.0\" encoding=\"iso-8859-1\"?>\n"
            @"<response xmlns=\"urn:debugger_protocol_v1\" command=\"%@\" "
            @"transaction_id=\"%@\"%@", cmd, txid, body];
    };

    if ([cmd isEqualToString:@"feature_set"]) {
        [self sendFrame:resp(@" feature=\"x\" success=\"1\"></response>") split:NO];
    } else if ([cmd isEqualToString:@"feature_get"]) {
        [self sendFrame:resp(@" feature_name=\"x\" supported=\"1\">1</response>") split:NO];
    } else if ([cmd isEqualToString:@"breakpoint_set"]) {
        NSString *bpId = [@(_nextBpId++) stringValue];
        // Record -f and -n so breakpoint_list can echo them back faithfully.
        NSString *file = self.fileURI;
        NSString *line = [@(self.breakLine) stringValue];
        NSArray<NSString *> *toks = [args componentsSeparatedByString:@" "];
        for (NSUInteger i = 0; i + 1 < toks.count; i++) {
            if ([toks[i] isEqualToString:@"-f"]) file = toks[i + 1];
            if ([toks[i] isEqualToString:@"-n"]) line = toks[i + 1];
        }
        [_breakpoints addObject:@{@"id": bpId, @"file": file, @"line": line}];
        [self sendFrame:resp([NSString stringWithFormat:
            @" id=\"%@\" state=\"enabled\"></response>", bpId]) split:NO];
    } else if ([cmd isEqualToString:@"breakpoint_remove"]) {
        NSArray<NSString *> *toks = [args componentsSeparatedByString:@" "];
        for (NSUInteger i = 0; i + 1 < toks.count; i++) {
            if (![toks[i] isEqualToString:@"-d"]) continue;
            NSString *bpId = toks[i + 1];
            for (NSDictionary *bp in _breakpoints.copy)
                if ([bp[@"id"] isEqualToString:bpId]) [_breakpoints removeObject:bp];
        }
        [self sendFrame:resp(@"></response>") split:NO];
    } else if ([cmd isEqualToString:@"breakpoint_list"]) {
        NSMutableString *body = [NSMutableString stringWithString:@">"];
        for (NSDictionary *bp in _breakpoints) {
            [body appendFormat:
                @"<breakpoint type=\"line\" filename=\"%@\" lineno=\"%@\" "
                @"state=\"enabled\" hit_count=\"0\" hit_value=\"0\" id=\"%@\">"
                @"</breakpoint>", bp[@"file"], bp[@"line"], bp[@"id"]];
        }
        [body appendString:@"</response>"];
        [self sendFrame:resp(body) split:NO];
    } else if ([cmd isEqualToString:@"run"] || [cmd hasPrefix:@"step_"]) {
        _runCount++;
        if (_runCount >= 3) {
            [self sendFrame:resp(@" status=\"stopped\" reason=\"ok\"></response>") split:NO];
            dispatch_async(_queue, ^{ usleep(50000); [self engineClosed]; });
        } else {
            [self sendFrame:resp(@" status=\"break\" reason=\"ok\"></response>") split:NO];
        }
    } else if ([cmd isEqualToString:@"stop"]) {
        [self sendFrame:resp(@" status=\"stopped\" reason=\"ok\"></response>") split:NO];
        dispatch_async(_queue, ^{ usleep(50000); [self engineClosed]; });
    } else if ([cmd isEqualToString:@"stack_get"]) {
        [self sendFrame:resp([NSString stringWithFormat:
            @"><stack level=\"0\" type=\"file\" filename=\"%@\" lineno=\"%ld\" "
            @"where=\"{main}\"></stack></response>",
            self.fileURI, (long)self.breakLine]) split:NO];
    } else if ([cmd isEqualToString:@"context_get"]) {
        [self sendFrame:resp([NSString stringWithFormat:
            @" context=\"0\">"
            @"<property name=\"greeting\" fullname=\"$greeting\" type=\"string\" "
            @"size=\"5\" encoding=\"base64\"><![CDATA[%@]]></property>"
            @"<property name=\"arr\" fullname=\"$arr\" type=\"array\" "
            @"children=\"1\" numchildren=\"2\">"
            @"<property name=\"0\" fullname=\"$arr[0]\" type=\"int\">11</property>"
            @"<property name=\"k\" type=\"string\" encoding=\"base64\">"
            @"<![CDATA[%@]]></property>"
            @"</property></response>",
            b64(@"hello"), b64(@"vee")]) split:NO];
    } else if ([cmd isEqualToString:@"eval"]) {
        [self sendFrame:resp([NSString stringWithFormat:
            @"><property type=\"string\" size=\"9\" encoding=\"base64\">"
            @"<![CDATA[%@]]></property></response>", b64(@"evaluated")]) split:NO];
    } else if ([cmd isEqualToString:@"property_get"]) {
        NSString *name = @"$x";
        NSRange r = [args rangeOfString:@"-n "];
        if (r.location != NSNotFound)
            name = [args substringFromIndex:NSMaxRange(r)];
        [self sendFrame:resp([NSString stringWithFormat:
            @"><property name=\"%@\" fullname=\"%@\" type=\"string\" "
            @"encoding=\"base64\"><![CDATA[%@]]></property></response>",
            name, name, b64(@"propvalue")]) split:NO];
    } else if ([cmd isEqualToString:@"source"]) {
        [self sendFrame:resp([NSString stringWithFormat:
            @" encoding=\"base64\"><![CDATA[%@]]></response>",
            b64(@"<?php // fetched source ?>")]) split:NO];
    } else {
        [self sendFrame:resp(@"></response>") split:NO];
    }
}

- (BOOL)waitForCommand:(NSString *)cmd timeout:(NSTimeInterval)t {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:t];
    [_cond lock];
    while (![_received containsObject:cmd]) {
        if (![_cond waitUntilDate:deadline]) { [_cond unlock]; return NO; }
        if (deadline.timeIntervalSinceNow <= 0 && ![_received containsObject:cmd]) {
            [_cond unlock];
            return NO;
        }
    }
    [_cond unlock];
    return YES;
}

- (NSString *)lastArgsForCommand:(NSString *)cmd {
    [_cond lock];
    NSString *a = _lastArgs[cmd] ?: @"";
    [_cond unlock];
    return a;
}

@end

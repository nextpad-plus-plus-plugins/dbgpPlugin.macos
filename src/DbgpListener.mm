// dbgpPlugin.macos — DbgpListener.mm. See header.

#import "DbgpListener.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

@implementation DbgpListener {
    int _fd;
    dispatch_source_t _acceptSource;
    dispatch_queue_t _delegateQueue;
}

- (instancetype)initWithDelegateQueue:(dispatch_queue_t)queue {
    if ((self = [super init])) {
        _fd = -1;
        _delegateQueue = queue ?: dispatch_get_main_queue();
    }
    return self;
}

- (BOOL)startOnPort:(uint16_t)port error:(NSString **)error {
    if (_acceptSource) return YES;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        if (error) *error = @"socket() failed";
        return NO;
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        if (error)
            *error = [NSString stringWithFormat:@"Cannot bind 127.0.0.1:%u (%s)",
                                                port, strerror(errno)];
        close(fd);
        return NO;
    }
    if (listen(fd, 8) != 0) {
        if (error) *error = [NSString stringWithFormat:@"listen() failed (%s)", strerror(errno)];
        close(fd);
        return NO;
    }
    socklen_t len = sizeof(addr);
    getsockname(fd, (struct sockaddr *)&addr, &len);
    _port = ntohs(addr.sin_port);
    _fd = fd;

    static dispatch_queue_t acceptQueue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        acceptQueue = dispatch_queue_create("org.nextpadplusplus.dbgp.accept",
                                            DISPATCH_QUEUE_SERIAL);
    });

    __weak DbgpListener *weakSelf = self;
    _acceptSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0,
                                           acceptQueue);
    dispatch_source_set_event_handler(_acceptSource, ^{
        struct sockaddr_in peer;
        socklen_t plen = sizeof(peer);
        int client = accept(fd, (struct sockaddr *)&peer, &plen);
        if (client < 0) return;
        char ip[INET_ADDRSTRLEN] = "?";
        inet_ntop(AF_INET, &peer.sin_addr, ip, sizeof(ip));
        NSString *peerStr = [NSString stringWithUTF8String:ip] ?: @"?";
        DbgpListener *self2 = weakSelf;
        if (!self2) { close(client); return; }
        dispatch_async(self2->_delegateQueue, ^{
            id<DbgpListenerDelegate> d = self2.delegate;
            if (d) [d listener:self2 didAcceptSocket:client peer:peerStr];
            else close(client);
        });
    });
    dispatch_source_set_cancel_handler(_acceptSource, ^{ close(fd); });
    dispatch_resume(_acceptSource);
    _active = YES;
    return YES;
}

- (void)stop {
    if (!_acceptSource) return;
    dispatch_source_cancel(_acceptSource);
    _acceptSource = nil;
    _fd = -1;
    _active = NO;
    _port = 0;
}

- (void)dealloc {
    [self stop];
}

@end

// dbgpPlugin.macos — DbgpListener.h: TCP listener the debugging engine
// connects to (DBGp is engine-initiated). GCD accept source; binds
// 127.0.0.1 only — binding all interfaces would trip the macOS application
// firewall prompt, and local Xdebug (or an SSH tunnel) is the normal setup.
// Foundation only.

#import <Foundation/Foundation.h>

@class DbgpListener;

@protocol DbgpListenerDelegate <NSObject>
/// Called on the delegate queue with an accepted, connected socket.
- (void)listener:(DbgpListener *)listener
    didAcceptSocket:(int)fd
               peer:(NSString *)peerAddress;
@end

@interface DbgpListener : NSObject
@property(nonatomic, weak) id<DbgpListenerDelegate> delegate;
@property(nonatomic, readonly) BOOL active;
@property(nonatomic, readonly) uint16_t port;  // actual port (after start with 0)

- (instancetype)initWithDelegateQueue:(dispatch_queue_t)queue;
/// Bind 127.0.0.1:port (port 0 = ephemeral, for tests) and start accepting.
- (BOOL)startOnPort:(uint16_t)port error:(NSString **)error;
- (void)stop;
@end

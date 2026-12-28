// dbgpPlugin.macos — DbgpSession.h: one DBGp (Xdebug) debugging session over
// an accepted TCP connection. Native rewrite of TDbgpWinSocket
// (DbgpWinSocket.pas) with one deliberate redesign: every request is
// ASYNCHRONOUS. The Windows plugin's WaitForAsyncAnswer pumped the message
// loop inside Scintilla notifications; here replies arrive as completions on
// the delegate queue (the main queue in the app, a test queue in CLI tests).
//
// Framing: each DBGp message is "<decimal length>\0<xml>\0".
// Commands go out as "cmd -i N [args] [-- base64(data)]\0".
// Foundation only — no AppKit.

#import <Foundation/Foundation.h>
#import "DbgpTypes.h"
#import "PathMapper.h"

NS_ASSUME_NONNULL_BEGIN

@class DbgpSession;

@protocol DbgpSessionDelegate <NSObject>
- (void)sessionDidInit:(DbgpSession *)session;
- (void)session:(DbgpSession *)session didChangeState:(DbgpState)state stopped:(BOOL)stopped;
- (void)session:(DbgpSession *)session didReceiveStack:(NSArray<DbgpStackFrame *> *)stack;
- (void)session:(DbgpSession *)session didReceiveContext:(NSInteger)context
     properties:(NSArray<DbgpProperty *> *)props;
- (void)session:(DbgpSession *)session didReceiveEval:(NSArray<DbgpProperty *> *)props;
- (void)session:(DbgpSession *)session didReceiveBreakpoints:(NSArray<DbgpBreakpoint *> *)bps;
- (void)session:(DbgpSession *)session didReceiveStream:(NSString *)type data:(NSString *)data;
- (void)session:(DbgpSession *)session didLogRaw:(NSString *)line;   // Raw console feed
- (void)session:(DbgpSession *)session didWarn:(NSString *)message;  // Npp.Warn parity
- (void)sessionDidDisconnect:(DbgpSession *)session;
@end

typedef void (^DbgpResponseBlock)(NSXMLElement *_Nullable response,
                                  NSString *_Nullable errorMessage);

@interface DbgpSession : NSObject

@property(nonatomic, weak) id<DbgpSessionDelegate> delegate;
@property(nonatomic, readonly) DbgpState state;
@property(nonatomic, readonly) DbgpInit *engineInit;
@property(nonatomic, readonly) PathMapper *mapper;
@property(nonatomic, readonly) NSArray<DbgpStackFrame *> *stack; // last stack_get
@property(nonatomic) BOOL stackReentrant;                        // Windows parity flag
@property(nonatomic, readonly) BOOL connected;

/// fd: accepted socket (session takes ownership). peer: remote IP string.
/// delegateQueue: where delegate methods and completions run (main in-app).
- (instancetype)initWithSocket:(int)fd
                          peer:(NSString *)peer
                 delegateQueue:(dispatch_queue_t)delegateQueue;

- (void)start;   // begin reading
- (void)close;   // shutdown the socket (delegate gets sessionDidDisconnect)

/// Generic command. data (optional) is sent base64-encoded after " -- ".
/// completion (optional) runs on the delegate queue with the <response>
/// element whose transaction_id matches, instead of the default routing.
- (NSInteger)sendCommand:(NSString *)cmd
                    args:(nullable NSString *)args
                    data:(nullable NSString *)data
              completion:(nullable DbgpResponseBlock)completion;

// Convenience (all asynchronous; results arrive via delegate unless noted).
- (void)resume:(DbgpRun)run;                 // sets state to running first
- (void)getStack;
- (void)getContext:(NSInteger)context;
- (void)getContext:(NSInteger)context depth:(NSInteger)depth;
- (void)getBreakpoints;
- (void)sendEval:(NSString *)expression;
- (void)setFeature:(NSString *)name value:(NSString *)value;
- (void)setBreakpoint:(DbgpBreakpoint *)bp;  // breakpoint_set from a model object
- (void)setLineBreakpointAtFile:(NSString *)localPath line:(NSInteger)line;
- (void)removeBreakpoint:(DbgpBreakpoint *)bp;
- (void)updateBreakpoint:(DbgpBreakpoint *)bp;
/// property_get with a parsed result: completion(errorOrNil, properties).
- (void)getProperty:(NSString *)fullname
         completion:(void (^)(NSString *_Nullable error,
                              NSArray<DbgpProperty *> *_Nonnull props))completion;
/// Raw console: send a user-typed protocol line verbatim (plus the \0).
- (void)sendRawUserCommand:(NSString *)line;

/// Parse <property> children of an element into model objects (exposed for
/// completions and tests).
+ (NSArray<DbgpProperty *> *)propertiesFromElement:(NSXMLElement *)parent
                                        parentItem:(nullable DbgpProperty *)parentItem
                                          lastEval:(nullable NSString *)lastEval;
@end

NS_ASSUME_NONNULL_END

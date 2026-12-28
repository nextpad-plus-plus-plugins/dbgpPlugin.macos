// dbgpPlugin.macos — MockEngine.h: a scripted fake Xdebug engine used by the
// offline tests AND the in-app probe. It connects to the plugin's listener,
// sends <init>, and answers every command like a tiny PHP debug session:
//
//   feature_set        → success ack
//   breakpoint_set     → ack with a fresh id (records the breakpoint)
//   breakpoint_remove  → ack (forgets it)
//   breakpoint_list    → list of recorded breakpoints
//   run / step_*       → status="break" on `scriptFile` at `breakLine`
//                        (second run → "stopped", then the engine disconnects)
//   stack_get          → one frame: scriptFile:breakLine inside main()
//   context_get        → $greeting (string, base64) + $arr (2 children)
//   eval               → string property "evaluated"
//   property_get       → string property named after -n
//   stop               → status="stopped", then disconnect
//
// Foundation only.

#import <Foundation/Foundation.h>

@interface MockEngine : NSObject
@property(nonatomic, copy) NSString *fileURI;      // init fileuri (file://…)
@property(nonatomic, copy) NSString *ideKey;
@property(nonatomic) NSInteger breakLine;          // 1-based
@property(nonatomic) BOOL chunkedInit;             // send init in 2 TCP chunks
@property(nonatomic, readonly) NSArray<NSString *> *receivedCommands; // "cmd" names
@property(nonatomic, copy) void (^onClosed)(void);

- (BOOL)connectToPort:(uint16_t)port;
- (void)disconnect;
/// Wait until a command whose name == cmd has been received (times out).
- (BOOL)waitForCommand:(NSString *)cmd timeout:(NSTimeInterval)t;
/// Full argument string of the last received command with this name ("" if none).
- (NSString *)lastArgsForCommand:(NSString *)cmd;
@end

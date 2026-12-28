// dbgpPlugin.macos — macOS port of the DBGp plugin for Notepad++
// (original Windows plugin by Damjan Zobo Cvetko, maintained by rdipardo,
//  https://github.com/rdipardo/dbgpPlugin — Delphi/VCL; this port is a
//  native rewrite against the Nextpad++ macOS plugin API).
//
// DbgpTypes.h — protocol value types shared by the session, panel and tests.
// Foundation only: the protocol layer must stay AppKit-free for CLI tests.

#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, DbgpState) {
    DbgpStateStarting,
    DbgpStateStopping,
    DbgpStateStopped,
    DbgpStateRunning,
    DbgpStateBreak,
};

typedef NS_ENUM(NSInteger, DbgpRun) {
    DbgpRunRun,
    DbgpRunStepInto,
    DbgpRunStepOver,
    DbgpRunStepOut,
    DbgpRunStop,
};

typedef NS_ENUM(NSInteger, DbgpBreakpointType) {
    DbgpBreakpointLine,
    DbgpBreakpointCall,
    DbgpBreakpointReturn,
    DbgpBreakpointException,
    DbgpBreakpointConditional,
    DbgpBreakpointWatch,
};

/// <init> payload (fileuri already mapped to a local path).
@interface DbgpInit : NSObject
@property(nonatomic, copy) NSString *filename;   // local path (may be empty)
@property(nonatomic, copy) NSString *language;
@property(nonatomic, copy) NSString *appid;
@property(nonatomic, copy) NSString *idekey;
@property(nonatomic, copy) NSString *server;     // proxied attr or peer address
@end

/// One <stack> frame; filename is the mapped LOCAL path.
@interface DbgpStackFrame : NSObject
@property(nonatomic) NSInteger level;
@property(nonatomic, copy) NSString *stackType;
@property(nonatomic, copy) NSString *filename;
@property(nonatomic) NSInteger lineno;           // 1-based (DBGp convention)
@property(nonatomic, copy) NSString *where;
@end

/// One <property> node (recursive). `children == nil` + hasChildren means
/// the children have not been fetched yet (lazy, via property_get).
@interface DbgpProperty : NSObject
@property(nonatomic, copy) NSString *name;
@property(nonatomic, copy) NSString *fullname;
@property(nonatomic, copy) NSString *dataType;
@property(nonatomic, copy) NSString *className;
@property(nonatomic) BOOL constant;
@property(nonatomic) BOOL hasChildren;
@property(nonatomic, copy) NSString *size;
@property(nonatomic, copy) NSString *numChildren;
@property(nonatomic, copy) NSString *data;       // decoded value
@property(nonatomic, strong) NSMutableArray<DbgpProperty *> *children; // nil = unloaded
/// Display value: class name for objects, raw data otherwise (Windows parity).
- (NSString *)displayValue;
@end

/// One breakpoint; markerHandle is the Scintilla marker handle in the
/// document that currently shows it (0 = none).
@interface DbgpBreakpoint : NSObject
@property(nonatomic, copy) NSString *bpId;       // engine id ("" until set)
@property(nonatomic) DbgpBreakpointType type;
@property(nonatomic, copy) NSString *filename;   // local path (line/conditional)
@property(nonatomic) NSInteger lineno;           // 1-based
@property(nonatomic) BOOL enabled;
@property(nonatomic, copy) NSString *functionName;
@property(nonatomic, copy) NSString *className;
@property(nonatomic) BOOL temporary;
@property(nonatomic) NSInteger hitCount;
@property(nonatomic) NSInteger hitValue;
@property(nonatomic, copy) NSString *hitCondition; // default ">="
@property(nonatomic, copy) NSString *exceptionName;
@property(nonatomic, copy) NSString *expression;
@property(nonatomic) intptr_t markerHandle;
- (instancetype)init;                             // sets defaults (enabled, ">=")
- (NSString *)typeString;                         // "line" / "call" / ...
+ (DbgpBreakpointType)typeFromString:(NSString *)s;
/// DBGp args for breakpoint_set (without "-i"); expression goes as base64 data.
- (NSString *)setArgsWithRemotePath:(NSString *)remotePath;
@end

/// Plugin configuration (dbgp.ini) — mirrors the Windows TDbgpNppPluginConfig.
@interface DbgpConfig : NSObject
@property(nonatomic, strong) NSMutableArray<NSArray<NSString *> *> *maps; // [server, idekey, remotePrefix, localPrefix]
@property(nonatomic) BOOL refreshLocal;
@property(nonatomic) BOOL refreshGlobal;
@property(nonatomic) BOOL useSource;
@property(nonatomic) BOOL localSetup;
@property(nonatomic) BOOL startClosed;
@property(nonatomic) BOOL breakFirstLine;
@property(nonatomic) NSInteger maxDepth;
@property(nonatomic) NSInteger maxChildren;
@property(nonatomic) NSInteger maxData;
@property(nonatomic) NSInteger listenPort;
- (instancetype)init;                             // Windows defaults
+ (instancetype)configFromIniFile:(NSString *)path;
- (BOOL)writeToIniFile:(NSString *)path;
@end

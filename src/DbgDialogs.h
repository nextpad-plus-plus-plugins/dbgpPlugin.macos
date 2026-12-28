// dbgpPlugin.macos — DbgDialogs.h: the plugin's secondary windows.
// Modal dialogs mirror the Delphi ShowModal forms (Eval prompt, Breakpoint
// editor, Config); the Raw console and the string Inspector are floating
// non-modal panels.

#import <Cocoa/Cocoa.h>
#import "DbgpTypes.h"

/// Eval prompt (TDebugEvalForm1): combo with history. Returns the expression
/// or nil on cancel; appends to history on OK.
NSString *dbgRunEvalPrompt(NSMutableArray<NSString *> *history, NSString *initialText);

/// Breakpoint editor (TDebugBreakpointEditForm1). Edits bp in place; type and
/// "temporary" are only editable for a NEW breakpoint (empty bpId), as on
/// Windows. Returns YES on OK.
BOOL dbgRunBreakpointEditor(DbgpBreakpoint *bp);

/// Config dialog (TConfigForm1): listener port, flags, feature limits and the
/// path-mapping table (server ; idekey ; remote prefix ; local prefix).
/// Edits cfg in place; returns YES on OK.
BOOL dbgRunConfigDialog(DbgpConfig *cfg);

/// About box.
void dbgShowAbout(void);

/// Floating raw-protocol console (TDebugRawForm1).
@interface DbgRawConsole : NSObject
@property(nonatomic, copy) void (^onSendRaw)(NSString *line);
- (void)show;
- (void)appendLine:(NSString *)line;
@end

/// Floating string inspector (TDebugInspectorForm1).
void dbgShowInspector(NSString *title, NSString *data);

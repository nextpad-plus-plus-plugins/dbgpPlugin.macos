// dbgpPlugin.macos — PathMapper.h: remote-URI ⇄ local-path mapping.
// POSIX rewrite of TDbgpWinSocket's mapping block (DbgpWinSocket.pas:257-442):
// drive-letter/UNC handling is gone; file:// URIs decode to native paths.
// Foundation only (unit-tested off-app).

#import <Foundation/Foundation.h>
#import "DbgpTypes.h"

@interface PathMapper : NSObject

/// Mapping rules: each entry [serverIP, ideKey, remotePrefix, localPrefix].
/// Empty serverIP/ideKey match anything (Windows parity).
@property(nonatomic, copy) NSArray<NSArray<NSString *> *> *maps;
@property(nonatomic) BOOL useSource;     // always map through the source command
@property(nonatomic) BOOL localSetup;    // engine runs on this machine
@property(nonatomic, copy) NSString *server;  // init server/peer, for rule matching
@property(nonatomic, copy) NSString *ideKey;

/// Remote → local. `needsSource` is set when the caller must fetch the file
/// with the DBGp `source` command into the returned temp path (the path is
/// then stable for the given remote URI). `warning` (optional out) carries
/// the Windows plugin's "Unable to map remote:" message when mapping fell
/// back to source.
- (NSString *)mapRemoteToLocal:(NSString *)remoteURI
                   needsSource:(BOOL *)needsSource
                       warning:(NSString **)warning;

/// Local → remote URI for breakpoint_set. Empty string when unmappable.
- (NSString *)mapLocalToRemote:(NSString *)localPath;

/// file:///x/y → /x/y (percent-decoded); "" when not a file: URI.
+ (NSString *)uriToFile:(NSString *)remoteURI;

/// Local file:// URI for a POSIX path (percent-encoded per RFC 3986 path rules).
+ (NSString *)fileURIForPath:(NSString *)path;

/// Deterministic temp path for a source-fetched remote URI.
+ (NSString *)sourceTempPathForRemote:(NSString *)remoteURI;

/// Remember remote→local source mapping (session-scoped).
- (void)rememberSourceFile:(NSString *)localPath forRemote:(NSString *)remoteURI;
- (NSString *)remoteForSourceFile:(NSString *)localPath;      // "" if none
- (NSArray<NSString *> *)allSourceTempFiles;
- (BOOL)isKnownSourceRemote:(NSString *)remoteURI;

@end

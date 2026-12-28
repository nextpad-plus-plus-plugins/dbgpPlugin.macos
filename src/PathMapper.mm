// dbgpPlugin.macos — PathMapper.mm. See header. The rule order mirrors
// TDbgpWinSocket.MapRemoteToLocal / MapLocalToRemote exactly; only the
// Windows path syntax (drive letters, UNC, '\' flips) is gone.

#import "PathMapper.h"

@implementation PathMapper {
    NSMutableDictionary<NSString *, NSString *> *_sourceFiles; // remote URI → local temp
}

- (instancetype)init {
    if ((self = [super init])) {
        _maps = @[];
        _server = @"";
        _ideKey = @"";
        _sourceFiles = [NSMutableDictionary dictionary];
    }
    return self;
}

+ (NSString *)uriToFile:(NSString *)remoteURI {
    // file:///var/www/x.php → /var/www/x.php.  file://host/... is a remote
    // authority we cannot read — return "" (caller falls back to maps/source).
    NSString *decoded = [remoteURI stringByRemovingPercentEncoding] ?: remoteURI;
    if (![decoded.lowercaseString hasPrefix:@"file:"]) return @"";
    NSString *rest = [decoded substringFromIndex:5];
    // strip leading slashes of "file://" — exactly two, keeping the path's own
    while ([rest hasPrefix:@"//"]) {
        rest = [rest substringFromIndex:2];
        break;
    }
    if (![rest hasPrefix:@"/"]) {
        // "file://host/path" → rest is "host/path": non-local authority.
        // "file:/path" (rare) → rest already starts with '/' and never lands here.
        return @"";
    }
    return rest;
}

+ (NSString *)fileURIForPath:(NSString *)path {
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/"];
    NSString *enc = [path stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: path;
    return [@"file://" stringByAppendingString:enc];
}

+ (NSString *)sourceTempPathForRemote:(NSString *)remoteURI {
    // Windows: TEMP/dbgp_<urlencoded remote>. Same idea; keep it filename-safe.
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    NSString *enc = [remoteURI stringByAddingPercentEncodingWithAllowedCharacters:allowed]
                        ?: remoteURI;
    return [NSTemporaryDirectory() stringByAppendingPathComponent:
               [@"dbgp_" stringByAppendingString:enc]];
}

- (BOOL)ruleMatches:(NSArray<NSString *> *)m {
    if (m.count < 4) return NO;
    if (m[0].length && ![m[0] isEqualToString:self.server]) return NO;
    if (m[1].length && ![m[1] isEqualToString:self.ideKey]) return NO;
    return YES;
}

- (NSString *)mapRemoteToLocal:(NSString *)remoteURI
                   needsSource:(BOOL *)needsSource
                       warning:(NSString **)warning {
    if (needsSource) *needsSource = NO;
    if (warning) *warning = nil;

    NSString *source = [remoteURI stringByRemovingPercentEncoding] ?: remoteURI;
    NSString *direct = [PathMapper uriToFile:source];
    BOOL isDbgp = [source.lowercaseString hasPrefix:@"dbgp:"];

    // 1. local_setup: no mapping; fall back to source only when undecodable.
    if (self.localSetup && !isDbgp) {
        if (direct.length == 0) {
            if (warning)
                *warning = [NSString stringWithFormat:
                    @"Unable to map remote: %@ (ip: %@ idekey: %@ local_setup) "
                    @"fallback to source", source, self.server, self.ideKey];
            return [self sourceLocalFor:source needsSource:needsSource];
        }
        return direct;
    }

    // 2. dbgp: URIs and use_source always go through the source command.
    if (isDbgp || self.useSource)
        return [self sourceLocalFor:source needsSource:needsSource];

    // 3. Mapping rules (remote prefix compared case-insensitively, as Windows).
    for (NSArray<NSString *> *m in self.maps) {
        if (![self ruleMatches:m]) continue;
        NSString *remotePrefix = m[2];
        if (remotePrefix.length == 0) continue;
        if (source.length < remotePrefix.length) continue;
        if ([source compare:remotePrefix
                    options:NSCaseInsensitiveSearch
                      range:NSMakeRange(0, remotePrefix.length)] != NSOrderedSame)
            continue;
        if ([m[3].uppercaseString isEqualToString:@"DBGP:"])
            return [self sourceLocalFor:source needsSource:needsSource];
        NSString *rest = [source substringFromIndex:remotePrefix.length];
        return [m[3] stringByAppendingString:rest];
    }

    // 4. No rule: direct path if it exists, else warn + source.
    if (direct.length &&
        [[NSFileManager defaultManager] fileExistsAtPath:direct])
        return direct;
    if (warning)
        *warning = [NSString stringWithFormat:
            @"Unable to map remote: %@ (ip: %@ idekey: %@) fallback to source",
            source, self.server, self.ideKey];
    return [self sourceLocalFor:source needsSource:needsSource];
}

- (NSString *)sourceLocalFor:(NSString *)source needsSource:(BOOL *)needsSource {
    NSString *known = _sourceFiles[source];
    if (known) return known;
    NSString *tmp = [PathMapper sourceTempPathForRemote:source];
    _sourceFiles[source] = tmp;
    if (needsSource) *needsSource = YES;   // caller must issue `source -f <remote>`
    return tmp;
}

- (NSString *)mapLocalToRemote:(NSString *)localPath {
    // 1. Source-fetched files are addressed by their original remote URI.
    //    (The Windows code returned the LOCAL temp path here — an upstream
    //    bug that made breakpoints in source-mapped files point at a path the
    //    engine never saw. Deliberately fixed in the port.)
    for (NSString *remote in _sourceFiles) {
        if ([_sourceFiles[remote] isEqualToString:localPath]) return remote;
    }
    // 2. local_setup: translate blindly.
    if (self.localSetup) return [PathMapper fileURIForPath:localPath];
    // 3. Mapping rules in reverse.
    for (NSArray<NSString *> *m in self.maps) {
        if (![self ruleMatches:m]) continue;
        NSString *localPrefix = m[3];
        if (localPrefix.length == 0) continue;
        if (localPath.length < localPrefix.length) continue;
        if ([localPath compare:localPrefix
                       options:NSCaseInsensitiveSearch
                         range:NSMakeRange(0, localPrefix.length)] != NSOrderedSame)
            continue;
        NSString *rest = [localPath substringFromIndex:localPrefix.length];
        return [m[2] stringByAppendingString:rest];
    }
    // 4. Loopback engines can take a file URI.
    if ([self.server isEqualToString:@"127.0.0.1"] ||
        [self.server isEqualToString:@"::1"] ||
        [self.server isEqualToString:@"localhost"])
        return [PathMapper fileURIForPath:localPath];
    return @"";
}

- (void)rememberSourceFile:(NSString *)localPath forRemote:(NSString *)remoteURI {
    _sourceFiles[remoteURI] = localPath;
}
- (NSString *)remoteForSourceFile:(NSString *)localPath {
    for (NSString *remote in _sourceFiles)
        if ([_sourceFiles[remote] isEqualToString:localPath]) return remote;
    return @"";
}
- (NSArray<NSString *> *)allSourceTempFiles { return _sourceFiles.allValues; }
- (BOOL)isKnownSourceRemote:(NSString *)remoteURI { return _sourceFiles[remoteURI] != nil; }

@end

/*
   Copyright (c) 2012-2019, Pierre-Olivier Latour
   All rights reserved.

   Redistribution and use in source and binary forms, with or without
   modification, are permitted provided that the following conditions are met:
 * Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.
 * Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the distribution.
 * The name of Pierre-Olivier Latour may not be used to endorse
   or promote products derived from this software without specific
   prior written permission.

   THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
   ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
   WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
   DISCLAIMED. IN NO EVENT SHALL PIERRE-OLIVIER LATOUR BE LIABLE FOR ANY
   DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
   (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
   LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND
   ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
   (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
   SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

#if !__has_feature(objc_arc)
#error WSKWebServer requires ARC
#endif

#import <TargetConditionals.h>
#if !TARGET_OS_IPHONE
#import <SystemConfiguration/SystemConfiguration.h>
#endif
#import <CommonCrypto/CommonDigest.h>
#import <dirent.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <netdb.h>
#import <os/lock.h>
#import <signal.h>
#import <sys/ioctl.h>
#import <sys/mount.h>
#import <sys/param.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#import "WSKPrivate.h"

NSString *WSKOwnedTemporaryPath(NSString *directory, NSString *kind) {
    return [directory stringByAppendingPathComponent:[NSString stringWithFormat:@"WebServerKit-%@-v1-%d-%@", kind, getpid(), NSUUID.UUID.UUIDString.lowercaseString]];
}

BOOL WSKCleanAbandonedTemporaryFiles(NSString *directory, NSString *kind, NSError **error) {
    // The system temp directory can have a canonical alias (e.g. /var on macOS).
    // Pin the directory once; never follow a candidate entry or recurse into it.
    char resolved[PATH_MAX];
    int descriptor = -1;
    if (realpath(directory.fileSystemRepresentation, resolved)) {
        descriptor = open(resolved, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    }
    if (descriptor < 0) {
        if (error) *error = WSKMakePosixError(errno);
        return NO;
    }
    DIR *const stream = fdopendir(descriptor);
    if (!stream) {
        int const code = errno;
        close(descriptor);
        if (error) *error = WSKMakePosixError(code);
        return NO;
    }
    NSString *const prefix = [NSString stringWithFormat:@"WebServerKit-%@-v1-", kind];
    int failure = 0;
    while (YES) {
        errno = 0;
        struct dirent *const entry = readdir(stream);
        if (!entry) {
            if (!failure) failure = errno;
            break;
        }
        NSString *const name = [NSString stringWithUTF8String:entry->d_name];
        if (![name hasPrefix:prefix]) continue;
        NSString *const suffix = [name substringFromIndex:prefix.length];
        NSRange const separator = [suffix rangeOfString:@"-"];
        if (separator.location == NSNotFound) continue;
        NSString *const owner = [suffix substringToIndex:separator.location];
        NSString *const identifier = [suffix substringFromIndex:separator.location + 1];
        long long const number = owner.longLongValue;
        if (number <= 1 || number > INT_MAX || ![owner isEqualToString:[NSString stringWithFormat:@"%lld", number]] || ![[[NSUUID alloc] initWithUUIDString:identifier].UUIDString.lowercaseString isEqualToString:identifier]) continue;
        // No age heuristics, PID reuse guesses or locks held for an upload's
        // lifetime. Creation is safe from reaping because its process is alive.
        // EPERM and every other uncertain result conservatively retain the file.
        if (kill((pid_t)number, 0) == 0 || errno != ESRCH) continue;
        struct stat info;
        if (fstatat(descriptor, entry->d_name, &info, AT_SYMLINK_NOFOLLOW) != 0) {
            if (errno != ENOENT && !failure) failure = errno;
            continue;
        }
        if (!S_ISREG(info.st_mode) || info.st_uid != geteuid() || info.st_nlink != 1) continue;
        if (unlinkat(descriptor, entry->d_name, 0) != 0 && errno != ENOENT && !failure) failure = errno;
    }
    if (closedir(stream) != 0 && !failure) failure = errno;
    if (failure && error) *error = WSKMakePosixError(failure);
    return failure == 0;
}

static NSDateFormatter *_dateFormatterRFC822 = nil;
// RFC 9110 s5.6.7 requires a recipient to accept all three HTTP-date formats — a spelling
// that parses to nil makes the precondition ABSENT, a validator failing open. The two
// obsolete forms are only ever parsed with, never formatted: senders must emit IMF-fixdate.
static NSDateFormatter *_dateFormatterRFC850 = nil;
static NSDateFormatter *_dateFormatterAsctime = nil;
static NSDateFormatter *_dateFormatterISO8601 = nil;
static dispatch_queue_t _dateFormatterQueue = NULL;
// Anything earlier than this is not a date any HTTP client meant to send; see _EnsureDateFormatters.
static NSTimeInterval _earliestPlausibleDate = 0.0;

// The longest legal HTTP-date is the RFC 850 form with the longest weekday:
// "Wednesday, 06-Nov-94 08:49:37 GMT" — 33 characters. The cap is deliberately loose; its job is
// only to keep rejection CONSTANT-TIME, not to validate.
static const NSUInteger kMaxHTTPDateLength = 64;

// Idempotent and safe from any thread: everything here is built exactly once, under
// dispatch_once, and read-only thereafter (all use is serialized on _dateFormatterQueue).
//
// It MUST be called lazily from every function that touches a formatter, not only from
// +[WSKWebServer initialize]: initialized only from there, the four public date functions
// dispatch_sync on a NULL queue — an immediate crash — for a host app that calls one before
// touching the server class. (No in-suite test can pin this; the suite has always
// initialized the class by the time any test runs. The oracle is out-of-process.)
// There is no main-thread requirement: NSDateFormatter is safe to construct off the main
// thread, and dispatch_once removes the race the old assertion stood in for.
static void _EnsureDateFormatters(void) {
    static dispatch_once_t onceToken;

    dispatch_once(&onceToken, ^{
        _dateFormatterRFC822 = [[NSDateFormatter alloc] init];
        _dateFormatterRFC822.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"GMT"];
        _dateFormatterRFC822.dateFormat = @"EEE',' dd MMM yyyy HH':'mm':'ss 'GMT'";
        _dateFormatterRFC822.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US"];

        _dateFormatterRFC850 = [[NSDateFormatter alloc] init];
        _dateFormatterRFC850.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"GMT"];
        _dateFormatterRFC850.dateFormat = @"EEEE',' dd'-'MMM'-'yy HH':'mm':'ss 'GMT'";
        _dateFormatterRFC850.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US"];
        // RFC 9110 s5.6.7: a two-digit year more than 50 years in the future means the most
        // recent past year with those digits. A window opening 50 years ago is exactly that
        // rule. Sampled once, which is right for a formatter built once — the boundary moves
        // by a year annually and no HTTP client is sending dates near it.
        _dateFormatterRFC850.twoDigitStartDate = [NSDate dateWithTimeIntervalSinceNow:-50.0 * 365.2425 * 24.0 * 60.0 * 60.0];

        _dateFormatterAsctime = [[NSDateFormatter alloc] init];
        _dateFormatterAsctime.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"GMT"];
        _dateFormatterAsctime.dateFormat = @"EEE MMM d HH':'mm':'ss yyyy";
        _dateFormatterAsctime.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US"];

        _dateFormatterISO8601 = [[NSDateFormatter alloc] init];
        _dateFormatterISO8601.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"GMT"];
        _dateFormatterISO8601.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'+00:00'";
        _dateFormatterISO8601.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US"];

        _dateFormatterQueue = dispatch_queue_create(NULL, DISPATCH_QUEUE_SERIAL);

        // ICU is lenient about digit COUNT: it accepts 1-3 digits for a "yyyy" field and 1
        // for "yy", so "…94" parses to the year 94 AD instead of failing — a date preceding
        // every real mtime, turning If-Unmodified-Since into a permanent 412 no retry can
        // satisfy. RFC 9110 §13.1.4 requires an unparseable date to be IGNORED (fail open).
        // Anchoring the calendar year is cheaper and less brittle than tightening three ICU
        // patterns, and it covers all three spellings.
        NSDateComponents *const earliest = [[NSDateComponents alloc] init];
        earliest.year = 1000;
        earliest.month = 1;
        earliest.day = 1;
        NSCalendar *const gregorian = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
        gregorian.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];  // Non-null, unlike +timeZoneWithAbbreviation:, and NSCalendar.timeZone is non-null.
        _earliestPlausibleDate = [[gregorian dateFromComponents:earliest] timeIntervalSinceReferenceDate];
    });
}

void WSKInitializeFunctions(void) {
    _EnsureDateFormatters();
}

NSString *WSKNormalizeHeaderValue(NSString *value) {
    if (value) {
        // NSLiteralSearch: the default search honours composed character sequences, so a combining
        // mark straight after a ";" hides it. This is the ONE member of that class that reaches
        // client input — multipart PART headers are decoded as UTF-8 (WSKMultiPartFormRequest.m),
        // unlike top-level headers, which CFHTTPMessage decodes as Latin-1 so no composed sequence
        // can form. Hide every ";" in a Content-Disposition and the whole value is lowercased
        // rather than just its prefix: filename="MixedFour.TXT" was stored as "mixedfour.txt".
        NSRange const range = [value rangeOfString:@";" options:NSLiteralSearch];  // Assume part before ";" separator is case-insensitive

        if (range.location != NSNotFound) {
            value = [[[value substringToIndex:range.location] lowercaseString] stringByAppendingString:[value substringFromIndex:range.location]];
        } else {
            value = [value lowercaseString];
        }
    }

    return value;
}

NSString *WSKTruncateHeaderValue(NSString *value) {
    if (value) {
        NSRange const range = [value rangeOfString:@";" options:NSLiteralSearch];

        if (range.location != NSNotFound) {
            return [value substringToIndex:range.location];
        }
    }

    return value;
}

NSString *WSKExtractHeaderValueParameter(NSString *value, NSString *name) {
    if ((value == nil) || (name.length == 0)) {
        return nil;
    }

    NSCharacterSet *const separators = [NSCharacterSet characterSetWithCharactersInString:@" \t;,"];
    NSString *const token = [name stringByAppendingString:@"="];
    NSUInteger const length = value.length;
    NSUInteger offset = 0;
    while (offset < length) {
        BOOL const match = (offset == 0 || [separators characterIsMember:[value characterAtIndex:offset - 1]]) &&
                           token.length <= length - offset &&
                           [value compare:token
                                  options:(NSLiteralSearch | NSCaseInsensitiveSearch)
                                    range:NSMakeRange(offset, token.length)] == NSOrderedSame;
        if (match) {
            offset += token.length;
            while (offset < length && ([value characterAtIndex:offset] == ' ' || [value characterAtIndex:offset] == '\t')) {
                offset++;
            }
            if (offset == length) {
                return nil;
            }
            if ([value characterAtIndex:offset] != '"') {
                // Preserve commas in unquoted multipart boundaries (RFC 2046).
                NSCharacterSet *const end = [name caseInsensitiveCompare:@"boundary"] == NSOrderedSame ? [NSCharacterSet characterSetWithCharactersInString:@" \t;"] : separators;
                NSUInteger const start = offset;
                while (offset < length && ![end characterIsMember:[value characterAtIndex:offset]]) {
                    offset++;
                }
                return offset > start ? [value substringWithRange:NSMakeRange(start, offset - start)] : nil;
            }
        }

        // Skip entire quoted strings even for other parameters. A filename may
        // itself contain a semicolon, a quoted-pair, or the text " name=".
        if ([value characterAtIndex:offset++] == '"') {
            NSMutableString *const quoted = match ? [NSMutableString string] : nil;
            NSUInteger start = offset;
            while (offset < length) {
                unichar const c = [value characterAtIndex:offset++];
                if (c == '"') {
                    if (match) {
                        [quoted appendString:[value substringWithRange:NSMakeRange(start, offset - start - 1)]];
                        return quoted.length ? quoted : nil;
                    }
                    break;
                }
                if (c == '\\' && offset < length) {
                    if (match) {
                        [quoted appendString:[value substringWithRange:NSMakeRange(start, offset - start - 1)]];
                    }
                    start = offset++;
                }
            }
        }
    }
    return nil;
}

// http://www.w3schools.com/tags/ref_charactersets.asp
NSStringEncoding WSKStringEncodingFromCharset(NSString *charset) {
    NSStringEncoding encoding = kCFStringEncodingInvalidId;

    if (charset) {
        encoding = CFStringConvertEncodingToNSStringEncoding(CFStringConvertIANACharSetNameToEncoding((CFStringRef)charset));
    }

    return (encoding != kCFStringEncodingInvalidId ? encoding : NSUTF8StringEncoding);
}

NSString *WSKFormatRFC822(NSDate *date) {
    __block NSString *string;

    _EnsureDateFormatters();
    dispatch_sync(_dateFormatterQueue, ^{
        string = [_dateFormatterRFC822 stringFromDate:date];
    });
    return string;
}

NSDate *WSKParseRFC822(NSString *string) {
    // Length is checked BEFORE any formatter runs, and this is load-bearing: rejecting a
    // non-date is otherwise linear in its length (three ICU passes plus a double-space
    // collapse), all inside the single process-wide serial queue that also serializes every
    // response's Date header — and If-Modified-Since is parsed for every request, before any
    // handler or authentication. No legal HTTP-date exceeds 33 characters.
    if ((string.length == 0) || (string.length > kMaxHTTPDateLength)) {
        return nil;
    }

    __block NSDate *date;

    _EnsureDateFormatters();
    dispatch_sync(_dateFormatterQueue, ^{
        date = [_dateFormatterRFC822 dateFromString:string];

        if (date == nil) {
            date = [_dateFormatterRFC850 dateFromString:string];
        }

        if (date == nil) {
            // asctime() pads a single-digit day to width two ("Sun Nov  6 ..."), which the
            // "d" specifier does not absorb. Collapsing runs of spaces makes the one legal
            // variant parse without loosening the pattern itself.
            NSString *const collapsed = [string stringByReplacingOccurrencesOfString:@"  " withString:@" "];
            date = [_dateFormatterAsctime dateFromString:collapsed];
        }

        // ICU's tolerance of short year fields turns malformed input into a first- or
        // second-century date rather than nil. Applied to all three spellings, never a subset.
        if ((date != nil) && ([date timeIntervalSinceReferenceDate] < _earliestPlausibleDate)) {
            date = nil;
        }
    });
    return date;
}

NSString *WSKFormatISO8601(NSDate *date) {
    __block NSString *string;

    _EnsureDateFormatters();
    dispatch_sync(_dateFormatterQueue, ^{
        string = [_dateFormatterISO8601 stringFromDate:date];
    });
    return string;
}

NSDate *WSKParseISO8601(NSString *string) {
    __block NSDate *date;

    _EnsureDateFormatters();
    dispatch_sync(_dateFormatterQueue, ^{
        date = [_dateFormatterISO8601 dateFromString:string];
    });
    return date;
}

BOOL WSKIsTextContentType(NSString *type) {
    return ([type hasPrefix:@"text/"] || [type hasPrefix:@"application/json"] || [type hasPrefix:@"application/xml"]);
}

NSString *WSKDescribeData(NSData *data, NSString *type) {
    if (WSKIsTextContentType(type)) {
        NSString *const charset = WSKExtractHeaderValueParameter(type, @"charset");
        NSString *const string = [[NSString alloc] initWithData:data encoding:WSKStringEncodingFromCharset(charset)];

        if (string) {
            return string;
        }
    }

    return [NSString stringWithFormat:@"<%lu bytes>", (unsigned long)data.length];
}

NSString *WSKGetMimeTypeForExtension(NSString *extension, NSDictionary<NSString *, NSString *> *overrides) {
    NSDictionary *const builtInOverrides = @{
        @"css": @"text/css"
    };
    NSString *mimeType = nil;

    extension = [extension lowercaseString];

    if (extension.length) {
        mimeType = overrides[extension];

        if (mimeType == nil) {
            mimeType = builtInOverrides[extension];
        }

        if (mimeType == nil) {
            // Memoized: the LaunchServices-backed UTType lookup dominated PROPFIND's ~1 ms/entry
            // cost. Cached after the override checks (extension→type is the pure part), BOUNDED
            // because clients mint arbitrary extensions and unbounded growth is accumulation.
            static NSCache<NSString *, NSString *> *typeCache = nil;
            static dispatch_once_t once;
            dispatch_once(&once, ^{
                typeCache = [[NSCache alloc] init];
                typeCache.countLimit = 256;
            });
            mimeType = [typeCache objectForKey:extension];

            if (mimeType == nil) {
                // UniformTypeIdentifiers is available unconditionally at the deployment floors
                // this library ships against: no availability check, no CoreServices fallback —
                // a fallback's @available clause has to name each platform by hand, and omitting
                // one is a silent per-platform bug.
                UTType *const type = [UTType typeWithFilenameExtension:extension];
                mimeType = type.preferredMIMEType;

                if (mimeType != nil) {
                    [typeCache setObject:mimeType forKey:extension];
                }
            }
        }
    }

    return mimeType ? mimeType : kWSKDefaultMimeType;
}

NSString *WSKEscapeURLString(NSString *string) {
    NSMutableCharacterSet *const allowed = [[NSCharacterSet URLQueryAllowedCharacterSet] mutableCopy];
    [allowed removeCharactersInString:@":@/?&=+"];
    return [string stringByAddingPercentEncodingWithAllowedCharacters:allowed];
}

NSString *WSKUnescapeURLString(NSString *string) {
    return [string stringByRemovingPercentEncoding];
}

static int _HexDigit(uint8_t c) {
    if (c >= '0' && c <= '9') {
        return c - '0';
    }
    if (c >= 'A' && c <= 'F') {
        return c - 'A' + 10;
    }
    if (c >= 'a' && c <= 'f') {
        return c - 'a' + 10;
    }
    return -1;
}

static NSString *_DecodeFormComponent(const uint8_t *bytes, NSUInteger length, NSStringEncoding encoding) {
    if (length == 0) {
        return @"";
    }
    if (!memchr(bytes, '%', length) && !memchr(bytes, '+', length)) {
        return [[NSString alloc] initWithBytes:bytes length:length encoding:encoding];
    }
    NSMutableData *const data = [NSMutableData dataWithLength:length];
    uint8_t *const decoded = data.mutableBytes;
    NSUInteger count = 0;
    for (NSUInteger i = 0; i < length; i++) {
        uint8_t c = bytes[i];
        if (c == '%') {
            if (length - i < 3) {
                return nil;
            }
            int const high = _HexDigit(bytes[i + 1]);
            int const low = _HexDigit(bytes[i + 2]);
            if (high < 0 || low < 0) {
                return nil;
            }
            c = (uint8_t)((high << 4) | low);
            i += 2;
        } else if (c == '+') {
            c = ' ';
        }
        decoded[count++] = c;
    }
    data.length = count;
    return [[NSString alloc] initWithData:data encoding:encoding];
}

NSDictionary<NSString *, NSString *> *WSKParseURLEncodedFormData(NSData *data, NSStringEncoding encoding) {
    NSMutableDictionary *const parameters = [NSMutableDictionary dictionary];
    const uint8_t *const bytes = data.bytes;
    NSUInteger const length = data.length;
    NSUInteger offset = 0;
    while (offset < length) {
        @autoreleasepool {
            // Only literal separators count. Decode the octets of each component
            // before interpreting its charset, so %E9 can represent a Latin-1 é.
            const uint8_t *const start = bytes + offset;
            const uint8_t *const separator = memchr(start, '&', length - offset);
            const uint8_t *const end = separator ? separator : bytes + length;
            offset = (NSUInteger)(end - bytes) + 1;
            if (start == end) {
                continue;
            }
            const uint8_t *const firstEquals = memchr(start, '=', (NSUInteger)(end - start));
            const uint8_t *const equals = firstEquals ? firstEquals : end;
            const uint8_t *const value = equals < end ? equals + 1 : end;
            NSString *const key = _DecodeFormComponent(start, (NSUInteger)(equals - start), encoding);
            NSString *const decoded = _DecodeFormComponent(value, (NSUInteger)(end - value), encoding);
            if (key && decoded) {
                parameters[key] = decoded;
            }
        }
    }
    return parameters;
}

NSDictionary<NSString *, NSString *> *WSKParseURLEncodedForm(NSString *form) {
    NSData *const data = [form dataUsingEncoding:NSUTF8StringEncoding];
    return data ? WSKParseURLEncodedFormData(data, NSUTF8StringEncoding) : @{};
}

NSString *WSKStringFromSockAddr(const struct sockaddr *addr, BOOL includeService) {
    char hostBuffer[NI_MAXHOST];
    char serviceBuffer[NI_MAXSERV];

    // sa_len is read below before getnameinfo can fail, so a NULL address is a SEGV rather
    // than an error return — and it is reachable: a WSKRequest built by a WSKMatchBlock has
    // no address data until the connection populates it AFTER the block returns. Same "" the
    // getnameinfo failure below returns, so callers need no new case.
    if (addr == NULL) {
        return @"";
    }

    // Always return on failure. Falling through would format two uninitialized stack
    // buffers into the result, leaking stack contents into logs — which is what happened
    // in debug builds whenever WSK_DNOT_REACHED did not actually abort (it is a no-op
    // under a custom or XLFacility logging facility).
    int const result = getnameinfo(addr, addr->sa_len, hostBuffer, sizeof(hostBuffer), serviceBuffer, sizeof(serviceBuffer), NI_NUMERICHOST | NI_NUMERICSERV | NI_NOFQDN);

    if (result != 0) {
        WSK_LOG_ERROR(@"Failed converting socket address to string: %s", gai_strerror(result));
        return @"";
    }

    return includeService ? [NSString stringWithFormat:@"%s:%s", hostBuffer, serviceBuffer] : (NSString *)[NSString stringWithUTF8String:hostBuffer];
}

BOOL WSKNamePassesExtensionAllowList(NSString *name, NSArray<NSString *> *allowedExtensions) {
    return (allowedExtensions == nil) || [allowedExtensions containsObject:[[name pathExtension] lowercaseString]];
}

BOOL WSKEntryPassesExtensionAllowList(NSString *namedName, NSString *resolvedName, NSArray<NSString *> *allowedExtensions) {
    if (!WSKNamePassesExtensionAllowList(namedName, allowedExtensions)) {
        return NO;
    }

    // Only a link presents a second name, and only a differing one is worth asking about.
    if ((resolvedName != nil) && ![resolvedName isEqualToString:namedName]) {
        return WSKNamePassesExtensionAllowList(resolvedName, allowedExtensions);
    }

    return YES;
}

NSString *WSKHostNameWithoutRootLabel(NSString *host) {
    // Only one dot is stripped; "name.local.." remains malformed and is refused.
    return [host hasSuffix:@"."] ? [host substringToIndex:(host.length - 1)] : host;
}

// One home for "authority -> host name (+ port)", shared by the Host allow-list and WebDAV's
// Destination check. Two parsers for this would be the same-rule-twice shape that keeps producing
// defects here — and the two callers ask the same question of the same grammar, differing only in
// the status they answer with.
BOOL WSKSplitAuthority(NSString *authority, NSString *__autoreleasing *outName, NSString *__autoreleasing *outPort, BOOL *outBracketed) {
    NSString *const normalized = [authority lowercaseString];
    NSString *name = normalized;
    NSString *portText = nil;
    BOOL const isBracketed = [normalized hasPrefix:@"["];

    if (isBracketed) {  // Bracketed IPv6 literal, optionally followed by a port
        NSRange const closing = [name rangeOfString:@"]" options:NSLiteralSearch];

        if (closing.location == NSNotFound) {
            return NO;
        }

        NSString *const remainder = [name substringFromIndex:(closing.location + 1)];

        if (remainder.length && ![remainder hasPrefix:@":"]) {
            return NO;
        }

        portText = remainder.length ? [remainder substringFromIndex:1] : nil;
        name = [name substringWithRange:NSMakeRange(1, closing.location - 1)];
    } else {
        // Searched BACKWARDS so an unbracketed IPv6 literal cannot be mistaken for name:port in a
        // way that silently succeeds — it still fails the checks the caller applies afterwards.
        NSRange const colon = [name rangeOfString:@":" options:(NSBackwardsSearch | NSLiteralSearch)];

        if (colon.location != NSNotFound) {
            portText = [name substringFromIndex:(colon.location + 1)];
            name = [name substringToIndex:colon.location];
        }
    }

    if (outName) {
        *outName = WSKHostNameWithoutRootLabel(name);
    }

    if (outPort) {
        *outPort = portText;
    }

    if (outBracketed) {
        *outBracketed = isBracketed;
    }

    return YES;
}

BOOL WSKIsHeaderTokenCharacter(unsigned char character) {
    if (((character >= 'a') && (character <= 'z')) || ((character >= 'A') && (character <= 'Z')) || ((character >= '0') && (character <= '9'))) {
        return YES;
    }

    switch (character) {
    case '!':
    case '#':
    case '$':
    case '%':
    case '&':
    case '\'':
    case '*':
    case '+':
    case '-':
    case '.':
    case '^':
    case '_':
    case '`':
    case '|':
    case '~':
        return YES;
    default:
        return NO;
    }
}

BOOL WSKIsHeaderTokenString(NSString *string) {
    // 1*tchar: at least one character, every one of them a tchar. Compared over UTF-8 bytes so a
    // non-ASCII name fails on its lead byte rather than being silently truncated somewhere later.
    NSData *const bytes = [string dataUsingEncoding:NSUTF8StringEncoding];

    if (bytes.length == 0) {
        return NO;
    }

    unsigned char const *const buffer = bytes.bytes;

    for (NSUInteger i = 0; i < bytes.length; i++) {
        if (!WSKIsHeaderTokenCharacter(buffer[i])) {
            return NO;
        }
    }

    return YES;
}

WSKServerErrorHTTPStatusCode WSKServerErrorStatusCodeForError(NSError *error) {
    if (error == nil) {
        return kWSKHTTPStatusCode_InternalServerError;
    }

    // NSFileManager reports a full volume as a Cocoa error, but the POSIX errno survives under
    // NSUnderlyingError for the calls that go through it, and EDQUOT never gets a Cocoa code of
    // its own. Both spellings have to be read or the mapping closes only half the class.
    for (NSError *candidate = error; candidate != nil; candidate = candidate.userInfo[NSUnderlyingErrorKey]) {
        if ([candidate.domain isEqualToString:NSCocoaErrorDomain] && (candidate.code == NSFileWriteOutOfSpaceError)) {
            return kWSKHTTPStatusCode_InsufficientStorage;
        }

        if ([candidate.domain isEqualToString:NSPOSIXErrorDomain] && ((candidate.code == ENOSPC) || (candidate.code == EDQUOT))) {
            return kWSKHTTPStatusCode_InsufficientStorage;
        }
    }

    return kWSKHTTPStatusCode_InternalServerError;
}

NSString *WSKGetPrimaryIPAddress(BOOL useIPv6) {
    NSString *address = nil;

#if TARGET_OS_IPHONE
#if !TARGET_IPHONE_SIMULATOR && !TARGET_OS_TV
    const char *primaryInterface = "en0";  // WiFi interface on iOS
#endif
#else
    const char *primaryInterface = NULL;
    SCDynamicStoreRef store = SCDynamicStoreCreate(kCFAllocatorDefault, CFSTR("WSKWebServer"), NULL, NULL);

    if (store) {
        CFPropertyListRef info = SCDynamicStoreCopyValue(store, CFSTR("State:/Network/Global/IPv4"));  // There is no equivalent for IPv6 but the primary interface should be the same

        if (info) {
            NSString *const interface = ((__bridge NSDictionary *)info)[@"PrimaryInterface"];

            if (interface) {
                primaryInterface = [[NSString stringWithString:interface] UTF8String];  // Copy string to auto-release pool
            }

            CFRelease(info);
        }

        CFRelease(store);
    }

    if (primaryInterface == NULL) {
        primaryInterface = "lo0";
    }

#endif /* if TARGET_OS_IPHONE */
    struct ifaddrs *list;

    if (getifaddrs(&list) >= 0) {
        for (struct ifaddrs *ifap = list; ifap; ifap = ifap->ifa_next) {
#if TARGET_IPHONE_SIMULATOR || TARGET_OS_TV

            // Assume en0 is Ethernet and en1 is WiFi since there is no way to use SystemConfiguration framework in iOS Simulator
            // Assumption holds for Apple TV running tvOS
            if (strcmp(ifap->ifa_name, "en0") && strcmp(ifap->ifa_name, "en1"))
#else

            if (strcmp(ifap->ifa_name, primaryInterface))
#endif
            {
                continue;
            }

            if ((ifap->ifa_flags & IFF_UP) && ifap->ifa_addr && ((!useIPv6 && (ifap->ifa_addr->sa_family == AF_INET)) || (useIPv6 && (ifap->ifa_addr->sa_family == AF_INET6)))) {  // getifaddrs can return entries with a NULL ifa_addr
                address = WSKStringFromSockAddr(ifap->ifa_addr, NO);
                break;
            }
        }

        freeifaddrs(list);
    }

    return address;
}

NSString *WSKComputeMD5Digest(NSString *format, ...) {
    va_list arguments;

    va_start(arguments, format);
    NSString *const string = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    // Hash the whole byte string, not up to the first NUL. A NUL survives from the wire into
    // request.headers, so a -UTF8String/strlen pair let a client end the hashed input early:
    // for a Digest nonce of "<hex>\0X" the per-process secret never reached the digest, and
    // its integrity tag could be computed by anyone. Not an auth bypass on its own (the
    // response digest still needs HA1) but it defeats the "we minted this nonce" property.
    NSData *const bytes = [string dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char md5[CC_MD5_DIGEST_LENGTH];
    // MD5 is mandated by HTTP Digest Auth (RFC 2617). No non-deprecated replacement exists.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_MD5(bytes.bytes, (CC_LONG)bytes.length, md5);
#pragma clang diagnostic pop
    char buffer[2 * CC_MD5_DIGEST_LENGTH + 1];

    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; ++i) {
        unsigned char byte = md5[i];
        unsigned char byteHi = (byte & 0xF0) >> 4;
        buffer[2 * i + 0] = byteHi >= 10 ? 'a' + byteHi - 10 : '0' + byteHi;
        unsigned char byteLo = byte & 0x0F;
        buffer[2 * i + 1] = byteLo >= 10 ? 'a' + byteLo - 10 : '0' + byteLo;
    }

    buffer[2 * CC_MD5_DIGEST_LENGTH] = 0;
    return (NSString *)[NSString stringWithUTF8String:buffer];
}

BOOL WSKSocketHasUnreadInboundData(int socket) {
    int pending = 0;

    if (ioctl(socket, FIONREAD, &pending) != 0) {
        return NO;
    }

    return (pending > 0);
}

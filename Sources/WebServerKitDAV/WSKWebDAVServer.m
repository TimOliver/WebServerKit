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
#error WSKWebDAVServer requires ARC
#endif

// WebDAV specifications: http://webdav.org/specs/rfc4918.html

// Requires "HEADER_SEARCH_PATHS = $(SDKROOT)/usr/include/libxml2" in Xcode build settings
#import "WSKWebDAVServer.h"

#import <dirent.h>
#import <libxml/parser.h>
#import <libxml/uri.h>
#import <libxml/valid.h>
#import <sys/xattr.h>
#import <unistd.h>

#import "WSKDataRequest.h"
#import "WSKDataResponse.h"
#import "WSKErrorResponse.h"
#import "WSKFileRequest.h"
#import "WSKFileResponse.h"
#import "WSKFunctions.h"
#import "WSKPrivate.h"

#define kXMLParseOptions (XML_PARSE_NONET | XML_PARSE_RECOVER | XML_PARSE_NOBLANKS | XML_PARSE_COMPACT | XML_PARSE_NOWARNING | XML_PARSE_NOERROR)

// A DAV request body is a property list or a lock description: real clients send a few
// hundred bytes. libxml2 builds a DOM many times the size of an element-dense source,
// and that DOM is not covered by the request-side memory budget — which bounds the bytes
// we receive, not what a handler subsequently builds out of them. A 16 MB PROPFIND body
// of empty elements took the process from 5 MB to 561 MB and still answered 207.
#define kDAVMaxRequestBodyLength (256 * 1024)
#define kDAVMaxListingEntries 32768
#define kDAVMaxListingLength (8 * 1024 * 1024)
#define kDAVMaxLocks 256
#define kDAVMaxLockSeconds 600

// What a PROPFIND body asked for. The old model was a bitmask of the four live properties and an
// unrecognised name was logged and dropped — which is why a requested-but-unavailable property got
// no acknowledgement at all, and why <propname/> could not be answered. RFC 4918 §9.1 requires both:
// a property that cannot be returned is reported in its own propstat with 404, and propname returns
// the NAMES with empty values. Remembering the request is what makes either expressible.
typedef NS_ENUM(NSInteger, DAVPropFindKind) {
    kDAVPropFind_AllProp = 0,
    kDAVPropFind_PropName,
    kDAVPropFind_Named
};

typedef NS_ENUM(NSInteger, DAVProperties) {
    kDAVProperty_ResourceType = (1 << 0),
    kDAVProperty_CreationDate = (1 << 1),
    kDAVProperty_LastModified = (1 << 2),
    kDAVProperty_ContentLength = (1 << 3),
    // The four above were all PROPFIND published; everything else answered with a 404 propstat, so
    // PROPFIND actively contradicted GET about the same resource — GET sends an ETag and a
    // Content-Type while PROPFIND reported no such property exists. RFC 4918 §15.5/§15.6 make both
    // SHOULDs precisely because the matching header is sent, §15.2 asks for displayname on every
    // compliant resource, and §18.2 makes supportedlock and lockdiscovery part of the class 2 this
    // server advertises to Finder.
    kDAVProperty_ETag = (1 << 4),
    kDAVProperty_ContentType = (1 << 5),
    kDAVProperty_DisplayName = (1 << 6),
    kDAVProperty_SupportedLock = (1 << 7),
    kDAVProperty_LockDiscovery = (1 << 8),
    kDAVAllProperties = kDAVProperty_ResourceType | kDAVProperty_CreationDate | kDAVProperty_LastModified | kDAVProperty_ContentLength |
                        kDAVProperty_ETag | kDAVProperty_ContentType | kDAVProperty_DisplayName | kDAVProperty_SupportedLock | kDAVProperty_LockDiscovery
};

// The same names select live properties and identify requested properties that could not
// be returned. Prefix spelling is irrelevant; only the exact DAV: namespace selects this map.
static const struct {
    NSString *__unsafe_unretained name;
    DAVProperties property;
} kDAVLiveProperties[] = {
    {@"resourcetype", kDAVProperty_ResourceType},
    {@"creationdate", kDAVProperty_CreationDate},
    {@"getlastmodified", kDAVProperty_LastModified},
    {@"getcontentlength", kDAVProperty_ContentLength},
    {@"getetag", kDAVProperty_ETag},
    {@"getcontenttype", kDAVProperty_ContentType},
    {@"displayname", kDAVProperty_DisplayName},
    {@"supportedlock", kDAVProperty_SupportedLock},
    {@"lockdiscovery", kDAVProperty_LockDiscovery}};

static DAVProperties _DAVLivePropertyForName(NSString *namespaceHref, NSString *localName) {
    if ([namespaceHref isEqualToString:@"DAV:"]) {
        for (NSUInteger index = 0; index < sizeof(kDAVLiveProperties) / sizeof(kDAVLiveProperties[0]); index++) {
            if ([localName isEqualToString:kDAVLiveProperties[index].name]) {
                return kDAVLiveProperties[index].property;
            }
        }
    }
    return 0;
}

NS_ASSUME_NONNULL_BEGIN

// Apply the XML limit both to known lengths before 100 Continue and to bytes
// delivered after dechunking and content decoding.
@interface WSKDAVDataRequest : WSKDataRequest
@end

@implementation WSKDAVDataRequest
- (NSUInteger)maximumBodyLength {
    return MIN([super maximumBodyLength], kDAVMaxRequestBodyLength);
}

- (BOOL)writeData:(NSData *)data error:(NSError **)error {
    NSUInteger const limit = self.maximumBodyLength;
    if (self.data.length > limit || data.length > limit - self.data.length) {
        if (error) {
            *error = [NSError errorWithDomain:kWSKErrorDomain code:kWSKRequestBodyError_TooLarge userInfo:nil];
        }
        return NO;
    }
    return [super writeData:data error:error];
}
@end

// Finder requests exclusive Depth: 0 write locks. Keep a bounded, per-server
// registry. Mutation checks and lock changes share the filesystem commit lock.
@interface WSKDAVLock : NSObject
@property (nonatomic, copy) NSString *token;
@property (nonatomic, copy) NSString *root;
@property (nonatomic, copy, nullable) NSString *owner;
@property (nonatomic) NSTimeInterval expires;
@end

@implementation WSKDAVLock
@end

@interface WSKWebDAVServer (Methods)
- (nullable WSKResponse *)performOPTIONS:(WSKRequest *)request;
- (nullable WSKResponse *)performGET:(WSKRequest *)request;
- (nullable WSKResponse *)performPUT:(WSKFileRequest *)request;
- (nullable WSKResponse *)performDELETE:(WSKRequest *)request;
- (nullable WSKResponse *)performMKCOL:(WSKDataRequest *)request;
- (nullable WSKResponse *)performCOPY:(WSKRequest *)request isMove:(BOOL)isMove;
- (nullable WSKResponse *)performPROPFIND:(WSKDataRequest *)request;
- (nullable WSKResponse *)performPROPPATCH:(WSKDataRequest *)request;
- (nullable WSKResponse *)performLOCK:(WSKDataRequest *)request;
- (nullable WSKResponse *)performUNLOCK:(WSKRequest *)request;
@end

NS_ASSUME_NONNULL_END

@implementation WSKWebDAVServer {
    // Coordinate final validation with every DAV filesystem mutation, including sibling staging
    // and rollback. A directory MOVE/COPY must not carry another request's staging file away.
    // Receiving request bodies, authorization callbacks and reads stay outside this lock. A large
    // COPY or recursive removal can delay other commits; using one lock also covers path aliases
    // and overlapping collections without retaining a growing registry of per-path locks.
    NSObject *_resourceMutationLock;
    NSMutableDictionary<NSString *, WSKDAVLock *> *_locks;
}

@dynamic delegate;

- (instancetype)initWithUploadDirectory:(NSString *)path {
    if ((self = [super init])) {
        // Standardize once. Every request resolves the served root with realpath(3) to
        // check containment, and that fails outright for a host-app path carrying a tilde
        // or a trailing separator — which fails closed, i.e. every request gets a 403.
        _uploadDirectory = [[path stringByStandardizingPath] copy];
        _resourceMutationLock = [[NSObject alloc] init];
        _locks = [NSMutableDictionary dictionary];
        WSKWebDAVServer *const __unsafe_unretained server = self;

        // 9.1 PROPFIND method
        [self addDefaultHandlerForMethod:@"PROPFIND"
                            requestClass:[WSKDAVDataRequest class]
                            processBlock:^WSKResponse *(WSKRequest *request) {
                                return [server performPROPFIND:(WSKDataRequest *)request];
                            }];

        // 9.2 PROPPATCH method
        [self addDefaultHandlerForMethod:@"PROPPATCH"
                            requestClass:[WSKDAVDataRequest class]
                            processBlock:^WSKResponse *(WSKRequest *request) {
                                return [server performPROPPATCH:(WSKDataRequest *)request];
                            }];

        // 9.3 MKCOL Method
        [self addDefaultHandlerForMethod:@"MKCOL"
                            requestClass:[WSKDAVDataRequest class]
                            processBlock:^WSKResponse *(WSKRequest *request) {
                                return [server performMKCOL:(WSKDataRequest *)request];
                            }];

        // 9.4 GET & HEAD methods
        [self addDefaultHandlerForMethod:@"GET"
                            requestClass:[WSKRequest class]
                            processBlock:^WSKResponse *(WSKRequest *request) {
                                return [server performGET:request];
                            }];

        // 9.6 DELETE method
        [self addDefaultHandlerForMethod:@"DELETE"
                            requestClass:[WSKRequest class]
                            processBlock:^WSKResponse *(WSKRequest *request) {
                                return [server performDELETE:request];
                            }];

        // 9.7 PUT method
        [self addDefaultHandlerForMethod:@"PUT"
                            requestClass:[WSKFileRequest class]
                            processBlock:^WSKResponse *(WSKRequest *request) {
                                return [server performPUT:(WSKFileRequest *)request];
                            }];

        // 9.8 COPY method
        [self addDefaultHandlerForMethod:@"COPY"
                            requestClass:[WSKRequest class]
                            processBlock:^WSKResponse *(WSKRequest *request) {
                                return [server performCOPY:request isMove:NO];
                            }];

        // 9.9 MOVE method
        [self addDefaultHandlerForMethod:@"MOVE"
                            requestClass:[WSKRequest class]
                            processBlock:^WSKResponse *(WSKRequest *request) {
                                return [server performCOPY:request isMove:YES];
                            }];

        // 9.10 LOCK method
        [self addDefaultHandlerForMethod:@"LOCK"
                            requestClass:[WSKDAVDataRequest class]
                            processBlock:^WSKResponse *(WSKRequest *request) {
                                return [server performLOCK:(WSKDataRequest *)request];
                            }];

        // 9.11 UNLOCK method
        [self addDefaultHandlerForMethod:@"UNLOCK"
                            requestClass:[WSKRequest class]
                            processBlock:^WSKResponse *(WSKRequest *request) {
                                return [server performUNLOCK:request];
                            }];

        // 10.1 OPTIONS method / DAV Header
        [self addDefaultHandlerForMethod:@"OPTIONS"
                            requestClass:[WSKRequest class]
                            processBlock:^WSKResponse *(WSKRequest *request) {
                                return [server performOPTIONS:request];
                            }];
    }

    return self;
}

@end

@implementation WSKWebDAVServer (Methods)

// RFC 4918 §1.4 adopts the ABNF of RFC 2616 §2.1, in which a quoted literal is case-insensitive.
// "T", "F" and "infinity" are all such literals, so "f" and "Infinity" are conformant spellings
// and must mean what the client meant. Comparing them with -isEqualToString: made the exact byte
// "F" the ONLY spelling that meant "do not overwrite", and every other one — "f", "False", "no",
// an empty value — permission to destroy the destination, answered 204. That direction fails
// OPEN, which is why it mattered; the Depth pair has the identical shape and fails closed.
static inline BOOL _HeaderTokenIs(NSString *value, NSString *token) {
    return (value != nil) && ([value caseInsensitiveCompare:token] == NSOrderedSame);
}

// The entity-tag list evaluation lives in WSKEntityTagMatchesList (one home, shared with the
// connection's read-side precondition check since the eighteenth pass).

// RFC 9110 §13.1.1 requires an origin server NOT to perform the method when If-Match evaluates
// false. Nothing here did: preconditions were evaluated only in -overrideResponse:forRequest:,
// which runs AFTER the handler has already written, and compares against a response ETag that a
// 201/204 does not carry — so no 412 could ever be produced. If-Match was not parsed anywhere in
// the tree at all. The lost-update protection a WebDAV client believes it has did not exist, so
// two clients editing one file each silently overwrote the other.
//
// Called from every verb that replaces or destroys the resource it addresses — PUT, DELETE, MOVE
// and COPY — rather than only from PUT where it was found. Evaluated against the resource as it
// is on disk, before any destructive step, and against the same tag WSKFileResponse issues.
- (nullable WSKResponse *)_preconditionFailureForRequest:(WSKRequest *)request atPath:(NSString *)absolutePath {
    NSString *const ifMatch = request.headers[@"If-Match"];
    NSString *const ifNoneMatch = request.headers[@"If-None-Match"];
    // The date form of the same guarantee, and it was not read anywhere in the tree: a client that
    // said "If-Unmodified-Since: <a date the file is newer than>" had its resource destroyed and was
    // told the method succeeded. Same lost-update failure the entity-tag form was fixed for, left
    // open in the spelling a date-only client uses.
    NSString *const ifUnmodifiedSince = request.headers[@"If-Unmodified-Since"];

    if ((ifMatch == nil) && (ifNoneMatch == nil) && (ifUnmodifiedSince == nil)) {
        return nil;
    }

    struct stat info;
    // `stated` covers collections too, which the entity-tag path never reached because a tag is
    // only minted for a regular file. A date condition is meaningful for a collection — DELETE of
    // one is a destructive method like any other — so this deliberately admits a new refusal there.
    BOOL const stated = (stat([absolutePath fileSystemRepresentation], &info) == 0);
    BOOL const exists = stated && ((info.st_mode & S_IFMT) == S_IFREG);
    NSString *const currentTag = exists ? WSKEntityTagForFileInfo(&info) : nil;

    // Evaluation order is RFC 9110 §13.2.2: If-Match, then If-Unmodified-Since ONLY in its absence,
    // then If-None-Match — which step 3 evaluates whatever the earlier steps did. Only step 2 is
    // conditional on step 1; writing all three as one else-if ladder made a satisfied If-Match skip
    // the client's If-None-Match entirely, so "replace this exact version, but only if it is still
    // there" performed the write and reported success on a condition it never checked.
    // If-Modified-Since plays no part in a state-changing method.
    if (ifMatch != nil) {
        if (!WSKEntityTagMatchesList(stated, currentTag, ifMatch, YES)) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_PreconditionFailed message:@"\"If-Match\" precondition failed for \"%@\"", request.path];
        }
    } else if (ifUnmodifiedSince != nil) {
        NSDate *const limit = WSKParseRFC822(ifUnmodifiedSince);

        // A date this server cannot parse is ignored rather than treated as failed, per RFC 9110
        // §13.1.4. NOTE the cap that leaves: WSKParseRFC822 reads only the RFC 1123 form, so the
        // RFC 850 and asctime spellings §5.6.7 also requires a server to accept parse to nil and
        // the method PROCEEDS. That is shared with If-Modified-Since and If-Range rather than
        // introduced here, so this closes the common spelling and not the whole class.
        // Truncated to whole seconds through a named local rather than casting the call directly:
        // -Weverything's -Wbad-function-cast flags a cast applied to a function result, and this
        // project builds Debug with it.
        double const limitSeconds = floor(limit.timeIntervalSince1970);

        if (stated && (limit != nil) && ((time_t)limitSeconds < info.st_mtimespec.tv_sec)) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_PreconditionFailed message:@"\"If-Unmodified-Since\" precondition failed for \"%@\"", request.path];
        }
    }

    // Step 3, reached however steps 1 and 2 were answered. The nil check is explicit rather than
    // left to the matcher: a nil list reaching it relies on messaging nil, which this codebase has
    // been bitten by often enough to spell out at the call site.
    if ((ifNoneMatch != nil) && WSKEntityTagMatchesList(stated, currentTag, ifNoneMatch, NO)) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_PreconditionFailed message:@"\"If-None-Match\" precondition failed for \"%@\"", request.path];
    }

    return nil;
}

- (BOOL)_checkFileExtension:(NSString *)fileName {
    return WSKNamePassesExtensionAllowList(fileName, self.allowedFileExtensions);
}

// Both names an entry presents must satisfy the allow-list; see WSKEntryPassesExtensionAllowList.
// An absent or identical resolved name reduces to the single-name rule.
- (BOOL)_checkFileExtensionForName:(NSString *)namedName resolvedName:(nullable NSString *)resolvedName {
    return WSKEntryPassesExtensionAllowList(namedName, resolvedName, self.allowedFileExtensions);
}

// A destructive verb must refuse whatever a direct request would refuse; see
// WSKFirstUnvettableItemAtPath, which documents the rule and its two judgement calls. Reached from
// both destructive shapes, because each has been a hole in turn: DELETE of a collection removes its
// whole subtree, and MOVE/COPY destroy exactly as much through Overwrite (a collection
// *destination* named "Backup.txt" satisfies the file-source form).
- (nullable NSString *)_firstUnvettableItemAtPath:(NSString *)absolutePath isDirectory:(BOOL)isDirectory {
    return WSKFirstUnvettableItemAtPath(absolutePath, isDirectory, self.allowedFileExtensions);
}

// Yields the entry the client NAMED rather than what it points at; see
// WSKNamedEntryPathForRelativePath. Used by the verbs that REMOVE or RELOCATE an entry (DELETE, and
// MOVE/COPY on both source and destination), because `rm latest` removes the alias and
// `mv a latest` replaces it; only reads follow a link.
- (nullable NSString *)_namedEntryPathForRelativePath:(NSString *)relativePath hidden:(BOOL *)outHidden {
    return WSKNamedEntryPathForRelativePath(relativePath, _uploadDirectory, _allowHiddenItems, outHidden);
}

// Resolve ONCE, following a final symlink; see WSKResolvedPathForRelativePath. Callers must act on
// the RETURNED path: judging containment with one realpath and hiddenness with another meant two
// observations that need not agree, and a symlink retargeted between them served content from
// outside the share and landed a PUT outside it.
- (nullable NSString *)_resolvedPathForRelativePath:(NSString *)relativePath hidden:(BOOL *)outHidden {
    return WSKResolvedPathForRelativePath(relativePath, _uploadDirectory, _allowHiddenItems, outHidden);
}

// Dead properties — the arbitrary name/value pairs PROPPATCH stores — live in a single extended
// attribute holding a property list keyed in Clark notation ("{namespace}localname"). One blob
// rather than one xattr per property so the key never has to be escaped into an xattr name, and so
// a set of properties is written in one call and cannot half-apply.
//
// Deliberately NOT added to WSKFunctions: this is WebDAV's business, and that header is public, so
// putting it there would widen the API for a build-graph reason. See the structural-cleanup note.
static NSString *const kDAVDeadPropertyAttribute = @"com.webserverkit.dav.deadproperties";

// What one resource may accumulate in dead properties, across every PROPPATCH ever sent to it.
// kDAVMaxRequestBodyLength bounds a single request; this bounds the STORE, which is the quantity
// that outlives the request — it survives restarts, it is echoed back amplified by every allprop
// PROPFIND, and nothing else reclaims it. Without it a client could keep adding properties
// indefinitely: measured at 1.28 MB on a 19-byte file, answered by a 1.29 MB PROPFIND response.
//
#define kDAVMaxDeadPropertyStorageLength (64 * 1024)

static NSUInteger _PropertyValueLength(NSObject *value) {
    return [value isKindOfClass:[NSData class]] ? [(NSData *)value length] : [(NSString *)value length];
}

// Plists may deduplicate repeated values. Apply the same cumulative bound on
// expanded values when writing as when reading, across successive updates.
static BOOL _ConsumePropertyBudget(NSString *key, NSObject *value, NSUInteger *remaining) {
    NSUInteger const length = key.length + _PropertyValueLength(value);
    if (length > *remaining) {
        return NO;
    }
    *remaining -= length;
    return YES;
}

// NO on failure, with errno left as the filesystem set it. Filesystems that cannot store extended
// attributes at all — exFAT among them — report ENOTSUP, and the caller turns that into a
// per-property 403 rather than pretending the property was stored. Over the storage cap it reports
// EDQUOT, which the caller maps to 507: "no room" is what happened, and it is not the client's
// request that was forbidden.
static BOOL _SetDeadPropertiesAtPath(NSString *path, NSDictionary<NSString *, id> *properties) {
    const char *const filePath = [path fileSystemRepresentation];

    if (properties.count == 0) {
        return (removexattr(filePath, [kDAVDeadPropertyAttribute UTF8String], 0) == 0) || (errno == ENOATTR);
    }

    NSUInteger remaining = kDAVMaxRequestBodyLength;
    for (NSString *key in properties) {
        if (!_ConsumePropertyBudget(key, properties[key], &remaining)) {
            errno = EDQUOT;
            return NO;
        }
    }
    NSData *const data = [NSPropertyListSerialization dataWithPropertyList:properties format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];

    if (data == nil) {
        errno = EINVAL;
        return NO;
    }

    // Judged on the SERIALIZED whole, after the merge, so it bounds what the resource ends up
    // holding rather than the size of any one instruction. A removal shrinks the plist and so can
    // never be refused by this: a full store must stay possible to empty.
    if (data.length > kDAVMaxDeadPropertyStorageLength) {
        errno = EDQUOT;
        return NO;
    }

    return setxattr(filePath, [kDAVDeadPropertyAttribute UTF8String], data.bytes, data.length, 0, 0) == 0;
}

// PUT and depth-zero collection COPY both stage a new item that must inherit the original
// resource's dead properties (including DAV:displayname). Preserve the stored bytes exactly,
// including attributes written by another application. A read failure must abort publication.
// Called with _resourceMutationLock held, before anything at the destination is changed.
- (BOOL)_copyDeadPropertiesAtPath:(NSString *)path toPath:(NSString *)stagingPath error:(NSError **)error {
    const char *const attribute = [kDAVDeadPropertyAttribute UTF8String];
    ssize_t const size = getxattr([path fileSystemRepresentation], attribute, NULL, 0, 0, 0);
    int failure = 0;

    if (size < 0) {
        failure = errno;

        if ((failure == ENOATTR) || (failure == ENOTSUP)) {
            return YES;
        }
    } else if (size > kDAVMaxDeadPropertyStorageLength) {
        // Honor the same bound as PROPPATCH, including attributes written outside this server.
        failure = EDQUOT;
    } else {
        NSMutableData *const data = [NSMutableData dataWithLength:(NSUInteger)size];
        ssize_t const copied = getxattr([path fileSystemRepresentation], attribute, data.mutableBytes, (size_t)size, 0, 0);

        if (copied < 0) {
            failure = errno;
        } else if (copied != size) {
            // An external writer changed the attribute between sizing and reading it.
            failure = EAGAIN;
        } else if (setxattr([stagingPath fileSystemRepresentation], attribute, data.bytes, (size_t)size, 0, 0) == 0) {
            return YES;
        } else {
            failure = errno;
        }
    }

    if (error) {
        *error = WSKMakePosixError(failure);
    }

    return NO;
}

// "{namespace}localname", the unambiguous spelling of a qualified name, and the element markup to
// echo it back with. A property in no namespace is keyed by its bare name.
static NSString *_DeadPropertyKey(NSString *namespaceHref, NSString *localName) {
    return namespaceHref.length ? [NSString stringWithFormat:@"{%@}%@", namespaceHref, localName] : localName;
}

// Is every byte of this string reachable through its C representation? -UTF8String stops at the
// first NUL, so any validator built on it judges a PREFIX while the whole string is what gets
// written out — the truncation class this record has recorded seven times, and the re-fuzz of the
// property functions found it in BOTH validators below within minutes of each other. ONE home, so
// the next validator added here inherits the answer.
static BOOL _IsWholeUTF8String(NSString *string, const char *utf8) {
    return (utf8 != NULL) && (strlen(utf8) == [string lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
}

// Can this local name be written back as an XML element name? Neither a colon nor a closing brace
// can appear in an NCName, and each arrives here for exactly one reason.
//
// A COLON: PROPFIND reads with XML_PARSE_RECOVER, so a property whose namespace
// prefix was never DECLARED survives with the prefix baked into node->name — "Z:note", with
// node->ns NULL and nothing anywhere declaring Z.
//
// A BRACE: the name was not parsed at all but DERIVED, by splitting a "{href}localname" key at its
// first "}" — so a key written by an older build from a namespace URI containing one splits in the
// wrong place and hands back "b}note". Refusing the URI on the way in (see
// _PropertyNamespaceIsRepresentable) stops new ones; refusing the derived name here is what lets a
// store already poisoned heal on upgrade instead of staying unreadable forever.
//
// Emitting either produces a document no conformant client can parse, and an element NAME cannot be
// escaped into legality the way a value can. Worse, storing one makes the damage persistent and
// contagious: every later allprop PROPFIND of the resource re-emits the key, so the Depth:1 listing
// of the PARENT directory is unparseable too — one poisoned file takes out the folder. Such a name
// is refused rather than stored, and any key already on disk from before these checks is skipped
// when writing a response instead of corrupting it.
static BOOL _PropertyLocalNameIsRepresentable(NSString *localName) {
    // Ask libxml2 whether it is an NCName rather than blacklisting characters, for the same reason
    // the namespace check asks xmlParseURI: the blacklist was wrong twice. It began as ":" alone,
    // gained "}" when a namespace could smuggle one into the DERIVED name, and a re-fuzz of this
    // function then produced `{n:}a{bnbn` — a key an older build could have written, whose derived
    // name `a{bnbn` carries a "{" that is no more a legal XML name character than the other two.
    // Any character the split can leave here is fair game, so test the actual property.
    const char *const utf8 = [localName UTF8String];

    if ((localName.length == 0) || !_IsWholeUTF8String(localName, utf8)) {
        return NO;
    }

    return xmlValidateNCName((const xmlChar *)utf8, 0) == 0;
}

// The same question about the other half of the key, asked twice because the first answer was too
// narrow.
//
// The KEY reason: "{href}localname" is read back by splitting at the FIRST "}", so a URI containing
// one splits in the wrong place — xmlns:Z="urn:a}b" stores {urn:a}b}note and emits
// <W:b}note xmlns:W="urn:a"/>, whose prefix IS declared and whose name is still not XML.
//
// The CLIENT reason, which the "}" check alone missed: a namespace name is required to be a URI
// reference, and a Cocoa client parses a 207 with NSXMLDocument, which refuses the WHOLE document
// when one is not. Measured over 19 spellings against a live server: a space, tab, newline, NBSP,
// ">", "%", "^", "`", "{", "|", "\" or any non-ASCII character each make NSXMLDocument reject the
// resource's allprop AND its parent's Depth:1 listing, for as long as the property exists.
// NSXMLParser, WebDAVFS, neon and rclone tolerate every one of them, which is why only the "}"
// spelling — the one that also breaks the key — was caught the first time.
//
// So ask libxml2 the question directly rather than enumerating characters: xmlParseURI is the same
// implementation the client-side check comes from. Measured against NSXMLDocument on all 19
// spellings they agree on 17, and the two where xmlParseURI is stricter ("<" and a bare quote) are
// excluded from a URI by RFC 3986 anyway. The explicit "}" test stays in front of it: that one
// protects the key encoding, which would still be broken if libxml2 ever loosened.
static BOOL _PropertyNamespaceIsRepresentable(NSString *namespaceHref) {
    if ([namespaceHref rangeOfString:@"}" options:NSLiteralSearch].location != NSNotFound) {
        return NO;
    }

    if (namespaceHref.length == 0) {
        return YES;  // A property in no namespace at all; keyed by its bare local name.
    }

    const char *const utf8 = [namespaceHref UTF8String];

    if (!_IsWholeUTF8String(namespaceHref, utf8)) {
        return NO;  // A NUL would be validated away and then emitted; see _IsWholeUTF8String.
    }

    xmlURIPtr const uri = xmlParseURI(utf8);

    if (uri == NULL) {
        return NO;
    }

    xmlFreeURI(uri);

    return YES;
}

// The namespace URI of a property element, with libxml2's own escaping undone — ONE home, because
// both parsers ask this question and a disagreement between them means a property can be stored
// under a key the other can never name.
//
// libxml2 writes every "&" in a namespace URI as "&#38;" while parsing the attribute value, and
// does it to nothing else (measured across &, <, >, ", ' and whitespace). Left alone it goes into
// the key and is published verbatim, so a client declaring xmlns:Z="urn:a&b" is told its property
// lives in "urn:a&#38;b". Undoing it is exactly inverse — every "&" was escaped, so every "&#38;"
// came from one — and therefore lossless: a URI whose literal text is "&#38;" arrives as
// "&#38;#38;" and comes back out whole.
static NSString *_PropertyNamespaceHref(xmlNodePtr node) {
    if (!node->ns || !node->ns->href) {
        return @"";  // A property in no namespace at all, keyed by its bare local name.
    }

    NSString *const href = [NSString stringWithUTF8String:(const char *)node->ns->href];

    if (href == nil) {
        return @"";  // Not valid UTF-8; nothing may reach the key formatter as nil.
    }

    return [href stringByReplacingOccurrencesOfString:@"&#38;" withString:@"&" options:NSLiteralSearch range:NSMakeRange(0, href.length)];
}

// nil for a key whose local name cannot be an element name — see _PropertyLocalNameIsRepresentable.
// Requests carrying one are refused before anything is stored, so this only meets keys written by
// an older build; skipping them keeps the rest of the document well-formed, which is the difference
// between one lost property and an unparseable listing. Every call site must handle nil.
static NSString *_Nullable _DeadPropertyElement(NSString *key) {
    // Literal: a combining mark starting the localname hides the "}" from the default search.
    NSRange const close = [key rangeOfString:@"}" options:NSLiteralSearch];

    if (![key hasPrefix:@"{"] || (close.location == NSNotFound)) {
        return _PropertyLocalNameIsRepresentable(key) ? [NSString stringWithFormat:@"<%@/>", _XMLEscape(key)] : nil;
    }

    NSString *const href = [key substringWithRange:NSMakeRange(1, close.location - 1)];
    NSString *const name = [key substringFromIndex:(close.location + 1)];

    if (!href.length || !_PropertyNamespaceIsRepresentable(href) || !_PropertyLocalNameIsRepresentable(name)) {
        return nil;
    }

    if ([href isEqualToString:@"DAV:"]) {
        return [NSString stringWithFormat:@"<D:%@/>", _XMLEscape(name)];
    }

    return [NSString stringWithFormat:@"<W:%@ xmlns:W=\"%@\"/>", _XMLEscape(name), _XMLEscape(href)];
}

// Writes and persisted XML require declared namespaces and well-formed XML.
// Preserve whitespace in property values and reject DTDs.
static xmlDocPtr _StrictDAVDocument(NSData *data) {
    if (data.length == 0 || data.length > kDAVMaxRequestBodyLength) {
        return NULL;
    }
    xmlParserCtxtPtr const context = xmlNewParserCtxt();
    if (!context) {
        return NULL;
    }
    xmlDocPtr document = xmlCtxtReadMemory(context, data.bytes, (int)data.length, NULL, NULL, XML_PARSE_NONET | XML_PARSE_NOWARNING | XML_PARSE_NOERROR);
    if (document && (!context->wellFormed || !context->nsWellFormed || document->intSubset || document->extSubset || !xmlDocGetRootElement(document))) {
        xmlFreeDoc(document);
        document = NULL;
    }
    xmlFreeParserCtxt(context);
    return document;
}

static BOOL _IsDAVElement(xmlNodePtr node, const char *name) {
    return node && node->type == XML_ELEMENT_NODE && xmlStrEqual(node->name, (const xmlChar *)name) &&
           node->ns && xmlStrEqual(node->ns->href, (const xmlChar *)"DAV:");
}

// Preserve inherited namespaces and language when detaching the property. Keep
// plain values as strings for compatibility. NSData holds one complete XML element.
static NSData *_PropertyXML(xmlNodePtr node) {
    xmlDocPtr const document = xmlNewDoc((const xmlChar *)"1.0");
    xmlNodePtr const copy = document ? xmlDocCopyNode(node, document, 1) : NULL;
    NSData *result = nil;
    if (copy) {
        xmlDocSetRootElement(document, copy);
        xmlChar *const language = xmlNodeGetLang(node);
        if (language) {
            xmlNodeSetLang(copy, language);
            xmlFree(language);
        }
        xmlBufferPtr const buffer = xmlBufferCreate();
        if (buffer && xmlReconciliateNs(document, copy) >= 0 && xmlNodeDump(buffer, document, copy, 0, 0) >= 0) {
            result = [NSData dataWithBytes:xmlBufferContent(buffer) length:(NSUInteger)xmlBufferLength(buffer)];
        }
        if (buffer) {
            xmlBufferFree(buffer);
        }
    }
    if (document) {
        xmlFreeDoc(document);
    }
    return result;
}

static NSObject *_PropertyValue(xmlNodePtr node) {
    xmlChar *const language = xmlNodeGetLang(node);
    if (language) {
        xmlFree(language);
        return _PropertyXML(node);
    }
    xmlNodePtr const child = node->children;
    if (node->properties || (child && (child->type != XML_TEXT_NODE || child->next))) {
        return _PropertyXML(node);
    }
    return child ? [NSString stringWithUTF8String:(const char *)child->content] : @"";
}

// Only an absent or unsupported attribute is an empty store. A read failure prevents PROPPATCH
// from overwriting metadata. PROPFIND can still publish the live properties.
static NSDictionary<NSString *, id> *_DeadPropertiesAtPathOrDescriptor(NSString *path, int descriptor) {
    const char *const filePath = path.fileSystemRepresentation;
    const char *const attribute = kDAVDeadPropertyAttribute.UTF8String;
    ssize_t const size = (descriptor >= 0) ? fgetxattr(descriptor, attribute, NULL, 0, 0, 0) : getxattr(filePath, attribute, NULL, 0, 0, 0);
    if (size < 0) {
        return (errno == ENOATTR || errno == ENOTSUP) ? @{} : nil;
    }
    if (size == 0 || size > kDAVMaxDeadPropertyStorageLength) {
        return nil;
    }
    NSMutableData *const data = [NSMutableData dataWithLength:(NSUInteger)size];
    ssize_t const count = (descriptor >= 0) ? fgetxattr(descriptor, attribute, data.mutableBytes, data.length, 0, 0) : getxattr(filePath, attribute, data.mutableBytes, data.length, 0, 0);
    if (count != size) {
        return nil;
    }
    NSDictionary *const stored = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
    if (![stored isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    // A binary plist can reuse one large value many times. Bound expansion too.
    NSUInteger remaining = kDAVMaxRequestBodyLength;
    NSMutableDictionary *const validated = [NSMutableDictionary dictionary];
    for (NSString *key in stored) {
        NSObject *value = stored[key];
        if (![key isKindOfClass:[NSString class]] || (![value isKindOfClass:[NSString class]] && ![value isKindOfClass:[NSData class]])) {
            return nil;
        }
        if (!_ConsumePropertyBudget(key, value, &remaining)) {
            return nil;
        }
        if ([value isKindOfClass:[NSData class]]) {
            xmlDocPtr const document = _StrictDAVDocument((NSData *)value);
            if (!document) {
                return nil;
            }
            xmlNodePtr const node = xmlDocGetRootElement(document);
            NSString *const name = [NSString stringWithUTF8String:(const char *)node->name];
            NSString *const href = _PropertyNamespaceHref(node);
            value = [_DeadPropertyKey(href, name) isEqualToString:key] && _PropertyNamespaceIsRepresentable(href) ? _PropertyXML(node) : nil;
            xmlFreeDoc(document);
            if (!value) {
                return nil;
            }
        }
        validated[key] = value;
    }
    return validated;
}

static NSDictionary<NSString *, id> *_DeadPropertiesAtPath(NSString *path) {
    return _DeadPropertiesAtPathOrDescriptor(path, -1);
}

static WSKErrorResponse *_ResponseIfRequestBodyTooLarge(WSKDataRequest *request) {
    if (request.data.length <= kDAVMaxRequestBodyLength) {
        return nil;
    }

    return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_RequestEntityTooLarge message:@"Request body is too large (%lu bytes)", (unsigned long)request.data.length];
}

// Is `path` inside `directory`, compared the way the volume would? Case-insensitive on
// purpose: over-refusing a COPY costs nothing, whereas under-refusing one lets
// copyItemAtPath: recurse into the tree it is still walking.
static BOOL _PathIsInsideDirectoryOnDisk(NSString *path, NSString *directory) {
    if ((path.length == 0) || (directory.length == 0)) {
        return NO;
    }

    NSString *const prefix = [directory hasSuffix:@"/"] ? directory : [directory stringByAppendingString:@"/"];
    return [path rangeOfString:prefix options:(NSCaseInsensitiveSearch | NSAnchoredSearch)].location != NSNotFound;
}

static NSString *_StagingPathForPath(NSString *path) {
    NSString *const name = [@"." stringByAppendingString:[[NSProcessInfo processInfo] globallyUniqueString]];
    return [[path stringByDeletingLastPathComponent] stringByAppendingPathComponent:name];
}

// Swap the staged item into `path`, replacing whatever is already there. rename(2) does
// that atomically, which -moveItemAtPath: cannot (it refuses an existing destination); it
// will not replace a *non-empty directory*, so that one case still needs an explicit
// removal first — safe here, because by then the replacement is already complete on disk.
// `expected` is the identity the caller vetted, or NULL when the caller established that nothing
// was there. The fallback removal below is recursive, and vetting happens ~30 lines above the
// swap — a TOCTOU window in which a collection can arrive at the path. Comparing dev+ino makes
// the removal refuse anything the caller did not authorise.
- (BOOL)_replaceItemAtPath:(NSString *)path withStagedItemAtPath:(NSString *)stagingPath expecting:(nullable const struct stat *)expected error:(NSError **)error {
    // With nothing vetted at the destination the swap must not replace anything: an item that
    // appeared during the window belongs to whoever created it. RENAME_EXCL fails rather than
    // clobbering, which is what lets the caller refuse and leave the newcomer alone.
    if (expected == NULL) {
        if (renamex_np([stagingPath fileSystemRepresentation], [path fileSystemRepresentation], RENAME_EXCL) == 0) {
            return YES;
        }

        int const exclusiveError = errno;

        // Not every filesystem implements an exclusive rename. macOS 15's FSKit exFAT returns
        // ENOTSUP, and with no fallback that made WebDAV MOVE and COPY to any NEW name answer 403
        // on an exFAT-backed share — 10/10, files and collections alike, i.e. rename and duplicate
        // simply did not work. APFS, FAT32 and HFS+ all implement it, which is why nothing caught
        // it until the share was put on a USB stick.
        //
        // Reserve the name ourselves instead, which gets the same exclusivity from O_EXCL/mkdir:
        // both fail with EEXIST if anything occupies the name, so an item that appeared in the
        // window still survives and the request still refuses. ONLY on ENOTSUP/ENOSYS — every
        // other errno, EEXIST above all, must keep failing, or the racing newcomer this branch
        // exists to protect gets clobbered.
        if ((exclusiveError == ENOTSUP) || (exclusiveError == ENOSYS)) {
            struct stat stagedInfo;
            BOOL const stagedIsDirectory = (lstat([stagingPath fileSystemRepresentation], &stagedInfo) == 0) &&
                                           ((stagedInfo.st_mode & S_IFMT) == S_IFDIR);
            BOOL reserved;

            if (stagedIsDirectory) {
                reserved = (mkdir([path fileSystemRepresentation], 0755) == 0);
            } else {
                int const descriptor = open([path fileSystemRepresentation], O_WRONLY | O_CREAT | O_EXCL, 0644);
                reserved = (descriptor >= 0);

                if (reserved) {
                    close(descriptor);
                }
            }

            if (reserved) {
                if (rename([stagingPath fileSystemRepresentation], [path fileSystemRepresentation]) == 0) {
                    return YES;
                }

                // Reclaim the reservation. Without this a failed rename leaves a zero-byte file or
                // an empty directory at a name the request then refuses — a brand-new residue class
                // on the failure path, which is exactly what this library says a transaction must
                // never do. The original errno is what the client is told about.
                int const renameError = errno;

                if (stagedIsDirectory) {
                    rmdir([path fileSystemRepresentation]);
                } else {
                    unlink([path fileSystemRepresentation]);
                }

                if (error) {
                    *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:renameError userInfo:nil];
                }

                return NO;
            }
        }

        if (error) {
            *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:exclusiveError userInfo:nil];
        }

        return NO;
    }

    if (rename([stagingPath fileSystemRepresentation], [path fileSystemRepresentation]) == 0) {
        return YES;
    }

    // rename(2) refuses here only when the destination is a non-empty directory, which means the
    // path is no longer the item that was vetted — a plain file cannot become one in place. Verify
    // before destroying anything.
    struct stat current;

    if ((lstat([path fileSystemRepresentation], &current) != 0) ||
        (current.st_dev != expected->st_dev) || (current.st_ino != expected->st_ino)) {
        if (error) {
            *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOTEMPTY userInfo:@{NSLocalizedDescriptionKey: @"The destination changed while the replacement was being built"}];
        }

        return NO;
    }

    // The overwrite destroys the destination, so it inherits the partial-removal problem the
    // DELETE path has — and a failed COPY/MOVE that had already gutted the destination is the
    // worse half of it. Same atomic primitive.
    int failure = 0;

    if (!WSKRemoveItemAtPath(path, &failure)) {
        if (error) {
            *error = WSKMakePosixError(failure);
        }

        return NO;
    }

    if (rename([stagingPath fileSystemRepresentation], [path fileSystemRepresentation]) != 0) {
        if (error) {
            *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
        }

        return NO;
    }

    return YES;
}

// A control character below 0x20 other than tab, LF and CR cannot appear in an XML 1.0
// document *at all* — there is no escape for it, and a numeric reference to one is equally
// illegal. A Unix filename may legally contain one, so escaping the five metacharacters was
// not enough: a file named "a\x01b.txt" made us emit a document we declare as
// application/xml that no conforming parser will accept ("not well-formed (invalid token)"),
// which broke that resource for every client. Drop them, since there is nothing else a
// well-formed document can do with them.
static NSString *_XMLEscape(NSString *string) {
    NSMutableString *const escaped = [string mutableCopy];
    [escaped replaceOccurrencesOfString:@"&" withString:@"&amp;" options:0 range:NSMakeRange(0, escaped.length)];  // Must run first.
    [escaped replaceOccurrencesOfString:@"<" withString:@"&lt;" options:0 range:NSMakeRange(0, escaped.length)];
    [escaped replaceOccurrencesOfString:@">" withString:@"&gt;" options:0 range:NSMakeRange(0, escaped.length)];
    [escaped replaceOccurrencesOfString:@"\"" withString:@"&quot;" options:0 range:NSMakeRange(0, escaped.length)];
    [escaped replaceOccurrencesOfString:@"'" withString:@"&apos;" options:0 range:NSMakeRange(0, escaped.length)];

    NSMutableString *const sanitized = [NSMutableString stringWithCapacity:escaped.length];

    [escaped enumerateSubstringsInRange:NSMakeRange(0, escaped.length)
                                options:NSStringEnumerationByComposedCharacterSequences
                             usingBlock:^(NSString *substring, NSRange substringRange, NSRange enclosingRange, BOOL *stop) {
                                 unichar const character = [substring characterAtIndex:0];

                                 if ((character >= 0x20) || (character == '\t') || (character == '\n') || (character == '\r')) {
                                     [sanitized appendString:substring];
                                 }
                             }];

    return sanitized;
}

static inline BOOL _IsMacFinder(WSKRequest *request) {
    NSString *const userAgentHeader = request.headers[@"User-Agent"];

    return ([userAgentHeader hasPrefix:@"WebDAVFS/"] || [userAgentHeader hasPrefix:@"WebDAVLib/"]);  // OS X WebDAV client
}

// Every method this server implements, in the two spellings the Finder gate produces. RFC 9110
// §15.5.6 requires an Allow header on a 405, and §10.2.1 recommends one on OPTIONS; a client
// discovering capabilities from OPTIONS otherwise has to guess. Kept beside performOPTIONS: so
// adding a verb without advertising it is visible here. PROPPATCH was implemented by the class-1
// work and never added here, so capability discovery disagreed with routing: a client reading
// OPTIONS concluded the method was unavailable and never tried it, while the server would have
// answered it perfectly well.
//
// Two lists because acquiring a lock is Finder-only: for everyone else LOCK answers 405, and one
// shared constant meant that 405's own Allow header LISTED the method it was refusing — §15.5.6
// defines Allow as the target's currently supported methods, and for that client LOCK is not
// one. The DAV class header has always made this per-client distinction; Allow now tells the
// same story.
static NSString *const kDAVAllowedMethods = @"OPTIONS, HEAD, GET, PUT, DELETE, MKCOL, PROPFIND, PROPPATCH, COPY, MOVE, LOCK, UNLOCK";
static NSString *const kDAVClass1AllowedMethods = @"OPTIONS, HEAD, GET, PUT, DELETE, MKCOL, PROPFIND, PROPPATCH, COPY, MOVE";

static NSString *_AllowedMethodsForRequest(WSKRequest *request) {
    return _IsMacFinder(request) ? kDAVAllowedMethods : kDAVClass1AllowedMethods;
}

// RFC 9110 §15.5.6 makes Allow mandatory on a 405. Every site answering one goes through here so
// a refusal added later cannot forget it — the omission this replaces was in two of the four.
static WSKResponse *_MethodNotAllowed(WSKRequest *request, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3);

static WSKResponse *_MethodNotAllowed(WSKRequest *request, NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *const message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);

    WSKResponse *const response = [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_MethodNotAllowed message:@"%@", message];
    [response setValue:_AllowedMethodsForRequest(request) forAdditionalHeader:@"Allow"];
    return response;
}

// A separately synchronized snapshot lets readers query lockdiscovery without
// blocking on a long COPY. Writers always hold _resourceMutationLock first.
- (NSDictionary<NSString *, WSKDAVLock *> *)_activeLocks {
    @synchronized(_locks) {
        NSTimeInterval const now = NSProcessInfo.processInfo.systemUptime;
        for (NSString *path in _locks.allKeys) {
            if (_locks[path].expires <= now) {
                [_locks removeObjectForKey:path];
            }
        }
        return [_locks copy];
    }
}

static NSString *_LockKey(NSString *path) {
    // The containing directory determines whether two spellings name the same entry.
    // It also survives DELETE and MOVE when their locks are purged. If the volume
    // cannot report its behavior, keep protecting case-only aliases conservatively.
    NSString *const normalized = path.precomposedStringWithCanonicalMapping;
    return pathconf(path.stringByDeletingLastPathComponent.fileSystemRepresentation, _PC_CASE_SENSITIVE) > 0 ? normalized : normalized.lowercaseString;
}

- (void)_removeLocksAtPath:(NSString *)path includeRoot:(BOOL)includeRoot {
    NSString *const key = _LockKey(path);
    @synchronized(_locks) {
        for (NSString *item in _locks.allKeys) {
            if ((includeRoot && [item isEqualToString:key]) || WSKPathIsInsideDirectory(item, key)) {
                [_locks removeObjectForKey:item];
            }
        }
    }
}

static NSString *_ActiveLockXML(WSKDAVLock *lock, NSUInteger seconds) {
    NSMutableString *const xml = [NSMutableString stringWithString:@"<D:activelock>\n<D:locktype><D:write/></D:locktype>\n<D:lockscope><D:exclusive/></D:lockscope>\n<D:depth>0</D:depth>\n"];
    if (lock.owner) {
        [xml appendFormat:@"<D:owner><D:href>%@</D:href></D:owner>\n", _XMLEscape(lock.owner)];
    }
    [xml appendFormat:@"<D:timeout>Second-%lu</D:timeout>\n", (unsigned long)seconds];
    [xml appendFormat:@"<D:locktoken><D:href>%@</D:href></D:locktoken>\n", _XMLEscape(lock.token)];
    [xml appendFormat:@"<D:lockroot><D:href>%@</D:href></D:lockroot>\n</D:activelock>\n", _XMLEscape(lock.root)];
    return xml;
}

static NSString *_ScanCodedURL(NSScanner *scanner) {
    NSString *url = nil;
    if (![scanner scanString:@"<" intoString:NULL] || ![scanner scanUpToString:@">" intoString:&url] || ![scanner scanString:@">" intoString:NULL]) {
        return nil;
    }
    return [url rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location == NSNotFound ? url : nil;
}

// RFC 4918 §10.4. Conditions within a list are ANDed. Alternative lists are
// ORed. Only a positive token matching the tagged resource in a successful list
// authorizes a write. Every affected lock still needs its own token.
- (WSKResponse *)_davConditionFailure:(WSKRequest *)request path:(NSString *)path writes:(NSArray<NSString *> *)writes {
    NSString *const header = request.headers[@"If"];
    NSDictionary<NSString *, WSKDAVLock *> *const locks = [self _activeLocks];
    if (!header && !locks.count) {
        return nil;
    }
    NSMutableSet<NSString *> *const submitted = [NSMutableSet set];
    if (header) {
        WSKErrorResponse *const invalid = [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Malformed DAV If header"];
        WSKErrorResponse *const failed = [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_PreconditionFailed message:@"DAV If condition failed"];
        NSScanner *const scanner = [NSScanner scannerWithString:header];
        scanner.caseSensitive = YES;
        BOOL const tagged = [header hasPrefix:@"<"];
        BOOL matched = NO;
        do {
            NSString *resource = path;
            if (tagged) {
                NSString *const uri = _ScanCodedURL(scanner);
                BOOL foreign = NO;
                NSString *const relative = uri ? [self _localPathForURI:uri request:request foreign:&foreign] : nil;
                BOOL hidden = NO;
                resource = relative ? [self _resolvedPathForRelativePath:relative hidden:&hidden] : nil;
                if (!resource || hidden) {
                    return foreign ? failed : invalid;
                }
            }
            if (![scanner scanString:@"(" intoString:NULL]) {
                return invalid;
            }
            WSKDAVLock *const lock = locks[_LockKey(resource)];
            struct stat metadata;
            NSString *const tag = stat(resource.fileSystemRepresentation, &metadata) == 0 && S_ISREG(metadata.st_mode) ? WSKEntityTagForFileInfo(&metadata) : nil;
            do {
                BOOL success = YES;
                BOOL submittedToken = NO;
                do {
                    BOOL const negate = [scanner scanString:@"Not" intoString:NULL];
                    BOOL present;
                    if ([scanner scanString:@"[" intoString:NULL]) {
                        [scanner scanString:@"W/" intoString:NULL];
                        if (![scanner scanString:@"\"" intoString:NULL]) {
                            return invalid;
                        }
                        NSString *opaque = @"";
                        [scanner scanUpToString:@"\"" intoString:&opaque];
                        if (![scanner scanString:@"\"" intoString:NULL] || ![scanner scanString:@"]" intoString:NULL]) {
                            return invalid;
                        }
                        present = [tag isEqualToString:[NSString stringWithFormat:@"\"%@\"", opaque]];
                    } else {
                        NSString *const token = _ScanCodedURL(scanner);
                        if (!token) {
                            return invalid;
                        }
                        present = [lock.token isEqualToString:token];
                        if (present && !negate) {
                            submittedToken = YES;
                        }
                    }
                    success = success && (present != negate);
                } while (![scanner scanString:@")" intoString:NULL]);
                if (success) {
                    matched = YES;
                    if (submittedToken) {
                        [submitted addObject:lock.token];
                    }
                }
            } while ([scanner scanString:@"(" intoString:NULL]);
        } while (tagged && !scanner.isAtEnd);
        if (!scanner.isAtEnd) {
            return invalid;
        }
        if (!matched) {
            return failed;
        }
    }
    BOOL const recursive = [request.method isEqualToString:@"DELETE"] || [request.method isEqualToString:@"MOVE"] || [request.method isEqualToString:@"COPY"];
    for (NSString *write in writes) {
        NSString *const key = _LockKey(write);
        BOOL const membership = recursive || [request.method isEqualToString:@"MKCOL"] ||
                                ([request.method isEqualToString:@"PUT"] && ![[NSFileManager defaultManager] fileExistsAtPath:write]);
        for (NSString *item in locks) {
            BOOL const affects = [item isEqualToString:key] || (recursive && WSKPathIsInsideDirectory(item, key)) ||
                                 (membership && [item isEqualToString:key.stringByDeletingLastPathComponent]);
            if (affects && ![submitted containsObject:(NSString *_Nonnull)locks[item].token]) {
                return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Locked message:@"A DAV lock token is required"];
            }
        }
    }
    return nil;
}

- (WSKResponse *)performOPTIONS:(WSKRequest *)request {
    WSKResponse *const response = [WSKResponse response];
    [response setValue:_AllowedMethodsForRequest(request) forAdditionalHeader:@"Allow"];

    if (_IsMacFinder(request)) {
        [response setValue:@"1, 2" forAdditionalHeader:@"DAV"];  // Classes 1 and 2
    } else {
        [response setValue:@"1" forAdditionalHeader:@"DAV"];  // Class 1
    }

    return response;
}

- (WSKResponse *)performGET:(WSKRequest *)request {
    NSString *const relativePath = request.path;
    NSString *absolutePath = nil;  // Bound below to the resolver's answer; the unresolved spelling was a dead store here, and the resolved path is the only one any rule may consult anyway.
    BOOL isDirectory = NO;

    // Containment comes before the item is stat'ed: answering 404-vs-403 from a path that
    // has not been checked yet is an existence oracle for the whole filesystem. Verify the
    // resolved location, not just the path text — a symlink inside the share can point out
    // of it, and the textual normalize/prefix checks cannot see that.
    BOOL isHidden = NO;
    NSString *const resolvedPath = [self _resolvedPathForRelativePath:relativePath hidden:&isHidden];

    if (resolvedPath == nil) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Downloading \"%@\" is not allowed", relativePath];
    }

    absolutePath = resolvedPath;

    if (![[NSFileManager defaultManager] fileExistsAtPath:absolutePath isDirectory:&isDirectory]) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotFound message:@"\"%@\" does not exist", relativePath];
    }

    // absolutePath is the RESOLVED location by now, so its leaf is the target's name. The name the
    // client actually used has to be judged too, or a link is vetted by a different name here than
    // in the listing that advertised it — advertise-then-403 in one direction, hidden-then-200 in
    // the other.
    NSString *const itemName = [relativePath lastPathComponent];
    NSString *resolvedName = [absolutePath lastPathComponent];

    if (isHidden || (!isDirectory && ![self _checkFileExtensionForName:itemName resolvedName:resolvedName])) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Downloading \"%@\" is not allowed", relativePath];
    }

    if (request.headers[@"If"]) {
        WSKResponse *const failure = [self _davConditionFailure:request path:absolutePath writes:@[]];
        if (failure) {
            return failure;
        }
    }

    // Because HEAD requests are mapped to GET ones, we need to handle directories but it's OK to return nothing per http://webdav.org/specs/rfc4918.html#rfc.section.9.4
    if (isDirectory) {
        return [WSKResponse response];
    }

    if ([self.delegate respondsToSelector:@selector(davServer:didDownloadFileAtPath:)]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // Re-read and re-check inside the block. The property is weak AND mutable, so the
            // object checked above need not be the one messaged here — a host app that swaps
            // its delegate for another LIVE object implementing a different subset of these
            // optional methods raises unrecognized-selector, and nothing in Sources/ catches an
            // NSException. (Setting it to nil, or letting it deallocate, was always safe: the
            // weak read yields nil and the message is a no-op.) The strong local also removes a
            // second weak load between this check and the send. Deliberately NOT a strong
            // capture at check time: that would keep a delegate the host app has released alive
            // and deliver into an object mid-teardown.
            id<WSKWebDAVServerDelegate> const delegate = self.delegate;

            if ([delegate respondsToSelector:@selector(davServer:didDownloadFileAtPath:)]) {
                [delegate davServer:self didDownloadFileAtPath:absolutePath];
            }
        });
    }

    // Serve as an attachment so a browser pointed at a PUT'd file (e.g. an ".html" or
    // ".svg") downloads it instead of rendering it inline as active content on our own
    // origin. WebDAV clients read the body regardless of the disposition, so this does
    // not affect normal file access.
    WSKFileResponse *const response = [request hasByteRange]
                                          ? [WSKFileResponse responseWithFile:absolutePath byteRange:request.byteRange isAttachment:YES ifRange:request.ifRange]
                                          : [WSKFileResponse responseWithFile:absolutePath isAttachment:YES];

    // Honouring Range and ADVERTISING it are different promises, and only the base-path handler
    // made the second one. A client decides whether an interrupted transfer can be resumed by
    // looking for this header (RFC 9110 §14.3) — and it looks on the PLAIN response, before it has
    // any reason to send a Range — so a multi-hundred-MB build restarted from zero for want of one
    // header. Set on both shapes, including the 416, matching what the base-path handler emits.
    [response setValue:@"bytes" forAdditionalHeader:@"Accept-Ranges"];
    return response;
}

// Reject a forbidden upload before 100 Continue or writing a temporary file.
// The handler still resolves and checks the destination again at commit.
- (WSKResponse *)preflightRequest:(WSKRequest *)request {
    WSKResponse *const failure = [super preflightRequest:request];
    if (failure) {
        return failure;
    }
    if ([request.method isEqualToString:@"PUT"] && [request isKindOfClass:[WSKFileRequest class]]) {
        BOOL hidden = NO;
        NSString *const path = [self _resolvedPathForRelativePath:request.path hidden:&hidden];
        if (!path || hidden || ![self _checkFileExtensionForName:request.path.lastPathComponent resolvedName:path.lastPathComponent]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Uploading to \"%@\" is not allowed", request.path];
        }
        return [self _davConditionFailure:request path:path writes:@[path]];
    }
    return nil;
}

- (WSKResponse *)performPUT:(WSKFileRequest *)request {
    // The uploaded body only exists on disk once the connection has recognized the
    // request's framing and opened the request — -temporaryPath names a file that is never
    // created when -hasBody is NO. Reject that here, before any filesystem work: a PUT
    // whose framing we cannot read has nothing to store, and the alternative is to
    // discover it only after the destination has already been replaced.
    if (![request hasBody]) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_LengthRequired message:@"Missing or unsupported body framing for PUT"];
    }

    NSString *const relativePath = request.path;
    NSString *absolutePath = [_uploadDirectory stringByAppendingPathComponent:WSKNormalizePath(relativePath)];
    BOOL isDirectory;

    if (!WSKPathIsInsideDirectory(absolutePath, _uploadDirectory)) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Operating on the root directory is not allowed"];
    }

    // Resolve and test containment BEFORE asking whether the parent exists. `-fileExistsAtPath:`
    // follows symlinks, so asking it first answers a question about the filesystem OUTSIDE the
    // share: through an escaping link, `PUT /esc/nodir/x` and `PUT /esc/there/x` differ only in
    // whether `there` exists out there — an existence oracle, the write-verb half of the one the
    // read verbs closed. Same rule at all five sites: here, MKCOL, the COPY and MOVE
    // destinations, and the COPY/MOVE source (404-vs-403 rather than 409-vs-403).
    //
    // The old order was deliberate, and its comment ("checked after the parent-exists test so a
    // genuinely missing collection still reports 409 rather than 403") was TRUE at the time:
    // _RealPath tolerated exactly one missing component, so resolving first turned every
    // legitimately-missing-ancestor 409 into a 403. Now that it walks up until an ancestor
    // resolves, a path inside the share resolves whatever its depth, and the parent test can run
    // where it belongs — against the RESOLVED parent, which is the location that will actually be
    // written to. An escape is reported as an escape; a genuine missing collection still gets 409.
    BOOL isHidden = NO;
    NSString *const resolvedPath = [self _resolvedPathForRelativePath:relativePath hidden:&isHidden];

    if (resolvedPath == nil) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Uploading to \"%@\" is not allowed", relativePath];
    }

    absolutePath = resolvedPath;

    if (![[NSFileManager defaultManager] fileExistsAtPath:[absolutePath stringByDeletingLastPathComponent] isDirectory:&isDirectory] || !isDirectory) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Conflict message:@"Missing intermediate collection(s) for \"%@\"", relativePath];
    }

    BOOL existing = [[NSFileManager defaultManager] fileExistsAtPath:absolutePath isDirectory:&isDirectory];

    if (existing && isDirectory) {
        return _MethodNotAllowed(request, @"PUT not allowed on existing collection \"%@\"", relativePath);
    }

    if (isHidden || ![self _checkFileExtensionForName:[relativePath lastPathComponent] resolvedName:[absolutePath lastPathComponent]]) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Uploading to \"%@\" is not allowed", relativePath];
    }

    WSKResponse *const preconditionFailure = [self _preconditionFailureForRequest:request atPath:absolutePath];

    if (preconditionFailure) {
        return preconditionFailure;
    }

    if (![self shouldUploadFileAtPath:absolutePath withTemporaryFile:request.temporaryPath]) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Uploading file to \"%@\" is not permitted", relativePath];
    }

    // Receive the body before taking the lock, but keep sibling staging inside it: a concurrent
    // directory MOVE could otherwise relocate that temporary file beyond this request's cleanup.
    NSFileManager *const fileManager = [NSFileManager defaultManager];
    NSString *const stagingPath = _StagingPathForPath(absolutePath);
    NSError *error = nil;

    WSKResponse *commitFailure = nil;

    @synchronized(_resourceMutationLock) {
        // Recheck the state of the authorized destination before staging or committing.
        // An earlier check alone lets concurrent writers all satisfy the same stale ETag.
        // Unconditional PUTs also take this lock, so they cannot slip between check and swap.
        BOOL hidden = NO;
        NSString *const currentPath = [self _resolvedPathForRelativePath:relativePath hidden:&hidden];

        if (hidden || ![currentPath isEqualToString:absolutePath]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Upload destination changed for \"%@\"", relativePath];
        }

        if (![fileManager fileExistsAtPath:[absolutePath stringByDeletingLastPathComponent] isDirectory:&isDirectory] || !isDirectory) {
            commitFailure = [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Conflict message:@"Missing intermediate collection(s) for \"%@\"", relativePath];
        } else {
            // Use one snapshot for the collection refusal and the identity passed to the
            // replacement helper's destructive fallback.
            struct stat vetted;
            existing = (lstat([absolutePath fileSystemRepresentation], &vetted) == 0);

            if (existing && ((vetted.st_mode & S_IFMT) == S_IFDIR)) {
                commitFailure = _MethodNotAllowed(request, @"PUT not allowed on existing collection \"%@\"", relativePath);
            } else {
                commitFailure = [self _preconditionFailureForRequest:request atPath:absolutePath];

                if (!commitFailure) {
                    commitFailure = [self _davConditionFailure:request path:absolutePath writes:@[absolutePath]];
                }

                if (!commitFailure && ![fileManager moveItemAtPath:request.temporaryPath toPath:stagingPath error:&error]) {
                    commitFailure = [WSKErrorResponse responseWithServerError:WSKServerErrorStatusCodeForError(error) underlyingError:error message:@"Failed moving uploaded file to \"%@\"", relativePath];
                }

                if (!commitFailure && existing && ![self _copyDeadPropertiesAtPath:absolutePath toPath:stagingPath error:&error]) {
                    commitFailure = [WSKErrorResponse responseWithServerError:WSKServerErrorStatusCodeForError(error) underlyingError:error message:@"Failed preserving DAV properties for \"%@\"", relativePath];
                }

                if (!commitFailure && ![self _replaceItemAtPath:absolutePath withStagedItemAtPath:stagingPath expecting:(existing ? &vetted : NULL)error:&error]) {
                    commitFailure = [WSKErrorResponse responseWithServerError:WSKServerErrorStatusCodeForError(error) underlyingError:error message:@"Failed moving uploaded file to \"%@\"", relativePath];
                }
            }
        }

        if (commitFailure) {
            [fileManager removeItemAtPath:stagingPath error:NULL];
        }
    }

    if (commitFailure) {
        return commitFailure;
    }

    if ([self.delegate respondsToSelector:@selector(davServer:didUploadFileAtPath:)]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // Re-read and re-check inside the block. The property is weak AND mutable, so the
            // object checked above need not be the one messaged here — a host app that swaps
            // its delegate for another LIVE object implementing a different subset of these
            // optional methods raises unrecognized-selector, and nothing in Sources/ catches an
            // NSException. (Setting it to nil, or letting it deallocate, was always safe: the
            // weak read yields nil and the message is a no-op.) The strong local also removes a
            // second weak load between this check and the send. Deliberately NOT a strong
            // capture at check time: that would keep a delegate the host app has released alive
            // and deliver into an object mid-teardown.
            id<WSKWebDAVServerDelegate> const delegate = self.delegate;

            if ([delegate respondsToSelector:@selector(davServer:didUploadFileAtPath:)]) {
                [delegate davServer:self didUploadFileAtPath:absolutePath];
            }
        });
    }

    return [WSKResponse responseWithStatusCode:(existing ? kWSKHTTPStatusCode_NoContent : kWSKHTTPStatusCode_Created)];
}

- (WSKResponse *)performDELETE:(WSKRequest *)request {
    NSString *const depthHeader = request.headers[@"Depth"];

    // "Depth: 0" is accepted here as well as "infinity", but only survives the collection check
    // further down. For a resource with no internal members it cannot mean anything else, and
    // refusing it outright meant a client that sets Depth uniformly could not delete a single FILE
    // at all — 400 for an operation that is trivially satisfiable.
    if (depthHeader && !_HeaderTokenIs(depthHeader, @"infinity") && !_HeaderTokenIs(depthHeader, @"0")) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Unsupported 'Depth' header: %@", depthHeader];
    }

    NSString *const relativePath = request.path;
    NSString *absolutePath = [_uploadDirectory stringByAppendingPathComponent:WSKNormalizePath(relativePath)];

    // Refuse to operate on the upload directory itself: "DELETE /" collapses to it
    // and would remove the entire share.
    if (!WSKPathIsInsideDirectory(absolutePath, _uploadDirectory)) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Operating on the root directory is not allowed"];
    }

    // Deleting is destructive, so also confirm the resolved target is inside the share
    // rather than whatever a symlink points to outside it.
    BOOL isHidden = NO;
    NSString *const resolvedPath = [self _namedEntryPathForRelativePath:relativePath hidden:&isHidden];

    if (resolvedPath == nil) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Deleting \"%@\" is not allowed", relativePath];
    }

    absolutePath = resolvedPath;

    // Use the same policy checks before authorization and at the mutation boundary. A request
    // parked in a host hook must not later delete a different type or an unvetted collection.
    WSKResponse * (^validate)(void) = ^WSKResponse * {
        // lstat, not -fileExistsAtPath:. This verb acts on the entry the client NAMED — the resolver
        // above returned the alias itself, deliberately — and -fileExistsAtPath: follows the final
        // link, so it answers about the TARGET. A dangling alias therefore read as "does not exist":
        // DELETE said 404 while the link stayed, and every write verb refused the name because it did
        // exist. The name was wedged, clearable only from the filesystem. A dangling alias is the
        // ordinary end state of the publish-by-symlink pattern this library supports (the target is
        // replaced or removed and the alias outlives it), and DELETE is exactly how a client tidies
        // one up.
        //
        // isDirectory follows from the same observation: a symlink is not a collection, whatever it
        // points at. That keeps this verb consistent with what it will actually remove — the link —
        // rather than vetting and Depth-checking a subtree it never touches.
        struct stat namedInfo;

        if (lstat([absolutePath fileSystemRepresentation], &namedInfo) != 0) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotFound message:@"\"%@\" does not exist", relativePath];
        }

        BOOL const isDirectory = ((namedInfo.st_mode & S_IFMT) == S_IFDIR);

        if (isHidden) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Deleting \"%@\" is not allowed", relativePath];
        }

        // RFC 4918 §9.6.1 forbids any Depth but infinity on a DELETE of a COLLECTION, and every other
        // spelling was already refused above — leaving "0" as the one invalid value that got through,
        // and the one whose plain reading ("do not touch the members") is the opposite of what happened:
        // 204, subtree destroyed. §9.6.1 does also fix the semantics at infinity, so answering the
        // request as infinity was defensible; expanding a request the client deliberately scoped narrow
        // is not, and this library refuses rather than approximating. Asked here rather than at the
        // header check above because it needs to know the target is a collection — on a plain file "0"
        // and "infinity" mean the same thing and it keeps working.
        if (isDirectory && depthHeader && _HeaderTokenIs(depthHeader, @"0")) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest
                                                     message:@"'Depth: 0' is not allowed when deleting the collection \"%@\" (RFC 4918 §9.6.1)", relativePath];
        }

        NSString *const undeletable = [self _firstUnvettableItemAtPath:absolutePath isDirectory:isDirectory];

        if (undeletable) {
            if (isDirectory) {
                return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Deleting \"%@\" is not allowed: it contains \"%@\"", relativePath, undeletable];
            }

            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Deleting \"%@\" is not allowed", relativePath];
        }

        // A removal that only partly succeeds is the worst outcome this library recognises, and
        // -removeItemAtPath: produces one by design: it deletes as it walks and stops at the first
        // member it cannot unlink, keeping everything it already destroyed and reporting a bare
        // failure. Refuse before touching anything instead.
        NSString *const unremovable = WSKFirstUnremovableItemAtPath(absolutePath);

        if (unremovable) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Deleting \"%@\" is not allowed: \"%@\" cannot be removed", relativePath, unremovable];
        }

        return [self _preconditionFailureForRequest:request atPath:absolutePath];
    };
    WSKResponse *const initialFailure = validate();

    if (initialFailure) {
        return initialFailure;
    }

    if (![self shouldDeleteItemAtPath:absolutePath]) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Deleting \"%@\" is not permitted", relativePath];
    }

    @synchronized(_resourceMutationLock) {
        BOOL hidden = NO;
        NSString *const currentPath = [self _namedEntryPathForRelativePath:relativePath hidden:&hidden];

        if (hidden || ![currentPath isEqualToString:absolutePath]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Delete target changed for \"%@\"", relativePath];
        }

        WSKResponse *const finalFailure = validate();

        if (finalFailure) {
            return finalFailure;
        }

        WSKResponse *const lockFailure = [self _davConditionFailure:request path:absolutePath writes:@[absolutePath]];
        if (lockFailure) {
            return lockFailure;
        }

        // Atomic from the client's point of view, and answering with an errno so a lost race reads as
        // one: the removability walk above vets a SNAPSHOT, which cannot close a window against a
        // second client writing into the tree. See WSKRemoveItemAtPath.
        int failure = 0;

        if (!WSKRemoveItemAtPath(absolutePath, &failure)) {
            NSInteger const status = WSKStatusCodeForRemovalErrno(failure);
            NSError *const error = WSKMakePosixError(failure);

            if (status < 500) {
                return [WSKErrorResponse responseWithClientError:(WSKClientErrorHTTPStatusCode)status message:@"Failed deleting \"%@\": %s", relativePath, strerror(failure)];
            }

            return [WSKErrorResponse responseWithServerError:(WSKServerErrorHTTPStatusCode)status underlyingError:error message:@"Failed deleting \"%@\"", relativePath];
        }
        [self _removeLocksAtPath:absolutePath includeRoot:YES];
    }

    if ([self.delegate respondsToSelector:@selector(davServer:didDeleteItemAtPath:)]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // Re-read and re-check inside the block. The property is weak AND mutable, so the
            // object checked above need not be the one messaged here — a host app that swaps
            // its delegate for another LIVE object implementing a different subset of these
            // optional methods raises unrecognized-selector, and nothing in Sources/ catches an
            // NSException. (Setting it to nil, or letting it deallocate, was always safe: the
            // weak read yields nil and the message is a no-op.) The strong local also removes a
            // second weak load between this check and the send. Deliberately NOT a strong
            // capture at check time: that would keep a delegate the host app has released alive
            // and deliver into an object mid-teardown.
            id<WSKWebDAVServerDelegate> const delegate = self.delegate;

            if ([delegate respondsToSelector:@selector(davServer:didDeleteItemAtPath:)]) {
                [delegate davServer:self didDeleteItemAtPath:absolutePath];
            }
        });
    }

    return [WSKResponse responseWithStatusCode:kWSKHTTPStatusCode_NoContent];
}

- (WSKResponse *)performMKCOL:(WSKDataRequest *)request {
    // Chunked requests have no declared length. The decoded bytes decide whether a body was supplied.
    if (request.data.length > 0) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_UnsupportedMediaType message:@"Unexpected request body for MKCOL method"];
    }

    NSString *const relativePath = request.path;
    NSString *absolutePath = [_uploadDirectory stringByAppendingPathComponent:WSKNormalizePath(relativePath)];
    BOOL isDirectory;

    if (!WSKPathIsInsideDirectory(absolutePath, _uploadDirectory)) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Operating on the root directory is not allowed"];
    }

    // Resolve and test containment first, then test the RESOLVED parent — see the long note in
    // -performPUT: for why the old order leaked whether a path exists outside the share, and why
    // it was nevertheless correct until _RealPath learned to walk up.
    BOOL isHidden = NO;
    NSString *const resolvedPath = [self _resolvedPathForRelativePath:relativePath hidden:&isHidden];

    if (resolvedPath == nil) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Creating \"%@\" is not allowed", relativePath];
    }

    absolutePath = resolvedPath;

    if (![[NSFileManager defaultManager] fileExistsAtPath:[absolutePath stringByDeletingLastPathComponent] isDirectory:&isDirectory] || !isDirectory) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Conflict message:@"Missing intermediate collection(s) for \"%@\"", relativePath];
    }

    if (isHidden) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Creating \"%@\" is not allowed", relativePath];
    }

    if (![self shouldCreateDirectoryAtPath:absolutePath]) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Creating directory \"%@\" is not permitted", relativePath];
    }

    @synchronized(_resourceMutationLock) {
        BOOL hidden = NO;
        NSString *const currentPath = [self _resolvedPathForRelativePath:relativePath hidden:&hidden];

        if (hidden || ![currentPath isEqualToString:absolutePath]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Collection destination changed for %@", relativePath];
        }

        if (![[NSFileManager defaultManager] fileExistsAtPath:[absolutePath stringByDeletingLastPathComponent] isDirectory:&isDirectory] || !isDirectory) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Conflict message:@"Missing intermediate collection(s) for %@", relativePath];
        }

        // RFC 4918 §9.3.1: a URL that already identifies a resource MUST answer 405, not a 5xx.
        // createDirectoryAtPath:withIntermediateDirectories:NO reports EEXIST as
        // NSFileWriteFileExistsError, which WSKServerErrorStatusCodeForError does not recognise, so it
        // fell through to 500 — and "MKCOL each ancestor, treat 405 as already-exists" is how every
        // client creates a tree, so a 5xx reads as "the server broke" and the whole copy aborts.
        // Keyed on the RESOLVED path so it asks about the same entry creation will attempt, and placed
        // after the permission checks so an existing item the caller may not touch still reports the
        // refusal rather than its existence. Tested against an existing FILE as well as a collection:
        // §9.3.1 says "resource", not "collection", and both took the 500 branch.
        if ([[NSFileManager defaultManager] fileExistsAtPath:absolutePath]) {
            return _MethodNotAllowed(request, @"Collection \"%@\" already exists", relativePath);
        }

        WSKResponse *failureResponse = [self _preconditionFailureForRequest:request atPath:absolutePath];
        if (!failureResponse) {
            failureResponse = [self _davConditionFailure:request path:absolutePath writes:@[absolutePath]];
        }
        if (failureResponse) {
            return failureResponse;
        }

        NSError *error = nil;

        if (![[NSFileManager defaultManager] createDirectoryAtPath:absolutePath withIntermediateDirectories:NO attributes:nil error:&error]) {
            // The preflight above cannot close the window between asking and creating, so an entry
            // that appears in it must still answer 405 rather than the 500 the mapping would give.
            for (NSError *candidate = error; candidate != nil; candidate = candidate.userInfo[NSUnderlyingErrorKey]) {
                BOOL const cocoaExists = [candidate.domain isEqualToString:NSCocoaErrorDomain] && (candidate.code == NSFileWriteFileExistsError);
                BOOL const posixExists = [candidate.domain isEqualToString:NSPOSIXErrorDomain] && (candidate.code == EEXIST);

                if (cocoaExists || posixExists) {
                    return _MethodNotAllowed(request, @"Collection \"%@\" already exists", relativePath);
                }
            }

            return [WSKErrorResponse responseWithServerError:WSKServerErrorStatusCodeForError(error) underlyingError:error message:@"Failed creating directory \"%@\"", relativePath];
        }

#ifdef __WEBSERVERKIT_ENABLE_TESTING__
        NSString *const creationDateHeader = request.headers[@"X-WebServerKit-CreationDate"];

        if (creationDateHeader) {
            NSDate *const date = WSKParseISO8601(creationDateHeader);

            if (!date || ![[NSFileManager defaultManager] setAttributes:@{NSFileCreationDate: date} ofItemAtPath:absolutePath error:&error]) {
                // This step runs AFTER the collection exists, so returning without removing it
                // tells the client the method failed while the retry gets 405 because the
                // collection is there. "A refused transaction leaves nothing behind" applies to
                // the failure paths too.
                [[NSFileManager defaultManager] removeItemAtPath:absolutePath error:NULL];
                return [WSKErrorResponse responseWithServerError:kWSKHTTPStatusCode_InternalServerError underlyingError:error message:@"Failed setting creation date for directory \"%@\"", relativePath];
            }
        }

#endif
    }

    if ([self.delegate respondsToSelector:@selector(davServer:didCreateDirectoryAtPath:)]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // Re-read and re-check inside the block. The property is weak AND mutable, so the
            // object checked above need not be the one messaged here — a host app that swaps
            // its delegate for another LIVE object implementing a different subset of these
            // optional methods raises unrecognized-selector, and nothing in Sources/ catches an
            // NSException. (Setting it to nil, or letting it deallocate, was always safe: the
            // weak read yields nil and the message is a no-op.) The strong local also removes a
            // second weak load between this check and the send. Deliberately NOT a strong
            // capture at check time: that would keep a delegate the host app has released alive
            // and deliver into an object mid-teardown.
            id<WSKWebDAVServerDelegate> const delegate = self.delegate;

            if ([delegate respondsToSelector:@selector(davServer:didCreateDirectoryAtPath:)]) {
                [delegate davServer:self didCreateDirectoryAtPath:absolutePath];
            }
        });
    }

    return [WSKResponse responseWithStatusCode:kWSKHTTPStatusCode_Created];
}

// Whether two paths refer to the same underlying file — either identical strings, or
// (on a case-insensitive volume) different spellings that resolve to a single inode.
- (BOOL)_fileAtPath:(NSString *)path1 isSameAsPath:(NSString *)path2 {
    return WSKPathsNameTheSameFile(path1, path2);
}

// Split on the literal URI delimiters before decoding. Use the same port, scheme
// and explicit reverse-proxy aliases as the browser origin check.
- (NSString *)_localPathForURI:(NSString *)value request:(WSKRequest *)request foreign:(BOOL *)foreign {
    if (!value.length || [value rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"?#"]].location != NSNotFound) {
        return nil;
    }
    NSString *path = value;
    if ([value hasPrefix:@"///"]) {
        path = [value substringFromIndex:2];
    } else if (![value hasPrefix:@"/"] || [value hasPrefix:@"//"]) {
        NSString *const uri = [value hasPrefix:@"//"] ? [@"http:" stringByAppendingString:value] : value;
        NSRange const scheme = [uri rangeOfString:@"://" options:NSLiteralSearch];
        if (scheme.location == NSNotFound || !scheme.location) {
            return nil;
        }
        NSUInteger const start = NSMaxRange(scheme);
        NSRange const slash = [uri rangeOfString:@"/" options:NSLiteralSearch range:NSMakeRange(start, uri.length - start)];
        if (slash.location == NSNotFound || slash.location == start) {
            return nil;
        }
        if (![self acceptsOrigin:[uri substringToIndex:slash.location] forRequest:request]) {
            *foreign = YES;
            return nil;
        }
        path = [uri substringFromIndex:slash.location];
    }
    return WSKUnescapeURLString(path);
}

- (WSKResponse *)performCOPY:(WSKRequest *)request isMove:(BOOL)isMove {
    // RFC 4918 §9.8.3: "Depth: 0" copies the collection itself WITHOUT its members, and an absent
    // header means infinity. The value was validated and then discarded — the implementation
    // always did a recursive copy — so a client asking for a shallow copy was answered 201 and
    // silently handed the whole subtree. Silently doing an approximation of what was asked is the
    // outcome this project refuses everywhere else, and for Shape A a collection of builds is not
    // a cheap thing to duplicate by accident.
    BOOL shallowCopy = NO;

    // Validated for BOTH verbs — inside `if (!isMove)` MOVE reads the header not at all, so
    // every spelling ("banana", "0,") performs a full recursive relocation while COPY, DELETE
    // and PROPFIND all answer 400 for the same values.
    //
    // Deliberately NOT stricter: RFC 4918 §9.9.2 says a client MUST NOT send any Depth but
    // infinity on a MOVE of a COLLECTION, so "0" there could be refused too. COPY and DELETE
    // both accept "0" on a plain file because it means the same as infinity with no internal
    // members, and an asymmetry only MOVE enforces would refuse requests real clients send.
    NSString *const depthHeader = request.headers[@"Depth"];

    if (depthHeader && !_HeaderTokenIs(depthHeader, @"infinity") && !_HeaderTokenIs(depthHeader, @"0")) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Unsupported 'Depth' header: %@", depthHeader];
    }

    if (!isMove) {
        shallowCopy = _HeaderTokenIs(depthHeader, @"0");
    }

    NSString *const srcRelativePath = request.path;
    NSString *srcAbsolutePath = [_uploadDirectory stringByAppendingPathComponent:WSKNormalizePath(srcRelativePath)];

    NSString *const destinationHeader = request.headers[@"Destination"];
    NSString *const hostHeader = request.headers[@"Host"];

    NSString *const overwriteHeader = request.headers[@"Overwrite"];
    if (overwriteHeader && !_HeaderTokenIs(overwriteHeader, @"T") && !_HeaderTokenIs(overwriteHeader, @"F")) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Invalid Overwrite header"];
    }
    // Keep the protective MOVE default. Only COPY assumes overwrite when omitted.
    BOOL const mayOverwrite = overwriteHeader ? _HeaderTokenIs(overwriteHeader, @"T") : !isMove;
    if (!hostHeader.length) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Missing Host header"];
    }
    BOOL foreign = NO;
    NSString *const dstRelativePath = [self _localPathForURI:destinationHeader request:request foreign:&foreign];
    if (foreign) {
        return [WSKErrorResponse responseWithServerError:kWSKHTTPStatusCode_BadGateway message:@"Destination \"%@\" is on another server", destinationHeader];
    }

    if (dstRelativePath.length == 0) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Malformed 'Destination' header: %@", destinationHeader];
    }

    NSString *dstAbsolutePath = [_uploadDirectory stringByAppendingPathComponent:WSKNormalizePath(dstRelativePath)];

    // Neither source nor destination may be the upload directory itself: a Destination
    // that collapses to the root (e.g. "/" or "/..") would otherwise let a MOVE with
    // Overwrite:T remove the whole share before failing.
    if (!WSKPathIsInsideDirectory(srcAbsolutePath, _uploadDirectory) || !WSKPathIsInsideDirectory(dstAbsolutePath, _uploadDirectory)) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Operating on the root directory is not allowed"];
    }

    // Both endpoints must resolve inside the share, and that is established BEFORE either
    // existence question is asked. `-fileExistsAtPath:` follows symlinks, so asking it first
    // answers about the filesystem OUTSIDE the share — the existence oracle described at length in
    // -performPUT:, here on both the destination's parent AND the source. The two existence tests
    // keep their original order relative to each other, so a request that is wrong in both ways
    // still reports the same status it always did.
    BOOL srcIsHidden = NO;
    BOOL dstIsHidden = NO;
    NSString *const resolvedSrcPath = [self _namedEntryPathForRelativePath:srcRelativePath hidden:&srcIsHidden];
    NSString *const resolvedDstPath = [self _namedEntryPathForRelativePath:dstRelativePath hidden:&dstIsHidden];

    if ((resolvedSrcPath == nil) || (resolvedDstPath == nil)) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"%@ \"%@\" to \"%@\" is not allowed", isMove ? @"Moving" : @"Copying", srcRelativePath, dstRelativePath];
    }

    srcAbsolutePath = resolvedSrcPath;
    dstAbsolutePath = resolvedDstPath;

    __block BOOL srcIsDirectory = NO;
    __block BOOL existing = NO;
    // Authorization may yield to another writer. Reuse these checks under the mutation lock,
    // including destination policy: the source and destination can both change in that window.
    WSKResponse * (^validate)(void) = ^WSKResponse * {
        BOOL isDirectory;

        if (![[NSFileManager defaultManager] fileExistsAtPath:[dstAbsolutePath stringByDeletingLastPathComponent] isDirectory:&isDirectory] || !isDirectory) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Conflict message:@"Invalid destination \"%@\"", dstRelativePath];
        }

        // The extension allow-list applies to files, not directories, so derive that from
        // the SOURCE item. The previous code reused the destination-parent's isDirectory
        // (always a directory), so `!isDirectory` was always false and the extension check
        // never ran on COPY/MOVE — letting an allowed file be renamed to any extension.

        // The named entry, not what it points at — a dangling alias is a thing this verb can move, and
        // is the ordinary end state of publish-by-symlink. See WSKNamedEntryExistsAtPath.
        if (!WSKNamedEntryExistsAtPath(srcAbsolutePath, &srcIsDirectory)) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotFound message:@"\"%@\" does not exist", srcRelativePath];
        }

        NSString *const srcName = [srcAbsolutePath lastPathComponent];

        if (srcIsHidden || (!srcIsDirectory && ![self _checkFileExtension:srcName])) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"%@ from \"%@\" is not allowed", isMove ? @"Moving" : @"Copying", srcRelativePath];
        }

        NSString *const dstName = [dstAbsolutePath lastPathComponent];

        if (dstIsHidden || (!srcIsDirectory && ![self _checkFileExtension:dstName])) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"%@ to \"%@\" is not allowed", isMove ? @"Moving" : @"Copying", dstRelativePath];
        }

        // The precondition names the resource the Request-URI addresses, i.e. the SOURCE.
        WSKResponse *const preconditionFailure = [self _preconditionFailureForRequest:request atPath:srcAbsolutePath];

        if (preconditionFailure) {
            return preconditionFailure;
        }

        BOOL dstIsDirectory = NO;
        // Likewise for the destination: a dangling alias sitting there EXISTS, so Overwrite decides
        // whether it may be replaced. Read as absent it produced 403 from renamex_np's EEXIST with
        // Overwrite: T, and 403 rather than the owed 412 without.
        existing = WSKNamedEntryExistsAtPath(dstAbsolutePath, &dstIsDirectory);

        if (existing && !mayOverwrite) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_PreconditionFailed message:@"Destination \"%@\" already exists", dstRelativePath];
        }

        // The SOURCE has to clear the same bar as a DELETE of it would, and for the same reason: a
        // client told it may not touch "Coll/sub/secret.pem" must not be able to relocate or
        // duplicate that file by naming its PARENT — a recursive operation doing what a direct
        // request refuses. Deliberately vetted for COPY too, which destroys nothing: duplicating a
        // file the client may not read is still acting on it.
        //
        // The COST, accepted and pinned by the test: a collection holding anything outside the
        // allow-list becomes unmovable, not merely undeletable — exactly the cost already accepted
        // for DELETE, and the inconsistency was the defect.
        if (srcIsDirectory) {
            NSString *const unvettable = [self _firstUnvettableItemAtPath:srcAbsolutePath isDirectory:YES];

            if (unvettable) {
                return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"%@ \"%@\" is not allowed: it contains \"%@\"", isMove ? @"Moving" : @"Copying", srcRelativePath, unvettable];
            }
        }

        // An overwrite destroys the destination just as a DELETE would, so it has to clear the same
        // bar. The two extension checks above cannot stand in for this: both are skipped when the
        // source is a collection, and the destination form only ever judges a *name*, which says
        // nothing about what a collection named "Backup.txt" contains. Checked here, before any
        // filesystem work, so a refusal leaves the destination exactly as it was.
        if (existing) {
            NSString *const undeletable = [self _firstUnvettableItemAtPath:dstAbsolutePath isDirectory:dstIsDirectory];

            if (undeletable) {
                return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"%@ to \"%@\" is not allowed: it would destroy \"%@\"", isMove ? @"Moving" : @"Copying", dstRelativePath, undeletable];
            }

            // The overwrite removes the destination, so it inherits the partial-removal problem
            // too — without this, a failed operation AND a gutted destination.
            NSString *const unremovable = WSKFirstUnremovableItemAtPath(dstAbsolutePath);

            if (unremovable) {
                return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"%@ to \"%@\" is not allowed: \"%@\" cannot be removed", isMove ? @"Moving" : @"Copying", dstRelativePath, unremovable];
            }
        }

        // Reject a MOVE/COPY whose destination resolves to the source file itself — an exact
        // self-move, or a case-only rename on a case-insensitive volume (different path
        // strings, one underlying inode). Replacing the "destination" below would otherwise
        // destroy the source, i.e. the only copy of the file. RFC 4918 forbids this.
        if ([self _fileAtPath:srcAbsolutePath isSameAsPath:dstAbsolutePath]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"%@ \"%@\" onto itself is not allowed", isMove ? @"Moving" : @"Copying", srcRelativePath];
        }

        // Refuse a copy or move into the source's own subtree, which RFC 4918 §9.8.5 requires
        // to be a 403. Without it -[NSFileManager copyItemAtPath:] creates the destination
        // inside the tree it is still walking and re-enters it, nesting directories until a
        // path exceeds PATH_MAX. The copy then fails — and its own cleanup fails for the same
        // reason — so a request that answers 403 still leaves ~250 nested directories in the
        // share that the server can no longer delete through its own API. Checked before the
        // staging path is derived, since a staging sibling of the destination is inside the
        // source too.
        if (_PathIsInsideDirectoryOnDisk(dstAbsolutePath, srcAbsolutePath)) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"%@ \"%@\" into its own subtree \"%@\" is not allowed", isMove ? @"Moving" : @"Copying", srcRelativePath, dstRelativePath];
        }

        return nil;
    };
    WSKResponse *const initialFailure = validate();

    if (initialFailure) {
        return initialFailure;
    }

    if (isMove) {
        if (![self shouldMoveItemFromPath:srcAbsolutePath toPath:dstAbsolutePath]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Moving \"%@\" to \"%@\" is not permitted", srcRelativePath, dstRelativePath];
        }
    } else {
        if (![self shouldCopyItemFromPath:srcAbsolutePath toPath:dstAbsolutePath]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Copying \"%@\" to \"%@\" is not permitted", srcRelativePath, dstRelativePath];
        }
    }

    NSError *error = nil;
    NSFileManager *const fileManager = [NSFileManager defaultManager];

    // COPY must keep its source tree stable while staging; a final stat of the collection
    // cannot detect replacement of an arbitrary descendant. MOVE also keeps rollback protected.
    @synchronized(_resourceMutationLock) {
        BOOL sourceHidden = NO;
        BOOL destinationHidden = NO;
        NSString *const currentSource = [self _namedEntryPathForRelativePath:srcRelativePath hidden:&sourceHidden];
        NSString *const currentDestination = [self _namedEntryPathForRelativePath:dstRelativePath hidden:&destinationHidden];

        if (sourceHidden || destinationHidden || ![currentSource isEqualToString:srcAbsolutePath] || ![currentDestination isEqualToString:dstAbsolutePath]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Source or destination changed for %@", request.method];
        }

        WSKResponse *const finalFailure = validate();

        if (finalFailure) {
            return finalFailure;
        }

        NSArray<NSString *> *const writes = isMove ? @[srcAbsolutePath, dstAbsolutePath] : @[dstAbsolutePath];
        WSKResponse *const lockFailure = [self _davConditionFailure:request path:srcAbsolutePath writes:writes];
        if (lockFailure) {
            return lockFailure;
        }

        // Overwriting is only reachable when the precondition check above permitted it (MOVE
        // needs Overwrite:T, COPY needs Overwrite!=F). Build the replacement under a staging
        // name rather than removing the destination first: copying a tree takes as long as the
        // tree is big, and a failure part way through the old destroy-then-create left the
        // client with neither the old item nor a whole new one.
        // Staged unconditionally. With `existing ? ... : nil`, a destination that looked absent made
        // writePath the destination itself — so the cleanup below, written for "a failed tree copy
        // leaves a partial tree behind", recursively removed whatever occupied that name by the time
        // the copy failed (a collection another client just created; a pre-existing dangling symlink,
        // which -fileExistsAtPath: reports as absent because it follows links).
        //
        // Staging always means writePath is never a path this request did not create, so the cleanup
        // is safe by construction rather than by the caller remembering which branch it is in. The
        // swap then decides whether replacing is allowed: `expecting` is NULL when nothing was
        // vetted, which makes it EXCLUSIVE, so an item that appeared in the window survives and the
        // request refuses. Staging unconditionally WITHOUT the exclusive swap is worse than the
        // defect — it moves the destruction into the swap's fallback and answers 201.
        struct stat vettedDst;
        BOOL const haveVettedDst = existing && (lstat([dstAbsolutePath fileSystemRepresentation], &vettedDst) == 0);
        NSString *const stagingPath = _StagingPathForPath(dstAbsolutePath);
        NSString *const writePath = stagingPath;

        if (isMove) {
            if (![fileManager moveItemAtPath:srcAbsolutePath toPath:writePath error:&error]) {
                // A full volume is not a permission problem, and 403 tells the client it is never
                // allowed to do this rather than that there is no room for it right now.
                if (WSKServerErrorStatusCodeForError(error) == kWSKHTTPStatusCode_InsufficientStorage) {
                    return [WSKErrorResponse responseWithServerError:kWSKHTTPStatusCode_InsufficientStorage underlyingError:error message:@"Failed moving \"%@\" to \"%@\"", srcRelativePath, dstRelativePath];
                }

                return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden underlyingError:error message:@"Failed moving \"%@\" to \"%@\"", srcRelativePath, dstRelativePath];
            }
        } else if (shallowCopy && srcIsDirectory) {
            // The collection without its members. Built under the same staging name and swapped in by
            // the same exclusive path as every other spelling, so the destination is replaced only if
            // it was vetted — a separate "just mkdir it" shortcut here would sidestep that.
            // Deliberately NOT applied to a plain file: it has no internal members, so Depth: 0 and
            // Depth: infinity mean the same thing and copying the bytes is the only sensible reading.
            if (![fileManager createDirectoryAtPath:writePath withIntermediateDirectories:NO attributes:nil error:&error]) {
                if (WSKServerErrorStatusCodeForError(error) == kWSKHTTPStatusCode_InsufficientStorage) {
                    return [WSKErrorResponse responseWithServerError:kWSKHTTPStatusCode_InsufficientStorage underlyingError:error message:@"Failed copying \"%@\" to \"%@\"", srcRelativePath, dstRelativePath];
                }

                return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden underlyingError:error message:@"Failed copying \"%@\" to \"%@\"", srcRelativePath, dstRelativePath];
            }
            if (![self _copyDeadPropertiesAtPath:srcAbsolutePath toPath:writePath error:&error]) {
                [fileManager removeItemAtPath:writePath error:NULL];
                return [WSKErrorResponse responseWithServerError:WSKServerErrorStatusCodeForError(error) underlyingError:error message:@"Failed copying DAV properties for \"%@\"", srcRelativePath];
            }
        } else {
            if (![fileManager copyItemAtPath:srcAbsolutePath toPath:writePath error:&error]) {
                [fileManager removeItemAtPath:writePath error:NULL];  // A failed tree copy leaves a partial tree behind.

                if (WSKServerErrorStatusCodeForError(error) == kWSKHTTPStatusCode_InsufficientStorage) {
                    return [WSKErrorResponse responseWithServerError:kWSKHTTPStatusCode_InsufficientStorage underlyingError:error message:@"Failed copying \"%@\" to \"%@\"", srcRelativePath, dstRelativePath];
                }

                return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden underlyingError:error message:@"Failed copying \"%@\" to \"%@\"", srcRelativePath, dstRelativePath];
            }
        }

        if (![self _replaceItemAtPath:dstAbsolutePath withStagedItemAtPath:stagingPath expecting:(haveVettedDst ? &vettedDst : NULL)error:&error]) {
            // The swap is the only step that can fail with the replacement already built, so
            // unwind it: put a MOVE's source back rather than stranding it under the staging
            // name, and drop a COPY's staged duplicate. Either way the destination is intact.
            if (isMove) {
                [fileManager moveItemAtPath:stagingPath toPath:srcAbsolutePath error:NULL];
            } else {
                [fileManager removeItemAtPath:stagingPath error:NULL];
            }

            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden underlyingError:error message:@"Failed replacing \"%@\"", dstRelativePath];
        }
        if (isMove) {
            [self _removeLocksAtPath:srcAbsolutePath includeRoot:YES];
        }
        [self _removeLocksAtPath:dstAbsolutePath includeRoot:NO];
    }

    if (isMove) {
        if ([self.delegate respondsToSelector:@selector(davServer:didMoveItemFromPath:toPath:)]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                // Re-read and re-check inside the block. The property is weak AND mutable, so the
                // object checked above need not be the one messaged here — a host app that swaps
                // its delegate for another LIVE object implementing a different subset of these
                // optional methods raises unrecognized-selector, and nothing in Sources/ catches an
                // NSException. (Setting it to nil, or letting it deallocate, was always safe: the
                // weak read yields nil and the message is a no-op.) The strong local also removes a
                // second weak load between this check and the send. Deliberately NOT a strong
                // capture at check time: that would keep a delegate the host app has released alive
                // and deliver into an object mid-teardown.
                id<WSKWebDAVServerDelegate> const delegate = self.delegate;

                if ([delegate respondsToSelector:@selector(davServer:didMoveItemFromPath:toPath:)]) {
                    [delegate davServer:self didMoveItemFromPath:srcAbsolutePath toPath:dstAbsolutePath];
                }
            });
        }
    } else {
        if ([self.delegate respondsToSelector:@selector(davServer:didCopyItemFromPath:toPath:)]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                // Re-read and re-check inside the block. The property is weak AND mutable, so the
                // object checked above need not be the one messaged here — a host app that swaps
                // its delegate for another LIVE object implementing a different subset of these
                // optional methods raises unrecognized-selector, and nothing in Sources/ catches an
                // NSException. (Setting it to nil, or letting it deallocate, was always safe: the
                // weak read yields nil and the message is a no-op.) The strong local also removes a
                // second weak load between this check and the send. Deliberately NOT a strong
                // capture at check time: that would keep a delegate the host app has released alive
                // and deliver into an object mid-teardown.
                id<WSKWebDAVServerDelegate> const delegate = self.delegate;

                if ([delegate respondsToSelector:@selector(davServer:didCopyItemFromPath:toPath:)]) {
                    [delegate davServer:self didCopyItemFromPath:srcAbsolutePath toPath:dstAbsolutePath];
                }
            });
        }
    }

    return [WSKResponse responseWithStatusCode:(existing ? kWSKHTTPStatusCode_NoContent : kWSKHTTPStatusCode_Created)];
}

static inline xmlNodePtr _XMLChildWithName(xmlNodePtr child, const xmlChar *name) {
    while (child) {
        if ((child->type == XML_ELEMENT_NODE) && !xmlStrcmp(child->name, name)) {
            return child;
        }

        child = child->next;
    }
    return NULL;
}

// The closing tag matching _DeadPropertyElement()'s opening one, so a stored value can be wrapped.
- (NSString *)_closingElementForDeadPropertyKey:(NSString *)key {
    // Literal, matching _DeadPropertyElement: else the open/close tags split the key differently.
    NSRange const close = [key rangeOfString:@"}" options:NSLiteralSearch];

    if (![key hasPrefix:@"{"] || (close.location == NSNotFound)) {
        return [NSString stringWithFormat:@"</%@>", _XMLEscape(key)];
    }

    NSString *const href = [key substringWithRange:NSMakeRange(1, close.location - 1)];
    NSString *const name = [key substringFromIndex:(close.location + 1)];
    return [NSString stringWithFormat:@"</%@:%@>", [href isEqualToString:@"DAV:"] ? @"D" : @"W", _XMLEscape(name)];
}

// Request paths are already decoded. Encode them once as URI paths before embedding in
// XML, including literal percent signs; another decode would change the resource identity.
static NSString *_DAVResourceHref(NSString *resourcePath) {
    NSMutableCharacterSet *const allowed = [[NSCharacterSet URLPathAllowedCharacterSet] mutableCopy];
    [allowed removeCharactersInString:@"<&>?+"];
    return [resourcePath stringByAddingPercentEncodingWithAllowedCharacters:allowed];
}

- (void)_addPropertyResponseForItem:(NSString *)itemPath resource:(NSString *)resourcePath properties:(DAVProperties)properties kind:(DAVPropFindKind)kind unsupported:(NSArray<NSString *> *)unsupported lockCapable:(BOOL)lockCapable xmlString:(NSMutableString *)xmlString {
    NSString *const escapedPath = _DAVResourceHref(resourcePath);

    if (escapedPath) {
        // Classified by what a symlink points at, so the listing describes what is actually served.
        NSString *resolvedName = nil;
        NSString *resolvedItemPath = nil;
        NSString *const type = WSKServableFileTypeAtPath(itemPath, _uploadDirectory, _allowHiddenItems, &resolvedName, &resolvedItemPath);
        BOOL const isFile = [type isEqualToString:NSFileTypeRegular];
        BOOL const isDirectory = [type isEqualToString:NSFileTypeDirectory];
        // A Depth:1 symlink describes its target, just as GET does. Do not resolve again.
        NSString *const metadataPath = resolvedItemPath;
        if (!metadataPath) {
            return;
        }

        if ((isFile && [self _checkFileExtensionForName:[itemPath lastPathComponent] resolvedName:resolvedName]) || isDirectory) {
            NSDate *creationDate = nil;
            NSDate *lastModified = nil;
            unsigned long long contentLength = 0;
            NSString *entityTag = nil;
            NSDictionary<NSString *, id> *dead = nil;
            if (isFile) {
                // Atomic publication may replace the name between any two filesystem calls.
                // Pin one inode for size, dates, ETag, timestamp seal and stored properties.
                // NONBLOCK also makes an intervening non-regular replacement safe to inspect.
                int const descriptor = open([metadataPath fileSystemRepresentation], O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
                if (descriptor < 0) {
                    return;
                }
                struct stat info;
                if ((fstat(descriptor, &info) != 0) || !S_ISREG(info.st_mode)) {
                    close(descriptor);
                    return;
                }
                creationDate = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)info.st_birthtimespec.tv_sec];
                contentLength = (unsigned long long)info.st_size;
                entityTag = WSKEntityTagForFileInfo(&info);
                // Match GET's whole-second date and seal, both from this same observation.
                if ((properties & kDAVProperty_LastModified) && WSKLastModifiedDateIsSealed(descriptor, &info)) {
                    lastModified = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)info.st_mtimespec.tv_sec];
                }
                dead = _DeadPropertiesAtPathOrDescriptor(metadataPath, descriptor);
                close(descriptor);  // No descriptor survives into XML generation or its early returns.
            } else {
                NSDictionary *const attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:metadataPath error:NULL];
                creationDate = attributes.fileCreationDate;
                dead = _DeadPropertiesAtPath(metadataPath);
            }

            [xmlString appendString:@"<D:response>"];
            [xmlString appendFormat:@"<D:href>%@</D:href>", escapedPath];

            // A stored displayname is published by the live block below, so both places that walk
            // the dead-property store have to skip it or one <D:prop> carries the name twice.
            // Declared here, above both, because teaching only ONE of them is the defect this
            // replaces: the allprop loop learned it and <propname/> did not.
            NSString *const displayNameKey = _DeadPropertyKey(@"DAV:", @"displayname");

            // <propname/> asks which properties EXIST, not what they hold, so the names go out
            // as empty elements. RFC 4918 §9.1 makes it part of the method, not a malformed
            // body to refuse.
            if (kind == kDAVPropFind_PropName) {
                [xmlString appendString:@"<D:propstat><D:prop>"];
                [xmlString appendString:@"<D:resourcetype/>"];
                [xmlString appendString:@"<D:creationdate/>"];
                [xmlString appendString:@"<D:displayname/>"];
                [xmlString appendString:@"<D:supportedlock/>"];
                [xmlString appendString:@"<D:lockdiscovery/>"];

                if (isFile) {
                    [xmlString appendString:@"<D:getlastmodified/>"];
                    [xmlString appendString:@"<D:getcontentlength/>"];
                    [xmlString appendString:@"<D:getetag/>"];
                    [xmlString appendString:@"<D:getcontenttype/>"];
                }

                for (NSString *key in dead) {
                    if ([key isEqualToString:displayNameKey]) {
                        continue;  // Already listed above
                    }

                    NSString *const element = _DeadPropertyElement(key);

                    if (element) {  // nil only for an unrepresentable key stored by an older build
                        [xmlString appendString:element];
                    }
                }

                [xmlString appendString:@"</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>"];
                [xmlString appendString:@"</D:response>\n"];
                return;
            }

            [xmlString appendString:@"<D:propstat>"];
            [xmlString appendString:@"<D:prop>"];
            // Local to this resource: a Depth:1 request can have file properties available
            // on one child and unavailable on the next. Empty values still count as returned.
            DAVProperties returnedProperties = 0;

            if (properties & kDAVProperty_ResourceType) {
                if (isDirectory) {
                    [xmlString appendString:@"<D:resourcetype><D:collection/></D:resourcetype>"];
                } else {
                    [xmlString appendString:@"<D:resourcetype/>"];
                }
                returnedProperties |= kDAVProperty_ResourceType;
            }

            if ((properties & kDAVProperty_CreationDate) && creationDate) {
                [xmlString appendFormat:@"<D:creationdate>%@</D:creationdate>", WSKFormatISO8601(creationDate)];
                returnedProperties |= kDAVProperty_CreationDate;
            }

            if ((properties & kDAVProperty_LastModified) && lastModified) {
                [xmlString appendFormat:@"<D:getlastmodified>%@</D:getlastmodified>", WSKFormatRFC822(lastModified)];
                returnedProperties |= kDAVProperty_LastModified;
            }

            if ((properties & kDAVProperty_ContentLength) && isFile) {
                [xmlString appendFormat:@"<D:getcontentlength>%llu</D:getcontentlength>", contentLength];
                returnedProperties |= kDAVProperty_ContentLength;
            }

            // The shared formatter matches GET and If-Match. Collections have no entity tag.
            if ((properties & kDAVProperty_ETag) && entityTag) {
                [xmlString appendFormat:@"<D:getetag>%@</D:getetag>", entityTag];
                returnedProperties |= kDAVProperty_ETag;
            }

            // The same MIME lookup WSKFileResponse performs, for the same reason as the entity tag:
            // PROPFIND must not describe a resource differently from the GET that serves it.
            // Collections have no content type and say nothing rather than guessing one.
            if ((properties & kDAVProperty_ContentType) && isFile) {
                NSString *const mimeType = WSKGetMimeTypeForExtension([metadataPath pathExtension], nil);

                if (mimeType.length) {
                    [xmlString appendFormat:@"<D:getcontenttype>%@</D:getcontenttype>", _XMLEscape(mimeType)];
                    returnedProperties |= kDAVProperty_ContentType;
                }
            }

            // A STORED displayname wins, because RFC 4918 §15.2 says the property "SHOULD NOT be
            // protected" — a client may set one, and refusing that (as this did when the property was
            // first published) traded one §15.2 obligation for the other. With nothing stored the name
            // is DERIVED from the RESOURCE path the client used, never from the filesystem path: the
            // client already knows the name it asked for, whereas the on-disk leaf can differ (a
            // symlink alias) and the share's own directory name is not the client's business.
            //
            // resourcePath arrives ALREADY unescaped — the connection unescaped it before the handler
            // ever saw it — so it must NOT be unescaped again. Doing so published a name that was not
            // the name on disk for any name legitimately containing a percent sign: "100%20off.txt"
            // came out as "100 off.txt", "%2Fnot-a-slash.txt" was truncated at the decoded separator,
            // and "50%.txt" came out EMPTY because an invalid escape makes WSKUnescapeURLString
            // return nil. Note the recorded trap that makes the root a special case —
            // [@"/" lastPathComponent] is @"/", the one input that does not yield a leaf.
            if (properties & kDAVProperty_DisplayName) {
                NSObject *const stored = dead[displayNameKey];
                NSString *published = (NSString *)stored;

                if (published == nil) {
                    NSString *const trimmed = [resourcePath hasSuffix:@"/"] ? [resourcePath substringToIndex:(resourcePath.length - 1)] : resourcePath;
                    NSString *const leaf = (trimmed.length > 0) ? [trimmed lastPathComponent] : @"";
                    published = [leaf isEqualToString:@"/"] ? @"" : leaf;
                }

                if ([stored isKindOfClass:[NSData class]]) {
                    [xmlString appendString:(NSString *_Nonnull)[[NSString alloc] initWithData:(NSData *)stored encoding:NSUTF8StringEncoding]];
                } else {
                    [xmlString appendFormat:@"<D:displayname>%@</D:displayname>", _XMLEscape(published)];
                }
                returnedProperties |= kDAVProperty_DisplayName;
            }

            // RFC 4918 §18.2 counts DAV:supportedlock as part of class 2, which OPTIONS advertises
            // to Finder alone — so the property tells the same per-client story the DAV and Allow
            // headers do (see -performOPTIONS: and _AllowedMethodsForRequest). An empty element for
            // everyone else is the truthful answer: their LOCK is answered 405.
            if (properties & kDAVProperty_SupportedLock) {
                if (lockCapable) {
                    [xmlString appendString:@"<D:supportedlock><D:lockentry><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockentry></D:supportedlock>"];
                } else {
                    [xmlString appendString:@"<D:supportedlock/>"];
                }
                returnedProperties |= kDAVProperty_SupportedLock;
            }

            if (properties & kDAVProperty_LockDiscovery) {
                WSKDAVLock *lock = nil;
                @synchronized(_locks) {
                    if (_locks.count) {
                        lock = _locks[_LockKey(metadataPath)];
                    }
                }
                if (lock.expires <= NSProcessInfo.processInfo.systemUptime) {
                    lock = nil;
                }
                if (lock) {
                    double const seconds = ceil(MAX(0.0, lock.expires - NSProcessInfo.processInfo.systemUptime));
                    [xmlString appendFormat:@"<D:lockdiscovery>%@</D:lockdiscovery>", _ActiveLockXML(lock, (NSUInteger)seconds)];
                } else {
                    [xmlString appendString:@"<D:lockdiscovery/>"];
                }
                returnedProperties |= kDAVProperty_LockDiscovery;
            }

            // Dead properties stored by PROPPATCH. <allprop/> returns them all; a named request
            // returns the ones it asked for and reports the rest as 404 below. A stored displayname
            // is SKIPPED here because the live block above has already published it — emitting it
            // from both would put two <D:displayname> elements in one <D:prop>.
            NSMutableArray<NSString *> *const notFound = [NSMutableArray array];

            if (kind == kDAVPropFind_Named) {
                DAVProperties const missing = properties & ~returnedProperties;
                for (NSUInteger index = 0; index < sizeof(kDAVLiveProperties) / sizeof(kDAVLiveProperties[0]); index++) {
                    if (missing & kDAVLiveProperties[index].property) {
                        [notFound addObject:_DeadPropertyKey(@"DAV:", kDAVLiveProperties[index].name)];
                    }
                }
            }

            NSArray<NSString *> *const keys = kind == kDAVPropFind_AllProp ? dead.allKeys : unsupported;
            for (NSString *key in keys) {
                if ([key isEqualToString:displayNameKey]) {
                    continue;
                }
                NSString *const element = _DeadPropertyElement(key);
                if (!element) {
                    continue;
                }
                NSObject *const value = dead[key];
                if ([value isKindOfClass:[NSData class]]) {
                    [xmlString appendString:(NSString *_Nonnull)[[NSString alloc] initWithData:(NSData *)value encoding:NSUTF8StringEncoding]];
                } else if (value) {
                    [xmlString appendFormat:@"%@%@%@", [element stringByReplacingOccurrencesOfString:@"/>" withString:@">"], _XMLEscape((NSString *)value), [self _closingElementForDeadPropertyKey:key]];
                } else {
                    [notFound addObject:key];
                }
            }

            [xmlString appendString:@"</D:prop>"];
            [xmlString appendString:@"<D:status>HTTP/1.1 200 OK</D:status>"];
            [xmlString appendString:@"</D:propstat>"];

            // A property that was asked for and cannot be returned gets its OWN propstat with 404.
            // Without it the response asserted "HTTP/1.1 200 OK" over a <prop> that silently
            // omitted them, so a client asking for three properties and receiving one could not
            // tell "this property does not exist here" from "it exists and is empty" — which is
            // the distinction the propstat structure exists to draw.
            if (notFound.count > 0) {
                [xmlString appendString:@"<D:propstat><D:prop>"];

                for (NSString *key in notFound) {
                    NSString *const element = _DeadPropertyElement(key);

                    if (element) {
                        [xmlString appendString:element];
                    }
                }

                [xmlString appendString:@"</D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat>"];
            }

            [xmlString appendString:@"</D:response>\n"];
        }

    } else {
        [self logError:@"Failed escaping path: %@", itemPath];
    }
}

// RFC 4918 §9.2. Class 1 lists this as a MUST, and it was 501 while OPTIONS advertised "DAV: 1" —
// a promise the code did not keep. Live properties are derived from the filesystem and cannot be
// set, so they are refused with 403; everything else is a dead property and is stored.
//
// The method is ATOMIC (§9.2): either every instruction applies or none does. So the whole update is
// computed against a copy first, and only written if nothing was refused — a client told 424 Failed
// Dependency for the rest can retry the whole document without having to work out what half-landed.
- (WSKResponse *)performPROPPATCH:(WSKDataRequest *)request {
    WSKErrorResponse *const tooLarge = _ResponseIfRequestBodyTooLarge(request);

    if (tooLarge) {
        return tooLarge;
    }

    NSString *const relativePath = request.path;
    BOOL isHidden = NO;
    NSString *const absolutePath = [self _resolvedPathForRelativePath:relativePath hidden:&isHidden];

    if (absolutePath == nil) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Setting properties on \"%@\" is not allowed", relativePath];
    }

    BOOL isDirectory = NO;

    if (![[NSFileManager defaultManager] fileExistsAtPath:absolutePath isDirectory:&isDirectory]) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotFound message:@"\"%@\" does not exist", relativePath];
    }

    if (isHidden || (!isDirectory && ![self _checkFileExtensionForName:[relativePath lastPathComponent] resolvedName:[absolutePath lastPathComponent]])) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Setting properties on \"%@\" is not allowed", relativePath];
    }

    WSKResponse *const preconditionFailure = [self _preconditionFailureForRequest:request atPath:absolutePath];

    if (preconditionFailure) {
        return preconditionFailure;
    }

    xmlDocPtr const document = _StrictDAVDocument(request.data);
    xmlNodePtr const rootNode = document ? xmlDocGetRootElement(document) : NULL;

    if (!_IsDAVElement(rootNode, "propertyupdate")) {
        if (document) {
            xmlFreeDoc(document);
        }

        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Invalid DAV property update for \"%@\"", relativePath];
    }

    // Declared out here because the response below is built from them; only the read, the merge and
    // the write need to be one step.
    NSMutableArray<NSString *> *const applied = [NSMutableArray array];
    NSMutableArray<NSString *> *const refused = [NSMutableArray array];

    // The status the refused group carries. 403 is right for a property this server will not let a
    // client set; a storage failure is a different answer, and saying "forbidden" for one sends the
    // client back to retry a request that was never the problem.
    NSString *refusalStatus = @"HTTP/1.1 403 Forbidden";

    // Serialize with PUT's property snapshot and replacement, as well as other patches.
    @synchronized(_resourceMutationLock) {
        BOOL hidden = NO;
        NSString *const currentPath = [self _resolvedPathForRelativePath:relativePath hidden:&hidden];

        if (hidden || ![currentPath isEqualToString:absolutePath]) {
            xmlFreeDoc(document);
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Property target changed for %@", relativePath];
        }

        if (![[NSFileManager defaultManager] fileExistsAtPath:absolutePath isDirectory:&isDirectory]) {
            xmlFreeDoc(document);
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotFound message:@"\"%@\" does not exist", relativePath];
        }

        if (!isDirectory && ![self _checkFileExtensionForName:[relativePath lastPathComponent] resolvedName:[absolutePath lastPathComponent]]) {
            xmlFreeDoc(document);
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Setting properties on %@ is not allowed", relativePath];
        }

        WSKResponse *finalPreconditionFailure = [self _preconditionFailureForRequest:request atPath:absolutePath];
        if (!finalPreconditionFailure) {
            finalPreconditionFailure = [self _davConditionFailure:request path:absolutePath writes:@[absolutePath]];
        }

        if (finalPreconditionFailure) {
            xmlFreeDoc(document);
            return finalPreconditionFailure;
        }

        NSMutableDictionary<NSString *, id> *const properties = [_DeadPropertiesAtPath(absolutePath) mutableCopy];
        if (!properties) {
            xmlFreeDoc(document);
            return [WSKErrorResponse responseWithServerError:kWSKHTTPStatusCode_InternalServerError message:@"Could not read stored DAV properties"];
        }
        NSUInteger expandedLength = 0;
        BOOL changed = NO;

        for (xmlNodePtr instruction = rootNode->children; instruction != NULL; instruction = instruction->next) {
            if (instruction->type != XML_ELEMENT_NODE) {
                continue;
            }

            BOOL const isSet = _IsDAVElement(instruction, "set");
            if (!isSet && !_IsDAVElement(instruction, "remove")) {
                continue;  // Ignore foreign extension instructions.
            }
            xmlNodePtr propNode = NULL;
            for (xmlNodePtr child = instruction->children; child; child = child->next) {
                if (_IsDAVElement(child, "prop")) {
                    if (propNode) {
                        xmlFreeDoc(document);
                        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Duplicate DAV:prop"];
                    }
                    propNode = child;
                }
            }
            if (!propNode) {
                xmlFreeDoc(document);
                return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Missing DAV:prop"];
            }
            for (xmlNodePtr node = propNode->children; node != NULL; node = node->next) {
                if (node->type != XML_ELEMENT_NODE) {
                    continue;
                }

                NSString *const localName = [NSString stringWithUTF8String:(const char *)node->name];
                NSString *const href = _PropertyNamespaceHref(node);

                if (localName.length == 0) {
                    continue;
                }

                // A prefixed name whose prefix was never declared is not well-formed XML — only
                // XML_PARSE_RECOVER let it reach here, with the prefix baked into the local name. It
                // cannot be written back, and STORING it would make every later allprop PROPFIND of
                // this resource (and the Depth:1 listing of its parent) unparseable. Refuse the
                // request rather than half-honour it.
                if (!_PropertyLocalNameIsRepresentable(localName)) {
                    xmlFreeDoc(document);
                    return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest
                                                             message:@"Property name \"%@\" is not a valid XML name (an undeclared namespace prefix?)", localName];
                }

                // The same refusal for the namespace half of the key, which is stored and echoed with
                // the name and breaks the document in exactly the same way.
                if (!_PropertyNamespaceIsRepresentable(href)) {
                    xmlFreeDoc(document);
                    return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest
                                                             message:@"Property namespace \"%@\" cannot be stored (it contains \"}\")", href];
                }

                // A live property is computed from the filesystem, so it cannot be stored. RFC 4918
                // §9.2 wants that reported per-property rather than the request failing as malformed.
                expandedLength += href.length + localName.length;
                if (expandedLength > kDAVMaxRequestBodyLength) {
                    xmlFreeDoc(document);
                    return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_RequestEntityTooLarge message:@"Expanded DAV properties too large"];
                }
                DAVProperties const live = _DAVLivePropertyForName(href, localName);
                if (live && live != kDAVProperty_DisplayName) {
                    [refused addObject:(NSString *_Nonnull)_DeadPropertyElement(_DeadPropertyKey(href, localName))];
                    continue;
                }

                NSString *const key = _DeadPropertyKey(href, localName);

                if (isSet) {
                    NSObject *const value = _PropertyValue(node);
                    if (!value) {
                        xmlFreeDoc(document);
                        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Invalid DAV property value"];
                    }
                    expandedLength += _PropertyValueLength(value);
                    if (expandedLength > kDAVMaxRequestBodyLength) {
                        xmlFreeDoc(document);
                        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_RequestEntityTooLarge message:@"Expanded DAV properties too large"];
                    }
                    properties[key] = value;
                } else {
                    [properties removeObjectForKey:key];
                }

                [applied addObject:(NSString *_Nonnull)_DeadPropertyElement(key)];
                changed = YES;
            }
        }

        xmlFreeDoc(document);

        // Atomic: nothing is written when any instruction was refused, and the applied ones become 424.
        if ((refused.count == 0) && changed && !_SetDeadPropertiesAtPath(absolutePath, properties)) {
            int const failure = errno;
            [self logWarning:@"Failed storing DAV properties for \"%@\" (errno %i)", relativePath, failure];

            // Out of room — the per-resource cap, a full disk, or the user's quota — is 507, the same
            // answer PUT/MKCOL/COPY/MOVE already give for ENOSPC and EDQUOT. Anything else (ENOTSUP on
            // a filesystem with no extended attributes) stays 403.
            if ((failure == EDQUOT) || (failure == ENOSPC)) {
                refusalStatus = @"HTTP/1.1 507 Insufficient Storage";
            }

            [refused addObjectsFromArray:applied];
            [applied removeAllObjects];
        }
    }

    NSMutableString *const xmlString = [NSMutableString stringWithString:@"<?xml version=\"1.0\" encoding=\"utf-8\" ?>"];
    [xmlString appendString:@"<D:multistatus xmlns:D=\"DAV:\">\n"];
    [xmlString appendString:@"<D:response>"];
    NSString *const resourcePath = [relativePath hasPrefix:@"/"] ? relativePath : [@"/" stringByAppendingString:relativePath];
    [xmlString appendFormat:@"<D:href>%@</D:href>", _XMLEscape(_DAVResourceHref(resourcePath))];

    if (refused.count > 0) {
        [xmlString appendString:@"<D:propstat><D:prop>"];

        for (NSString *element in refused) {
            [xmlString appendString:element];
        }

        [xmlString appendFormat:@"</D:prop><D:status>%@</D:status></D:propstat>", refusalStatus];

        if (applied.count > 0) {
            [xmlString appendString:@"<D:propstat><D:prop>"];

            for (NSString *element in applied) {
                [xmlString appendString:element];
            }

            [xmlString appendString:@"</D:prop><D:status>HTTP/1.1 424 Failed Dependency</D:status></D:propstat>"];
        }
    } else {
        [xmlString appendString:@"<D:propstat><D:prop>"];

        for (NSString *element in applied) {
            [xmlString appendString:element];
        }

        [xmlString appendString:@"</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>"];
    }

    [xmlString appendString:@"</D:response>\n</D:multistatus>"];

    WSKDataResponse *const response = [WSKDataResponse responseWithData:(NSData *_Nonnull)[xmlString dataUsingEncoding:NSUTF8StringEncoding] contentType:@"application/xml; charset=\"utf-8\""];
    response.statusCode = kWSKHTTPStatusCode_MultiStatus;
    return response;
}

- (WSKResponse *)performPROPFIND:(WSKDataRequest *)request {
    NSInteger depth;
    NSString *const depthHeader = request.headers[@"Depth"];

    if ([depthHeader isEqualToString:@"0"]) {
        depth = 0;
    } else if ([depthHeader isEqualToString:@"1"]) {
        depth = 1;
    } else if ((depthHeader == nil) || _HeaderTokenIs(depthHeader, @"infinity")) {
        // RFC 4918 §9.1: an absent Depth on PROPFIND means "infinity". It fell through to the
        // bare 400 below, telling a client its perfectly legal request was malformed rather than
        // that it should retry with a bounded depth — the same rule as the explicit spelling,
        // enforced at only one of its two spellings.
        // RFC 4918 §9.1: a server that refuses an infinite-depth PROPFIND SHOULD answer 403 with
        // the DAV:propfind-finite-depth precondition, which is machine-readable and tells the
        // client to retry with a bounded depth. A bare 400 says only "malformed", which this is not.
        WSKDataResponse *const response = [WSKDataResponse responseWithData:(NSData *_Nonnull)[@"<?xml version=\"1.0\" encoding=\"utf-8\" ?><D:error xmlns:D=\"DAV:\"><D:propfind-finite-depth/></D:error>" dataUsingEncoding:NSUTF8StringEncoding] contentType:@"application/xml; charset=\"utf-8\""];
        response.statusCode = kWSKHTTPStatusCode_Forbidden;
        return response;
    } else {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Unsupported 'Depth' header: %@", depthHeader];
    }

    DAVProperties properties = 0;
    DAVPropFindKind kind = kDAVPropFind_AllProp;
    NSMutableOrderedSet<NSString *> *const unsupported = [NSMutableOrderedSet orderedSet];
    NSUInteger expandedLength = 0;

    if (request.data.length) {
        WSKErrorResponse *const tooLarge = _ResponseIfRequestBodyTooLarge(request);

        if (tooLarge) {
            return tooLarge;
        }

        BOOL success = YES;
        xmlDocPtr const document = xmlReadMemory(request.data.bytes, (int)request.data.length, NULL, NULL, kXMLParseOptions);

        if (document) {
            xmlNodePtr rootNode = _XMLChildWithName(document->children, (const xmlChar *)"propfind");
            xmlNodePtr allNode = rootNode ? _XMLChildWithName(rootNode->children, (const xmlChar *)"allprop") : NULL;
            xmlNodePtr nameNode = rootNode ? _XMLChildWithName(rootNode->children, (const xmlChar *)"propname") : NULL;
            xmlNodePtr propNode = rootNode ? _XMLChildWithName(rootNode->children, (const xmlChar *)"prop") : NULL;

            if (allNode) {
                properties = kDAVAllProperties;
            } else if (nameNode) {
                kind = kDAVPropFind_PropName;
                properties = kDAVAllProperties;
            } else if (propNode) {
                kind = kDAVPropFind_Named;
                xmlNodePtr node = propNode->children;

                while (node) {
                    if (node->type == XML_ELEMENT_NODE) {
                        NSString *const localName = [NSString stringWithUTF8String:(const char *)node->name];
                        NSString *const href = _PropertyNamespaceHref(node);

                        expandedLength += localName.length + href.length;
                        if (expandedLength > kDAVMaxRequestBodyLength) {
                            xmlFreeDoc(document);
                            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_RequestEntityTooLarge message:@"Expanded DAV property names too large"];
                        }
                        // Validate both halves before classifying, just as PROPPATCH does.
                        // A familiar local name does not make a foreign namespace a DAV property.
                        if (!_PropertyLocalNameIsRepresentable(localName) || !_PropertyNamespaceIsRepresentable(href)) {
                            success = NO;
                            break;
                        }

                        DAVProperties const liveProperty = _DAVLivePropertyForName(href, localName);
                        if (liveProperty) {
                            properties |= liveProperty;
                        } else if (localName.length) {
                            // Foreign and unqualified names use the same keys as PROPPATCH, even
                            // when their local names collide with built-in DAV properties.
                            [unsupported addObject:_DeadPropertyKey(href, localName)];
                        }
                    }

                    node = node->next;
                }
            } else {
                success = NO;
            }

            xmlFreeDoc(document);
        } else {
            success = NO;
        }

        if (!success) {
            NSString *string = [[NSString alloc] initWithData:request.data encoding:NSUTF8StringEncoding];
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Invalid DAV properties:\n%@", string];
        }
    } else {
        properties = kDAVAllProperties;
    }

    NSString *relativePath = request.path;
    NSString *absolutePath = nil;  // Bound below to the resolver's answer; the unresolved spelling was a dead store here, and the resolved path is the only one any rule may consult anyway.
    BOOL isDirectory = NO;

    // As in -performGET:, containment is confirmed before the item is stat'ed so that the
    // 404-vs-403 answer is not an existence oracle for paths outside the share.
    BOOL isHidden = NO;
    NSString *const resolvedPath = [self _resolvedPathForRelativePath:relativePath hidden:&isHidden];

    if (resolvedPath == nil) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Retrieving properties for \"%@\" is not allowed", relativePath];
    }

    absolutePath = resolvedPath;

    if (![[NSFileManager defaultManager] fileExistsAtPath:absolutePath isDirectory:&isDirectory]) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotFound message:@"\"%@\" does not exist", relativePath];
    }

    if (isHidden || (!isDirectory && ![self _checkFileExtensionForName:[relativePath lastPathComponent] resolvedName:[absolutePath lastPathComponent]])) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Retrieving properties for \"%@\" is not allowed", relativePath];
    }

    if (request.headers[@"If"]) {
        WSKResponse *const failure = [self _davConditionFailure:request path:absolutePath writes:@[]];
        if (failure) {
            return failure;
        }
    }

    // Keep the sorted listing bounded even when the directory has more entries than
    // can fit in a response. Depth zero needs no access to the directory's contents.
    NSMutableArray<NSString *> *const items = [NSMutableArray array];
    if (isDirectory && depth == 1) {
        DIR *const directory = opendir(absolutePath.fileSystemRepresentation);
        if (!directory) {
            return [WSKErrorResponse responseWithServerError:kWSKHTTPStatusCode_InternalServerError message:@"Failed listing directory"];
        }
        for (;;) {
            errno = 0;
            struct dirent *const entry = readdir(directory);
            if (!entry) {
                int const failure = errno;
                closedir(directory);
                if (failure != 0) {
                    return [WSKErrorResponse responseWithServerError:kWSKHTTPStatusCode_InternalServerError message:@"Failed reading directory"];
                }
                break;
            }
            if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) {
                continue;
            }
            @autoreleasepool {
                NSString *const name = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:entry->d_name length:entry->d_namlen];
                if (name && (_allowHiddenItems || !WSKNameIsHidden(name))) {
                    if (items.count >= kDAVMaxListingEntries) {
                        closedir(directory);
                        return [WSKErrorResponse responseWithServerError:kWSKHTTPStatusCode_InsufficientStorage message:@"Too many DAV directory entries"];
                    }
                    [items addObject:name];
                }
            }
        }
        [items sortUsingSelector:@selector(localizedStandardCompare:)];
    }

    NSMutableString *const xmlString = [NSMutableString stringWithString:@"<?xml version=\"1.0\" encoding=\"utf-8\" ?>"];
    [xmlString appendString:@"<D:multistatus xmlns:D=\"DAV:\">\n"];

    if (![relativePath hasPrefix:@"/"]) {
        relativePath = [@"/" stringByAppendingString:relativePath];
    }

    // Class 2 is advertised to Finder alone, so the lock properties are told the same thing OPTIONS
    // and every 405's Allow header are (see _AllowedMethodsForRequest).
    BOOL const lockCapable = _IsMacFinder(request);
    NSArray<NSString *> *const requestedNames = unsupported.array;
    [self _addPropertyResponseForItem:absolutePath resource:relativePath properties:properties kind:kind unsupported:requestedNames lockCapable:lockCapable xmlString:xmlString];
    NSMutableData *const responseData = [[xmlString dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    NSData *const end = [@"</D:multistatus>" dataUsingEncoding:NSUTF8StringEncoding];
    if (![relativePath hasSuffix:@"/"]) {
        relativePath = [relativePath stringByAppendingString:@"/"];
    }
    // Encode one member at a time so the full UTF-16 and UTF-8 copies never coexist.
    for (NSString *item in items) {
        @autoreleasepool {
            [xmlString setString:@""];
            [self _addPropertyResponseForItem:[absolutePath stringByAppendingPathComponent:item] resource:[relativePath stringByAppendingString:item] properties:properties kind:kind unsupported:requestedNames lockCapable:lockCapable xmlString:xmlString];
            NSData *const member = [xmlString dataUsingEncoding:NSUTF8StringEncoding];
            if (responseData.length + member.length + end.length > kDAVMaxListingLength) {
                return [WSKErrorResponse responseWithServerError:kWSKHTTPStatusCode_InsufficientStorage message:@"DAV listing exceeds the response budget"];
            }
            [responseData appendData:member];
        }
    }
    [responseData appendData:end];

    WSKDataResponse *const response = [WSKDataResponse responseWithData:responseData contentType:@"application/xml; charset=\"utf-8\""];
    response.statusCode = kWSKHTTPStatusCode_MultiStatus;
    return response;
}

// Finder uses short, exclusive write locks on existing resources. A bodyless
// LOCK refreshes a live token. No client can edit through someone else's lock.
- (WSKResponse *)performLOCK:(WSKDataRequest *)request {
    if (!_IsMacFinder(request)) {
        return _MethodNotAllowed(request, @"LOCK method only allowed for Mac Finder");
    }
    NSString *const host = request.headers[@"Host"];
    if (!host.length) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Missing 'Host' header"];
    }
    WSKErrorResponse *const tooLarge = _ResponseIfRequestBodyTooLarge(request);
    if (tooLarge) {
        return tooLarge;
    }

    BOOL const refresh = request.data.length == 0;
    WSKDAVLock *const lock = [WSKDAVLock new];
    if (!refresh) {
        xmlDocPtr const document = _StrictDAVDocument(request.data);
        xmlNodePtr const root = document ? xmlDocGetRootElement(document) : NULL;
        if (!_IsDAVElement(root, "lockinfo")) {
            if (document) {
                xmlFreeDoc(document);
            }
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Invalid DAV lock description"];
        }
        xmlNodePtr const scope = _XMLChildWithName(root->children, (const xmlChar *)"lockscope");
        xmlNodePtr const type = _XMLChildWithName(root->children, (const xmlChar *)"locktype");
        BOOL const supported = _IsDAVElement(scope, "lockscope") && _IsDAVElement(xmlFirstElementChild(scope), "exclusive") &&
                               _IsDAVElement(type, "locktype") && _IsDAVElement(xmlFirstElementChild(type), "write") &&
                               [request.headers[@"Depth"] isEqualToString:@"0"];
        xmlNodePtr const owner = _XMLChildWithName(root->children, (const xmlChar *)"owner");
        if (_IsDAVElement(owner, "owner") && _IsDAVElement(xmlFirstElementChild(owner), "href")) {
            xmlChar *const href = xmlNodeGetContent(xmlFirstElementChild(owner));
            if (href) {
                lock.owner = [NSString stringWithUTF8String:(const char *)href];
                xmlFree(href);
            }
        }
        xmlFreeDoc(document);
        if (!supported || lock.owner.length > 4096) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Unsupported DAV lock"];
        }
        lock.token = [@"urn:uuid:" stringByAppendingString:NSUUID.UUID.UUIDString];
#ifdef __WEBSERVERKIT_ENABLE_TESTING__
        NSString *const testToken = request.headers[@"X-WebServerKit-LockToken"];
        if (testToken) {
            lock.token = testToken;
        }
#endif
        // Tagged If headers must be able to use the returned URI verbatim.
        lock.root = [NSString stringWithFormat:@"http://%@%@", host, _DAVResourceHref(WSKNormalizePath(request.path))];
    }

    NSString *const timeout = request.headers[@"Timeout"];
    NSUInteger seconds = kDAVMaxLockSeconds;
    if ([timeout.lowercaseString hasPrefix:@"second-"]) {
        NSInteger const requested = [timeout substringFromIndex:7].integerValue;
        if (requested > 0 && requested < kDAVMaxLockSeconds) {
            seconds = (NSUInteger)requested;
        }
    }

    @synchronized(_resourceMutationLock) {
        BOOL hidden = NO;
        BOOL directory = NO;
        NSString *const path = [self _resolvedPathForRelativePath:request.path hidden:&hidden];
        if (!path || hidden) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Locking is not allowed"];
        }
        if (![[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&directory]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotFound message:@"Lock target does not exist"];
        }
        if (!directory && ![self _checkFileExtensionForName:request.path.lastPathComponent resolvedName:path.lastPathComponent]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Locking is not allowed"];
        }
        WSKResponse *failure = [self _preconditionFailureForRequest:request atPath:path];
        if (!failure) {
            failure = [self _davConditionFailure:request path:path writes:@[path]];
        }
        if (failure) {
            return failure;
        }
        NSString *const key = _LockKey(path);
        NSDictionary<NSString *, WSKDAVLock *> *const active = [self _activeLocks];
        WSKDAVLock *const previous = active[key];
        if (refresh) {
            if (!previous || !request.headers[@"If"]) {
                return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_PreconditionFailed message:@"No lock to refresh"];
            }
            lock.token = previous.token;
            lock.owner = previous.owner;
            lock.root = previous.root;
        } else if (previous) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Locked message:@"Already locked"];
        } else if (active.count >= kDAVMaxLocks) {
            return [WSKErrorResponse responseWithServerError:kWSKHTTPStatusCode_InsufficientStorage message:@"Too many active locks"];
        }
        lock.expires = NSProcessInfo.processInfo.systemUptime + (NSTimeInterval)seconds;
        @synchronized(_locks) {
            _locks[key] = lock;
        }
    }

    NSString *const xml = [NSString stringWithFormat:@"<?xml version=\"1.0\" encoding=\"utf-8\" ?><D:prop xmlns:D=\"DAV:\">\n<D:lockdiscovery>\n%@</D:lockdiscovery>\n</D:prop>", _ActiveLockXML(lock, seconds)];
    WSKDataResponse *const response = [WSKDataResponse responseWithData:(NSData *)[xml dataUsingEncoding:NSUTF8StringEncoding] contentType:@"application/xml; charset=\"utf-8\""];
    if (!refresh) {
        [response setValue:[NSString stringWithFormat:@"<%@>", lock.token] forAdditionalHeader:@"Lock-Token"];
    }
    return response;
}

- (WSKResponse *)performUNLOCK:(WSKRequest *)request {
    if (!_IsMacFinder(request)) {
        return _MethodNotAllowed(request, @"UNLOCK method only allowed for Mac Finder");
    }
    NSString *const token = request.headers[@"Lock-Token"];
    if (!token.length) {
        return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_BadRequest message:@"Missing 'Lock-Token' header"];
    }
    @synchronized(_resourceMutationLock) {
        BOOL hidden = NO;
        BOOL directory = NO;
        NSString *const path = [self _resolvedPathForRelativePath:request.path hidden:&hidden];
        if (!path || hidden) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Unlocking is not allowed"];
        }
        if (![[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&directory]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_NotFound message:@"Unlock target does not exist"];
        }
        if (!directory && ![self _checkFileExtensionForName:request.path.lastPathComponent resolvedName:path.lastPathComponent]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Forbidden message:@"Unlocking is not allowed"];
        }
        NSString *const key = _LockKey(path);
        WSKDAVLock *const lock = [self _activeLocks][key];
        if (!lock || ![token isEqualToString:[NSString stringWithFormat:@"<%@>", lock.token]]) {
            return [WSKErrorResponse responseWithClientError:kWSKHTTPStatusCode_Conflict message:@"Lock token does not match"];
        }
        WSKResponse *const failure = [self _davConditionFailure:request path:path writes:@[]];
        if (failure) {
            return failure;
        }
        @synchronized(_locks) {
            [_locks removeObjectForKey:key];
        }
    }
    return [WSKResponse responseWithStatusCode:kWSKHTTPStatusCode_NoContent];
}

@end

@implementation WSKWebDAVServer (Subclassing)

- (BOOL)shouldUploadFileAtPath:(NSString *)path withTemporaryFile:(NSString *)tempPath {
    return YES;
}

- (BOOL)shouldMoveItemFromPath:(NSString *)fromPath toPath:(NSString *)toPath {
    return YES;
}

- (BOOL)shouldCopyItemFromPath:(NSString *)fromPath toPath:(NSString *)toPath {
    return YES;
}

- (BOOL)shouldDeleteItemAtPath:(NSString *)path {
    return YES;
}

- (BOOL)shouldCreateDirectoryAtPath:(NSString *)path {
    return YES;
}

@end

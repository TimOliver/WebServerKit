// WebDAV method semantics, status conformance, and the destructive verbs.
//
// Split out of the single Tests.m that held all 159 tests; the grouping is by subject, not by
// the pass that added each test.

#import <sys/xattr.h>

#import "TestsSupport.h"

// Park uploads at the public authorization hook, after their first precondition check. This
// forces the lost-update interleaving without relying on file sizes or scheduler timing.
@interface WSKGatedUploadDAVServer : WSKWebDAVServer
@property (nonatomic, copy) BOOL (^uploadAuthorization)(NSString *path, NSString *temporaryPath);
@end

@implementation WSKGatedUploadDAVServer

- (BOOL)shouldUploadFileAtPath:(NSString *)path withTemporaryFile:(NSString *)tempPath {
    return self.uploadAuthorization ? self.uploadAuthorization(path, tempPath) : [super shouldUploadFileAtPath:path withTemporaryFile:tempPath];
}

@end

// Test-only declarations of the commit seams. Nothing is added to the public DAV API.
@interface WSKWebDAVServer (PUTMetadataTesting)
- (int)_renameItemAtPath:(NSString *)source toPath:(NSString *)path swap:(BOOL)swap;
- (BOOL)_copyDeadPropertiesAtPath:(NSString *)path toPath:(NSString *)stagingPath error:(NSError **)error;
- (WSKResponse *)_preconditionFailureForRequest:(WSKRequest *)request atPath:(NSString *)path;
- (BOOL)_checkFileExtensionForName:(NSString *)name resolvedName:(NSString *)resolvedName;
- (void)_addPropertyResponseForItem:(NSString *)itemPath resource:(NSString *)resourcePath properties:(NSInteger)properties kind:(NSInteger)kind unsupported:(NSArray<NSString *> *)unsupported lockCapable:(BOOL)lockCapable xmlString:(NSMutableString *)xmlString;
@end

@interface WSKFailingRenameDAVServer : WSKWebDAVServer
@property (atomic) int renameFailure;
@property (atomic) int exchangeFailure;
@end

@implementation WSKFailingRenameDAVServer
- (int)_renameItemAtPath:(NSString *)source toPath:(NSString *)path swap:(BOOL)swap {
    int const failure = swap ? self.exchangeFailure : self.renameFailure;
    return failure ? failure : [super _renameItemAtPath:source toPath:path swap:swap];
}
@end

@interface WSKDAVDownloadDelegate : NSObject <WSKWebDAVServerDelegate>
@property (nonatomic) NSMutableArray<NSString *> *paths;
@property (nonatomic) XCTestExpectation *finished;
@end

@implementation WSKDAVDownloadDelegate
- (void)davServer:(WSKWebDAVServer *)server didDownloadFileAtPath:(NSString *)path {
    [self.paths addObject:path.lastPathComponent];
    [self.finished fulfill];
}
@end

@interface WSKSnapshotDAVServer : WSKWebDAVServer
@property (nonatomic, copy) dispatch_block_t afterExtensionCheck;
@end

@implementation WSKSnapshotDAVServer
- (BOOL)_checkFileExtensionForName:(NSString *)name resolvedName:(NSString *)resolvedName {
    BOOL const allowed = [super _checkFileExtensionForName:name resolvedName:resolvedName];
    if (self.afterExtensionCheck) {
        self.afterExtensionCheck();
    }
    return allowed;
}
@end

// Replace an ordinary published file exactly when XML emission starts. This exercises a
// concurrent publisher without sleeps, global swizzles, or a production-only test hook.
@interface WSKSnapshotXMLString : NSMutableString
@property (nonatomic) NSMutableString *storage;
@property (nonatomic, copy) dispatch_block_t beforeResponse;
@end

@implementation WSKSnapshotXMLString
- (instancetype)init {
    if ((self = [super init])) {
        _storage = [NSMutableString string];
    }
    return self;
}
- (NSUInteger)length {
    return self.storage.length;
}
- (unichar)characterAtIndex:(NSUInteger)index {
    return [self.storage characterAtIndex:index];
}
- (void)replaceCharactersInRange:(NSRange)range withString:(NSString *)string {
    [self.storage replaceCharactersInRange:range withString:string];
}
- (void)appendString:(NSString *)string {
    if ([string isEqualToString:@"<D:response>"] && self.beforeResponse) {
        self.beforeResponse();
    }
    [self.storage appendString:string];
}
@end

@interface WSKGatedMetadataDAVServer : WSKGatedUploadDAVServer
@property (nonatomic, copy) dispatch_block_t afterPropertyCopy;
@property (nonatomic, copy) dispatch_block_t propertyPreconditionChecked;
@property (nonatomic) NSError *propertyCopyError;
@end

@implementation WSKGatedMetadataDAVServer
- (BOOL)_copyDeadPropertiesAtPath:(NSString *)path toPath:(NSString *)stagingPath error:(NSError **)error {
    if (self.propertyCopyError) {
        if (error) {
            *error = self.propertyCopyError;
        }
        return NO;
    }
    BOOL const copied = [super _copyDeadPropertiesAtPath:path toPath:stagingPath error:error];
    if (copied && self.afterPropertyCopy) {
        self.afterPropertyCopy();
    }
    return copied;
}

- (WSKResponse *)_preconditionFailureForRequest:(WSKRequest *)request atPath:(NSString *)path {
    WSKResponse *const response = [super _preconditionFailureForRequest:request atPath:path];
    if ([request.method isEqualToString:@"PROPPATCH"] && self.propertyPreconditionChecked) {
        self.propertyPreconditionChecked();
    }
    return response;
}
@end

@interface WSKGatedMutationDAVServer : WSKGatedMetadataDAVServer
@property (nonatomic, copy) void (^mutationPreconditionChecked)(WSKRequest *request);
@property (nonatomic, copy) BOOL (^mutationAuthorization)(NSString *method, NSString *sourcePath, NSString *destinationPath);
@end

@implementation WSKGatedMutationDAVServer
- (WSKResponse *)_preconditionFailureForRequest:(WSKRequest *)request atPath:(NSString *)path {
    WSKResponse *const response = [super _preconditionFailureForRequest:request atPath:path];
    if (self.mutationPreconditionChecked) {
        self.mutationPreconditionChecked(request);
    }
    return response;
}

- (BOOL)shouldDeleteItemAtPath:(NSString *)path {
    return self.mutationAuthorization ? self.mutationAuthorization(@"DELETE", path, nil) : [super shouldDeleteItemAtPath:path];
}

- (BOOL)shouldMoveItemFromPath:(NSString *)fromPath toPath:(NSString *)toPath {
    return self.mutationAuthorization ? self.mutationAuthorization(@"MOVE", fromPath, toPath) : [super shouldMoveItemFromPath:fromPath toPath:toPath];
}

- (BOOL)shouldCopyItemFromPath:(NSString *)fromPath toPath:(NSString *)toPath {
    return self.mutationAuthorization ? self.mutationAuthorization(@"COPY", fromPath, toPath) : [super shouldCopyItemFromPath:fromPath toPath:toPath];
}
@end

static NSData *DAVDeadPropertyBytes(NSString *path) {
    const char *const attribute = "com.webserverkit.dav.deadproperties";
    ssize_t const length = getxattr(path.fileSystemRepresentation, attribute, NULL, 0, 0, 0);
    if (length < 0) {
        return nil;
    }
    NSMutableData *const data = [NSMutableData dataWithLength:(NSUInteger)length];
    return getxattr(path.fileSystemRepresentation, attribute, data.mutableBytes, data.length, 0, 0) == length ? data : nil;
}

static NSString *DAVMetadataPatch(NSUInteger port, NSString *instructions, NSString *condition) {
    NSString *const body = [NSString stringWithFormat:@"<D:propertyupdate xmlns:D=\"DAV:\" xmlns:X=\"urn:put-metadata\">%@</D:propertyupdate>", instructions];
    NSString *const request = [NSString stringWithFormat:@"PROPPATCH /f.txt HTTP/1.1\r\nHost: localhost\r\n%@Content-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", condition, (unsigned long)UTF8Data(body).length, body];
    return SendRawRequest(port, request);
}

static NSString *DAVMetadataPut(NSUInteger port, NSString *path, NSString *body, NSString *condition) {
    NSString *const request = [NSString stringWithFormat:@"PUT %@ HTTP/1.1\r\nHost: localhost\r\n%@Content-Length: %lu\r\n\r\n%@", path, condition, (unsigned long)UTF8Data(body).length, body];
    return SendRawRequest(port, request);
}

static NSString *DAVMetadataFind(NSUInteger port) {
    return SendRawRequest(port, @"PROPFIND /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Length: 0\r\n\r\n");
}

static NSString *DAVReplyETag(NSString *reply) {
    for (NSString *line in [reply componentsSeparatedByString:@"\r\n"]) {
        if ([line rangeOfString:@"Etag: " options:(NSCaseInsensitiveSearch | NSAnchoredSearch)].location != NSNotFound) {
            return [line substringFromIndex:6];
        }
    }
    return nil;
}

// File downloads can contain non-UTF-8 bytes in attachment headers. Keep the header and
// payload encodings separate so the href oracle compares the actual resource bytes.
static NSData *DAVFetchHref(NSUInteger port, NSString *href, NSString **headers) {
    *headers = nil;
    int const fd = ConnectToLocalhostPort(port);
    if (fd < 0) {
        return nil;
    }
    NSString *const request = [NSString stringWithFormat:@"GET %@ HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", href];
    NSData *const requestData = UTF8Data(request);
    NSUInteger sent = 0;
    while (sent < requestData.length) {
        ssize_t const count = send(fd, (const uint8_t *)requestData.bytes + sent, requestData.length - sent, 0);
        if (count <= 0) {
            break;
        }
        sent += (NSUInteger)count;
    }
    BOOL sawEOF = NO;
    NSData *const reply = ReadToEOF(fd, &sawEOF);
    close(fd);
    NSRange const separator = [reply rangeOfData:UTF8Data(@"\r\n\r\n") options:0 range:NSMakeRange(0, reply.length)];
    if (!sawEOF || separator.location == NSNotFound) {
        return nil;
    }
    *headers = [[NSString alloc] initWithData:[reply subdataWithRange:NSMakeRange(0, NSMaxRange(separator))] encoding:NSISOLatin1StringEncoding];
    return [reply subdataWithRange:NSMakeRange(NSMaxRange(separator), reply.length - NSMaxRange(separator))];
}

static NSArray<NSString *> *DAVLivePropertyNames(void) {
    return @[@"resourcetype", @"creationdate", @"getlastmodified", @"getcontentlength", @"getetag", @"getcontenttype", @"displayname", @"supportedlock", @"lockdiscovery"];
}

static NSString *DAVExpandedName(NSString *uri, NSString *name) {
    return [NSString stringWithFormat:@"{%@}%@", uri ? uri : @"", name];
}

static NSArray<NSXMLNode *> *DAVDirectChildren(NSXMLNode *parent, NSString *name) {
    NSMutableArray<NSXMLNode *> *const result = [NSMutableArray array];
    for (NSXMLNode *const child in parent.children) {
        if (child.kind == NSXMLElementKind && [child.localName isEqualToString:name] && [child.URI isEqualToString:@"DAV:"]) {
            [result addObject:child];
        }
    }
    return result;
}

static NSString *DAVNamedPropertiesXML(BOOL live, BOOL foreign, BOOL emptyNamespace) {
    NSMutableString *const elements = [NSMutableString string];
    for (NSString *const name in DAVLivePropertyNames()) {
        if (live) {
            [elements appendFormat:@"<D:%@/>", name];
        }
        if (foreign) {
            [elements appendFormat:@"<X:%@ xmlns:X=\"urn:metadata\"/>", name];
        }
        if (emptyNamespace) {
            [elements appendFormat:@"<%@ xmlns=\"\"/>", name];
        }
    }
    return elements;
}

static NSString *DAVPropertyFind(NSUInteger port, NSString *path, NSUInteger depth, NSString *selection) {
    NSString *const body = [NSString stringWithFormat:@"<D:propfind xmlns:D=\"DAV:\">%@</D:propfind>", selection];
    NSString *const request = [NSString stringWithFormat:@"PROPFIND %@ HTTP/1.1\r\nHost: localhost\r\nDepth: %lu\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n%@", path, (unsigned long)depth, (unsigned long)UTF8Data(body).length, body];
    return SendRawRequest(port, request);
}

static NSString *DAVCustomMetadataValue(NSString *uri, NSString *name) {
    // Empty stored values must still be found rather than mistaken for missing properties.
    if ([name isEqualToString:@"lockdiscovery"]) {
        return @"";
    }
    return [NSString stringWithFormat:@"%@-%@", uri.length ? @"foreign" : @"empty", name];
}

@interface WSKWebDAVTests : XCTestCase
@end

@implementation WSKWebDAVTests

// The expected hrefs are explicit URI spellings, not the production encoder repeated in a
// test. Parse XML first, then use the returned href unchanged as another HTTP request target.
- (void)_assertDAVResponse:(NSString *)reply href:(NSString *)expected decodedPath:(NSString *)decodedPath port:(NSUInteger)port contents:(NSString *)contents {
    XCTAssertTrue(ReplyHasStatus(reply, 207), @"%@", reply);
    if (!reply.length) {
        return;
    }
    NSRange const separator = [reply rangeOfString:@"\r\n\r\n"];
    XCTAssertNotEqual(separator.location, NSNotFound);
    if (separator.location == NSNotFound) {
        return;
    }
    NSString *const body = [reply substringFromIndex:NSMaxRange(separator)];
    NSError *error = nil;
    NSXMLDocument *const document = [[NSXMLDocument alloc] initWithXMLString:body options:0 error:&error];
    XCTAssertNotNil(document, @"%@", error);
    // Cocoa's XPath namespace-uri() returns an empty value for these prefixed nodes;
    // verify the parsed node URIs directly instead of making that predicate the oracle.
    NSArray<NSXMLNode *> *const hrefs = [document nodesForXPath:@"/*[local-name()='multistatus']/*[local-name()='response']/*[local-name()='href']" error:&error];
    XCTAssertEqualObjects(document.rootElement.URI, @"DAV:");
    XCTAssertEqualObjects(hrefs.firstObject.URI, @"DAV:");
    XCTAssertEqualObjects(hrefs.firstObject.parent.URI, @"DAV:");
    XCTAssertNil(error);
    XCTAssertEqual(hrefs.count, (NSUInteger)1, @"%@", body);
    NSString *const href = hrefs.firstObject.stringValue;
    XCTAssertEqualObjects(href, expected);
    if (!href.length) {
        return;
    }
    XCTAssertTrue([href canBeConvertedToEncoding:NSASCIIStringEncoding], @"href must be a URI, including UTF-8 percent escapes: %@", href);
    NSURLComponents *const components = [NSURLComponents componentsWithString:href];
    XCTAssertNotNil(components);
    XCTAssertNil(components.scheme);
    XCTAssertNil(components.host);
    XCTAssertNil(components.query);
    XCTAssertNil(components.fragment);
    XCTAssertEqualObjects(components.percentEncodedPath, href, @"URL parsing must not need to repair the published href");
    XCTAssertEqualObjects(components.path, decodedPath, @"one URI decode must recover the same resource path");
    if (href.length) {
        NSString *headers = nil;
        NSData *const fetchedBody = DAVFetchHref(port, href, &headers);
        XCTAssertTrue(ReplyHasStatus(headers, 200), @"published href %@ must fetch the resource: %@", href, headers);
        XCTAssertEqualObjects(fetchedBody, UTF8Data(contents), @"published href must address the exact original resource");
    }
}

- (void)_checkDAVProppatchResponseHrefsWithRefusedProperty:(BOOL)refused {
    NSFileManager *const fm = [NSFileManager defaultManager];
    NSString *const dir = MakeTempDirectory();
    WSKWebDAVServer *const server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);
    NSArray<NSArray<NSString *> *> *const cases = @[
        @[@"plain.txt", @"plain.txt"],
        @[@"space name.txt", @"space%20name.txt"],
        @[@"hash#name.txt", @"hash%23name.txt"],
        @[@"percent%name.txt", @"percent%25name.txt"],
        @[@"plus+name.txt", @"plus%2Bname.txt"],
        @[@"question?name.txt", @"question%3Fname.txt"],
        @[@"amp&name.txt", @"amp%26name.txt"],
        @[@"quote'name.txt", @"quote'name.txt"],
        @[@"日本語 🐈.txt", @"%E6%97%A5%E6%9C%AC%E8%AA%9E%20%F0%9F%90%88.txt"],
        @[@"NFC-café.txt", @"NFC-caf%C3%A9.txt"],
        @[@"NFD-cafe\u0301.txt", @"NFD-cafe%CC%81.txt"],
        @[@"literal%20name.txt", @"literal%2520name.txt"],
        @[@"literal%2Fname.txt", @"literal%252Fname.txt"],
        @[@"folder #+%/child?.txt", @"folder%20%23%2B%25/child%3F.txt"]
    ];
    for (NSArray<NSString *> *const row in cases) {
        NSString *const path = [dir stringByAppendingPathComponent:row[0]];
        XCTAssertTrue([fm createDirectoryAtPath:[path stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:NULL]);
        NSString *const contents = [@"resource: " stringByAppendingString:row[0]];
        XCTAssertTrue([contents writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        NSString *const target = [@"/" stringByAppendingString:row[1]];
        NSString *const decodedPath = [@"/" stringByAppendingString:row[0]];
        NSString *const protectedProperty = refused ? @"<D:getcontentlength>999</D:getcontentlength>" : @"";
        NSString *const body = [NSString stringWithFormat:@"<D:propertyupdate xmlns:D=\"DAV:\" xmlns:X=\"urn:href-test\"><D:set><D:prop><X:colour>blue</X:colour>%@</D:prop></D:set></D:propertyupdate>", protectedProperty];
        NSString *const patchRequest = [NSString stringWithFormat:@"PROPPATCH %@ HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n%@", target, (unsigned long)UTF8Data(body).length, body];
        NSString *const patch = SendRawRequest(server.port, patchRequest);
        [self _assertDAVResponse:patch href:target decodedPath:decodedPath port:server.port contents:contents];
        if (refused) {
            XCTAssertTrue([patch containsString:@"<D:status>HTTP/1.1 403 Forbidden</D:status>"]);
            XCTAssertTrue([patch containsString:@"<D:status>HTTP/1.1 424 Failed Dependency</D:status>"]);
            XCTAssertNil(DAVDeadPropertyBytes(path), @"the dead property must not be partially committed when the live property is refused");
        } else {
            XCTAssertTrue([patch containsString:@"<D:status>HTTP/1.1 200 OK</D:status>"]);
            NSData *const propertyData = DAVDeadPropertyBytes(path);
            XCTAssertNotNil(propertyData);
            NSDictionary *const properties = propertyData ? [NSPropertyListSerialization propertyListWithData:propertyData options:0 format:NULL error:NULL] : nil;
            XCTAssertEqualObjects(properties[@"{urn:href-test}colour"], @"blue");
        }
        NSString *const findRequest = [NSString stringWithFormat:@"PROPFIND %@ HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", target];
        NSString *const find = SendRawRequest(server.port, findRequest);
        [self _assertDAVResponse:find href:target decodedPath:decodedPath port:server.port contents:contents];
    }
    [server stop];
    XCTAssertTrue([fm removeItemAtPath:dir error:NULL]);
}

- (void)testDAVProppatchSuccessHrefsRoundTripReservedAndUnicodePaths {
    [self _checkDAVProppatchResponseHrefsWithRefusedProperty:NO];
}

- (void)testDAVProppatchAtomicRefusalHrefsRoundTripReservedAndUnicodePaths {
    [self _checkDAVProppatchResponseHrefsWithRefusedProperty:YES];
}

// Index only direct children of DAV:prop. Nested content (e.g. DAV:collection) is a value,
// not another requested property. Reject duplicates before dictionary insertion can hide them.
- (NSDictionary<NSString *, NSDictionary *> *)_davPropertyResults:(NSString *)reply {
    XCTAssertTrue(ReplyHasStatus(reply, 207), @"%@", reply);
    if (!reply.length) {
        return @{};
    }
    NSRange const separator = [reply rangeOfString:@"\r\n\r\n"];
    XCTAssertNotEqual(separator.location, NSNotFound);
    if (separator.location == NSNotFound) {
        return @{};
    }
    NSError *error = nil;
    NSXMLDocument *const document = [[NSXMLDocument alloc] initWithXMLString:[reply substringFromIndex:NSMaxRange(separator)] options:0 error:&error];
    XCTAssertNotNil(document, @"%@", error);
    XCTAssertNil(error);
    XCTAssertEqualObjects(document.rootElement.localName, @"multistatus");
    XCTAssertEqualObjects(document.rootElement.URI, @"DAV:");
    NSMutableDictionary<NSString *, NSDictionary *> *const resources = [NSMutableDictionary dictionary];
    for (NSXMLNode *const response in DAVDirectChildren(document.rootElement, @"response")) {
        NSArray<NSXMLNode *> *const hrefs = DAVDirectChildren(response, @"href");
        XCTAssertEqual(hrefs.count, (NSUInteger)1);
        NSString *const href = hrefs.firstObject.stringValue;
        if (!href.length) {
            XCTFail(@"resource response has no href");
            continue;
        }
        XCTAssertNil(resources[href], @"duplicate response for %@", href);
        NSMutableDictionary<NSString *, NSDictionary *> *const properties = [NSMutableDictionary dictionary];
        NSArray<NSXMLNode *> *const propstats = DAVDirectChildren(response, @"propstat");
        XCTAssertGreaterThan(propstats.count, (NSUInteger)0);
        for (NSXMLNode *const propstat in propstats) {
            NSArray<NSXMLNode *> *const statuses = DAVDirectChildren(propstat, @"status");
            NSArray<NSXMLNode *> *const containers = DAVDirectChildren(propstat, @"prop");
            XCTAssertEqual(statuses.count, (NSUInteger)1);
            XCTAssertEqual(containers.count, (NSUInteger)1);
            NSString *const statusLine = statuses.firstObject.stringValue;
            BOOL const found = [statusLine isEqualToString:@"HTTP/1.1 200 OK"];
            XCTAssertTrue(found || [statusLine isEqualToString:@"HTTP/1.1 404 Not Found"], @"%@", statusLine);
            for (NSXMLNode *const property in containers.firstObject.children) {
                if (property.kind != NSXMLElementKind) {
                    continue;
                }
                NSString *const key = DAVExpandedName(property.URI, property.localName);
                XCTAssertNil(properties[key], @"%@ appears more than once for %@", key, href);
                NSMutableArray<NSString *> *const children = [NSMutableArray array];
                for (NSXMLNode *const child in property.children) {
                    if (child.kind == NSXMLElementKind) {
                        [children addObject:DAVExpandedName(child.URI, child.localName)];
                    }
                }
                properties[key] = @{@"status": found ? @200 : @404, @"value": property.stringValue ? property.stringValue : @"", @"children": children};
            }
        }
        // Preserve the serializer's existing empty 200 propstat for all-missing requests.
        resources[href] = properties;
    }
    XCTAssertGreaterThan(resources.count, (NSUInteger)0);
    return resources;
}

- (void)_assertDAVProperties:(NSDictionary<NSString *, NSDictionary *> *)properties statuses:(NSDictionary<NSString *, NSNumber *> *)statuses {
    XCTAssertEqualObjects([NSSet setWithArray:properties.allKeys], [NSSet setWithArray:statuses.allKeys]);
    for (NSString *const key in statuses) {
        NSDictionary *const property = properties[key];
        XCTAssertEqualObjects(property[@"status"], statuses[key], @"%@", key);
        if (statuses[key].integerValue == 404) {
            XCTAssertEqualObjects(property[@"value"], @"", @"unavailable %@ must have no value", key);
            XCTAssertEqualObjects(property[@"children"], @[]);
        }
    }
}

- (WSKWebDAVServer *)_davMetadataServerAtDirectory:(NSString *)dir {
    NSFileManager *const fm = [NSFileManager defaultManager];
    XCTAssertTrue([fm createDirectoryAtPath:[dir stringByAppendingPathComponent:@"folder"] withIntermediateDirectories:NO attributes:nil error:NULL]);
    NSString *const known = [dir stringByAppendingPathComponent:@"known.css"];
    NSString *const future = [dir stringByAppendingPathComponent:@"future"];
    XCTAssertTrue([@"KNOWN-BODY" writeToFile:known atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertTrue([@"FUTURE" writeToFile:future atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    NSDictionary *const oldAttributes = @{NSFileModificationDate: [NSDate dateWithTimeIntervalSince1970:946684800.0]};
    NSDictionary *const futureAttributes = @{NSFileModificationDate: [NSDate dateWithTimeIntervalSinceNow:86400.0]};
    XCTAssertTrue([fm setAttributes:oldAttributes ofItemAtPath:known error:NULL]);
    XCTAssertTrue([fm setAttributes:futureAttributes ofItemAtPath:future error:NULL]);
    // No LaunchServices extension association can influence this unknown-type control.
    XCTAssertEqualObjects(WSKGetMimeTypeForExtension(@"", nil), @"application/octet-stream");
    WSKWebDAVServer *const server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);
    return server;
}

- (void)_storeDAVNamespaceCollisions:(WSKWebDAVServer *)server {
    NSMutableString *const elements = [NSMutableString string];
    NSMutableDictionary<NSString *, NSNumber *> *const statuses = [NSMutableDictionary dictionary];
    for (NSString *const name in DAVLivePropertyNames()) {
        [elements appendFormat:@"<X:%@>%@</X:%@><%@ xmlns=\"\">%@</%@>", name, DAVCustomMetadataValue(@"urn:metadata", name), name, name, DAVCustomMetadataValue(@"", name), name];
        statuses[DAVExpandedName(@"urn:metadata", name)] = @200;
        statuses[DAVExpandedName(@"", name)] = @200;
    }
    NSString *const body = [NSString stringWithFormat:@"<D:propertyupdate xmlns:D=\"DAV:\" xmlns:X=\"urn:metadata\"><D:set><D:prop>%@</D:prop></D:set></D:propertyupdate>", elements];
    NSString *const request = [NSString stringWithFormat:@"PROPPATCH /known.css HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n%@", (unsigned long)UTF8Data(body).length, body];
    NSDictionary *const resources = [self _davPropertyResults:SendRawRequest(server.port, request)];
    [self _assertDAVProperties:resources[@"/known.css"] statuses:statuses];
}

- (NSDictionary<NSString *, NSNumber *> *)_davLiveStatusesForResource:(NSString *)href {
    BOOL const collection = [href isEqualToString:@"/"] || [href isEqualToString:@"/folder"];
    NSSet<NSString *> *const fileOnly = [NSSet setWithArray:@[@"getlastmodified", @"getcontentlength", @"getetag", @"getcontenttype"]];
    NSMutableDictionary<NSString *, NSNumber *> *const statuses = [NSMutableDictionary dictionary];
    for (NSString *const name in DAVLivePropertyNames()) {
        BOOL const unavailable = (collection && [fileOnly containsObject:name]) || ([href isEqualToString:@"/future"] && [name isEqualToString:@"getlastmodified"]);
        statuses[DAVExpandedName(@"DAV:", name)] = unavailable ? @404 : @200;
    }
    return statuses;
}

- (void)_assertDAVLiveValues:(NSDictionary<NSString *, NSDictionary *> *)properties resource:(NSString *)href {
    BOOL const collection = [href isEqualToString:@"/"] || [href isEqualToString:@"/folder"];
    NSArray<NSString *> *const children = collection ? @[@"{DAV:}collection"] : @[];
    XCTAssertEqualObjects(properties[@"{DAV:}resourcetype"][@"children"], children);
    XCTAssertEqualObjects(properties[@"{DAV:}resourcetype"][@"value"], @"");
    XCTAssertEqualObjects(properties[@"{DAV:}lockdiscovery"][@"value"], @"");
    XCTAssertEqualObjects(properties[@"{DAV:}supportedlock"][@"value"], @"");
    NSString *const name = [href isEqualToString:@"/"] ? @"" : href.lastPathComponent;
    XCTAssertEqualObjects(properties[@"{DAV:}displayname"][@"value"], name);
    NSString *const creationDate = properties[@"{DAV:}creationdate"][@"value"];
    XCTAssertGreaterThan(creationDate.length, (NSUInteger)0);
    if (!collection) {
        BOOL const future = [href isEqualToString:@"/future"];
        XCTAssertEqualObjects(properties[@"{DAV:}getcontentlength"][@"value"], future ? @"6" : @"10");
        XCTAssertEqualObjects(properties[@"{DAV:}getcontenttype"][@"value"], future ? @"application/octet-stream" : @"text/css");
        NSString *const tag = properties[@"{DAV:}getetag"][@"value"];
        XCTAssertGreaterThan(tag.length, (NSUInteger)0);
        if (!future) {
            XCTAssertEqualObjects(properties[@"{DAV:}getlastmodified"][@"value"], @"Sat, 01 Jan 2000 00:00:00 GMT");
        }
    }
}

- (void)_checkDAVMetadataReplacementBeforeSnapshot:(BOOL)beforeSnapshot {
    NSFileManager *const fm = [NSFileManager defaultManager];
    // Exercise both sides of the Last-Modified seal: a replacement must not lend its
    // seal to a future-dated predecessor, or suppress the predecessor's sealed date.
    for (NSNumber *const futureOriginal in @[@NO, @YES]) {
        NSString *const dir = MakeTempDirectory();
        NSString *const path = [dir stringByAppendingPathComponent:@"build.txt"];
        NSString *const staging = [dir stringByAppendingPathComponent:@"replacement.txt"];
        NSArray<NSString *> *const paths = @[path, staging];
        NSDate *const oldDate = [NSDate dateWithTimeIntervalSince1970:946684800.0];
        NSDate *const futureDate = [NSDate dateWithTimeIntervalSinceNow:86400.0];
        for (NSUInteger index = 0; index < paths.count; index++) {
            XCTAssertTrue([UTF8Data(index ? @"REPLACEMENT-BUILD" : @"OLD") writeToFile:paths[index] atomically:YES]);
            NSDictionary *const dead = @{@"{urn:snapshot}version": index ? @"new" : @"old", @"{DAV:}displayname": index ? @"New build" : @"Old build"};
            NSData *const data = [NSPropertyListSerialization dataWithPropertyList:dead format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
            XCTAssertEqual(setxattr(paths[index].fileSystemRepresentation, "com.webserverkit.dav.deadproperties", data.bytes, data.length, 0, 0), 0);
            BOOL const future = (index == 0) == futureOriginal.boolValue;
            NSDictionary *const attributes = @{NSFileCreationDate: [NSDate dateWithTimeIntervalSince1970:915148800.0 + (double)index * 86400.0], NSFileModificationDate: future ? futureDate : oldDate};
            XCTAssertTrue([fm setAttributes:attributes ofItemAtPath:paths[index] error:NULL]);
        }
        WSKSnapshotDAVServer *const server = [[WSKSnapshotDAVServer alloc] initWithUploadDirectory:dir];
        NSUInteger const expectedIndex = beforeSnapshot ? 1 : 0;
        struct stat expectedInfo;
        XCTAssertEqual(stat(paths[expectedIndex].fileSystemRepresentation, &expectedInfo), 0);
        NSDictionary *const expectedAttributes = [fm attributesOfItemAtPath:paths[expectedIndex] error:NULL];
        NSString *const expectedETag = WSKEntityTagForFileInfo(&expectedInfo);
        BOOL const expectedSealed = beforeSnapshot ? futureOriginal.boolValue : !futureOriginal.boolValue;
        __block NSUInteger replacements = 0;
        dispatch_block_t const publish = ^{
            replacements++;
            XCTAssertEqual(rename(staging.fileSystemRepresentation, path.fileSystemRepresentation), 0);
        };
        WSKSnapshotXMLString *const xml = [[WSKSnapshotXMLString alloc] init];
        if (beforeSnapshot) {
            server.afterExtensionCheck = publish;
        } else {
            xml.beforeResponse = publish;
        }
        [xml appendString:@"<D:multistatus xmlns:D=\"DAV:\">"];
        NSUInteger const descriptors = OpenFileDescriptorCount();
        // The private builder's nine live bits, with named-property (kind 2) statuses.
        [server _addPropertyResponseForItem:path resource:@"/build.txt" properties:((1 << 9) - 1) kind:2 unsupported:@[@"{urn:snapshot}version"] lockCapable:NO xmlString:xml];
        XCTAssertEqual(OpenFileDescriptorCount(), descriptors);
        [xml appendString:@"</D:multistatus>"];
        XCTAssertEqual(replacements, (NSUInteger)1);
        NSString *const reply = [@"HTTP/1.1 207 Multi-Status\r\n\r\n" stringByAppendingString:xml];
        NSDictionary *const properties = [self _davPropertyResults:reply][@"/build.txt"];
        XCTAssertEqualObjects(properties[@"{DAV:}getetag"][@"value"], expectedETag);
        XCTAssertEqualObjects(properties[@"{DAV:}getcontentlength"][@"value"], beforeSnapshot ? @"17" : @"3");
        NSDate *const expectedCreationDate = expectedAttributes.fileCreationDate;
        XCTAssertNotNil(expectedCreationDate);
        if (expectedCreationDate) {
            XCTAssertEqualObjects(properties[@"{DAV:}creationdate"][@"value"], WSKFormatISO8601(expectedCreationDate));
        }
        XCTAssertEqualObjects(properties[@"{DAV:}getlastmodified"][@"status"], expectedSealed ? @200 : @404);
        XCTAssertEqualObjects(properties[@"{DAV:}getlastmodified"][@"value"], expectedSealed ? @"Sat, 01 Jan 2000 00:00:00 GMT" : @"");
        XCTAssertEqualObjects(properties[@"{urn:snapshot}version"][@"value"], beforeSnapshot ? @"new" : @"old");
        XCTAssertEqualObjects(properties[@"{DAV:}displayname"][@"value"], beforeSnapshot ? @"New build" : @"Old build");
        XCTAssertTrue([fm removeItemAtPath:dir error:NULL]);
    }
}

- (void)testDAVMetadataUsesOneFileVersionAfterAtomicReplacement {
    [self _checkDAVMetadataReplacementBeforeSnapshot:YES];
}

- (void)testDAVMetadataKeepsOneFileVersionDuringXMLEmission {
    [self _checkDAVMetadataReplacementBeforeSnapshot:NO];
}

- (void)testDAVMetadataSnapshotsReleaseDescriptorsOnEveryExit {
    NSFileManager *const fm = [NSFileManager defaultManager];
    NSString *const dir = MakeTempDirectory();
    NSString *const path = [dir stringByAppendingPathComponent:@"build.txt"];
    WSKSnapshotDAVServer *const server = [[WSKSnapshotDAVServer alloc] initWithUploadDirectory:dir];
    XCTAssertTrue([UTF8Data(@"BUILD") writeToFile:path atomically:YES]);
    NSUInteger const descriptors = OpenFileDescriptorCount();
    for (NSUInteger iteration = 0; iteration < 32; iteration++) {
        for (NSInteger kind = 0; kind < 3; kind++) {
            NSMutableString *const xml = [NSMutableString string];
            [server _addPropertyResponseForItem:path resource:@"/build.txt" properties:((1 << 9) - 1) kind:kind unsupported:@[] lockCapable:NO xmlString:xml];
            XCTAssertTrue([xml containsString:@"<D:response>"]);
            XCTAssertEqual(OpenFileDescriptorCount(), descriptors);
        }
    }
    for (NSNumber *const directoryReplacement in @[@NO, @YES]) {
        server.afterExtensionCheck = ^{
            XCTAssertTrue([fm removeItemAtPath:path error:NULL]);
            if (directoryReplacement.boolValue) {
                XCTAssertTrue([fm createDirectoryAtPath:path withIntermediateDirectories:NO attributes:nil error:NULL]);
            }
        };
        NSMutableString *const xml = [NSMutableString string];
        [server _addPropertyResponseForItem:path resource:@"/build.txt" properties:((1 << 9) - 1) kind:0 unsupported:@[] lockCapable:NO xmlString:xml];
        XCTAssertEqual(xml.length, (NSUInteger)0);
        XCTAssertEqual(OpenFileDescriptorCount(), descriptors);
        if (!directoryReplacement.boolValue) {
            XCTAssertTrue([UTF8Data(@"BUILD") writeToFile:path atomically:YES]);
        }
    }
    XCTAssertTrue([fm removeItemAtPath:dir error:NULL]);
}

- (void)testDAVNamedPropfindDistinguishesStoredNamespaceCollisions {
    NSString *const dir = MakeTempDirectory();
    WSKWebDAVServer *const server = [self _davMetadataServerAtDirectory:dir];
    [self _storeDAVNamespaceCollisions:server];
    NSString *const selection = [NSString stringWithFormat:@"<D:prop>%@</D:prop>", DAVNamedPropertiesXML(YES, YES, YES)];
    NSDictionary *const resources = [self _davPropertyResults:DAVPropertyFind(server.port, @"/known.css", 0, selection)];
    NSDictionary *const properties = resources[@"/known.css"];
    NSMutableDictionary<NSString *, NSNumber *> *const statuses = [[self _davLiveStatusesForResource:@"/known.css"] mutableCopy];
    for (NSString *const uri in @[@"urn:metadata", @""]) {
        for (NSString *const name in DAVLivePropertyNames()) {
            NSString *const key = DAVExpandedName(uri, name);
            statuses[key] = @200;
            NSDictionary *const property = properties[key];
            XCTAssertEqualObjects(property[@"value"], DAVCustomMetadataValue(uri, name), @"%@", key);
        }
    }
    [self _assertDAVProperties:properties statuses:statuses];
    [self _assertDAVLiveValues:properties resource:@"/known.css"];
    [server stop];
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
}

- (void)testDAVNamedPropfindReportsMissingNamespaceCollisions {
    NSString *const dir = MakeTempDirectory();
    WSKWebDAVServer *const server = [self _davMetadataServerAtDirectory:dir];
    for (NSNumber *const mixed in @[@NO, @YES]) {
        NSString *const selection = [NSString stringWithFormat:@"<D:prop>%@%@</D:prop>", DAVNamedPropertiesXML(NO, YES, YES), mixed.boolValue ? @"<D:getcontentlength/>" : @""];
        NSDictionary *const resources = [self _davPropertyResults:DAVPropertyFind(server.port, @"/known.css", 0, selection)];
        NSMutableDictionary<NSString *, NSNumber *> *const statuses = [NSMutableDictionary dictionary];
        for (NSString *const uri in @[@"urn:metadata", @""]) {
            for (NSString *const name in DAVLivePropertyNames()) {
                statuses[DAVExpandedName(uri, name)] = @404;
            }
        }
        if (mixed.boolValue) {
            statuses[@"{DAV:}getcontentlength"] = @200;
        }
        [self _assertDAVProperties:resources[@"/known.css"] statuses:statuses];
    }
    [server stop];
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
}

- (void)testDAVNamedPropfindAcceptsAlternateAndDefaultDAVPrefixes {
    NSString *const dir = MakeTempDirectory();
    WSKWebDAVServer *const server = [self _davMetadataServerAtDirectory:dir];
    for (NSString *const prefix in @[@"Other:", @""]) {
        NSMutableString *const elements = [NSMutableString string];
        for (NSString *const name in DAVLivePropertyNames()) {
            [elements appendFormat:@"<%@%@/>", prefix, name];
        }
        NSString *const declaration = prefix.length ? @"xmlns:Other=\"DAV:\"" : @"xmlns=\"DAV:\"";
        NSString *const selection = [NSString stringWithFormat:@"<D:prop %@>%@</D:prop>", declaration, elements];
        NSDictionary *const resources = [self _davPropertyResults:DAVPropertyFind(server.port, @"/known.css", 0, selection)];
        [self _assertDAVProperties:resources[@"/known.css"] statuses:[self _davLiveStatusesForResource:@"/known.css"]];
        [self _assertDAVLiveValues:resources[@"/known.css"] resource:@"/known.css"];
    }
    NSString *const emptyReply = DAVPropertyFind(server.port, @"/known.css", 0, @"<D:prop/>");
    NSDictionary *const empty = [self _davPropertyResults:emptyReply];
    XCTAssertEqualObjects(empty[@"/known.css"], @{});
    XCTAssertTrue([emptyReply containsString:@"<D:status>HTTP/1.1 200 OK</D:status>"]);
    XCTAssertFalse([emptyReply containsString:@"<D:status>HTTP/1.1 404 Not Found</D:status>"]);
    [server stop];
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
}

- (void)testDAVNamedPropfindReportsUnavailableLiveProperties {
    NSString *const dir = MakeTempDirectory();
    WSKWebDAVServer *const server = [self _davMetadataServerAtDirectory:dir];
    NSString *const selection = [NSString stringWithFormat:@"<D:prop>%@</D:prop>", DAVNamedPropertiesXML(YES, NO, NO)];
    for (NSString *const href in @[@"/folder", @"/known.css", @"/future"]) {
        NSDictionary *const resources = [self _davPropertyResults:DAVPropertyFind(server.port, href, 0, selection)];
        [self _assertDAVProperties:resources[href] statuses:[self _davLiveStatusesForResource:href]];
        [self _assertDAVLiveValues:resources[href] resource:href];
    }
    NSString *const allMissing = @"<D:prop><D:getlastmodified/><D:getetag/><D:getcontentlength/><D:getcontenttype/></D:prop>";
    NSDictionary *const missing = [self _davPropertyResults:DAVPropertyFind(server.port, @"/folder", 0, allMissing)];
    NSDictionary *const statuses = @{@"{DAV:}getlastmodified": @404, @"{DAV:}getetag": @404, @"{DAV:}getcontentlength": @404, @"{DAV:}getcontenttype": @404};
    [self _assertDAVProperties:missing[@"/folder"] statuses:statuses];
    [server stop];
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
}

- (void)testDAVDepthOnePropfindKeepsPropertyStatusesIndependent {
    NSString *const dir = MakeTempDirectory();
    WSKWebDAVServer *const server = [self _davMetadataServerAtDirectory:dir];
    [self _storeDAVNamespaceCollisions:server];
    NSString *const selection = [NSString stringWithFormat:@"<D:prop>%@<X:getetag xmlns:X=\"urn:metadata\"/></D:prop>", DAVNamedPropertiesXML(YES, NO, NO)];
    NSDictionary *const resources = [self _davPropertyResults:DAVPropertyFind(server.port, @"/", 1, selection)];
    NSSet *const expectedResources = [NSSet setWithArray:@[@"/", @"/folder", @"/known.css", @"/future"]];
    XCTAssertEqualObjects([NSSet setWithArray:resources.allKeys], expectedResources);
    for (NSString *const href in expectedResources) {
        NSMutableDictionary<NSString *, NSNumber *> *const statuses = [[self _davLiveStatusesForResource:href] mutableCopy];
        BOOL const stored = [href isEqualToString:@"/known.css"];
        statuses[@"{urn:metadata}getetag"] = stored ? @200 : @404;
        NSDictionary *const properties = resources[href];
        [self _assertDAVProperties:properties statuses:statuses];
        [self _assertDAVLiveValues:properties resource:href];
        if (stored) {
            NSDictionary *const custom = properties[@"{urn:metadata}getetag"];
            XCTAssertEqualObjects(custom[@"value"], @"foreign-getetag");
        }
    }
    [server stop];
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
}

- (void)testDAVAllpropAndPropnameKeepExistingEnumeration {
    NSString *const dir = MakeTempDirectory();
    WSKWebDAVServer *const server = [self _davMetadataServerAtDirectory:dir];
    [self _storeDAVNamespaceCollisions:server];
    for (NSNumber *const namesOnly in @[@NO, @YES]) {
        NSString *const selection = namesOnly.boolValue ? @"<D:propname/>" : @"<D:allprop/>";
        for (NSString *const href in @[@"/known.css", @"/future", @"/folder"]) {
            NSDictionary *const resources = [self _davPropertyResults:DAVPropertyFind(server.port, href, 0, selection)];
            NSDictionary<NSString *, NSDictionary *> *const properties = resources[href];
            NSMutableDictionary<NSString *, NSNumber *> *const statuses = [[self _davLiveStatusesForResource:href] mutableCopy];
            for (NSString *const key in [statuses.allKeys copy]) {
                if (statuses[key].integerValue == 404) {
                    if (namesOnly.boolValue && [href isEqualToString:@"/future"]) {
                        statuses[key] = @200;  // Existing propname lists regular-file names even when a date is unsealed.
                    } else {
                        [statuses removeObjectForKey:key];
                    }
                }
            }
            if ([href isEqualToString:@"/known.css"]) {
                for (NSString *const uri in @[@"urn:metadata", @""]) {
                    for (NSString *const name in DAVLivePropertyNames()) {
                        NSString *const key = DAVExpandedName(uri, name);
                        statuses[key] = @200;
                        XCTAssertEqualObjects(properties[key][@"value"], namesOnly.boolValue ? @"" : DAVCustomMetadataValue(uri, name));
                    }
                }
            }
            [self _assertDAVProperties:properties statuses:statuses];
            if (namesOnly.boolValue) {
                for (NSDictionary *const property in properties.allValues) {
                    XCTAssertEqualObjects(property[@"value"], @"");
                    XCTAssertEqualObjects(property[@"children"], @[]);
                }
            } else {
                [self _assertDAVLiveValues:properties resource:href];
            }
        }
    }
    [server stop];
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
}

- (void)testDAVServer {
    NSString *const dir = MakeTempDirectory();
    WSKWebDAVServer *const server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];

    XCTAssertNotNil(server);
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
}

// A MOVE whose destination resolves to the source file must never destroy it. The
// old code removed the destination then moved the (now-deleted) source, losing the
// only copy of the file.
- (void)testDAVMoveOntoItselfPreservesFile {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *path = [dir stringByAppendingPathComponent:@"a.txt"];
    XCTAssertTrue([@"important" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *reply = SendRawRequest(server.port, @"MOVE /a.txt HTTP/1.1\r\nHost: localhost\r\nDestination: http://localhost/a.txt\r\nOverwrite: T\r\n\r\n");
    XCTAssertNotNil(reply);
    XCTAssertTrue([fm fileExistsAtPath:path], @"a self-MOVE must not destroy the only copy; reply: %@", reply);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// COPY onto an existing destination (with overwrite permitted) must replace it, not
// fail. The old code never removed the existing destination, so copyItem always failed.
- (void)testDAVCopyOverExistingReplacesContent {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *srcPath = [dir stringByAppendingPathComponent:@"a.txt"];
    NSString *dstPath = [dir stringByAppendingPathComponent:@"b.txt"];
    XCTAssertTrue([@"source" writeToFile:srcPath atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertTrue([@"destination" writeToFile:dstPath atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *reply = SendRawRequest(server.port, @"COPY /a.txt HTTP/1.1\r\nHost: localhost\r\nDestination: http://localhost/b.txt\r\nOverwrite: T\r\n\r\n");
    XCTAssertNotNil(reply);
    XCTAssertTrue([fm fileExistsAtPath:srcPath], @"source should remain after a copy; reply: %@", reply);
    NSString *dstContent = [NSString stringWithContentsOfFile:dstPath encoding:NSUTF8StringEncoding error:NULL];
    XCTAssertEqualObjects(dstContent, @"source", @"copy-over-existing should replace the destination; reply: %@", reply);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// Regression guard: a MOVE onto a *different* existing destination (Overwrite: T)
// must still replace it and remove the source.
- (void)testDAVMoveOverExistingReplacesContent {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *srcPath = [dir stringByAppendingPathComponent:@"a.txt"];
    NSString *dstPath = [dir stringByAppendingPathComponent:@"b.txt"];
    XCTAssertTrue([@"source" writeToFile:srcPath atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertTrue([@"destination" writeToFile:dstPath atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *reply = SendRawRequest(server.port, @"MOVE /a.txt HTTP/1.1\r\nHost: localhost\r\nDestination: http://localhost/b.txt\r\nOverwrite: T\r\n\r\n");
    XCTAssertNotNil(reply);
    XCTAssertFalse([fm fileExistsAtPath:srcPath], @"source should be gone after a move; reply: %@", reply);
    NSString *dstContent = [NSString stringWithContentsOfFile:dstPath encoding:NSUTF8StringEncoding error:NULL];
    XCTAssertEqualObjects(dstContent, @"source", @"move-over-existing should replace the destination; reply: %@", reply);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// End-to-end: the data-destroying case. A PUT whose gzip body is truncated must
// leave the existing file byte-identical and must not answer 2xx.
- (void)testDAVPutWithTruncatedGZipBodyPreservesExistingFile {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *path = [dir stringByAppendingPathComponent:@"keep.txt"];
    NSData *original = SSEData(@"the original contents, which must survive a refused PUT");
    XCTAssertTrue([original writeToFile:path atomically:YES]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSData *full = GZipCompress([NSMutableData dataWithLength:(50 * 1024)]);
    NSData *truncated = [full subdataWithRange:NSMakeRange(0, 20)];
    NSMutableData *raw = [NSMutableData data];
    [raw appendData:SSEData([NSString stringWithFormat:@"PUT /keep.txt HTTP/1.1\r\nHost: localhost\r\nContent-Encoding: gzip\r\nContent-Length: %lu\r\n\r\n", (unsigned long)truncated.length])];
    [raw appendData:truncated];

    NSString *reply = SendRawDataRequest(server.port, raw);
    XCTAssertNotNil(reply);
    XCTAssertFalse([reply hasPrefix:@"HTTP/1.1 2"], @"a truncated gzip body must not be accepted: %@", reply);
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:path], original, @"the existing file must be untouched; reply: %@", reply);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// A COPY/MOVE carrying a Destination header but NO Host header must be rejected with
// 400, not crash the process. The destination parsing did [dst rangeOfString:Host]
// with a nil Host, which throws NSInvalidArgumentException; uncaught, that terminates
// the whole server. The server must survive and keep serving afterwards.
// libxml2 builds a DOM many times the size of an element-dense source, and that DOM is
// outside the request-side memory budget, so a 16 MB PROPFIND body of empty elements
// took the process from 5 MB to 561 MB and still answered 207. Oversized bodies must be
// refused before they are parsed.
- (void)testDAVRefusesOversizedRequestBody {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSMutableString *body = [NSMutableString stringWithString:@"<?xml version=\"1.0\"?><propfind xmlns=\"DAV:\"><prop>"];
    while (body.length < (512 * 1024)) {
        [body appendString:@"<a/>"];
    }
    [body appendString:@"</prop></propfind>"];

    NSString *request = [NSString stringWithFormat:@"PROPFIND / HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Type: text/xml\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)body.length, body];
    NSString *reply = SendRawRequest(server.port, request);
    XCTAssertNotNil(reply);
    XCTAssertTrue(ReplyHasStatus(reply, 413), @"an oversized DAV body must be refused with 413, got: %@", [reply substringToIndex:MIN((NSUInteger)80, reply.length)]);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// A COPY whose Destination is inside the source collection made copyItemAtPath: re-enter
// the tree it was still walking, nesting directories until a path exceeded PATH_MAX. The
// request answered 403 while leaving ~250 nested directories the server could no longer
// delete — a refused transaction must leave nothing behind.
- (void)testDAVCopyIntoOwnSubtreeIsRefusedAndLeavesNothingBehind {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *sub = [dir stringByAppendingPathComponent:@"d"];
    XCTAssertTrue([fm createDirectoryAtPath:sub withIntermediateDirectories:YES attributes:nil error:NULL]);
    XCTAssertTrue([[NSMutableData dataWithLength:(2 * 1024 * 1024)] writeToFile:[sub stringByAppendingPathComponent:@"f.bin"] atomically:YES]);

    NSArray *before = [fm subpathsOfDirectoryAtPath:dir error:NULL];

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *reply = SendRawRequest(server.port, @"COPY /d HTTP/1.1\r\nHost: localhost\r\nDestination: /d/sub\r\nOverwrite: T\r\n\r\n");
    XCTAssertNotNil(reply);
    XCTAssertTrue(ReplyHasStatus(reply, 403), @"copying into its own subtree must be refused: %@", reply);

    // It must be refused as a precondition, before any filesystem work. Previously the
    // only thing that stopped it was copyItemAtPath: nesting directories until a path
    // exceeded PATH_MAX and erroring out (NSCocoaErrorDomain 514) — so the refusal came
    // from ~250 levels of pointless recursion, and whether the cleanup afterwards could
    // still remove that tree depended on how long the share's own path was.
    XCTAssertTrue([reply containsString:@"into its own subtree"], @"must be refused up front, not by the copy failing: %@", reply);

    NSArray *after = [fm subpathsOfDirectoryAtPath:dir error:NULL];
    XCTAssertEqualObjects([NSSet setWithArray:after], [NSSet setWithArray:before], @"the refused COPY left entries behind (%lu vs %lu)", (unsigned long)after.count, (unsigned long)before.count);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

- (void)testDAVMoveWithoutHostHeaderDoesNotCrash {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *path = [dir stringByAppendingPathComponent:@"a.txt"];
    XCTAssertTrue([@"data" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    // Destination present, Host absent (HTTP/1.0 so CFHTTPMessage accepts no Host).
    NSString *reply = SendRawRequest(server.port, @"MOVE /a.txt HTTP/1.0\r\nDestination: http://localhost/b.txt\r\nOverwrite: T\r\n\r\n");
    XCTAssertNotNil(reply);
    XCTAssertTrue(ReplyHasStatus(reply, 400), @"missing Host must yield 400, got: %@", reply);
    XCTAssertTrue([fm fileExistsAtPath:path], @"file must be untouched; reply: %@", reply);

    // The process must still be alive: a fresh, well-formed request must get a reply.
    NSString *reply2 = SendRawRequest(server.port, @"OPTIONS / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertNotNil(reply2, @"server appears to have crashed after the malformed request");
    XCTAssertTrue(ReplyHasStatus(reply2, 200), @"server did not respond normally after the malformed request: %@", reply2);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// The uploader vets a subtree before destroying it; WebDAV did not, so a folder was a spelling
// that bypassed the allow-list entirely. Measured: with allowedFileExtensions=[txt],
// DELETE /Folder answered 204 and destroyed both "id_rsa" and ".env" — each of which the same
// server refuses with 403 when addressed directly.
- (void)testDAVRecursiveDeleteRespectsExtensionAllowList {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    server.allowedFileExtensions = @[@"txt"];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *guarded = [dir stringByAppendingPathComponent:@"Guarded"];
    XCTAssertTrue([fm createDirectoryAtPath:guarded withIntermediateDirectories:YES attributes:nil error:NULL]);
    XCTAssertTrue([@"ok" writeToFile:[guarded stringByAppendingPathComponent:@"note.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertTrue([@"KEYDATA" writeToFile:[guarded stringByAppendingPathComponent:@"id_rsa"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    // The same file, addressed directly, is refused — so the recursive form must be too, or one
    // request means two different things.
    XCTAssertTrue([SendRawRequest(server.port, @"DELETE /Guarded/id_rsa HTTP/1.1\r\nHost: localhost\r\n\r\n") hasPrefix:@"HTTP/1.1 403"], @"a direct delete of a disallowed file should be refused");

    NSString *refused = SendRawRequest(server.port, @"DELETE /Guarded HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertTrue([refused hasPrefix:@"HTTP/1.1 403"], @"expected 403 for a collection holding a disallowed file: %@", [refused substringToIndex:MIN((NSUInteger)40, refused.length)]);
    XCTAssertTrue([fm fileExistsAtPath:[guarded stringByAppendingPathComponent:@"id_rsa"]], @"the recursive delete destroyed a file a direct delete refuses");

    // A folder whose only extra entry is filesystem noise must still be deletable, or every
    // macOS folder becomes permanently undeletable by its own .DS_Store.
    NSString *ordinary = [dir stringByAppendingPathComponent:@"Ordinary"];
    XCTAssertTrue([fm createDirectoryAtPath:ordinary withIntermediateDirectories:YES attributes:nil error:NULL]);
    XCTAssertTrue([@"ok" writeToFile:[ordinary stringByAppendingPathComponent:@"note.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertTrue([@"junk" writeToFile:[ordinary stringByAppendingPathComponent:@".DS_Store"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    NSString *allowed = SendRawRequest(server.port, @"DELETE /Ordinary HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertFalse([allowed hasPrefix:@"HTTP/1.1 403"], @"a .DS_Store must not make an ordinary folder undeletable: %@", [allowed substringToIndex:MIN((NSUInteger)40, allowed.length)]);
    XCTAssertFalse([fm fileExistsAtPath:ordinary], @"the deletable folder was not removed: %@", allowed);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// The eighth pass closed the recursive DELETE and this file's design priorities then claimed the
// whole property — "a recursive delete refuses when it would destroy a file a direct delete would
// have refused". MOVE and COPY destroy just as much through Overwrite, and their two extension
// checks are both gated behind !srcIsDirectory, so a directory source skipped them entirely and
// nothing vetted the destination being replaced. Measured before this, with
// allowedFileExtensions=[txt] and 5/5 reproductions: MOVE and COPY of a directory over "Dst"
// (holding id_rsa) and over "secret.pem" all answered 204 and destroyed the target — each of
// which this same server refuses with 403 when addressed directly.
//
// The uploader needs no equivalent: -moveItem: routes around a collision with
// -_uniquePathForPath: and never overwrites, so it has no destructive-overwrite path at all.
- (void)testDAVOverwriteRespectsExtensionAllowList {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    server.allowedFileExtensions = @[@"txt"];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString * (^overwrite)(NSString *, NSString *, NSString *) = ^(NSString *method, NSString *source, NSString *destination) {
        return SendRawRequest(server.port, [NSString stringWithFormat:@"%@ %@ HTTP/1.1\r\nHost: localhost\r\nDestination: %@\r\nOverwrite: T\r\n\r\n", method, source, destination]);
    };

    NSString *source = [dir stringByAppendingPathComponent:@"Src"];
    NSString *guarded = [dir stringByAppendingPathComponent:@"Dst"];
    NSString *key = [guarded stringByAppendingPathComponent:@"id_rsa"];
    NSString *secret = [dir stringByAppendingPathComponent:@"secret.pem"];

    void (^rebuild)(void) = ^{
        [fm removeItemAtPath:source error:NULL];
        [fm removeItemAtPath:guarded error:NULL];
        [fm removeItemAtPath:secret error:NULL];
        XCTAssertTrue([fm createDirectoryAtPath:source withIntermediateDirectories:YES attributes:nil error:NULL]);
        XCTAssertTrue([@"payload" writeToFile:[source stringByAppendingPathComponent:@"ok.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        XCTAssertTrue([fm createDirectoryAtPath:guarded withIntermediateDirectories:YES attributes:nil error:NULL]);
        XCTAssertTrue([@"KEYDATA" writeToFile:key atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        XCTAssertTrue([@"KEYDATA" writeToFile:secret atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    };

    // The controls: both targets are refused when addressed directly, so the overwrite forms must
    // be refused too, or one request means two different things.
    rebuild();
    XCTAssertTrue([SendRawRequest(server.port, @"DELETE /secret.pem HTTP/1.1\r\nHost: localhost\r\n\r\n") hasPrefix:@"HTTP/1.1 403"], @"a direct delete of a disallowed file should be refused");
    XCTAssertTrue([SendRawRequest(server.port, @"DELETE /Dst HTTP/1.1\r\nHost: localhost\r\n\r\n") hasPrefix:@"HTTP/1.1 403"], @"a recursive delete of a collection holding a disallowed file should be refused");

    for (NSString *method in @[@"MOVE", @"COPY"]) {
        rebuild();
        NSString *ontoCollection = overwrite(method, @"/Src", @"/Dst");
        XCTAssertTrue([ontoCollection hasPrefix:@"HTTP/1.1 403"], @"%@ over a collection holding a disallowed file should be refused: %@", method, [ontoCollection substringToIndex:MIN((NSUInteger)40, ontoCollection.length)]);
        XCTAssertEqualObjects([NSString stringWithContentsOfFile:key encoding:NSUTF8StringEncoding error:NULL], @"KEYDATA", @"%@ destroyed a file a direct delete refuses", method);

        rebuild();
        NSString *ontoFile = overwrite(method, @"/Src", @"/secret.pem");
        XCTAssertTrue([ontoFile hasPrefix:@"HTTP/1.1 403"], @"%@ over a disallowed file should be refused: %@", method, [ontoFile substringToIndex:MIN((NSUInteger)40, ontoFile.length)]);
        // The path survives a rename-over as a *directory*, so assert the type as well as the
        // bytes — merely existing does not mean the file is still there.
        BOOL secretIsDirectory = NO;
        XCTAssertTrue([fm fileExistsAtPath:secret isDirectory:&secretIsDirectory] && !secretIsDirectory, @"%@ replaced a disallowed file with a directory", method);
        XCTAssertEqualObjects([NSString stringWithContentsOfFile:secret encoding:NSUTF8StringEncoding error:NULL], @"KEYDATA", @"%@ destroyed a file a direct delete refuses", method);
    }

    // The same hole with the checks the other way round: a *file* source does run the
    // destination-name check, but a destination *collection* named "Backup.txt" passes it — and
    // the collection being destroyed holds a file the allow-list refuses.
    for (NSString *method in @[@"MOVE", @"COPY"]) {
        rebuild();
        NSString *backup = [dir stringByAppendingPathComponent:@"Backup.txt"];
        XCTAssertTrue([fm createDirectoryAtPath:backup withIntermediateDirectories:YES attributes:nil error:NULL]);
        XCTAssertTrue([@"KEYDATA" writeToFile:[backup stringByAppendingPathComponent:@"id_rsa"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

        NSString *ontoNamedCollection = overwrite(method, @"/Src/ok.txt", @"/Backup.txt");
        XCTAssertTrue([ontoNamedCollection hasPrefix:@"HTTP/1.1 403"], @"%@ over a collection whose name passes the allow-list should be refused: %@", method, [ontoNamedCollection substringToIndex:MIN((NSUInteger)40, ontoNamedCollection.length)]);
        XCTAssertEqualObjects([NSString stringWithContentsOfFile:[backup stringByAppendingPathComponent:@"id_rsa"] encoding:NSUTF8StringEncoding error:NULL], @"KEYDATA", @"%@ destroyed a file a direct delete refuses", method);
        [fm removeItemAtPath:backup error:NULL];
    }

    // What must keep working. Moving a collection to a fresh name overwrites nothing, and a
    // destination whose only extra entry is filesystem noise stays replaceable — the same two
    // judgement calls the recursive DELETE makes, for the same reasons.
    rebuild();
    NSString *renamed = overwrite(@"MOVE", @"/Src", @"/Fresh");
    XCTAssertTrue([renamed hasPrefix:@"HTTP/1.1 201"], @"moving a collection to an unused name stopped working: %@", [renamed substringToIndex:MIN((NSUInteger)40, renamed.length)]);
    XCTAssertTrue([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"Fresh/ok.txt"]], @"the moved collection did not arrive");
    [fm removeItemAtPath:[dir stringByAppendingPathComponent:@"Fresh"] error:NULL];

    rebuild();
    XCTAssertTrue([@"junk" writeToFile:[guarded stringByAppendingPathComponent:@".DS_Store"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertTrue([fm removeItemAtPath:key error:NULL]);
    NSString *ordinary = overwrite(@"MOVE", @"/Src", @"/Dst");
    XCTAssertFalse([ordinary hasPrefix:@"HTTP/1.1 403"], @"a .DS_Store must not make an ordinary folder unreplaceable: %@", [ordinary substringToIndex:MIN((NSUInteger)40, ordinary.length)]);
    XCTAssertTrue([fm fileExistsAtPath:[guarded stringByAppendingPathComponent:@"ok.txt"]], @"the permitted overwrite did not happen: %@", ordinary);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// PROPPATCH, the last class-1 MUST this server did not meet: it was 501 while OPTIONS advertised
// "DAV: 1". Dead properties are stored in one extended attribute holding a plist keyed in Clark
// notation, so a set of them is written in a single call and cannot half-apply.
- (void)testDAVProppatchStoresAndRemovesDeadProperties {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    XCTAssertTrue([@"data" writeToFile:[dir stringByAppendingPathComponent:@"f.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString * (^send)(NSString *, NSString *) = ^(NSString *method, NSString *body) {
        return SendRawRequest(server.port, [NSString stringWithFormat:@"%@ /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", method, (unsigned long)body.length, body]);
    };

    // Set two dead properties, one in a foreign namespace.
    NSString *set = send(@"PROPPATCH", @"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\" xmlns:X=\"urn:example\"><D:set><D:prop><X:colour>blue</X:colour><X:rating>5</X:rating></D:prop></D:set></D:propertyupdate>");
    XCTAssertTrue([set hasPrefix:@"HTTP/1.1 207"], @"PROPPATCH should answer 207: %@", [set substringToIndex:MIN((NSUInteger)40, set.length)]);
    XCTAssertTrue([set containsString:@"200 OK"], @"the set should have applied: %@", set);

    // ...and read them back, by name and via allprop.
    NSString *named = send(@"PROPFIND", @"<?xml version=\"1.0\"?><D:propfind xmlns:D=\"DAV:\" xmlns:X=\"urn:example\"><D:prop><X:colour/></D:prop></D:propfind>");
    XCTAssertTrue([named containsString:@"blue"], @"a stored property must be readable by name: %@", named);
    XCTAssertFalse(ReplyHasStatus(named, 404), @"a stored property must not be reported missing: %@", named);

    NSString *all = send(@"PROPFIND", @"<?xml version=\"1.0\"?><D:propfind xmlns:D=\"DAV:\"><D:allprop/></D:propfind>");
    XCTAssertTrue([all containsString:@"blue"], @"allprop must include stored properties: %@", all);
    XCTAssertTrue([all containsString:@"urn:example"], @"the namespace must survive the round trip");

    // Remove one; the other survives.
    NSString *removed = send(@"PROPPATCH", @"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\" xmlns:X=\"urn:example\"><D:remove><D:prop><X:colour/></D:prop></D:remove></D:propertyupdate>");
    XCTAssertTrue([removed hasPrefix:@"HTTP/1.1 207"], @"remove should answer 207");
    NSString *after = send(@"PROPFIND", @"<?xml version=\"1.0\"?><D:propfind xmlns:D=\"DAV:\"><D:allprop/></D:propfind>");
    XCTAssertFalse([after containsString:@"blue"], @"the removed property is still there: %@", after);
    XCTAssertTrue([after containsString:@"5"], @"removing one property destroyed the other: %@", after);

    // A live property is derived from the filesystem and cannot be set: 403, and ATOMIC, so the
    // dead property alongside it must NOT have been stored either.
    NSString *live = send(@"PROPPATCH", @"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\" xmlns:X=\"urn:example\"><D:set><D:prop><D:getcontentlength>99</D:getcontentlength><X:sneaked>yes</X:sneaked></D:prop></D:set></D:propertyupdate>");
    XCTAssertTrue([live containsString:@"403 Forbidden"], @"a live property must be refused: %@", live);
    XCTAssertTrue([live containsString:@"424 Failed Dependency"], @"the rest of an atomic update must report 424: %@", live);
    NSString *unchanged = send(@"PROPFIND", @"<?xml version=\"1.0\"?><D:propfind xmlns:D=\"DAV:\"><D:allprop/></D:propfind>");
    XCTAssertFalse([unchanged containsString:@"sneaked"], @"a refused PROPPATCH still stored a property — it is not atomic: %@", unchanged);

    // propname lists the stored names, and the live ones.
    NSString *names = send(@"PROPFIND", @"<?xml version=\"1.0\"?><D:propfind xmlns:D=\"DAV:\"><D:propname/></D:propfind>");
    XCTAssertTrue([names containsString:@"rating"], @"propname must list stored property names: %@", names);
    XCTAssertTrue([names containsString:@"getcontentlength"], @"propname must still list the live names");

    // And a property this server has never been told about is still a 404, not a silent omission.
    NSString *missing = send(@"PROPFIND", @"<?xml version=\"1.0\"?><D:propfind xmlns:D=\"DAV:\" xmlns:X=\"urn:example\"><D:prop><X:nosuch/></D:prop></D:propfind>");
    XCTAssertTrue([missing containsString:@"404 Not Found"], @"an unknown property must still be reported missing: %@", missing);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// RFC 4918 class 1 completeness, minus PROPPATCH which needs storage of its own. Each of these was
// a documented MUST that this server did not meet while OPTIONS advertised "DAV: 1".
- (void)testDAVClassOnePropfindAndDepthSemantics {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    XCTAssertTrue([@"data" writeToFile:[dir stringByAppendingPathComponent:@"f.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertTrue([fm createDirectoryAtPath:[dir stringByAppendingPathComponent:@"coll"] withIntermediateDirectories:YES attributes:nil error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString * (^propfind)(NSString *, NSString *) = ^(NSString *depth, NSString *body) {
        return SendRawRequest(server.port, [NSString stringWithFormat:@"PROPFIND /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: %@\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", depth, (unsigned long)body.length, body]);
    };

    // A property that cannot be returned gets its own propstat with 404, rather than being dropped
    // from a <prop> the response then declares "200 OK".
    NSString *mixed = propfind(@"0", @"<?xml version=\"1.0\"?><D:propfind xmlns:D=\"DAV:\"><D:prop><D:getcontentlength/><D:getetag/><X:custom xmlns:X=\"urn:example\"/></D:prop></D:propfind>");
    XCTAssertTrue([mixed hasPrefix:@"HTTP/1.1 207"], @"PROPFIND stopped working: %@", [mixed substringToIndex:MIN((NSUInteger)40, mixed.length)]);
    XCTAssertTrue([mixed containsString:@"getcontentlength"], @"the supported property is missing");
    XCTAssertTrue([mixed containsString:@"404 Not Found"], @"an unavailable property must be reported in a 404 propstat: %@", mixed);
    XCTAssertTrue([mixed containsString:@"getetag"], @"the unavailable property must be named back");
    XCTAssertTrue([mixed containsString:@"urn:example"], @"a foreign namespace must survive into the 404 propstat");

    // <propname/> returns the names with empty values, and used to be refused with 400.
    NSString *names = propfind(@"0", @"<?xml version=\"1.0\"?><D:propfind xmlns:D=\"DAV:\"><D:propname/></D:propfind>");
    XCTAssertTrue([names hasPrefix:@"HTTP/1.1 207"], @"propname should be supported: %@", [names substringToIndex:MIN((NSUInteger)40, names.length)]);
    XCTAssertTrue([names containsString:@"getcontentlength"], @"propname must list the property names");
    XCTAssertFalse(ReplyHasStatus(names, 404), @"propname reports names, not failures: %@", names);

    // Depth: infinity is refused with the machine-readable precondition RFC 4918 §9.1 defines.
    NSString *infinite = propfind(@"infinity", @"<?xml version=\"1.0\"?><D:propfind xmlns:D=\"DAV:\"><D:allprop/></D:propfind>");
    XCTAssertTrue([infinite hasPrefix:@"HTTP/1.1 403"], @"an infinite-depth PROPFIND should be 403: %@", [infinite substringToIndex:MIN((NSUInteger)40, infinite.length)]);
    XCTAssertTrue([infinite containsString:@"propfind-finite-depth"], @"the refusal must carry the precondition element: %@", infinite);

    // Depth: 0 is meaningless for a plain file, so it must not make DELETE or COPY unusable.
    XCTAssertTrue([SendRawRequest(server.port, @"COPY /f.txt HTTP/1.1\r\nHost: localhost\r\nDestination: /copy.txt\r\nDepth: 0\r\n\r\n") hasPrefix:@"HTTP/1.1 201"], @"COPY of a file with Depth: 0 should be allowed");
    XCTAssertTrue([SendRawRequest(server.port, @"DELETE /copy.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\n\r\n") hasPrefix:@"HTTP/1.1 204"], @"DELETE with Depth: 0 should be allowed");
    // ...and a nonsense Depth is still refused.
    XCTAssertTrue([SendRawRequest(server.port, @"DELETE /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 7\r\n\r\n") hasPrefix:@"HTTP/1.1 400"], @"an unrecognised Depth should still be refused");

    // Allow, on OPTIONS and on the 405.
    NSString *opts = SendRawRequest(server.port, @"OPTIONS / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertTrue([opts containsString:@"Allow:"], @"OPTIONS should advertise Allow: %@", opts);
    XCTAssertTrue([opts containsString:@"PROPFIND"], @"Allow should name the DAV methods");
    NSString *onCollection = SendRawRequest(server.port, @"PUT /coll HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1\r\n\r\nx");
    XCTAssertTrue([onCollection hasPrefix:@"HTTP/1.1 405"], @"PUT onto a collection should still be 405");
    XCTAssertTrue([onCollection containsString:@"Allow:"], @"a 405 must carry Allow (RFC 9110 §15.5.6): %@", onCollection);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// Two regressions from the twelfth pass's own fixes, both in the default configuration.
//
// The removability walk required W_OK on every directory in the subtree, but unlink(2) and rmdir(2)
// need write permission on the PARENT, not on the item — so an EMPTY directory is removable whatever
// its own mode says. `chmod 555` on one therefore made its whole ancestry permanently undeletable,
// and both unzip and `ditto -x -k` preserve 0555, so it arrives through ordinary archive extraction.
//
// And `If-Match: *` was keyed on the entity tag, which is only minted for a regular file, so it
// always failed for a collection: a conditional DELETE/MOVE/COPY of a folder could never succeed.
- (void)testTwelfthPassFixesDoNotOverRefuse {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    // An extracted archive leaving a read-only EMPTY directory behind.
    NSString *build = [dir stringByAppendingPathComponent:@"Build"];
    NSString *empty = [build stringByAppendingPathComponent:@"Empty"];
    XCTAssertTrue([fm createDirectoryAtPath:empty withIntermediateDirectories:YES attributes:nil error:NULL]);
    XCTAssertTrue([@"data" writeToFile:[build stringByAppendingPathComponent:@"f.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertEqual(chmod(empty.fileSystemRepresentation, 0555), 0, @"could not make the directory read-only");

    NSString *deleted = SendRawRequest(server.port, @"DELETE /Build HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertTrue([deleted hasPrefix:@"HTTP/1.1 204"], @"a read-only EMPTY directory must not make its parent undeletable: %@", [deleted substringToIndex:MIN((NSUInteger)40, deleted.length)]);
    XCTAssertFalse([fm fileExistsAtPath:build], @"the tree was not removed");

    // A read-only NON-empty directory genuinely cannot be emptied, so it must still be refused.
    NSString *guarded = [dir stringByAppendingPathComponent:@"Guarded"];
    NSString *inner = [guarded stringByAppendingPathComponent:@"Inner"];
    XCTAssertTrue([fm createDirectoryAtPath:inner withIntermediateDirectories:YES attributes:nil error:NULL]);
    XCTAssertTrue([@"data" writeToFile:[inner stringByAppendingPathComponent:@"stuck.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertEqual(chmod(inner.fileSystemRepresentation, 0555), 0);

    NSString *refused = SendRawRequest(server.port, @"DELETE /Guarded HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertTrue([refused hasPrefix:@"HTTP/1.1 403"], @"a genuinely unremovable tree must still be refused: %@", [refused substringToIndex:MIN((NSUInteger)40, refused.length)]);
    XCTAssertTrue([fm fileExistsAtPath:[inner stringByAppendingPathComponent:@"stuck.txt"]], @"the refused delete still destroyed part of the tree");
    chmod(inner.fileSystemRepresentation, 0755);

    // If-Match: * must succeed against a collection, which has no entity tag.
    NSString *coll = [dir stringByAppendingPathComponent:@"Coll"];
    XCTAssertTrue([fm createDirectoryAtPath:coll withIntermediateDirectories:YES attributes:nil error:NULL]);
    NSString *conditional = SendRawRequest(server.port, @"DELETE /Coll HTTP/1.1\r\nHost: localhost\r\nIf-Match: *\r\n\r\n");
    XCTAssertTrue([conditional hasPrefix:@"HTTP/1.1 204"], @"If-Match: * should succeed against an existing collection: %@", [conditional substringToIndex:MIN((NSUInteger)40, conditional.length)]);
    XCTAssertFalse([fm fileExistsAtPath:coll], @"the conditional delete did not happen");

    // And must still fail against something that does not exist.
    NSString *absent = SendRawRequest(server.port, @"DELETE /Nope HTTP/1.1\r\nHost: localhost\r\nIf-Match: *\r\n\r\n");
    XCTAssertFalse([absent hasPrefix:@"HTTP/1.1 2"], @"If-Match: * should not succeed against an absent resource: %@", [absent substringToIndex:MIN((NSUInteger)40, absent.length)]);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// WSKFileResponse withholds Last-Modified while mtime is still inside its own timestamp bucket, so
// no client is ever handed a date that cannot identify one representation. PROPFIND applied no such
// test and published exactly that date — and it emits no getetag, so the unsealed date was the ONLY
// validator a PROPFIND-driven client could obtain. A later If-Range resume with it spliced two
// builds under one 206.
- (void)testDAVPropfindWithholdsAnUnsealedLastModified {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *propfind = @"PROPFIND /fresh.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\n\r\n";

    // Written and asked for in the same instant: the GET path would withhold the date here, so
    // PROPFIND must too, or the two surfaces disagree about what may be issued.
    XCTAssertTrue([@"BUILD-A" writeToFile:[dir stringByAppendingPathComponent:@"fresh.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    NSString *unsealed = SendRawRequest(server.port, propfind);
    XCTAssertTrue([unsealed hasPrefix:@"HTTP/1.1 207"], @"PROPFIND stopped working: %@", [unsealed substringToIndex:MIN((NSUInteger)40, unsealed.length)]);
    XCTAssertFalse([unsealed containsString:@"getlastmodified"], @"PROPFIND published a Last-Modified the GET path withholds");
    // The rest of the property set must be unaffected.
    XCTAssertTrue([unsealed containsString:@"getcontentlength"], @"PROPFIND dropped more than the date");

    // Once the bucket has closed the date must be published again, or this is a permanent
    // regression rather than a one-second delay. Two seconds, because FAT's bucket is two.
    [NSThread sleepForTimeInterval:2.2];
    NSString *sealed = SendRawRequest(server.port, propfind);
    XCTAssertTrue([sealed containsString:@"getlastmodified"], @"PROPFIND never publishes a Last-Modified at all: %@", sealed);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// performCOPY: derived its staging path only when the destination already existed, so when the
// destination looked absent `writePath` WAS the destination — and the cleanup written for "a
// failed tree copy leaves a partial tree behind" then recursively removed whatever occupied that
// name by the time the copy failed, i.e. an item this request never created.
//
// The deterministic form: -fileExistsAtPath: FOLLOWS symlinks, so a dangling link at the
// destination reads as absent while -copyItemAtPath: (which lstats) refuses because the name is
// taken. The cleanup then unlinked the client's link and the request answered 403 — a refusal
// that mutates the tree, which the design priorities forbid outright.
- (void)testDAVCopyOntoADanglingSymlinkRefusesWithoutRemovingIt {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    XCTAssertTrue([@"PAYLOAD" writeToFile:[dir stringByAppendingPathComponent:@"src.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    NSString *link = [dir stringByAppendingPathComponent:@"latest"];
    XCTAssertTrue([fm createSymbolicLinkAtPath:link withDestinationPath:@"builds/current" error:NULL], @"could not create the dangling link");

    // Overwrite: F, so the refusal is one the RFC asks for rather than an accident. This assertion
    // used to be written without the header, on the reasoning that a COPY onto an occupied name
    // refuses — but it only refused because -fileExistsAtPath: mis-read the dangling link as
    // ABSENT, so the Overwrite check never ran and -copyItemAtPath: failed with EEXIST. With the
    // destination seen correctly the default (T, per §10.6) replaces it, which is right; see
    // testDAVMoveAndCopyTreatADanglingAliasAsTheEntryItIs. What this test is really for is the
    // assertion below, and that is unchanged.
    NSString *reply = SendRawRequest(server.port, @"COPY /src.txt HTTP/1.1\r\nHost: localhost\r\nDestination: /latest\r\nOverwrite: F\r\n\r\n");
    XCTAssertFalse([reply hasPrefix:@"HTTP/1.1 2"], @"a COPY refused by Overwrite: F must not report success: %@", [reply substringToIndex:MIN((NSUInteger)40, reply.length)]);

    // The assertion that matters: the refusal left the tree exactly as it was. -fileExistsAtPath:
    // follows the link and would report NO for a link that is still there, so ask lstat.
    struct stat info;
    XCTAssertEqual(lstat(link.fileSystemRepresentation, &info), 0, @"the refused COPY unlinked a pre-existing symlink it was never asked to remove");

    // A COPY onto a genuinely free name must still work, or the assertion above is satisfied by a
    // server that refuses everything.
    NSString *ok = SendRawRequest(server.port, @"COPY /src.txt HTTP/1.1\r\nHost: localhost\r\nDestination: /copy.txt\r\n\r\n");
    XCTAssertTrue([ok hasPrefix:@"HTTP/1.1 201"], @"an ordinary COPY stopped working: %@", [ok substringToIndex:MIN((NSUInteger)40, ok.length)]);
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"copy.txt"] encoding:NSUTF8StringEncoding error:NULL], @"PAYLOAD");

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// The racing form of the same defect: a COPY whose destination is created by someone else between
// the existence check and the copy destroyed the newcomer and answered 403, while the creating
// client was told 201. Measured before the fix at 209 of 483 collections destroyed.
//
// This asserts a SAFETY property — nothing that was created is ever destroyed — so a machine too
// slow to produce the interleaving yields a false negative, never a false failure. That matters
// because two wall-clock-sensitive tests in this suite already fail under parallel load.
- (void)testDAVCopyRacingACreationNeverDestroysTheWinner {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);
    XCTAssertTrue([@"PAYLOAD" writeToFile:[dir stringByAppendingPathComponent:@"src.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    NSUInteger port = server.port;
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    NSUInteger destroyed = 0;
    NSUInteger created = 0;

    for (NSUInteger round = 0; round < 60; round++) {
        NSString *name = [NSString stringWithFormat:@"Target-%lu", (unsigned long)round];
        __block NSString *copyReply = nil;
        __block NSString *mkcolReply = nil;

        dispatch_group_t group = dispatch_group_create();
        dispatch_group_async(group, queue, ^{
            copyReply = SendRawRequest(port, [NSString stringWithFormat:@"COPY /src.txt HTTP/1.1\r\nHost: localhost\r\nDestination: /%@\r\n\r\n", name]);
        });
        dispatch_group_async(group, queue, ^{
            mkcolReply = SendRawRequest(port, [NSString stringWithFormat:@"MKCOL /%@ HTTP/1.1\r\nHost: localhost\r\n\r\n", name]);
        });
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);

        // Whichever of the two was told it succeeded must still be there afterwards. Only the
        // MKCOL is checked, because a 201 from it names a collection nobody asked to remove.
        if ([mkcolReply hasPrefix:@"HTTP/1.1 201"]) {
            created++;
            if (![fm fileExistsAtPath:[dir stringByAppendingPathComponent:name]]) {
                destroyed++;
            }
        }
    }

    XCTAssertGreaterThan(created, (NSUInteger)0, @"no MKCOL ever succeeded — the probe proved nothing");
    XCTAssertEqual(destroyed, (NSUInteger)0, @"%lu of %lu collections created with 201 were destroyed by a racing COPY", (unsigned long)destroyed, (unsigned long)created);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// "Overwrite" was compared with -isEqualToString:@"F", so only that exact byte meant "do not
// overwrite" and EVERY other spelling was taken as permission to destroy the destination —
// including "f", which RFC 4918 §10.6 makes a conformant spelling (its ABNF is RFC 2616 §2.1,
// where quoted literals are case-insensitive). Measured before this: "F" gave 412 and preserved
// the file, while "f", "False", "no", "0" and an empty value all gave 204 and clobbered it. A
// client that explicitly said "do not overwrite" lost its data and was told it succeeded.
//
// The Depth comparison two methods up has the identical shape but fails CLOSED (an unrecognised
// spelling refuses the request), so it is an interop nuisance rather than data loss; it is
// case-folded here too, in the same edit, because leaving one of a matched pair is how the next
// pass finds it.
- (void)testDAVOverwriteAndDepthAreCaseInsensitive {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *destination = [dir stringByAppendingPathComponent:@"dst.txt"];
    void (^rebuild)(void) = ^{
        XCTAssertTrue([@"SOURCE" writeToFile:[dir stringByAppendingPathComponent:@"src.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        XCTAssertTrue([@"ORIGINAL" writeToFile:destination atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    };

    // Both spellings of "do not overwrite" must refuse and leave the destination alone.
    for (NSString *no in @[@"F", @"f"]) {
        rebuild();
        NSString *reply = SendRawRequest(server.port, [NSString stringWithFormat:@"COPY /src.txt HTTP/1.1\r\nHost: localhost\r\nDestination: /dst.txt\r\nOverwrite: %@\r\n\r\n", no]);
        XCTAssertTrue([reply hasPrefix:@"HTTP/1.1 412"], @"Overwrite: %@ should refuse: %@", no, [reply substringToIndex:MIN((NSUInteger)40, reply.length)]);
        XCTAssertEqualObjects([NSString stringWithContentsOfFile:destination encoding:NSUTF8StringEncoding error:NULL], @"ORIGINAL", @"Overwrite: %@ clobbered the destination", no);
    }

    // Both spellings of "overwrite" must still work, or this becomes an over-refusal.
    for (NSString *yes in @[@"T", @"t"]) {
        rebuild();
        NSString *reply = SendRawRequest(server.port, [NSString stringWithFormat:@"MOVE /src.txt HTTP/1.1\r\nHost: localhost\r\nDestination: /dst.txt\r\nOverwrite: %@\r\n\r\n", yes]);
        XCTAssertTrue([reply hasPrefix:@"HTTP/1.1 204"], @"Overwrite: %@ should replace: %@", yes, [reply substringToIndex:MIN((NSUInteger)40, reply.length)]);
        XCTAssertEqualObjects([NSString stringWithContentsOfFile:destination encoding:NSUTF8StringEncoding error:NULL], @"SOURCE", @"Overwrite: %@ did not replace the destination", yes);
    }

    // Depth: the RFC's own spelling with a capital I must be accepted, not refused.
    rebuild();
    XCTAssertTrue([fm createDirectoryAtPath:[dir stringByAppendingPathComponent:@"Coll"] withIntermediateDirectories:YES attributes:nil error:NULL]);
    NSString *deleted = SendRawRequest(server.port, @"DELETE /Coll HTTP/1.1\r\nHost: localhost\r\nDepth: Infinity\r\n\r\n");
    XCTAssertTrue([deleted hasPrefix:@"HTTP/1.1 204"], @"Depth: Infinity should be accepted: %@", [deleted substringToIndex:MIN((NSUInteger)40, deleted.length)]);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

- (void)testDAVMKCOLChecksDecodedBodyForBothTransferEncodings {
    NSString *const dir = MakeTempDirectory();
    WSKWebDAVServer *const server = [self _davMetadataServerAtDirectory:dir];
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"MKCOL /Empty HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n"), 201));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"MKCOL /Chunked HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"), 201));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"MKCOL /Body HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1\r\n\r\nx"), 415));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"MKCOL /ChunkBody HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nx\r\n0\r\n\r\n"), 415));
    [server stop];
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
}

// RFC 4918 §9.3.1: MKCOL on a URL that already identifies a resource MUST answer 405. This
// answered 500, because createDirectoryAtPath:withIntermediateDirectories:NO fails with
// NSFileWriteFileExistsError and the error mapping recognises only the full-volume cases, so
// EEXIST fell through to the 500 fallback. The cost is not cosmetic: "MKCOL each ancestor and
// treat 405 as already-exists" is the universal way a client creates a directory tree, and a 5xx
// says the SERVER broke rather than "it is already there" — so rclone and anything shaped like it
// cannot copy into a folder that exists. An existing FILE at the name takes the same path and is
// also a 405 case, which the finding as reported missed.
- (void)testDAVMKCOLOnAnExistingResourceAnswersMethodNotAllowed {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    XCTAssertTrue([fm createDirectoryAtPath:[dir stringByAppendingPathComponent:@"Coll"] withIntermediateDirectories:YES attributes:nil error:NULL]);
    XCTAssertTrue([@"FILE" writeToFile:[dir stringByAppendingPathComponent:@"file.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    // Both spellings of "something is already here" answer 405, and RFC 9110 §15.5.6 makes Allow
    // mandatory on one.
    for (NSString *existing in @[@"/Coll", @"/file.txt"]) {
        NSString *reply = SendRawRequest(server.port, [NSString stringWithFormat:@"MKCOL %@ HTTP/1.1\r\nHost: localhost\r\n\r\n", existing]);
        XCTAssertTrue([reply hasPrefix:@"HTTP/1.1 405"], @"MKCOL on the existing %@ should be 405: %@", existing, [reply substringToIndex:MIN((NSUInteger)40, reply.length)]);
        XCTAssertTrue([reply containsString:@"Allow:"], @"a 405 must carry Allow (RFC 9110 §15.5.6): %@", existing);
    }

    // The collection must be untouched — a refusal that destroyed it would be far worse than the
    // wrong status it replaces.
    BOOL isDirectory = NO;
    XCTAssertTrue([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"Coll"] isDirectory:&isDirectory] && isDirectory, @"MKCOL on an existing collection must leave it alone");
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"file.txt"] encoding:NSUTF8StringEncoding error:NULL], @"FILE", @"MKCOL on an existing file must leave it alone");

    // And what must keep working: a brand-new name is still created. This is the half a guard
    // written for one failure mode is most likely to break.
    NSString *created = SendRawRequest(server.port, @"MKCOL /Fresh HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertTrue([created hasPrefix:@"HTTP/1.1 201"], @"a brand-new collection must still be created: %@", [created substringToIndex:MIN((NSUInteger)40, created.length)]);
    XCTAssertTrue([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"Fresh"] isDirectory:&isDirectory] && isDirectory);

    // A missing intermediate collection is 409 and must NOT be absorbed into the new 405 branch;
    // the two answers mean different things to a client walking a tree.
    NSString *orphan = SendRawRequest(server.port, @"MKCOL /Nope/Deep HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertTrue([orphan hasPrefix:@"HTTP/1.1 409"], @"a missing parent is still 409: %@", [orphan substringToIndex:MIN((NSUInteger)40, orphan.length)]);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// RFC 4918 §9.1: an absent Depth on PROPFIND means "infinity". This server deliberately refuses
// infinite traversal and answers 403 with the machine-readable DAV:propfind-finite-depth
// precondition — but only for the EXPLICIT spelling. The absent case fell through to a bare 400,
// telling a client its perfectly legal request was malformed rather than that it should retry with
// a bounded depth. Same rule, one of its two spellings, which is this codebase's signature shape.
- (void)testDAVPropfindWithoutDepthRefusesAsIfInfinite {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    XCTAssertTrue([@"DATA" writeToFile:[dir stringByAppendingPathComponent:@"a.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    // Absent must answer exactly as explicit "infinity" does, precondition element and all.
    NSString *absent = SendRawRequest(server.port, @"PROPFIND / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertTrue([absent hasPrefix:@"HTTP/1.1 403"], @"an absent Depth means infinity, so 403: %@", [absent substringToIndex:MIN((NSUInteger)40, absent.length)]);
    XCTAssertTrue([absent containsString:@"propfind-finite-depth"], @"the refusal must carry the precondition that tells the client what to do instead");

    NSString *infinite = SendRawRequest(server.port, @"PROPFIND / HTTP/1.1\r\nHost: localhost\r\nDepth: infinity\r\n\r\n");
    XCTAssertTrue([infinite hasPrefix:@"HTTP/1.1 403"], @"explicit infinity is unchanged");
    XCTAssertTrue([infinite containsString:@"propfind-finite-depth"]);

    // The depths every real client actually sends must keep working — this is what a careless
    // reordering of the branch would break.
    for (NSString *depth in @[@"0", @"1"]) {
        NSString *reply = SendRawRequest(server.port, [NSString stringWithFormat:@"PROPFIND / HTTP/1.1\r\nHost: localhost\r\nDepth: %@\r\n\r\n", depth]);
        XCTAssertTrue([reply hasPrefix:@"HTTP/1.1 207"], @"Depth: %@ must still enumerate: %@", depth, [reply substringToIndex:MIN((NSUInteger)40, reply.length)]);
    }

    // A genuinely unparseable Depth is still malformed, and must not be folded into the 403.
    NSString *garbage = SendRawRequest(server.port, @"PROPFIND / HTTP/1.1\r\nHost: localhost\r\nDepth: sideways\r\n\r\n");
    XCTAssertTrue([garbage hasPrefix:@"HTTP/1.1 400"], @"an unrecognised Depth is still 400: %@", [garbage substringToIndex:MIN((NSUInteger)40, garbage.length)]);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// Two halves of the same rule: what the server says it can do, and what it says when it refuses.
// PROPPATCH has been implemented since the class-1 work but was never added to the shared Allow
// value, so capability discovery disagreed with routing — a client reading OPTIONS concluded
// PROPPATCH was unavailable and never tried it. And the non-Finder LOCK/UNLOCK refusals answered
// 405 with no Allow at all, which RFC 9110 §15.5.6 makes mandatory.
- (void)testDAVAllowAdvertisesEveryImplementedMethodAndAccompaniesEvery405 {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    XCTAssertTrue([@"DATA" writeToFile:[dir stringByAppendingPathComponent:@"a.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *discovered = SendRawRequest(server.port, @"OPTIONS / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertTrue([discovered containsString:@"PROPPATCH"], @"OPTIONS must advertise PROPPATCH, which this server implements: %@", discovered);

    // Every method named in Allow must actually route, or the advertisement is the lie in the
    // other direction. PROPPATCH with an empty body is refused on its merits, not with 501.
    NSString *proppatch = SendRawRequest(server.port, @"PROPPATCH /a.txt HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n");
    XCTAssertFalse([proppatch hasPrefix:@"HTTP/1.1 501"], @"a method named in Allow must be routed: %@", [proppatch substringToIndex:MIN((NSUInteger)40, proppatch.length)]);

    // The LOCK/UNLOCK 405s: this client is not Finder, so both refuse — and both must say what is
    // allowed instead.
    for (NSString *method in @[@"LOCK", @"UNLOCK"]) {
        NSString *reply = SendRawRequest(server.port, [NSString stringWithFormat:@"%@ /a.txt HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n", method]);
        XCTAssertTrue([reply hasPrefix:@"HTTP/1.1 405"], @"%@ is refused for a non-Finder client: %@", method, [reply substringToIndex:MIN((NSUInteger)40, reply.length)]);
        XCTAssertTrue([reply containsString:@"Allow:"], @"the %@ 405 must carry Allow (RFC 9110 §15.5.6)", method);
    }

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// RFC 4918 §9.8.3: COPY of a collection with "Depth: 0" copies the collection itself WITHOUT its
// members. The header was accepted and then ignored — the implementation always did a recursive
// filesystem copy — so a client asking for a shallow copy was told 201 and silently given the whole
// subtree. That is precisely the "silently doing an approximation of what was asked" this project
// refuses everywhere else, and for Shape A a collection of builds is not a cheap thing to duplicate
// by accident.
- (void)testDAVShallowCopyOfCollectionOmitsMembers {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    XCTAssertTrue([fm createDirectoryAtPath:[dir stringByAppendingPathComponent:@"Coll/Inner"] withIntermediateDirectories:YES attributes:nil error:NULL]);
    XCTAssertTrue([@"MEMBER" writeToFile:[dir stringByAppendingPathComponent:@"Coll/member.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertTrue([@"DEEP" writeToFile:[dir stringByAppendingPathComponent:@"Coll/Inner/deep.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKGatedMetadataDAVServer *server = [[WSKGatedMetadataDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *const body = @"<D:propertyupdate xmlns:D=\"DAV:\" xmlns:X=\"urn:notes\"><D:set><D:prop><X:note>alpha</X:note></D:prop></D:set></D:propertyupdate>";
    NSString *const patch = [NSString stringWithFormat:@"PROPPATCH /Coll HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)UTF8Data(body).length, body];
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, patch), 207));
    NSData *const properties = DAVDeadPropertyBytes([dir stringByAppendingPathComponent:@"Coll"]);
    XCTAssertNotNil(properties);

    NSString *shallow = SendRawRequest(server.port, @"COPY /Coll HTTP/1.1\r\nHost: localhost\r\nDestination: /Shallow\r\nDepth: 0\r\n\r\n");
    XCTAssertTrue([shallow hasPrefix:@"HTTP/1.1 201"], @"a shallow collection copy still succeeds: %@", [shallow substringToIndex:MIN((NSUInteger)40, shallow.length)]);

    BOOL isDirectory = NO;
    XCTAssertTrue([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"Shallow"] isDirectory:&isDirectory] && isDirectory, @"the collection itself is created");
    XCTAssertFalse([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"Shallow/member.txt"]], @"Depth: 0 must NOT copy members");
    XCTAssertFalse([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"Shallow/Inner"]], @"Depth: 0 must NOT copy member collections");

    XCTAssertEqualObjects(DAVDeadPropertyBytes([dir stringByAppendingPathComponent:@"Shallow"]), properties);

    // A failed property transfer must preserve an existing destination and remove the staging directory.
    server.propertyCopyError = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOSPC userInfo:nil];
    NSArray *const entries = [[fm contentsOfDirectoryAtPath:dir error:NULL] sortedArrayUsingSelector:@selector(compare:)];
    XCTAssertNotNil(entries);
    NSString *const failed = SendRawRequest(server.port, @"COPY /Coll HTTP/1.1\r\nHost: localhost\r\nDestination: /Shallow\r\nDepth: 0\r\nOverwrite: T\r\n\r\n");
    XCTAssertTrue(ReplyHasStatus(failed, 507), @"%@", failed);
    XCTAssertEqualObjects([[fm contentsOfDirectoryAtPath:dir error:NULL] sortedArrayUsingSelector:@selector(compare:)], entries);
    XCTAssertEqualObjects(DAVDeadPropertyBytes([dir stringByAppendingPathComponent:@"Shallow"]), properties);
    server.propertyCopyError = nil;

    // Depth: infinity and an absent header both still copy everything (§9.8.3 makes absent mean
    // infinity), which is what a naive fix that shallow-copied unconditionally would destroy.
    NSString *deep = SendRawRequest(server.port, @"COPY /Coll HTTP/1.1\r\nHost: localhost\r\nDestination: /Deep\r\nDepth: infinity\r\n\r\n");
    XCTAssertTrue([deep hasPrefix:@"HTTP/1.1 201"], @"a deep copy still succeeds: %@", [deep substringToIndex:MIN((NSUInteger)40, deep.length)]);
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"Deep/Inner/deep.txt"] encoding:NSUTF8StringEncoding error:NULL], @"DEEP", @"Depth: infinity must copy the whole subtree");

    NSString *absent = SendRawRequest(server.port, @"COPY /Coll HTTP/1.1\r\nHost: localhost\r\nDestination: /Absent\r\n\r\n");
    XCTAssertTrue([absent hasPrefix:@"HTTP/1.1 201"], @"an absent Depth still succeeds: %@", [absent substringToIndex:MIN((NSUInteger)40, absent.length)]);
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"Absent/member.txt"] encoding:NSUTF8StringEncoding error:NULL], @"MEMBER", @"an absent Depth means infinity, so members are copied");

    // Depth: 0 on a plain FILE is meaningless and must keep working — a resource with no internal
    // members cannot mean anything else, and refusing it would break a client that sets Depth
    // uniformly. This is the case the thirteenth pass deliberately opened up.
    NSString *file = SendRawRequest(server.port, @"COPY /Coll/member.txt HTTP/1.1\r\nHost: localhost\r\nDestination: /leaf.txt\r\nDepth: 0\r\n\r\n");
    XCTAssertTrue([file hasPrefix:@"HTTP/1.1 201"], @"Depth: 0 on a plain file is still fine: %@", [file substringToIndex:MIN((NSUInteger)40, file.length)]);
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"leaf.txt"] encoding:NSUTF8StringEncoding error:NULL], @"MEMBER");

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

- (void)testUploaderRecursiveDeleteRespectsExtensionAllowList {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();

    WSKWebUploader *server = [[WSKWebUploader alloc] initWithUploadDirectory:dir];
    server.allowedFileExtensions = @[@"txt"];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);
    NSString *host = [NSString stringWithFormat:@"localhost:%lu", (unsigned long)server.port];

    NSString * (^deleteFolder)(NSString *) = ^(NSString *name) {
        NSString *body = [NSString stringWithFormat:@"path=/%@", name];
        return SendRawRequest(server.port, [NSString stringWithFormat:@"POST /delete HTTP/1.1\r\nHost: %@\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: %lu\r\n\r\n%@", host, (unsigned long)body.length, body]);
    };

    // A folder holding a file the client may not address must not be destroyed wholesale.
    NSString *guarded = [dir stringByAppendingPathComponent:@"Guarded"];
    XCTAssertTrue([fm createDirectoryAtPath:guarded withIntermediateDirectories:YES attributes:nil error:NULL]);
    XCTAssertTrue([@"ok" writeToFile:[guarded stringByAppendingPathComponent:@"note.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertTrue([@"secret" writeToFile:[guarded stringByAppendingPathComponent:@"id_rsa"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    NSString *refused = deleteFolder(@"Guarded");
    XCTAssertTrue(ReplyHasStatus(refused, 403), @"expected 403 for a folder containing a disallowed file, got: %@", refused);
    XCTAssertTrue([fm fileExistsAtPath:[guarded stringByAppendingPathComponent:@"id_rsa"]], @"recursive delete destroyed a file a direct delete would refuse");

    // A folder whose only extra entry is filesystem noise must still be deletable.
    NSString *ordinary = [dir stringByAppendingPathComponent:@"Ordinary"];
    XCTAssertTrue([fm createDirectoryAtPath:ordinary withIntermediateDirectories:YES attributes:nil error:NULL]);
    XCTAssertTrue([@"ok" writeToFile:[ordinary stringByAppendingPathComponent:@"note.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertTrue([@"junk" writeToFile:[ordinary stringByAppendingPathComponent:@".DS_Store"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    NSString *allowed = deleteFolder(@"Ordinary");
    XCTAssertFalse(ReplyHasStatus(allowed, 403), @"a .DS_Store must not make an ordinary folder undeletable, got: %@", allowed);
    XCTAssertFalse([fm fileExistsAtPath:ordinary], @"the deletable folder was not removed: %@", allowed);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// A WebDAV LOCK with no Host header must be rejected, not crash the process. The
// <D:lockroot> href was built by chaining -stringByAppendingString: through the Host
// header, which raises NSInvalidArgumentException on a nil argument. This is the sibling
// of the COPY/MOVE Host crash (see -testDAVMoveWithoutHostHeaderDoesNotCrash), which the
// LOCK path missed. Every other precondition here is attacker-supplied: the Mac Finder
// User-Agent, Depth: 0, and an exclusive/write lockinfo body.
- (void)testDAVLockWithoutHostHeaderDoesNotCrash {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *body = @"<?xml version=\"1.0\" encoding=\"utf-8\"?><D:lockinfo xmlns:D=\"DAV:\"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>";
    // HTTP/1.0 so CFHTTPMessage accepts the absent Host. Target "/" (the upload
    // directory itself), which always exists and skips the extension check.
    NSString *request = [NSString stringWithFormat:@"LOCK / HTTP/1.0\r\nUser-Agent: WebDAVFS/3.0.0\r\nDepth: 0\r\nContent-Type: text/xml\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)body.length, body];
    NSString *reply = SendRawRequest(server.port, request);
    XCTAssertNotNil(reply, @"server appears to have crashed handling LOCK with no Host header");
    XCTAssertTrue(ReplyHasStatus(reply, 400), @"missing Host must yield 400, got: %@", reply);

    // The process must still be alive: a fresh, well-formed request must get a reply.
    NSString *reply2 = SendRawRequest(server.port, @"OPTIONS / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertNotNil(reply2, @"server appears to have crashed after the malformed request");
    XCTAssertTrue(ReplyHasStatus(reply2, 200), @"server did not respond normally after the malformed request: %@", reply2);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// A LOCK that does carry a Host must still succeed, and must report a lockroot built
// from it — guarding the rewritten interpolation against a behavior change.
- (void)testDAVLockWithHostHeaderReportsLockRoot {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    XCTAssertTrue([@"data" writeToFile:[dir stringByAppendingPathComponent:@"a.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *body = @"<?xml version=\"1.0\" encoding=\"utf-8\"?><D:lockinfo xmlns:D=\"DAV:\"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>";
    NSString *request = [NSString stringWithFormat:@"LOCK /a.txt HTTP/1.1\r\nHost: localhost\r\nUser-Agent: WebDAVFS/3.0.0\r\nDepth: 0\r\nContent-Type: text/xml\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)body.length, body];
    NSString *reply = SendRawRequest(server.port, request);
    XCTAssertNotNil(reply);
    XCTAssertTrue(ReplyHasStatus(reply, 200), @"a well-formed LOCK should succeed, got: %@", reply);
    XCTAssertTrue([reply containsString:@"<D:lockroot><D:href>http://localhost/a.txt</D:href></D:lockroot>"], @"lockroot not built from the Host header: %@", reply);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

- (void)testDAVEncodedLockRootCanBeUsedInTaggedIf {
    NSString *const dir = MakeTempDirectory();
    WSKWebDAVServer *const server = [self _davMetadataServerAtDirectory:dir];
    NSString *const path = @"/Budget%20%231%25.txt";
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, path, @"one", @""), 201));
    NSString *const body = @"<D:lockinfo xmlns:D=\"DAV:\"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>";
    NSString *const request = [NSString stringWithFormat:@"LOCK %@ HTTP/1.1\r\nHost: localhost\r\nUser-Agent: WebDAVFS/3.0\r\nDepth: 0\r\nContent-Type: application/xml\r\nX-WebServerKit-LockToken: urn:uuid:BUDGET\r\nContent-Length: %lu\r\n\r\n%@", path, (unsigned long)body.length, body];
    NSString *const reply = SendRawRequest(server.port, request);
    NSString *const root = [@"http://localhost" stringByAppendingString:path];
    NSString *const expected = [NSString stringWithFormat:@"<D:lockroot><D:href>%@</D:href></D:lockroot>", root];
    XCTAssertTrue([reply containsString:expected], @"%@", reply);
    NSString *const condition = [NSString stringWithFormat:@"If: <%@> (<urn:uuid:BUDGET>)\r\n", root];
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, path, @"two", condition), 204));
    [server stop];
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
}

- (void)testDAVLocksRespectVolumeCaseSensitivity {
    NSString *const dir = MakeTempDirectory();
    WSKWebDAVServer *const server = [self _davMetadataServerAtDirectory:dir];
    NSFileManager *const files = [NSFileManager defaultManager];
    BOOL const distinct = ![files fileExistsAtPath:[dir stringByAppendingPathComponent:@"Folder"]];
    if (distinct) {
        XCTAssertTrue([files createDirectoryAtPath:[dir stringByAppendingPathComponent:@"Folder"] withIntermediateDirectories:NO attributes:nil error:NULL]);
    }
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/folder/a.txt", @"one", @""), 201));
    NSString *const body = @"<D:lockinfo xmlns:D=\"DAV:\"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>";
    NSString *const request = [NSString stringWithFormat:@"LOCK /folder/a.txt HTTP/1.1\r\nHost: localhost\r\nUser-Agent: WebDAVFS/3.0\r\nDepth: 0\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)body.length, body];
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, request), 200));
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/folder/A.txt", @"two", @""), distinct ? 201 : 423));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"DELETE /Folder HTTP/1.1\r\nHost: localhost\r\n\r\n"), distinct ? 204 : 423));
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/folder/a.txt", @"three", @""), 423));
    [server stop];
    [files removeItemAtPath:dir error:NULL];
}

// End to end: a WebDAV GET that reaches a file outside the share through a symlink
// planted inside it must be refused rather than serving the file's contents.
- (void)testDAVGetThroughEscapingSymlinkIsRefused {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *outside = MakeTempDirectory();
    XCTAssertTrue([@"TOP-SECRET-PAYLOAD" writeToFile:[outside stringByAppendingPathComponent:@"secret.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertTrue([fm createSymbolicLinkAtPath:[dir stringByAppendingPathComponent:@"Escape"] withDestinationPath:outside error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *reply = SendRawRequest(server.port, @"GET /Escape/secret.txt HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertNotNil(reply);
    XCTAssertFalse([reply containsString:@"TOP-SECRET-PAYLOAD"], @"a file outside the share was served through a symlink: %@", reply);
    XCTAssertTrue(ReplyHasStatus(reply, 403), @"expected the traversal to be refused, got: %@", reply);

    [server stop];
    [fm removeItemAtPath:outside error:NULL];
    [fm removeItemAtPath:dir error:NULL];
}

// A control character below 0x20 cannot appear in an XML 1.0 document at all — there is no
// escape for it — but a Unix filename may contain one. Emitting it raw produced a document
// we declare as application/xml that no conforming parser accepts, breaking that resource
// for every client.
- (void)testDAVResponseOmitsCharactersIllegalInXML {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *name = [NSString stringWithFormat:@"a%Cb.txt", (unichar)0x01];
    XCTAssertTrue([@"data" writeToFile:[dir stringByAppendingPathComponent:name] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    // LOCK is the case that reaches the wire raw: PROPFIND percent-encodes its href, but
    // <D:lockroot> interpolates the relative path through _XMLEscape only.
    NSString *lockBody = @"<?xml version=\"1.0\" encoding=\"utf-8\"?><D:lockinfo xmlns:D=\"DAV:\"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>";
    // Percent-encoded, because a raw control byte in the request-target is now itself a 400.
    NSString *request = [NSString stringWithFormat:@"LOCK /a%%01b.txt HTTP/1.1\r\nHost: localhost\r\nUser-Agent: WebDAVFS/3.0.0\r\nDepth: 0\r\nContent-Type: text/xml\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)lockBody.length, lockBody];
    NSString *reply = SendRawRequest(server.port, request);
    XCTAssertNotNil(reply);
    XCTAssertTrue(ReplyHasStatus(reply, 200), @"%@", [reply substringToIndex:MIN((NSUInteger)40, reply.length)]);

    NSRange body = [reply rangeOfString:@"\r\n\r\n"];
    XCTAssertNotEqual(body.location, (NSUInteger)NSNotFound);
    NSString *xml = [reply substringFromIndex:(body.location + body.length)];
    NSString *illegal = [NSString stringWithFormat:@"%C", (unichar)0x01];
    XCTAssertFalse([xml containsString:illegal], @"the emitted XML must not contain a raw 0x01");

    NSXMLParser *parser = [[NSXMLParser alloc] initWithData:UTF8Data(xml)];
    XCTAssertTrue([parser parse], @"the emitted document must be well-formed XML: %@", parser.parserError);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// The creation-date block runs AFTER the collection exists, so a failure there answered 500
// having already created it — the client is told the method failed and a retry then gets 405
// because the collection is there. "A transaction leaves nothing behind" applies to the
// failure paths too, so the collection is removed before the error goes out.
- (void)testMKCOLLeavesNothingBehindWhenItFailsAfterCreating {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    // An unparseable creation date fails the step that runs after the directory is made.
    NSString *response = SendRawRequest(server.port, @"MKCOL /NewFolder HTTP/1.1\r\nHost: localhost\r\nX-WebServerKit-CreationDate: not-a-date\r\n\r\n");
    BOOL const refused = ![response containsString:@" 201"];
    BOOL const present = [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"NewFolder"]];

    NSString *const detail = [NSString stringWithFormat:@"refused=%d present=%d response=%@", refused, present, [response substringToIndex:MIN((NSUInteger)40, response.length)]];
    XCTAssertFalse(refused && present, @"a refused MKCOL must not leave the collection behind: %@", detail);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// RFC 4918 §11.5: a volume that cannot store the representation is 507, not 500. Answering 500
// invites the client to retry an operation that cannot succeed until something is freed. Both
// spellings have to be read — NSFileManager reports a full volume as a Cocoa error, while
// EDQUOT only ever arrives as a POSIX errno under NSUnderlyingError.
- (void)testFullVolumeErrorsMapToInsufficientStorage {
    NSError *cocoa = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteOutOfSpaceError userInfo:nil];
    XCTAssertEqual(WSKServerErrorStatusCodeForError(cocoa), kWSKHTTPStatusCode_InsufficientStorage);

    NSError *posix = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOSPC userInfo:nil];
    XCTAssertEqual(WSKServerErrorStatusCodeForError(posix), kWSKHTTPStatusCode_InsufficientStorage);

    NSError *quota = [NSError errorWithDomain:NSPOSIXErrorDomain code:EDQUOT userInfo:nil];
    XCTAssertEqual(WSKServerErrorStatusCodeForError(quota), kWSKHTTPStatusCode_InsufficientStorage);

    // The errno is usually buried under a Cocoa wrapper rather than at the top level.
    NSDictionary *wrapped = @{NSUnderlyingErrorKey: [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOSPC userInfo:nil]};
    NSError *nested = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:wrapped];
    XCTAssertEqual(WSKServerErrorStatusCodeForError(nested), kWSKHTTPStatusCode_InsufficientStorage);

    // Everything else must stay 500, or this would relabel every failure as a full disk.
    NSError *permissions = [NSError errorWithDomain:NSPOSIXErrorDomain code:EACCES userInfo:nil];
    XCTAssertEqual(WSKServerErrorStatusCodeForError(permissions), kWSKHTTPStatusCode_InternalServerError);
    XCTAssertEqual(WSKServerErrorStatusCodeForError(nil), kWSKHTTPStatusCode_InternalServerError);
}

// The recursive-vetting class, at the last two verbs it never reached. With an allow-list set,
// DELETE of a collection is refused when it would destroy something a direct request refuses, and
// so is an overwrite -- but MOVE and COPY to a NEW destination were never vetted at all, so a
// collection carrying a file the client may not touch could be relocated or duplicated wholesale.
// Measured before this: every DIRECT operation on Coll/sub/secret.pem 403, recursive DELETE 403,
// MOVE onto an EXISTING destination 403 -- and MOVE and COPY to a new destination 201.
//
// The victim is deliberately ONE LEVEL DOWN. The top level of the addressed collection is immune
// to the -skipDescendants bug this class keeps recurring through, which is why three earlier tests
// passed against unfixed code.
//
// The cost is real and is asserted below rather than discovered later: a collection holding
// anything outside the allow-list becomes unmovable, not just undeletable. That is the same cost
// already accepted for DELETE, and consistency with it is the argument -- a client told it may not
// move a file must not be able to move it by naming its parent.
- (void)testCollectionMoveAndCopyAreVettedLikeTheDeleteThatWouldDestroyTheSameFiles {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *coll = [dir stringByAppendingPathComponent:@"Coll"];
    XCTAssertTrue([fm createDirectoryAtPath:[coll stringByAppendingPathComponent:@"sub"] withIntermediateDirectories:YES attributes:nil error:NULL]);
    XCTAssertTrue([@"k" writeToFile:[coll stringByAppendingPathComponent:@"sub/secret.pem"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertTrue([@"t" writeToFile:[coll stringByAppendingPathComponent:@"ok.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    // A second collection holding ONLY allow-listed content: the half that must keep working.
    NSString *clean = [dir stringByAppendingPathComponent:@"Clean"];
    XCTAssertTrue([fm createDirectoryAtPath:[clean stringByAppendingPathComponent:@"sub"] withIntermediateDirectories:YES attributes:nil error:NULL]);
    XCTAssertTrue([@"t" writeToFile:[clean stringByAppendingPathComponent:@"sub/fine.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    server.allowedFileExtensions = @[@"txt"];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};  // Hoisted: commas split the macro
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    // Control: the direct spelling is already refused, which is what makes the collection spelling
    // an inconsistency rather than a policy choice.
    NSString *direct = SendRawRequest(server.port, @"MOVE /Coll/sub/secret.pem HTTP/1.1\r\nHost: localhost\r\nDestination: /taken.pem\r\nOverwrite: T\r\n\r\n");
    XCTAssertTrue([direct hasPrefix:@"HTTP/1.1 403"], @"CONTROL: a direct MOVE of the file must already be refused: %@", direct);

    NSString *moved = SendRawRequest(server.port, @"MOVE /Coll HTTP/1.1\r\nHost: localhost\r\nDestination: /Moved\r\nOverwrite: T\r\n\r\n");
    XCTAssertTrue([moved hasPrefix:@"HTTP/1.1 403"], @"MOVE of a collection must be vetted like the DELETE that would destroy the same files: %@", moved);
    XCTAssertTrue([fm fileExistsAtPath:[coll stringByAppendingPathComponent:@"sub/secret.pem"]], @"a refused MOVE must leave the file where it was");
    XCTAssertFalse([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"Moved"]], @"a refused MOVE must not create the destination");

    NSString *copied = SendRawRequest(server.port, @"COPY /Coll HTTP/1.1\r\nHost: localhost\r\nDestination: /Copied\r\nOverwrite: T\r\n\r\n");
    XCTAssertTrue([copied hasPrefix:@"HTTP/1.1 403"], @"COPY of a collection must be vetted too -- it duplicates what a direct request may not read: %@", copied);
    XCTAssertFalse([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"Copied"]], @"a refused COPY must leave nothing behind");

    // A shallow copy acts only on the collection, but replacing an existing
    // destination would still delete all of that destination's children.
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"COPY /Coll HTTP/1.1\r\nHost: localhost\r\nDestination: /Shallow\r\nDepth: 0\r\n\r\n"), 201));
    XCTAssertEqualObjects([fm contentsOfDirectoryAtPath:[dir stringByAppendingPathComponent:@"Shallow"] error:NULL], @[]);
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"COPY /Clean HTTP/1.1\r\nHost: localhost\r\nDestination: /Coll\r\nDepth: 0\r\n\r\n"), 403));
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:[coll stringByAppendingPathComponent:@"sub/secret.pem"]], UTF8Data(@"k"));

    // The half that must keep working, or the fix is "refuse every collection operation".
    NSString *okMove = SendRawRequest(server.port, @"MOVE /Clean HTTP/1.1\r\nHost: localhost\r\nDestination: /CleanMoved\r\nOverwrite: T\r\n\r\n");
    XCTAssertTrue([okMove hasPrefix:@"HTTP/1.1 201"] || [okMove hasPrefix:@"HTTP/1.1 204"], @"a collection holding only allow-listed content must still move: %@", okMove);
    XCTAssertTrue([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"CleanMoved/sub/fine.txt"]], @"the permitted move must actually have happened");

    NSString *okCopy = SendRawRequest(server.port, @"COPY /CleanMoved HTTP/1.1\r\nHost: localhost\r\nDestination: /CleanCopy\r\nOverwrite: T\r\n\r\n");
    XCTAssertTrue([okCopy hasPrefix:@"HTTP/1.1 201"] || [okCopy hasPrefix:@"HTTP/1.1 204"], @"and must still copy: %@", okCopy);

    // And a plain allow-listed FILE is unaffected in both directions.
    NSString *fileMove = SendRawRequest(server.port, @"MOVE /Coll/ok.txt HTTP/1.1\r\nHost: localhost\r\nDestination: /ok2.txt\r\nOverwrite: T\r\n\r\n");
    XCTAssertTrue([fileMove hasPrefix:@"HTTP/1.1 201"] || [fileMove hasPrefix:@"HTTP/1.1 204"], @"an allow-listed file must still move: %@", fileMove);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// COPY, DELETE and PROPFIND all validate the Depth token and answer 400 for a value they cannot
// honour. MOVE reads the header not at all -- measured, every spelling including "banana" answered
// 201 and did a full recursive relocation. MOVE and COPY share performCOPY:isMove:, and the
// validation sits inside an `if (!isMove)`, so this is recurring defect shape #2 once more: the
// rule is present at three of the four verbs it applies to.
//
// Deliberately NOT taken here: RFC 4918 section 9.9.2 says a client MUST NOT send any Depth but
// infinity on a MOVE of a COLLECTION, so a strict server would refuse "0" there too. COPY and
// DELETE both accept "0" on a plain file for the good reason that it means the same as infinity
// when there are no internal members, and inventing an asymmetry MOVE alone enforces would refuse
// requests real clients send. Matching COPY exactly is the fix; the stricter rule is a separate
// judgement with its own client risk.
- (void)testMoveValidatesItsDepthHeaderLikeEveryOtherVerb {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};  // Hoisted: commas split the macro
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    // Values MOVE must refuse, because every sibling verb refuses them.
    for (NSString *bad in @[@"banana", @"2", @"0,", @"infinite"]) {
        XCTAssertTrue([@"x" writeToFile:[dir stringByAppendingPathComponent:@"m.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        NSString *request = [NSString stringWithFormat:@"MOVE /m.txt HTTP/1.1\r\nHost: localhost\r\nDestination: /moved.txt\r\nOverwrite: T\r\nDepth: %@\r\n\r\n", bad];
        NSString *reply = SendRawRequest(server.port, request);
        XCTAssertTrue([reply hasPrefix:@"HTTP/1.1 400"], @"MOVE with Depth: %@ must be refused as COPY refuses it: %@", bad, [reply substringToIndex:MIN((NSUInteger)32, reply.length)]);
        // "Refuse rather than half-succeed": the refusal must also have moved nothing.
        XCTAssertTrue([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"m.txt"]], @"a refused MOVE must leave the source in place (Depth: %@)", bad);
        XCTAssertFalse([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"moved.txt"]], @"a refused MOVE must not create the destination (Depth: %@)", bad);
        [fm removeItemAtPath:[dir stringByAppendingPathComponent:@"m.txt"] error:NULL];
    }

    // And the spellings that MUST keep working, so the fix cannot be "refuse Depth on MOVE".
    for (NSString *good in @[@"infinity", @"0", @"Infinity"]) {
        XCTAssertTrue([@"x" writeToFile:[dir stringByAppendingPathComponent:@"k.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
        NSString *request = [NSString stringWithFormat:@"MOVE /k.txt HTTP/1.1\r\nHost: localhost\r\nDestination: /kept.txt\r\nOverwrite: T\r\nDepth: %@\r\n\r\n", good];
        NSString *reply = SendRawRequest(server.port, request);
        XCTAssertTrue([reply hasPrefix:@"HTTP/1.1 201"] || [reply hasPrefix:@"HTTP/1.1 204"], @"MOVE with Depth: %@ must still succeed: %@", good, [reply substringToIndex:MIN((NSUInteger)32, reply.length)]);
        [fm removeItemAtPath:[dir stringByAppendingPathComponent:@"kept.txt"] error:NULL];
    }

    // No Depth header at all is the ordinary case and means infinity.
    XCTAssertTrue([@"x" writeToFile:[dir stringByAppendingPathComponent:@"n.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    NSString *plain = SendRawRequest(server.port, @"MOVE /n.txt HTTP/1.1\r\nHost: localhost\r\nDestination: /plain.txt\r\nOverwrite: T\r\n\r\n");
    XCTAssertTrue([plain hasPrefix:@"HTTP/1.1 201"] || [plain hasPrefix:@"HTTP/1.1 204"], @"MOVE with no Depth must still succeed: %@", plain);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// The class-2 façade is Finder-only by design: OPTIONS answers "DAV: 1, 2" and the LOCK stub
// works only for a WebDAVFS/WebDAVLib user agent; everyone else gets class 1 and a 405 for
// LOCK. The Allow header must tell the same story — RFC 9110 §10.2.1 makes Allow on a 405 the
// list of the target's CURRENTLY SUPPORTED methods, and one shared constant meant the 405 a
// non-Finder LOCK received listed LOCK inside its own refusal.
- (void)testNonFinderClientsAreNotOfferedTheLockMethods {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString * (^headerLine)(NSString *, NSString *) = ^NSString *(NSString *reply, NSString *name) {
        NSRange start = [reply rangeOfString:[name stringByAppendingString:@": "] options:NSCaseInsensitiveSearch];
        if (start.location == NSNotFound) {
            return nil;
        }
        NSString *rest = [reply substringFromIndex:NSMaxRange(start)];
        return [rest substringToIndex:[rest rangeOfString:@"\r\n"].location];
    };

    NSString *genericOptions = SendRawRequest(server.port, @"OPTIONS / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    NSString *genericAllow = headerLine(genericOptions, @"Allow");
    XCTAssertNotNil(genericAllow, @"OPTIONS must carry Allow: %@", genericOptions);
    XCTAssertFalse([genericAllow containsString:@"LOCK"], @"a client whose LOCK answers 405 must not be offered it: %@", genericAllow);
    XCTAssertTrue([genericAllow containsString:@"PROPPATCH"], @"trimming LOCK must not drop the methods everyone gets: %@", genericAllow);

    NSString *genericLock = SendRawRequest(server.port, @"LOCK / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue([genericLock hasPrefix:@"HTTP/1.1 405"], @"non-Finder LOCK stays 405: %@", [genericLock substringToIndex:MIN((NSUInteger)40, genericLock.length)]);
    NSString *refusalAllow = headerLine(genericLock, @"Allow");
    XCTAssertNotNil(refusalAllow, @"RFC 9110 §15.5.6: the 405 must carry Allow: %@", genericLock);
    XCTAssertFalse([refusalAllow containsString:@"LOCK"], @"the 405 for LOCK listed LOCK as allowed: %@", refusalAllow);

    NSString *finderOptions = SendRawRequest(server.port, @"OPTIONS / HTTP/1.1\r\nHost: localhost\r\nUser-Agent: WebDAVFS/3.0.1 (03018000) Darwin/13.1.0 (x86_64)\r\n\r\n");
    NSString *finderAllow = headerLine(finderOptions, @"Allow");
    XCTAssertTrue([finderAllow containsString:@"UNLOCK"], @"Finder must keep being offered the lock methods: %@", finderAllow);
    NSString *finderDAV = headerLine(finderOptions, @"DAV");
    XCTAssertEqualObjects(finderDAV, @"1, 2", @"Finder must keep seeing class 2: %@", finderOptions);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// RFC 4918 §9.10: a LOCK that creates a new lock MUST return the token in a Lock-Token response
// header, not only inside the lockdiscovery body. Finder happens to read the body — the trace
// corpus predates this header — but a conforming client is entitled to the header.
- (void)testANewLockCarriesTheLockTokenResponseHeader {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *path = [dir stringByAppendingPathComponent:@"f.txt"];
    XCTAssertTrue([@"LOCKED" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *body = @"<?xml version=\"1.0\" encoding=\"utf-8\"?><D:lockinfo xmlns:D=\"DAV:\"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>";
    NSString *request = [NSString stringWithFormat:@"LOCK /f.txt HTTP/1.1\r\nHost: localhost\r\nUser-Agent: WebDAVFS/3.0.1 (03018000) Darwin/13.1.0 (x86_64)\r\nDepth: 0\r\nContent-Type: application/xml\r\nX-WebServerKit-LockToken: urn:uuid:AUDIT-LOCK-TOKEN\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)body.length, body];
    NSString *reply = SendRawRequest(server.port, request);
    XCTAssertTrue([reply hasPrefix:@"HTTP/1.1 200"], @"the Finder-shaped LOCK must succeed: %@", [reply substringToIndex:MIN((NSUInteger)60, reply.length)]);

    NSRange start = [reply rangeOfString:@"Lock-Token: " options:NSCaseInsensitiveSearch];
    XCTAssertNotEqual(start.location, (NSUInteger)NSNotFound, @"a new lock owes a Lock-Token response header: %@", reply);

    if (start.location == NSNotFound) {  // The assertion above has already failed; don't throw on top of it
        [server stop];
        [fm removeItemAtPath:dir error:NULL];
        return;
    }

    NSString *rest = [reply substringFromIndex:NSMaxRange(start)];
    NSString *token = [rest substringToIndex:[rest rangeOfString:@"\r\n"].location];
    XCTAssertEqualObjects(token, @"<urn:uuid:AUDIT-LOCK-TOKEN>", @"the header must carry the minted token as a Coded-URL: %@", token);
    XCTAssertTrue([reply containsString:@"urn:uuid:AUDIT-LOCK-TOKEN"], @"the same token must appear in the lockdiscovery body");

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// RFC 4918 §9.8.3 / §9.9.4: a Destination on another server is the 502 (Bad Gateway) case. The
// authority was discarded and only the path used, so COPY and MOVE to any foreign host were
// performed LOCALLY and answered 201 — and MOVE additionally deleted the source, leaving a client
// that believes it relocated a file to another host with its source destroyed and the copy on the
// original server.
//
// An alternate scheme or translated port has to be configured explicitly.
- (void)testDestinationOnAnotherServerIsRefused {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *src = [dir stringByAppendingPathComponent:@"src.txt"];
    NSString *exfil = [dir stringByAppendingPathComponent:@"exfil.txt"];
    XCTAssertTrue([@"SOURCE" writeToFile:src atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    NSString * (^verb)(NSString *, NSString *) = ^(NSString *method, NSString *destination) {
        return SendRawRequest(server.port, [NSString stringWithFormat:@"%@ /src.txt HTTP/1.1\r\nHost: localhost\r\nDestination: %@\r\nOverwrite: T\r\n\r\n", method, destination]);
    };

    NSArray<NSString *> *foreign = @[@"http://evil.example/exfil.txt",
                                     @"http://evil.example:8080/exfil.txt",
                                     @"https://evil.example/exfil.txt",
                                     @"http://127.0.0.1/exfil.txt"];  // a different spelling is still not this Host
    for (NSString *destination in foreign) {
        NSString *copied = verb(@"COPY", destination);
        XCTAssertTrue([copied hasPrefix:@"HTTP/1.1 502"], @"COPY to \"%@\" owes 502: %@", destination, [copied substringToIndex:MIN((NSUInteger)40, copied.length)]);
        XCTAssertFalse([fm fileExistsAtPath:exfil], @"COPY to \"%@\" created the file locally", destination);
    }

    NSString *moved = verb(@"MOVE", @"http://elsewhere.example/gone.txt");
    XCTAssertTrue([moved hasPrefix:@"HTTP/1.1 502"], @"MOVE to another server owes 502: %@", [moved substringToIndex:MIN((NSUInteger)40, moved.length)]);
    XCTAssertTrue([fm fileExistsAtPath:src], @"a refused MOVE must leave the source alone");
    XCTAssertFalse([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"gone.txt"]], @"a refused MOVE must not write locally");

    // Every form a real client actually sends must keep working. All eight Destination values in
    // the recorded trace corpus are absolute URIs whose authority equals the request's Host.
    NSString *sameAuthority = verb(@"COPY", @"http://localhost/copy1.txt");
    XCTAssertTrue([sameAuthority hasPrefix:@"HTTP/1.1 201"], @"an authority matching Host must be served: %@", [sameAuthority substringToIndex:MIN((NSUInteger)40, sameAuthority.length)]);
    NSString *otherPort = verb(@"COPY", @"http://localhost:9999/copy2.txt");
    XCTAssertTrue(ReplyHasStatus(otherPort, 502));
    NSString *otherScheme = verb(@"COPY", @"https://localhost/copy3.txt");
    XCTAssertTrue(ReplyHasStatus(otherScheme, 502));
    XCTAssertTrue(ReplyHasStatus(verb(@"MOVE", @"//localhost:9999/gone.txt"), 502));
    XCTAssertTrue([fm fileExistsAtPath:src]);
    XCTAssertFalse([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"gone.txt"]]);
    NSString *pathOnly = verb(@"COPY", @"/copy4.txt");
    XCTAssertTrue([pathOnly hasPrefix:@"HTTP/1.1 201"], @"a path-only Destination names this server: %@", [pathOnly substringToIndex:MIN((NSUInteger)40, pathOnly.length)]);
    NSString *rootDotted = verb(@"COPY", @"http://localhost./copy5.txt");
    XCTAssertTrue([rootDotted hasPrefix:@"HTTP/1.1 201"], @"the DNS root label must normalize: %@", [rootDotted substringToIndex:MIN((NSUInteger)40, rootDotted.length)]);

    [server stop];
    NSDictionary *const proxy = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES, WSKOption_AllowedOrigins: @[@"https://share.local:8443"]};
    XCTAssertTrue([server startWithOptions:proxy error:NULL]);
    XCTAssertTrue(ReplyHasStatus(verb(@"COPY", @"https://share.local:8443/proxy.txt"), 201));
    XCTAssertTrue(ReplyHasStatus(verb(@"MOVE", @"https://share.local:8444/moved.txt"), 502));
    XCTAssertTrue([fm fileExistsAtPath:src]);
    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// RFC 9110 §9.3.4: an origin server MUST answer 400 to a PUT carrying Content-Range, "since the
// target resource may be truncated by the partial content and the client may not be aware of that".
// It was honoured as an ordinary whole-body write: `Content-Range: bytes 0-2/10` with a 3-byte body
// answered 201 and stored 3 bytes as the complete representation, and the range's OFFSET was
// ignored too, so `bytes 5-7/10` also wrote at offset 0. curl -C - puts this header on the wire for
// upload resume, so it is reachable by an everyday client.
//
// Refused on headers, before the body is read, so a large partial PUT never reaches the disk.
- (void)testPUTCarryingContentRangeIsRefused {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *existing = [dir stringByAppendingPathComponent:@"existing.txt"];
    XCTAssertTrue([@"ORIGINAL" writeToFile:existing atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    NSString * (^put)(NSString *, NSString *, NSString *) = ^(NSString *name, NSString *extra, NSString *body) {
        return SendRawRequest(server.port, [NSString stringWithFormat:@"PUT /%@ HTTP/1.1\r\nHost: localhost\r\n%@Content-Length: %lu\r\n\r\n%@", name, extra, (unsigned long)body.length, body]);
    };

    NSString *partial = put(@"partial.txt", @"Content-Range: bytes 0-2/10\r\n", @"abc");
    XCTAssertTrue([partial hasPrefix:@"HTTP/1.1 400"], @"a PUT carrying Content-Range owes 400: %@", [partial substringToIndex:MIN((NSUInteger)40, partial.length)]);
    XCTAssertFalse([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"partial.txt"]], @"the refused PUT still created the file");

    NSString *offset = put(@"existing.txt", @"Content-Range: bytes 5-7/10\r\n", @"xyz");
    XCTAssertTrue([offset hasPrefix:@"HTTP/1.1 400"], @"a PUT carrying Content-Range owes 400: %@", [offset substringToIndex:MIN((NSUInteger)40, offset.length)]);
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:existing encoding:NSUTF8StringEncoding error:NULL], @"ORIGINAL", @"the refused PUT truncated an existing file");

    // An ordinary PUT is untouched, and so is a Content-Range on a method where it has no
    // defined meaning (RFC 9110 scopes the refusal to PUT).
    NSString *plain = put(@"plain.txt", @"", @"whole");
    XCTAssertTrue([plain hasPrefix:@"HTTP/1.1 201"], @"an ordinary PUT must still succeed: %@", [plain substringToIndex:MIN((NSUInteger)40, plain.length)]);
    NSString *getWithRange = SendRawRequest(server.port, @"GET /existing.txt HTTP/1.1\r\nHost: localhost\r\nContent-Range: bytes 0-2/10\r\n\r\n");
    XCTAssertTrue([getWithRange hasPrefix:@"HTTP/1.1 200"], @"Content-Range on a GET is meaningless, not fatal: %@", [getWithRange substringToIndex:MIN((NSUInteger)40, getWithRange.length)]);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// RFC 4918 §9.6.1 forbids a client from sending any Depth but infinity on a DELETE of a collection,
// and the server validated that strictly for every value EXCEPT "0" — the one whose plain reading
// ("do not touch the members") is the opposite of what happened: 204, subtree destroyed. "0" stays
// valid on a plain FILE, where it genuinely means the same thing as infinity, which is why the two
// halves are pinned together here.
- (void)testDeleteRefusesDepthZeroOnACollectionButNotOnAFile {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    BOOL (^makeTree)(NSString *) = ^(NSString *name) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        return (BOOL)([fm createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:NULL] &&
                      [@"inner" writeToFile:[path stringByAppendingPathComponent:@"inner.txt"]
                                 atomically:YES
                                   encoding:NSUTF8StringEncoding
                                      error:NULL]);
    };
    NSString * (^del)(NSString *, NSString *) = ^(NSString *name, NSString *extra) {
        return SendRawRequest(server.port, [NSString stringWithFormat:@"DELETE /%@ HTTP/1.1\r\nHost: localhost\r\n%@\r\n", name, extra]);
    };

    XCTAssertTrue(makeTree(@"shallow"));
    NSString *refused = del(@"shallow", @"Depth: 0\r\n");
    XCTAssertTrue([refused hasPrefix:@"HTTP/1.1 400"], @"DELETE of a collection with Depth:0 owes 400: %@", [refused substringToIndex:MIN((NSUInteger)40, refused.length)]);
    XCTAssertTrue([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"shallow/inner.txt"]], @"the refused DELETE destroyed the subtree anyway");

    // The two spellings §9.6.1 defines must keep deleting the whole tree.
    XCTAssertTrue(makeTree(@"absent"));
    XCTAssertTrue([del(@"absent", @"") hasPrefix:@"HTTP/1.1 204"], @"an absent Depth means infinity");
    XCTAssertFalse([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"absent"]]);
    XCTAssertTrue(makeTree(@"infinite"));
    XCTAssertTrue([del(@"infinite", @"Depth: infinity\r\n") hasPrefix:@"HTTP/1.1 204"], @"Depth:infinity deletes the tree");
    XCTAssertFalse([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"infinite"]]);

    // A plain file has no internal members, so Depth:0 means exactly what infinity means.
    NSString *leaf = [dir stringByAppendingPathComponent:@"leaf.txt"];
    XCTAssertTrue([@"leaf" writeToFile:leaf atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertTrue([del(@"leaf.txt", @"Depth: 0\r\n") hasPrefix:@"HTTP/1.1 204"], @"Depth:0 must still delete a plain file");
    XCTAssertFalse([fm fileExistsAtPath:leaf]);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// PROPFIND published four properties and answered 404 for everything else, so it actively
// contradicted GET about the same resource: GET sends an ETag and a Content-Type while PROPFIND
// reported that no such property exists. RFC 4918 §15.5/§15.6 make both SHOULDs precisely because
// the server sends the matching header, and §15.2 asks for displayname on every compliant resource.
//
// getetag comes from WSKEntityTagForFileInfo — the same single formatter GET uses — so the equality
// asserted here is the property that stops the two surfaces drifting apart again.
- (void)testPropfindPublishesTheValidatorAndTypeProperties {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *file = [dir stringByAppendingPathComponent:@"page.html"];
    XCTAssertTrue([@"<b>hi</b>" writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    NSDate *settled = [NSDate dateWithTimeIntervalSinceNow:-30.0];
    XCTAssertTrue([fm setAttributes:@{NSFileModificationDate: settled} ofItemAtPath:file error:NULL]);
    XCTAssertTrue([fm createDirectoryAtPath:[dir stringByAppendingPathComponent:@"folder"] withIntermediateDirectories:YES attributes:nil error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *get = SendRawRequest(server.port, @"GET /page.html HTTP/1.1\r\nHost: localhost\r\n\r\n");
    NSRange tagStart = [get rangeOfString:@"Etag: " options:NSCaseInsensitiveSearch];
    XCTAssertNotEqual(tagStart.location, (NSUInteger)NSNotFound, @"fixture GET carried no ETag: %@", get);
    NSString *rest = [get substringFromIndex:NSMaxRange(tagStart)];
    NSString *eTag = [rest substringToIndex:[rest rangeOfString:@"\r\n"].location];

    NSString *allprop = SendRawRequest(server.port, @"PROPFIND /page.html HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue([allprop hasPrefix:@"HTTP/1.1 207"], @"%@", [allprop substringToIndex:MIN((NSUInteger)40, allprop.length)]);
    // Hoisted: a comma inside a bracketed expression still splits a macro's arguments.
    NSString *expectedTagElement = [NSString stringWithFormat:@"<D:getetag>%@</D:getetag>", eTag];
    XCTAssertTrue([allprop containsString:expectedTagElement],
                  @"PROPFIND must publish the same entity tag GET issues (%@): %@",
                  eTag,
                  allprop);
    XCTAssertTrue([allprop containsString:@"<D:getcontenttype>text/html</D:getcontenttype>"], @"getcontenttype missing: %@", allprop);
    XCTAssertTrue([allprop containsString:@"<D:displayname>page.html</D:displayname>"], @"displayname missing: %@", allprop);
    XCTAssertTrue([allprop containsString:@"<D:lockdiscovery/>"], @"lockdiscovery missing: %@", allprop);

    // Named requests must answer 200 for these now, not the 404 propstat they used to.
    NSString *namedBody = @"<?xml version=\"1.0\"?><D:propfind xmlns:D=\"DAV:\"><D:prop><D:getetag/><D:getcontenttype/><D:displayname/></D:prop></D:propfind>";
    NSString *namedRequest = [NSString stringWithFormat:@"PROPFIND /page.html HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@",
                                                        (unsigned long)namedBody.length,
                                                        namedBody];
    NSString *named = SendRawRequest(server.port, namedRequest);
    XCTAssertFalse([named containsString:@"404 Not Found"], @"the named properties are implemented and must not be reported missing: %@", named);
    XCTAssertTrue([named containsString:eTag], @"a named getetag request must carry the tag: %@", named);

    // A collection has no entity tag and no content type, and must say so rather than inventing one.
    NSString *collection = SendRawRequest(server.port, @"PROPFIND /folder HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue([collection containsString:@"<D:displayname>folder</D:displayname>"], @"a collection owes a displayname: %@", collection);
    XCTAssertFalse([collection containsString:@"<D:getetag>"], @"a collection has no entity tag: %@", collection);
    XCTAssertFalse([collection containsString:@"<D:getcontenttype>"], @"a collection has no content type: %@", collection);

    // Class 2 is advertised to Finder alone (see -testNonFinderClientsAreNotOfferedTheLockMethods),
    // and RFC 4918 §18.2 makes DAV:supportedlock part of that compliance class. The lock stub
    // stores nothing, so an EMPTY lockdiscovery is the truthful answer for every client.
    NSString *finder = SendRawRequest(server.port, @"PROPFIND /page.html HTTP/1.1\r\nHost: localhost\r\nUser-Agent: WebDAVFS/3.0.1 (03018000) Darwin/13.1.0 (x86_64)\r\nDepth: 0\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue([finder containsString:@"<D:lockentry>"], @"a class-2 client owes a supportedlock entry: %@", finder);
    XCTAssertTrue([finder containsString:@"<D:exclusive/>"], @"the advertised lock scope is exclusive write: %@", finder);
    XCTAssertTrue([finder containsString:@"<D:lockdiscovery/>"], @"nothing is locked, because nothing is stored: %@", finder);
    XCTAssertTrue([allprop containsString:@"<D:supportedlock/>"], @"a class-1 client is offered no lock types: %@", allprop);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// <propname/> answers which properties EXIST, so each name must appear ONCE. displayname is the only
// property that is both published live and storable as a dead property, and once a value was stored
// it came out twice — from the static name list and again from the dead-property loop. The allprop
// branch had been taught to skip the stored key; this branch had not, which is this codebase's
// signature shape (a class closed at one of the sites it applies to) landing one site away from the
// fix that created it. Asserted over every name rather than just displayname, so the next property
// to gain a stored form cannot reintroduce it quietly.
- (void)testPropnameListsEveryPropertyExactlyOnce {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    XCTAssertTrue([@"payload" writeToFile:[dir stringByAppendingPathComponent:@"f.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSUInteger (^countOf)(NSString *, NSString *) = ^(NSString *haystack, NSString *needle) {
        NSUInteger found = 0;
        NSRange scan = NSMakeRange(0, haystack.length);
        while (scan.length > 0) {
            NSRange hit = [haystack rangeOfString:needle options:0 range:scan];
            if (hit.location == NSNotFound) {
                break;
            }
            found += 1;
            NSUInteger resume = NSMaxRange(hit);
            scan = NSMakeRange(resume, haystack.length - resume);
        }
        return found;
    };
    NSString * (^propname)(void) = ^{
        NSString *body = @"<?xml version=\"1.0\"?><D:propfind xmlns:D=\"DAV:\"><D:propname/></D:propfind>";
        NSString *request = [NSString stringWithFormat:@"PROPFIND /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)body.length, body];
        return SendRawRequest(server.port, request);
    };

    NSArray<NSString *> *names = @[@"resourcetype", @"creationdate", @"displayname", @"supportedlock", @"lockdiscovery", @"getlastmodified", @"getcontentlength", @"getetag", @"getcontenttype"];

    // Nothing stored yet: the baseline every name must already satisfy.
    NSString *before = propname();
    XCTAssertTrue([before hasPrefix:@"HTTP/1.1 207"], @"%@", [before substringToIndex:MIN((NSUInteger)40, before.length)]);
    for (NSString *name in names) {
        NSString *element = [NSString stringWithFormat:@"<D:%@/>", name];
        XCTAssertEqual(countOf(before, element), (NSUInteger)1, @"%@ listed %lu times: %@", name, (unsigned long)countOf(before, element), before);
    }

    // Store a displayname AND a custom property, then ask again. Both must be listed once.
    NSString *setBody = @"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\" xmlns:z=\"urn:z\"><D:set><D:prop><D:displayname>Stored</D:displayname><z:custom>v</z:custom></D:prop></D:set></D:propertyupdate>";
    NSString *patchRequest = [NSString stringWithFormat:@"PROPPATCH /f.txt HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)setBody.length, setBody];
    NSString *patched = SendRawRequest(server.port, patchRequest);
    XCTAssertTrue([patched hasPrefix:@"HTTP/1.1 207"], @"%@", [patched substringToIndex:MIN((NSUInteger)40, patched.length)]);
    XCTAssertFalse([patched containsString:@"403 Forbidden"], @"both properties are settable: %@", patched);

    NSString *after = propname();
    for (NSString *name in names) {
        NSString *element = [NSString stringWithFormat:@"<D:%@/>", name];
        XCTAssertEqual(countOf(after, element), (NSUInteger)1, @"with a value stored, %@ listed %lu times: %@", name, (unsigned long)countOf(after, element), after);
    }
    XCTAssertEqual(countOf(after, @"custom"), (NSUInteger)1, @"a stored custom property must be listed once: %@", after);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// RFC 3986 §4.2: "//authority/path" is a network-path reference — the authority IS present. The
// foreign-Destination check added in the nineteenth pass lives in the branch that parses an absolute
// URI, and that branch is chosen by testing for a leading "/", which this form also has. So the
// authority was reinterpreted as a directory name and the check never ran: after one MKCOL of that
// name (which the same client can send) COPY answered 201 writing locally and MOVE answered 201
// having deleted the source, while the IDENTICAL request in absolute form answered 502.
//
// An EMPTY authority ("///path") means this server per §4.2 and must keep working, which is the case
// a naive "reject anything starting with //" fix breaks.
- (void)testProtocolRelativeDestinationIsJudgedLikeTheAbsoluteForm {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *src = [dir stringByAppendingPathComponent:@"src.txt"];
    XCTAssertTrue([@"SOURCE" writeToFile:src atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    NSString * (^verb)(NSString *, NSString *) = ^(NSString *method, NSString *destination) {
        return SendRawRequest(server.port, [NSString stringWithFormat:@"%@ /src.txt HTTP/1.1\r\nHost: localhost\r\nDestination: %@\r\nOverwrite: T\r\n\r\n", method, destination]);
    };

    // The collection the bypass needs, created exactly as a client would.
    NSString *mkcol = SendRawRequest(server.port, @"MKCOL /evil.example HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue([mkcol hasPrefix:@"HTTP/1.1 201"], @"fixture MKCOL failed: %@", [mkcol substringToIndex:MIN((NSUInteger)40, mkcol.length)]);

    NSString *copied = verb(@"COPY", @"//evil.example/stolen.txt");
    XCTAssertTrue([copied hasPrefix:@"HTTP/1.1 502"], @"a protocol-relative foreign authority owes 502: %@", [copied substringToIndex:MIN((NSUInteger)40, copied.length)]);
    XCTAssertFalse([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"evil.example/stolen.txt"]], @"the COPY was performed locally");

    NSString *moved = verb(@"MOVE", @"//evil.example/moved.txt");
    XCTAssertTrue([moved hasPrefix:@"HTTP/1.1 502"], @"a protocol-relative foreign authority owes 502: %@", [moved substringToIndex:MIN((NSUInteger)40, moved.length)]);
    XCTAssertTrue([fm fileExistsAtPath:src], @"a refused MOVE must leave the source alone");
    XCTAssertFalse([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"evil.example/moved.txt"]], @"the MOVE was performed locally");

    // A protocol-relative destination naming THIS server is legitimate and must work.
    NSString *ours = verb(@"COPY", @"//localhost/ours.txt");
    XCTAssertTrue([ours hasPrefix:@"HTTP/1.1 201"], @"a protocol-relative destination naming this Host must be served: %@", [ours substringToIndex:MIN((NSUInteger)40, ours.length)]);
    XCTAssertTrue([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"ours.txt"]]);

    // "///path" is an EMPTY authority, which per §4.2 means this server.
    NSString *empty = verb(@"COPY", @"///empty-authority.txt");
    XCTAssertTrue([empty hasPrefix:@"HTTP/1.1 201"], @"an empty authority names this server: %@", [empty substringToIndex:MIN((NSUInteger)40, empty.length)]);
    XCTAssertTrue([fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"empty-authority.txt"]]);

    // And the plain path form, which carries no authority at all.
    NSString *pathOnly = verb(@"COPY", @"/path-only.txt");
    XCTAssertTrue([pathOnly hasPrefix:@"HTTP/1.1 201"], @"a path-only Destination must be served: %@", [pathOnly substringToIndex:MIN((NSUInteger)40, pathOnly.length)]);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// Two nineteenth-pass defects in one property. `resourcePath` reaches the writer ALREADY unescaped,
// and the new code unescaped it a second time, so any name legitimately containing a percent sign
// was published wrong: "100%20off.txt" as "100 off.txt", "%2Fnot-a-slash.txt" truncated at the
// decoded separator, and "50%.txt" as EMPTY (an invalid escape makes WSKUnescapeURLString return
// nil). And adding displayname to the refused-live list removed a working capability: RFC 4918 §15.2
// says DAV:displayname "SHOULD NOT be protected", and pre-fix a client could PROPPATCH it and read
// it back. A stored value now wins, with the derived name as the fallback.
- (void)testDisplayNameIsTheRealNameAndRemainsSettable {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();

    // Written without a format string: these names are all percent hazards.
    NSArray<NSString *> *names = @[@"100%20off.txt", @"50%.txt", @"%2Fnot-a-slash.txt", @"%%%.txt", @"plain.txt"];
    for (NSString *name in names) {
        XCTAssertTrue([@"payload" writeToFile:[dir stringByAppendingPathComponent:name] atomically:YES encoding:NSUTF8StringEncoding error:NULL], @"fixture %@", name);
    }

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *listing = SendRawRequest(server.port, @"PROPFIND / HTTP/1.1\r\nHost: localhost\r\nDepth: 1\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue([listing hasPrefix:@"HTTP/1.1 207"], @"%@", [listing substringToIndex:MIN((NSUInteger)40, listing.length)]);

    for (NSString *name in names) {
        // The element carries the name verbatim; none of these need XML escaping.
        NSString *expected = [[@"<D:displayname>" stringByAppendingString:name] stringByAppendingString:@"</D:displayname>"];
        XCTAssertTrue([listing containsString:expected], @"displayname must be the name on disk (%@) — listing: %@", name, listing);
    }
    // Exactly one empty displayname is expected and correct: the share ROOT's. Its client-facing
    // name is "/", and the on-disk alternative is the share's own directory name, which is not the
    // client's business — deliberately pinned here so an empty name anywhere ELSE fails.
    NSUInteger empties = 0;
    NSRange emptyScan = NSMakeRange(0, listing.length);
    while (emptyScan.length > 0) {
        NSRange found = [listing rangeOfString:@"<D:displayname></D:displayname>" options:0 range:emptyScan];
        if (found.location == NSNotFound) {
            break;
        }
        empties += 1;
        NSUInteger resume = NSMaxRange(found);
        emptyScan = NSMakeRange(resume, listing.length - resume);
    }
    XCTAssertEqual(empties, (NSUInteger)1, @"only the root may publish an empty displayname, found %lu: %@", (unsigned long)empties, listing);

    // Settable, and a stored value wins over the derived one.
    NSString *setBody = @"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\"><D:set><D:prop><D:displayname>Friendly Name</D:displayname></D:prop></D:set></D:propertyupdate>";
    NSString *patchRequest = [NSString stringWithFormat:@"PROPPATCH /plain.txt HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)setBody.length, setBody];
    NSString *patched = SendRawRequest(server.port, patchRequest);
    XCTAssertTrue([patched hasPrefix:@"HTTP/1.1 207"], @"%@", [patched substringToIndex:MIN((NSUInteger)40, patched.length)]);
    XCTAssertFalse([patched containsString:@"403 Forbidden"], @"§15.2 makes displayname settable: %@", patched);

    NSString *afterSet = SendRawRequest(server.port, @"PROPFIND /plain.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue([afterSet containsString:@"<D:displayname>Friendly Name</D:displayname>"], @"a stored displayname must be published: %@", afterSet);

    // Exactly one element — the stored value must not ALSO come out of the dead-property loop.
    NSUInteger occurrences = 0;
    NSRange search = NSMakeRange(0, afterSet.length);
    while (search.length > 0) {
        NSRange found = [afterSet rangeOfString:@"<D:displayname" options:0 range:search];
        if (found.location == NSNotFound) {
            break;
        }
        occurrences += 1;
        NSUInteger resume = NSMaxRange(found);
        search = NSMakeRange(resume, afterSet.length - resume);
    }
    XCTAssertEqual(occurrences, (NSUInteger)1, @"displayname was emitted %lu times: %@", (unsigned long)occurrences, afterSet);

    // Removing the stored value falls back to the derived name.
    NSString *removeBody = @"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\"><D:remove><D:prop><D:displayname/></D:prop></D:remove></D:propertyupdate>";
    NSString *removeRequest = [NSString stringWithFormat:@"PROPPATCH /plain.txt HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)removeBody.length, removeBody];
    XCTAssertTrue([SendRawRequest(server.port, removeRequest) hasPrefix:@"HTTP/1.1 207"]);
    NSString *afterRemove = SendRawRequest(server.port, @"PROPFIND /plain.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue([afterRemove containsString:@"<D:displayname>plain.txt</D:displayname>"], @"removing the stored name must fall back to the derived one: %@", afterRemove);

    // The other live properties stay protected — this change is about displayname alone.
    NSString *etagBody = @"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\"><D:set><D:prop><D:getetag>x</D:getetag></D:prop></D:set></D:propertyupdate>";
    NSString *etagRequest = [NSString stringWithFormat:@"PROPPATCH /plain.txt HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)etagBody.length, etagBody];
    XCTAssertTrue([SendRawRequest(server.port, etagRequest) containsString:@"403 Forbidden"], @"getetag must stay protected");

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// Dead-property storage had a per-REQUEST bound (kDAVMaxRequestBodyLength) and no cumulative one,
// so a client could keep adding properties and the extended attribute grew without limit — measured
// at 1.28 MB on a 19-byte file, after which one allprop PROPFIND assembled a 1.29 MB response in
// memory, 67,000x the file it described. On a server measured in weeks with no rate limiting, an
// unbounded store that survives restarts is the accumulation this deployment cares most about.
//
// The bound belongs at the storage call, which is the one place every write passes through. Over it,
// the write is refused whole: PROPPATCH is atomic per §9.2, so a request that would cross the cap
// stores nothing at all rather than filling to the brim.
- (void)testDAVProppatchBoundsCumulativeDeadPropertyStorage {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *path = [dir stringByAppendingPathComponent:@"f.txt"];
    XCTAssertTrue([@"data" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString * (^proppatch)(NSString *) = ^(NSString *body) {
        return SendRawRequest(server.port, [NSString stringWithFormat:@"PROPPATCH /f.txt HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)body.length, body]);
    };
    NSString * (^store)(NSString *, NSUInteger) = ^(NSString *name, NSUInteger valueLength) {
        NSString *value = [@"" stringByPaddingToLength:valueLength withString:@"x" startingAtIndex:0];
        return proppatch([NSString stringWithFormat:@"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\" xmlns:X=\"urn:example\"><D:set><D:prop><X:%@>%@</X:%@></D:prop></D:set></D:propertyupdate>", name, value, name]);
    };

    // A small property still stores, so the bound has not simply broken the feature.
    XCTAssertTrue([store(@"small", 32) containsString:@"200 OK"], @"an ordinary dead property must still store");

    // Fill past the cap. Each request stays well under the per-request body limit, so only a
    // CUMULATIVE bound can stop this; without one every one of these succeeds.
    NSString *lastReply = nil;
    BOOL refused = NO;
    NSUInteger stored = 0;

    for (NSUInteger i = 0; (i < 40) && !refused; i++) {
        lastReply = store([NSString stringWithFormat:@"bulk%lu", (unsigned long)i], 8 * 1024);
        // The 507 is reported INSIDE the 207 multistatus, not as the response status, so this stays a
        // body check — with the reason phrase, which an entity tag cannot match.
        refused = [lastReply containsString:@"507 Insufficient Storage"];

        if (!refused) {
            stored += 1;
        }
    }

    XCTAssertTrue(refused, @"40 x 8 KB of dead properties were all accepted — storage is unbounded (last reply: %@)", [lastReply substringToIndex:MIN((NSUInteger)120, lastReply.length)]);
    XCTAssertTrue([lastReply hasPrefix:@"HTTP/1.1 207"], @"the refusal is still a multistatus: %@", [lastReply substringToIndex:MIN((NSUInteger)40, lastReply.length)]);

    // Atomic: the request that crossed the cap stored nothing, while everything before it survives.
    NSString *readback = SendRawRequest(server.port, @"PROPFIND /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Length: 0\r\n\r\n");
    // Hoisted: a comma inside brackets splits the macro's arguments (the project's recurring trap).
    NSString *refusedName = [NSString stringWithFormat:@"bulk%lu", (unsigned long)stored];
    XCTAssertFalse([readback containsString:refusedName], @"the refused property was stored anyway: %@", readback);
    XCTAssertTrue([readback containsString:@"small"], @"a property stored before the cap was lost: %@", readback);

    // The attribute on disk is bounded, which is the property that actually matters for a
    // long-lived server.
    ssize_t const attributeSize = getxattr([path fileSystemRepresentation], "com.webserverkit.dav.deadproperties", NULL, 0, 0, 0);
    XCTAssertLessThanOrEqual(attributeSize, (ssize_t)(64 * 1024), @"stored dead properties exceeded the cap: %zd bytes", attributeSize);

    // Removal still works at the cap — the store must not become unshrinkable once full.
    NSString *removal = proppatch(@"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\" xmlns:X=\"urn:example\"><D:remove><D:prop><X:bulk0/></D:prop></D:remove></D:propertyupdate>");
    XCTAssertTrue([removal containsString:@"200 OK"], @"a removal must still apply when storage is full: %@", removal);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// A Depth:1 listing must describe a symlink child by what a GET of it serves — the target —
// because "symlinks are aliases" makes reads follow. The enumeration handed the raw child name
// to the property builder, whose four observers then split: attributesOfItemAtPath: (no final-link
// traversal) published the LINK inode's byte count and dates, stat() published the TARGET's etag
// beside them, and open(O_NOFOLLOW) failed ELOOP so no getlastmodified went out at all. A
// PROPFIND-driven client (Finder, rclone) sizing its copy of the alias from the listing truncated
// a multi-hundred-MB build to the link's own length. Depth:0 of the alias URI was always correct
// (the follow-resolver hands that path in already resolved); this pins Depth:1 to the same answer.
- (void)testDAVDepthOnePublishesTargetMetadataForASymlinkAlias {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *target = [dir stringByAppendingPathComponent:@"build.bin"];
    XCTAssertTrue([[NSMutableData dataWithLength:1024] writeToFile:target atomically:YES]);
    // An mtime safely outside its timestamp bucket, so the seal cannot be the reason a date is absent.
    XCTAssertTrue([fm setAttributes:@{NSFileModificationDate: [NSDate dateWithTimeIntervalSinceNow:-3600]} ofItemAtPath:target error:NULL]);
    XCTAssertTrue([fm createSymbolicLinkAtPath:[dir stringByAppendingPathComponent:@"alias.bin"] withDestinationPath:@"build.bin" error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *listing = SendRawRequest(server.port, @"PROPFIND / HTTP/1.1\r\nHost: localhost\r\nDepth: 1\r\nContent-Length: 0\r\n\r\n");
    [server stop];
    [fm removeItemAtPath:dir error:NULL];

    NSRange aliasHref = [listing rangeOfString:@"<D:href>/alias.bin</D:href>"];
    XCTAssertTrue(aliasHref.location != NSNotFound, @"the alias vanished from the listing: %@", listing);
    NSString *tail = [listing substringFromIndex:NSMaxRange(aliasHref)];
    NSRange entryEnd = [tail rangeOfString:@"</D:response>"];
    XCTAssertTrue(entryEnd.location != NSNotFound);
    NSString *entry = [tail substringToIndex:entryEnd.location];
    XCTAssertTrue([entry containsString:@"<D:getcontentlength>1024</D:getcontentlength>"],
                  @"the alias's getcontentlength must be the 1,024 bytes a GET serves, not the link inode's: %@",
                  entry);
    XCTAssertTrue([entry containsString:@"<D:getlastmodified>"],
                  @"the alias entry published no date validator at all: %@",
                  entry);
}

// An extension allow-list applies to both names a symlink presents: the alias in the request and
// the resolved target holding the bytes. GET and Depth:1 PROPFIND already enforced that pair, but
// direct PUT, PROPFIND, PROPPATCH, LOCK and UNLOCK checked only the resolved leaf. With ["txt"],
// "blocked.bin -> allowed.txt" was therefore hidden from listings and unreadable, yet PUT replaced
// allowed.txt through it and PROPPATCH changed the target's metadata. Every direct verb must agree.
- (void)testDAVDirectVerbsApplyExtensionAllowListToAliasAndTargetNames {
    NSFileManager *const fm = [NSFileManager defaultManager];
    NSString *const dir = MakeTempDirectory();
    NSString *const allowedTarget = [dir stringByAppendingPathComponent:@"allowed.txt"];
    NSString *const blockedTarget = [dir stringByAppendingPathComponent:@"blocked.bin"];
    XCTAssertTrue([@"ALLOWED" writeToFile:allowedTarget atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertTrue([@"BLOCKED" writeToFile:blockedTarget atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    XCTAssertTrue([fm createSymbolicLinkAtPath:[dir stringByAppendingPathComponent:@"good.txt"] withDestinationPath:@"allowed.txt" error:NULL]);
    XCTAssertTrue([fm createSymbolicLinkAtPath:[dir stringByAppendingPathComponent:@"bad-alias.bin"] withDestinationPath:@"allowed.txt" error:NULL]);
    XCTAssertTrue([fm createSymbolicLinkAtPath:[dir stringByAppendingPathComponent:@"bad-target.txt"] withDestinationPath:@"blocked.bin" error:NULL]);

    WSKWebDAVServer *const server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    server.allowedFileExtensions = @[@"txt"];
    NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *const propertyBody = @"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\" xmlns:Z=\"urn:test\"><D:set><D:prop><Z:note>kept</Z:note></D:prop></D:set></D:propertyupdate>";
    NSString *const lockBody = @"<?xml version=\"1.0\"?><D:lockinfo xmlns:D=\"DAV:\"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>";
    NSString *const finder = @"WebDAVFS/3.0.1 (03018000) Darwin/13.1.0 (x86_64)";

    NSString * (^request)(NSString *, NSString *) = ^NSString *(NSString *method, NSString *path) {
        if ([method isEqualToString:@"PUT"]) {
            return SendRawRequest(server.port, [NSString stringWithFormat:@"PUT /%@ HTTP/1.1\r\nHost: localhost\r\nContent-Length: 7\r\n\r\nCHANGED", path]);
        }
        if ([method isEqualToString:@"PROPFIND"]) {
            return SendRawRequest(server.port, [NSString stringWithFormat:@"PROPFIND /%@ HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Length: 0\r\n\r\n", path]);
        }
        if ([method isEqualToString:@"PROPPATCH"]) {
            return SendRawRequest(server.port, [NSString stringWithFormat:@"PROPPATCH /%@ HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", path, (unsigned long)[propertyBody lengthOfBytesUsingEncoding:NSUTF8StringEncoding], propertyBody]);
        }
        if ([method isEqualToString:@"LOCK"]) {
            return SendRawRequest(server.port, [NSString stringWithFormat:@"LOCK /%@ HTTP/1.1\r\nHost: localhost\r\nUser-Agent: %@\r\nDepth: 0\r\nContent-Type: application/xml\r\nX-WebServerKit-LockToken: urn:uuid:ALLOW-LIST-TEST\r\nContent-Length: %lu\r\n\r\n%@", path, finder, (unsigned long)[lockBody lengthOfBytesUsingEncoding:NSUTF8StringEncoding], lockBody]);
        }
        if ([method isEqualToString:@"UNLOCK"]) {
            return SendRawRequest(server.port, [NSString stringWithFormat:@"UNLOCK /%@ HTTP/1.1\r\nHost: localhost\r\nUser-Agent: %@\r\nLock-Token: <urn:uuid:ALLOW-LIST-TEST>\r\nContent-Length: 0\r\n\r\n", path, finder]);
        }
        return SendRawRequest(server.port, [NSString stringWithFormat:@"GET /%@ HTTP/1.1\r\nHost: localhost\r\n\r\n", path]);
    };

    // Control: when both alias and target names pass, each request reaches the verb itself.
    NSDictionary<NSString *, NSNumber *> *const successfulStatuses = @{@"GET": @200, @"PUT": @204, @"PROPFIND": @207, @"PROPPATCH": @207, @"LOCK": @200, @"UNLOCK": @204};
    // Exercise writes before locking and submit the matching token to unlock.
    for (NSString *const method in @[@"GET", @"PUT", @"PROPFIND", @"PROPPATCH", @"LOCK", @"UNLOCK"]) {
        NSString *const reply = request(method, @"good.txt");
        XCTAssertTrue(ReplyHasStatus(reply, successfulStatuses[method].integerValue), @"%@ control failed: %@", method, reply);
    }
    NSData *const propertiesAfterControl = DAVDeadPropertyBytes(allowedTarget);
    XCTAssertNotNil(propertiesAfterControl, @"the PROPPATCH control did not reach the target");

    // Refuse both mismatch directions. None may change bytes or DAV metadata through the alias.
    for (NSString *const alias in @[@"bad-alias.bin", @"bad-target.txt"]) {
        NSString *const original = [NSString stringWithContentsOfFile:[alias isEqualToString:@"bad-alias.bin"] ? allowedTarget : blockedTarget encoding:NSUTF8StringEncoding error:NULL];
        NSData *const properties = DAVDeadPropertyBytes([alias isEqualToString:@"bad-alias.bin"] ? allowedTarget : blockedTarget);
        for (NSString *const method in successfulStatuses) {
            NSString *const reply = request(method, alias);
            XCTAssertTrue(ReplyHasStatus(reply, 403), @"%@ admitted disallowed symlink %@: %@", method, alias, reply);
        }
        NSString *const target = [alias isEqualToString:@"bad-alias.bin"] ? allowedTarget : blockedTarget;
        XCTAssertEqualObjects([NSString stringWithContentsOfFile:target encoding:NSUTF8StringEncoding error:NULL], original, @"a refused PUT changed %@", target);
        XCTAssertEqualObjects(DAVDeadPropertyBytes(target), properties, @"a refused PROPPATCH changed %@", target);
    }

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// RFC 9110 §13.2.2 orders the precondition steps but does not make step 3 conditional on steps 1
// and 2: only If-Unmodified-Since is skipped when If-Match is present. If-None-Match is evaluated
// whatever came before it. The chain here was written as one else-if ladder, so a request carrying
// a SATISFIED If-Match never reached its If-None-Match at all and the write went through.
//
// "If-Match: <current tag>, If-None-Match: *" is not a contrived pairing: it is how a client says
// "replace this exact version, and only if it still exists" — and the two together are also how a
// client checks its own assumptions. Answering 2xx tells it a condition it stated was met when it
// was not, which is the same lost-update shape the If-Unmodified-Since gap was fixed for.
- (void)testDAVWriteEvaluatesIfNoneMatchEvenWhenIfMatchIsPresent {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *path = [dir stringByAppendingPathComponent:@"a.txt"];
    XCTAssertTrue([@"ORIGINAL" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *head = SendRawRequest(server.port, @"HEAD /a.txt HTTP/1.1\r\nHost: localhost\r\n\r\n");
    NSRange tagLabel = [head rangeOfString:@"Etag: " options:NSCaseInsensitiveSearch];
    XCTAssertTrue(tagLabel.location != NSNotFound, @"the file must publish a validator to condition on: %@", head);
    NSString *afterLabel = [head substringFromIndex:NSMaxRange(tagLabel)];
    NSString *etag = [afterLabel substringToIndex:[afterLabel rangeOfString:@"\r\n"].location];

    // If-Match holds (that IS the current tag), so step 1 passes; If-None-Match: * matches the
    // existing resource, so step 3 must fail the request with 412 and touch nothing.
    NSString *request = [NSString stringWithFormat:@"PUT /a.txt HTTP/1.1\r\nHost: localhost\r\nIf-Match: %@\r\nIf-None-Match: *\r\nContent-Length: 9\r\n\r\nREPLACED!", etag];
    NSString *reply = SendRawRequest(server.port, request);

    XCTAssertTrue([reply hasPrefix:@"HTTP/1.1 412"], @"a matching If-None-Match must fail the write even behind a satisfied If-Match: %@", [reply substringToIndex:MIN((NSUInteger)40, reply.length)]);
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL], @"ORIGINAL", @"the refused write must not have replaced the file");

    // The half a naive fix breaks: If-Match alone, with no If-None-Match, must still succeed.
    NSString *plain = [NSString stringWithFormat:@"PUT /a.txt HTTP/1.1\r\nHost: localhost\r\nIf-Match: %@\r\nContent-Length: 8\r\n\r\nACCEPTED", etag];
    NSString *plainReply = SendRawRequest(server.port, plain);
    XCTAssertTrue([plainReply hasPrefix:@"HTTP/1.1 2"], @"a satisfied If-Match with no other condition must still write: %@", [plainReply substringToIndex:MIN((NSUInteger)40, plainReply.length)]);
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL], @"ACCEPTED");

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// PUT replaces an inode, but the DAV resource at this URI keeps its dead properties. Compare
// both the on-disk attribute and the real PROPFIND surface, including the settable displayname.
- (void)testDAVPutReplacementPreservesDeadPropertiesAndDisplayName {
    NSFileManager *const fm = [NSFileManager defaultManager];
    NSString *const dir = MakeTempDirectory();
    NSString *const path = [dir stringByAppendingPathComponent:@"f.txt"];
    XCTAssertTrue([UTF8Data(@"ORIGINAL") writeToFile:path atomically:YES]);
    WSKWebDAVServer *const server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);
    NSString *const patched = DAVMetadataPatch(server.port, @"<D:set><D:prop><X:colour>blue &amp; silver</X:colour><D:displayname>Office &amp; Travel</D:displayname></D:prop></D:set>", @"");
    XCTAssertTrue(ReplyHasStatus(patched, 207), @"%@", patched);
    XCTAssertTrue([patched containsString:@"HTTP/1.1 200 OK"], @"the fixture properties must be stored: %@", patched);
    NSData *const originalProperties = DAVDeadPropertyBytes(path);
    XCTAssertNotNil(originalProperties);
    NSString *const originalTag = DAVReplyETag(SendRawRequest(server.port, @"HEAD /f.txt HTTP/1.1\r\nHost: localhost\r\n\r\n"));

    NSString *const put = DAVMetadataPut(server.port, @"/f.txt", @"REPLACEMENT-CONTENT", @"");
    XCTAssertTrue(ReplyHasStatus(put, 204), @"%@", put);
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:path], UTF8Data(@"REPLACEMENT-CONTENT"));
    XCTAssertEqualObjects(DAVDeadPropertyBytes(path), originalProperties, @"replacing a resource body must preserve its stored DAV metadata byte-for-byte");
    NSString *const listing = DAVMetadataFind(server.port);
    XCTAssertTrue(ReplyHasStatus(listing, 207), @"%@", listing);
    XCTAssertTrue([listing containsString:@"blue &amp; silver"], @"the dead property disappeared after PUT: %@", listing);
    XCTAssertTrue([listing containsString:@"<D:displayname>Office &amp; Travel</D:displayname>"], @"the stored displayname disappeared after PUT: %@", listing);
    NSString *const newTag = DAVReplyETag(SendRawRequest(server.port, @"HEAD /f.txt HTTP/1.1\r\nHost: localhost\r\n\r\n"));
    XCTAssertNotEqualObjects(newTag, originalTag, @"preserving dead properties must not preserve the old content validator");
    // Older versions or external tools can leave an empty or non-plist attribute. PUT must
    // carry the raw blob, not decode it as an empty dictionary and silently erase it.
    NSArray<NSData *> *const rawAttributes = @[[NSData data], UTF8Data(@"legacy-non-plist-metadata")];
    for (NSData *raw in rawAttributes) {
        XCTAssertEqual(setxattr(path.fileSystemRepresentation, "com.webserverkit.dav.deadproperties", raw.bytes, raw.length, 0, 0), 0);
        XCTAssertEqualObjects(DAVDeadPropertyBytes(path), raw, @"the raw metadata fixture must exist");
        NSString *const rawPut = DAVMetadataPut(server.port, @"/f.txt", @"RAW-BLOB-REPLACEMENT", @"");
        XCTAssertTrue(ReplyHasStatus(rawPut, 204), @"raw metadata within the cap must not prevent replacement: %@", rawPut);
        XCTAssertEqualObjects(DAVDeadPropertyBytes(path), raw, @"PUT must preserve an existing empty or malformed blob exactly");
        XCTAssertEqualObjects([NSData dataWithContentsOfFile:path], UTF8Data(@"RAW-BLOB-REPLACEMENT"));
    }
    XCTAssertEqualObjects([fm contentsOfDirectoryAtPath:dir error:NULL], @[@"f.txt"]);
    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// Creating a resource and replacing one without properties remain ordinary PUTs. A refused
// conditional replacement must leave both the original payload and the existing metadata intact.
- (void)testDAVPutMetadataPreservationLeavesCreationAndRefusalsUnchanged {
    NSFileManager *const fm = [NSFileManager defaultManager];
    NSString *const dir = MakeTempDirectory();
    NSString *const path = [dir stringByAppendingPathComponent:@"f.txt"];
    WSKWebDAVServer *const server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);
    NSString *const created = DAVMetadataPut(server.port, @"/f.txt", @"CREATED", @"");
    XCTAssertTrue(ReplyHasStatus(created, 201), @"%@", created);
    XCTAssertNil(DAVDeadPropertyBytes(path), @"a newly created resource has no inherited DAV metadata");
    NSString *const replaced = DAVMetadataPut(server.port, @"/f.txt", @"BARE-REPLACEMENT", @"");
    XCTAssertTrue(ReplyHasStatus(replaced, 204), @"a filesystem resource without an xattr must still be replaceable: %@", replaced);
    XCTAssertNil(DAVDeadPropertyBytes(path));
    NSString *const patched = DAVMetadataPatch(server.port, @"<D:set><D:prop><X:colour>unchanged-blue</X:colour><D:displayname>Unchanged name</D:displayname></D:prop></D:set>", @"");
    XCTAssertTrue(ReplyHasStatus(patched, 207), @"%@", patched);
    NSData *const properties = DAVDeadPropertyBytes(path);
    XCTAssertNotNil(properties);
    NSString *const refused = DAVMetadataPut(server.port, @"/f.txt", @"MUST-NOT-LAND", @"If-Match: \"not-the-current-etag\"\r\n");
    XCTAssertTrue(ReplyHasStatus(refused, 412), @"%@", refused);
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:path], UTF8Data(@"BARE-REPLACEMENT"));
    XCTAssertEqualObjects(DAVDeadPropertyBytes(path), properties);
    XCTAssertEqualObjects([fm contentsOfDirectoryAtPath:dir error:NULL], @[@"f.txt"], @"a refused upload must not leave a staging sibling");
    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// Property changes completed while an upload waits for host authorization belong to the URI
// being replaced. Copying a snapshot before authorization would lose updates or resurrect removals.
- (void)testDAVPutUsesPropertiesUpdatedOrRemovedDuringAuthorization {
    for (NSNumber *removeAll in @[@NO, @YES]) {
        NSFileManager *const fm = [NSFileManager defaultManager];
        NSString *const dir = MakeTempDirectory();
        NSString *const path = [dir stringByAppendingPathComponent:@"f.txt"];
        XCTAssertTrue([UTF8Data(@"ORIGINAL") writeToFile:path atomically:YES]);
        WSKGatedUploadDAVServer *const server = [[WSKGatedUploadDAVServer alloc] initWithUploadDirectory:dir];
        NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
        XCTAssertTrue([server startWithOptions:options error:NULL]);
        NSUInteger const port = server.port;
        NSString *const initial = DAVMetadataPatch(port, @"<D:set><D:prop><X:colour>old-blue</X:colour><X:obsolete>remove-me</X:obsolete><D:displayname>Old name</D:displayname></D:prop></D:set>", @"");
        XCTAssertTrue(ReplyHasStatus(initial, 207), @"%@", initial);
        XCTAssertNotNil(DAVDeadPropertyBytes(path));
        dispatch_semaphore_t const arrived = dispatch_semaphore_create(0);
        dispatch_group_t const release = dispatch_group_create();
        dispatch_group_enter(release);
        server.uploadAuthorization = ^BOOL(NSString *uploadPath, NSString *temporaryPath) {
            dispatch_semaphore_signal(arrived);
            return dispatch_group_wait(release, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))) == 0;
        };
        __block NSString *putReply = nil;
        dispatch_group_t const putClient = dispatch_group_create();
        dispatch_group_async(putClient, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            putReply = DAVMetadataPut(port, @"/f.txt", @"LATEST-BODY", @"");
        });
        long const parked = dispatch_semaphore_wait(arrived, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));
        NSString *const instructions = removeAll.boolValue ? @"<D:remove><D:prop><X:colour/><X:obsolete/><D:displayname/></D:prop></D:remove>" : @"<D:set><D:prop><X:colour>latest-green</X:colour><D:displayname>Latest name</D:displayname></D:prop></D:set><D:remove><D:prop><X:obsolete/></D:prop></D:remove>";
        __block NSString *patchReply = nil;
        dispatch_group_t const patchClient = dispatch_group_create();
        dispatch_group_async(patchClient, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            patchReply = DAVMetadataPatch(port, instructions, @"");
        });
        long const patchedWhileParked = dispatch_group_wait(patchClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
        NSData *const latestProperties = DAVDeadPropertyBytes(path);
        dispatch_group_leave(release);  // Always release the worker, including on a failing oracle.
        XCTAssertEqual(parked, 0L, @"the upload must be awaiting authorization");
        XCTAssertEqual(patchedWhileParked, 0L, @"host authorization must not hold the property-commit lock");
        XCTAssertEqual(dispatch_group_wait(patchClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC))), 0L);
        XCTAssertEqual(dispatch_group_wait(putClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC))), 0L);
        XCTAssertTrue(ReplyHasStatus(patchReply, 207), @"%@", patchReply);
        XCTAssertTrue(ReplyHasStatus(putReply, 204), @"%@", putReply);
        XCTAssertEqualObjects(DAVDeadPropertyBytes(path), latestProperties, @"PUT must preserve the metadata present at commit, including complete removal");
        NSString *const listing = DAVMetadataFind(port);
        XCTAssertFalse([listing containsString:@"old-blue"], @"%@", listing);
        XCTAssertFalse([listing containsString:@"remove-me"], @"%@", listing);
        if (removeAll.boolValue) {
            XCTAssertNil(DAVDeadPropertyBytes(path));
            XCTAssertTrue([listing containsString:@"<D:displayname>f.txt</D:displayname>"], @"removing displayname must restore the derived name: %@", listing);
        } else {
            XCTAssertNotNil(latestProperties);
            XCTAssertTrue([listing containsString:@"latest-green"], @"%@", listing);
            XCTAssertTrue([listing containsString:@"<D:displayname>Latest name</D:displayname>"], @"%@", listing);
        }
        XCTAssertEqualObjects([NSData dataWithContentsOfFile:path], UTF8Data(@"LATEST-BODY"));
        XCTAssertEqualObjects([fm contentsOfDirectoryAtPath:dir error:NULL], @[@"f.txt"]);
        [server stop];
        [fm removeItemAtPath:dir error:NULL];
    }
}

- (void)testDAVProppatchCannotBeLostBetweenPutMetadataCopyAndRename {
    [self _assertPropertyPatchQueuedBehindPutIsConditional:NO];
}

- (void)testDAVConditionalProppatchRechecksAfterAQueuedPutReplacement {
    [self _assertPropertyPatchQueuedBehindPutIsConditional:YES];
}

// Pause immediately after the property snapshot reaches the staged inode. A separate PROPPATCH
// must either run wholly after the rename or be refused there if its old If-Match is now stale.
- (void)_assertPropertyPatchQueuedBehindPutIsConditional:(BOOL)conditional {
    NSFileManager *const fm = [NSFileManager defaultManager];
    NSString *const dir = MakeTempDirectory();
    NSString *const path = [dir stringByAppendingPathComponent:@"f.txt"];
    XCTAssertTrue([UTF8Data(@"ORIGINAL") writeToFile:path atomically:YES]);
    WSKGatedMetadataDAVServer *const server = [[WSKGatedMetadataDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);
    NSUInteger const port = server.port;
    NSString *const initial = DAVMetadataPatch(port, @"<D:set><D:prop><X:colour>snapshot-blue</X:colour></D:prop></D:set>", @"");
    XCTAssertTrue(ReplyHasStatus(initial, 207), @"%@", initial);
    NSData *const originalProperties = DAVDeadPropertyBytes(path);
    XCTAssertNotNil(originalProperties);
    NSString *const etag = DAVReplyETag(SendRawRequest(port, @"HEAD /f.txt HTTP/1.1\r\nHost: localhost\r\n\r\n"));
    XCTAssertNotNil(etag);
    NSString *const condition = conditional ? [NSString stringWithFormat:@"If-Match: %@\r\n", etag] : @"";
    dispatch_semaphore_t const copied = dispatch_semaphore_create(0);
    dispatch_semaphore_t const patchChecked = dispatch_semaphore_create(0);
    dispatch_group_t const release = dispatch_group_create();
    dispatch_group_enter(release);
    server.afterPropertyCopy = ^{
        dispatch_semaphore_signal(copied);
        dispatch_group_wait(release, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)));
    };
    server.propertyPreconditionChecked = ^{ dispatch_semaphore_signal(patchChecked); };
    __block NSString *putReply = nil;
    dispatch_group_t const putClient = dispatch_group_create();
    dispatch_group_async(putClient, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        putReply = DAVMetadataPut(port, @"/f.txt", @"REPLACEMENT", @"");
    });
    long const parked = dispatch_semaphore_wait(copied, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));
    __block NSString *patchReply = nil;
    dispatch_group_t const patchClient = dispatch_group_create();
    dispatch_group_async(patchClient, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        patchReply = DAVMetadataPatch(port, @"<D:set><D:prop><X:colour>concurrent-green</X:colour></D:prop></D:set>", condition);
    });
    long const checked = dispatch_semaphore_wait(patchChecked, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));
    // With separate locks this finishes now and is then erased by the staged snapshot. With
    // the shared lock it waits; the final body/property pair below is the correctness oracle.
    dispatch_group_wait(patchClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)));
    dispatch_group_leave(release);
    XCTAssertEqual(parked, 0L, @"the PUT must copy metadata before its final rename");
    XCTAssertEqual(checked, 0L, @"the PROPPATCH must reach its initial precondition check while the original inode exists");
    XCTAssertEqual(dispatch_group_wait(putClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC))), 0L);
    XCTAssertEqual(dispatch_group_wait(patchClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC))), 0L);
    XCTAssertTrue(ReplyHasStatus(putReply, 204), @"%@", putReply);
    XCTAssertTrue(ReplyHasStatus(patchReply, conditional ? 412 : 207), @"the queued property request must be judged against the committed file: %@", patchReply);
    NSString *const listing = DAVMetadataFind(port);
    if (conditional) {
        XCTAssertEqualObjects(DAVDeadPropertyBytes(path), originalProperties, @"a stale conditional PROPPATCH must leave the copied metadata intact");
        XCTAssertFalse([listing containsString:@"concurrent-green"], @"%@", listing);
    } else {
        XCTAssertTrue([listing containsString:@"concurrent-green"], @"an acknowledged PROPPATCH was lost during replacement: %@", listing);
        XCTAssertFalse([listing containsString:@"snapshot-blue"], @"the staged snapshot overwrote a completed PROPPATCH: %@", listing);
    }
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:path], UTF8Data(@"REPLACEMENT"));
    XCTAssertEqualObjects([fm contentsOfDirectoryAtPath:dir error:NULL], @[@"f.txt"]);
    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// Failure to carry the metadata is failure of the whole replacement. The original body and
// exact attribute must survive, and the staged upload must be removed even for a storage error.
- (void)testDAVPutMetadataCopyFailurePreservesTheOriginalAndCleansStaging {
    for (NSNumber *oversized in @[@NO, @YES]) {
        NSFileManager *const fm = [NSFileManager defaultManager];
        NSString *const dir = MakeTempDirectory();
        NSString *const path = [dir stringByAppendingPathComponent:@"f.txt"];
        XCTAssertTrue([UTF8Data(@"ORIGINAL") writeToFile:path atomically:YES]);
        WSKGatedMetadataDAVServer *const server = [[WSKGatedMetadataDAVServer alloc] initWithUploadDirectory:dir];
        NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
        XCTAssertTrue([server startWithOptions:options error:NULL]);
        NSString *const initial = DAVMetadataPatch(server.port, @"<D:set><D:prop><X:colour>protected-blue</X:colour><D:displayname>Protected name</D:displayname></D:prop></D:set>", @"");
        XCTAssertTrue(ReplyHasStatus(initial, 207), @"%@", initial);
        if (oversized.boolValue) {
            NSData *const legacy = [NSMutableData dataWithLength:(64 * 1024 + 1)];
            XCTAssertEqual(setxattr(path.fileSystemRepresentation, "com.webserverkit.dav.deadproperties", legacy.bytes, legacy.length, 0, 0), 0, @"the oversized legacy attribute is the failure fixture");
        } else {
            server.propertyCopyError = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOSPC userInfo:nil];
        }
        NSData *const originalProperties = DAVDeadPropertyBytes(path);
        XCTAssertNotNil(originalProperties);
        NSString *const put = DAVMetadataPut(server.port, @"/f.txt", @"MUST-NOT-LAND", @"");
        XCTAssertTrue(ReplyHasStatus(put, 507), @"a metadata storage failure must refuse the whole replacement: %@", put);
        XCTAssertEqualObjects([NSData dataWithContentsOfFile:path], UTF8Data(@"ORIGINAL"), @"metadata failure must preserve the old body");
        XCTAssertTrue([DAVDeadPropertyBytes(path) isEqualToData:originalProperties], @"metadata failure must preserve the old property blob");
        XCTAssertEqualObjects([fm contentsOfDirectoryAtPath:dir error:NULL], @[@"f.txt"], @"failed metadata copying must clean up the staged replacement");
        [server stop];
        [fm removeItemAtPath:dir error:NULL];
    }
}

// Every writer observes the same initial state and reaches authorization before any commit can
// happen. Only one may satisfy If-Match (replacement) or If-None-Match:* (creation); the others
// must report 412 and remove the hidden staging files containing their refused uploads.
- (void)assertConcurrentConditionalPutsAcceptOnlyOneWriterForExistingFile:(BOOL)existing {
    NSFileManager *const fm = [NSFileManager defaultManager];
    NSString *const dir = MakeTempDirectory();
    NSString *const path = [dir stringByAppendingPathComponent:@"shared.txt"];
    if (existing) {
        XCTAssertTrue([@"ORIGINAL" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    }

    WSKGatedUploadDAVServer *const server = [[WSKGatedUploadDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);
    NSUInteger const port = server.port;
    NSString *condition = @"If-None-Match: *";
    if (existing) {
        NSString *const head = SendRawRequest(port, @"HEAD /shared.txt HTTP/1.1\r\nHost: localhost\r\n\r\n");
        NSString *const etag = DAVReplyETag(head);
        XCTAssertNotNil(etag, @"the initial file must publish a validator: %@", head);
        if (etag == nil) {
            [server stop];
            [fm removeItemAtPath:dir error:NULL];
            return;
        }
        condition = [@"If-Match: " stringByAppendingString:etag];
    }

    NSUInteger const writers = 8;
    dispatch_semaphore_t const arrived = dispatch_semaphore_create(0);
    dispatch_group_t const release = dispatch_group_create();
    dispatch_group_enter(release);
    server.uploadAuthorization = ^BOOL(NSString *uploadPath, NSString *temporaryPath) {
        dispatch_semaphore_signal(arrived);
        return dispatch_group_wait(release, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))) == 0;
    };

    NSMutableDictionary<NSNumber *, NSString *> *const replies = [NSMutableDictionary dictionary];
    dispatch_group_t const clients = dispatch_group_create();
    for (NSUInteger i = 0; i < writers; i++) {
        dispatch_group_async(clients, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *const body = [NSString stringWithFormat:@"writer-%lu", (unsigned long)i];
            NSString *const request = [NSString stringWithFormat:@"PUT /shared.txt HTTP/1.1\r\nHost: localhost\r\n%@\r\nContent-Length: %lu\r\n\r\n%@", condition, (unsigned long)body.length, body];
            NSString *const reply = SendRawRequest(port, request);
            @synchronized(replies) {
                replies[@(i)] = reply ? reply : @"";
            }
        });
    }

    NSUInteger parked = 0;
    dispatch_time_t const arrivalDeadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC));
    while ((parked < writers) && (dispatch_semaphore_wait(arrived, arrivalDeadline) == 0)) {
        parked++;
    }
    // Release every waiter even if the assertion fails, so a regression cannot strand a server
    // thread. A lock surrounding authorization would prevent the remaining writers arriving.
    dispatch_group_leave(release);
    XCTAssertEqual(parked, writers, @"all writers must pass the initial check before any commit");
    XCTAssertEqual(dispatch_group_wait(clients, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))), 0L);

    NSUInteger accepted = 0;
    NSUInteger refused = 0;
    NSString *winningBody = nil;
    @synchronized(replies) {
        XCTAssertEqual(replies.count, writers);
        for (NSUInteger i = 0; i < writers; i++) {
            NSString *const reply = replies[@(i)];
            if (ReplyHasStatus(reply, existing ? 204 : 201)) {
                accepted++;
                winningBody = [NSString stringWithFormat:@"writer-%lu", (unsigned long)i];
            } else if (ReplyHasStatus(reply, 412)) {
                refused++;
            } else {
                XCTFail(@"conditional writer %lu returned an unexpected response: %@", (unsigned long)i, reply);
            }
        }
    }
    XCTAssertEqual(accepted, (NSUInteger)1, @"only one writer can satisfy the original condition: %@", condition);
    XCTAssertEqual(refused, writers - 1, @"every losing writer must report the failed precondition");
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL], winningBody, @"the accepted writer's complete body must survive");
    XCTAssertEqualObjects([fm contentsOfDirectoryAtPath:dir error:NULL], @[@"shared.txt"], @"refused writes must leave no staging files behind");

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

- (void)testDAVConcurrentConditionalPutsAcceptOnlyOneWriter {
    [self assertConcurrentConditionalPutsAcceptOnlyOneWriterForExistingFile:YES];
}

- (void)testDAVConcurrentCreateOnlyPutsAcceptOnlyOneWriter {
    [self assertConcurrentConditionalPutsAcceptOnlyOneWriterForExistingFile:NO];
}

// An unconditional writer can replace the version while a conditional writer is authorized.
// The latter must discover the changed validator before committing, even though its earlier
// check passed and the intervening request did not carry a precondition of its own.
- (void)testDAVUnconditionalPutInvalidatesAParkedConditionalPut {
    NSFileManager *const fm = [NSFileManager defaultManager];
    NSString *const dir = MakeTempDirectory();
    NSString *const path = [dir stringByAppendingPathComponent:@"shared.txt"];
    XCTAssertTrue([@"ORIGINAL" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKGatedUploadDAVServer *const server = [[WSKGatedUploadDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);
    NSUInteger const port = server.port;
    NSString *const etag = DAVReplyETag(SendRawRequest(port, @"HEAD /shared.txt HTTP/1.1\r\nHost: localhost\r\n\r\n"));
    XCTAssertNotNil(etag);
    if (etag == nil) {
        [server stop];
        [fm removeItemAtPath:dir error:NULL];
        return;
    }

    dispatch_semaphore_t const arrived = dispatch_semaphore_create(0);
    dispatch_group_t const release = dispatch_group_create();
    dispatch_group_enter(release);
    server.uploadAuthorization = ^BOOL(NSString *uploadPath, NSString *temporaryPath) {
        NSString *const body = [NSString stringWithContentsOfFile:temporaryPath encoding:NSUTF8StringEncoding error:NULL];
        if (![body isEqualToString:@"CONDITIONAL"]) {
            return YES;
        }
        dispatch_semaphore_signal(arrived);
        return dispatch_group_wait(release, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))) == 0;
    };

    __block NSString *conditionalReply = nil;
    dispatch_group_t const conditionalClient = dispatch_group_create();
    dispatch_group_async(conditionalClient, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *const request = [NSString stringWithFormat:@"PUT /shared.txt HTTP/1.1\r\nHost: localhost\r\nIf-Match: %@\r\nContent-Length: 11\r\n\r\nCONDITIONAL", etag];
        conditionalReply = SendRawRequest(port, request);
    });
    long const parked = dispatch_semaphore_wait(arrived, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));

    __block NSString *unconditionalReply = nil;
    dispatch_group_t const unconditionalClient = dispatch_group_create();
    dispatch_group_async(unconditionalClient, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        unconditionalReply = SendRawRequest(port, @"PUT /shared.txt HTTP/1.1\r\nHost: localhost\r\nContent-Length: 13\r\n\r\nUNCONDITIONAL");
    });
    long const replacedWhileParked = dispatch_group_wait(unconditionalClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
    dispatch_group_leave(release);
    XCTAssertEqual(parked, 0L, @"the conditional PUT must pass its initial check before the other writer commits");
    XCTAssertEqual(replacedWhileParked, 0L, @"authorization must not prevent the intervening PUT from completing");
    XCTAssertEqual(dispatch_group_wait(unconditionalClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))), 0L);
    XCTAssertEqual(dispatch_group_wait(conditionalClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))), 0L);
    XCTAssertTrue(ReplyHasStatus(unconditionalReply, 204), @"the unconditional writer must replace the original: %@", unconditionalReply);
    XCTAssertTrue(ReplyHasStatus(conditionalReply, 412), @"the parked writer's original validator is now stale: %@", conditionalReply);
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL], @"UNCONDITIONAL", @"the refused conditional PUT must preserve the intervening writer's body");
    XCTAssertEqualObjects([fm contentsOfDirectoryAtPath:dir error:NULL], @[@"shared.txt"], @"the refused upload must leave no staging files behind");

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// Authorization belongs outside the commit lock. A host may take time to approve a PUT, while
// downloads and independent uploads must remain available throughout that interval.
- (void)testDAVParkedPutDoesNotBlockReadsOrIndependentUploads {
    NSFileManager *const fm = [NSFileManager defaultManager];
    NSString *const dir = MakeTempDirectory();
    NSString *const path = [dir stringByAppendingPathComponent:@"parked.txt"];
    XCTAssertTrue([@"ORIGINAL" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
    WSKGatedUploadDAVServer *const server = [[WSKGatedUploadDAVServer alloc] initWithUploadDirectory:dir];

    dispatch_semaphore_t const arrived = dispatch_semaphore_create(0);
    dispatch_group_t const release = dispatch_group_create();
    dispatch_group_enter(release);
    server.uploadAuthorization = ^BOOL(NSString *uploadPath, NSString *temporaryPath) {
        if (![[uploadPath lastPathComponent] isEqualToString:@"parked.txt"]) {
            return YES;
        }
        dispatch_semaphore_signal(arrived);
        return dispatch_group_wait(release, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))) == 0;
    };
    NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);
    NSUInteger const port = server.port;

    __block NSString *parkedReply = nil;
    dispatch_group_t const parkedClient = dispatch_group_create();
    dispatch_group_async(parkedClient, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        parkedReply = SendRawRequest(port, @"PUT /parked.txt HTTP/1.1\r\nHost: localhost\r\nContent-Length: 11\r\n\r\nREPLACEMENT");
    });
    long const parked = dispatch_semaphore_wait(arrived, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));

    __block NSString *getReply = nil;
    __block NSString *otherPutReply = nil;
    dispatch_group_t const independentClients = dispatch_group_create();
    dispatch_group_async(independentClients, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        getReply = SendRawRequest(port, @"GET /parked.txt HTTP/1.1\r\nHost: localhost\r\n\r\n");
    });
    dispatch_group_async(independentClients, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        otherPutReply = SendRawRequest(port, @"PUT /other.txt HTTP/1.1\r\nHost: localhost\r\nContent-Length: 11\r\n\r\nINDEPENDENT");
    });
    long const finishedWhileParked = dispatch_group_wait(independentClients, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
    dispatch_group_leave(release);
    XCTAssertEqual(parked, 0L, @"the PUT must be inside authorization before probing independent requests");
    XCTAssertEqual(finishedWhileParked, 0L, @"a pending upload authorization must not block GET or a different PUT");
    XCTAssertEqual(dispatch_group_wait(independentClients, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))), 0L);
    XCTAssertEqual(dispatch_group_wait(parkedClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))), 0L);
    XCTAssertTrue(ReplyHasStatus(getReply, 200), @"the original file must remain downloadable during authorization: %@", getReply);
    XCTAssertTrue([getReply hasSuffix:@"\r\n\r\nORIGINAL"], @"the GET must receive the complete original body: %@", getReply);
    XCTAssertTrue(ReplyHasStatus(otherPutReply, 201), @"the independent upload must commit during authorization: %@", otherPutReply);
    XCTAssertTrue(ReplyHasStatus(parkedReply, 204), @"the parked upload must commit after release: %@", parkedReply);
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL], @"REPLACEMENT");
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"other.txt"] encoding:NSUTF8StringEncoding error:NULL], @"INDEPENDENT");
    NSArray *const expectedFiles = @[@"other.txt", @"parked.txt"];
    XCTAssertEqualObjects([[fm contentsOfDirectoryAtPath:dir error:NULL] sortedArrayUsingSelector:@selector(compare:)], expectedFiles, @"successful uploads must leave no staging files behind");

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// Each public authorization hook runs after the early If-Match check. Hold that hook while a
// PUT acknowledges a new source, then require the original request to refuse before removing,
// moving or copying the replacement. Both destination states matter: refusal must neither
// create a destination nor destroy an existing one, and must leave no hidden staging files.
- (void)_assertConditionalMutationRejectsSourceChangedDuringAuthorization:(NSString *)method {
    BOOL const isDelete = [method isEqualToString:@"DELETE"];
    NSArray<NSNumber *> *const destinationStates = isDelete ? @[@NO] : @[@NO, @YES];
    for (NSNumber *const destinationExists in destinationStates) {
        NSFileManager *const fm = [NSFileManager defaultManager];
        NSString *const dir = MakeTempDirectory();
        NSString *const sourcePath = [dir stringByAppendingPathComponent:@"source.txt"];
        NSString *const destinationPath = [dir stringByAppendingPathComponent:@"destination.txt"];
        NSData *const replacement = UTF8Data(@"replacement-B-after-PUT");
        NSData *const previousDestination = UTF8Data(@"destination-must-survive");
        XCTAssertTrue([UTF8Data(@"original-A") writeToFile:sourcePath atomically:YES]);
        if (destinationExists.boolValue) {
            XCTAssertTrue([previousDestination writeToFile:destinationPath atomically:YES]);
        }

        dispatch_semaphore_t const arrived = dispatch_semaphore_create(0);
        dispatch_group_t const release = dispatch_group_create();
        dispatch_group_enter(release);
        WSKGatedMutationDAVServer *const server = [[WSKGatedMutationDAVServer alloc] initWithUploadDirectory:dir];
        server.mutationAuthorization = ^BOOL(NSString *verb, NSString *fromPath, NSString *toPath) {
            dispatch_semaphore_signal(arrived);
            return dispatch_group_wait(release, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))) == 0;
        };
        NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
        XCTAssertTrue([server startWithOptions:options error:NULL]);
        NSUInteger const port = server.port;
        NSString *const etag = DAVReplyETag(SendRawRequest(port, @"HEAD /source.txt HTTP/1.1\r\nHost: localhost\r\n\r\n"));
        XCTAssertNotNil(etag);
        if (etag == nil) {
            dispatch_group_leave(release);
            [server stop];
            [fm removeItemAtPath:dir error:NULL];
            continue;
        }

        NSString *const destinationHeaders = isDelete ? @"" : @"Destination: /destination.txt\r\nOverwrite: T\r\n";
        NSString *const request = [NSString stringWithFormat:@"%@ /source.txt HTTP/1.1\r\nHost: localhost\r\nIf-Match: %@\r\n%@\r\n", method, etag, destinationHeaders];
        __block NSString *mutationReply = nil;
        dispatch_group_t const mutationClient = dispatch_group_create();
        dispatch_group_async(mutationClient, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            mutationReply = SendRawRequest(port, request);
        });
        long const parked = dispatch_semaphore_wait(arrived, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));
        __block NSString *putReply = nil;
        dispatch_group_t const putClient = dispatch_group_create();
        dispatch_group_async(putClient, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            putReply = DAVMetadataPut(port, @"/source.txt", @"replacement-B-after-PUT", @"");
        });
        long const replacedWhileParked = dispatch_group_wait(putClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
        // Release even after a failed arrival/progress assertion; a broken lock scope must not
        // strand the authorization hook or keep a test connection alive until suite teardown.
        dispatch_group_leave(release);
        XCTAssertEqual(parked, 0L, @"%@ must first reach authorization with a matching source tag", method);
        XCTAssertEqual(replacedWhileParked, 0L, @"%@ authorization must not hold the mutation lock while PUT needs it", method);
        XCTAssertEqual(dispatch_group_wait(putClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))), 0L);
        XCTAssertEqual(dispatch_group_wait(mutationClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))), 0L);
        XCTAssertTrue(ReplyHasStatus(putReply, 204), @"PUT must acknowledge its replacement before %@ resumes: %@", method, putReply);
        XCTAssertTrue(ReplyHasStatus(mutationReply, 412), @"%@ must refuse the now-stale source validator: %@", method, mutationReply);
        XCTAssertEqualObjects([NSData dataWithContentsOfFile:sourcePath], replacement, @"%@ must preserve the acknowledged PUT body", method);
        if (destinationExists.boolValue) {
            XCTAssertEqualObjects([NSData dataWithContentsOfFile:destinationPath], previousDestination, @"a refused %@ must preserve the old destination", method);
        } else {
            XCTAssertFalse([fm fileExistsAtPath:destinationPath], @"a refused %@ must not create its destination", method);
        }
        NSArray<NSString *> *const expectedFiles = destinationExists.boolValue ? @[@"destination.txt", @"source.txt"] : @[@"source.txt"];
        XCTAssertEqualObjects([[fm contentsOfDirectoryAtPath:dir error:NULL] sortedArrayUsingSelector:@selector(compare:)], expectedFiles, @"a refused %@ must leave no staging residue", method);
        [server stop];
        [fm removeItemAtPath:dir error:NULL];
    }
}

- (void)testDAVConditionalDeleteRefusesSourceReplacedDuringAuthorization {
    [self _assertConditionalMutationRejectsSourceChangedDuringAuthorization:@"DELETE"];
}

- (void)testDAVConditionalMoveRefusesSourceReplacedDuringAuthorization {
    [self _assertConditionalMutationRejectsSourceChangedDuringAuthorization:@"MOVE"];
}

- (void)testDAVConditionalCopyRefusesSourceReplacedDuringAuthorization {
    [self _assertConditionalMutationRejectsSourceChangedDuringAuthorization:@"COPY"];
}

// The final check must not reject an unchanged validator or disable ordinary replacements.
- (void)testDAVConditionalMutationsWithUnchangedSourcesStillSucceed {
    for (NSString *const method in @[@"DELETE", @"MOVE", @"COPY"]) {
        BOOL const isDelete = [method isEqualToString:@"DELETE"];
        NSArray<NSNumber *> *const destinationStates = isDelete ? @[@NO] : @[@NO, @YES];
        for (NSNumber *const destinationExists in destinationStates) {
            NSFileManager *const fm = [NSFileManager defaultManager];
            NSString *const dir = MakeTempDirectory();
            NSString *const sourcePath = [dir stringByAppendingPathComponent:@"source.txt"];
            NSString *const destinationPath = [dir stringByAppendingPathComponent:@"destination.txt"];
            NSData *const source = UTF8Data(@"unchanged-source");
            XCTAssertTrue([source writeToFile:sourcePath atomically:YES]);
            if (destinationExists.boolValue) {
                XCTAssertTrue([UTF8Data(@"old-destination") writeToFile:destinationPath atomically:YES]);
            }
            WSKWebDAVServer *const server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
            NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
            XCTAssertTrue([server startWithOptions:options error:NULL]);
            NSString *const etag = DAVReplyETag(SendRawRequest(server.port, @"HEAD /source.txt HTTP/1.1\r\nHost: localhost\r\n\r\n"));
            XCTAssertNotNil(etag);
            NSString *const destinationHeaders = isDelete ? @"" : @"Destination: /destination.txt\r\nOverwrite: T\r\n";
            NSString *const request = [NSString stringWithFormat:@"%@ /source.txt HTTP/1.1\r\nHost: localhost\r\nIf-Match: %@\r\n%@\r\n", method, etag, destinationHeaders];
            NSString *const reply = SendRawRequest(server.port, request);
            NSInteger const expectedStatus = (isDelete || destinationExists.boolValue) ? 204 : 201;
            XCTAssertTrue(ReplyHasStatus(reply, expectedStatus), @"%@ with an unchanged validator must succeed: %@", method, reply);
            BOOL const isCopy = [method isEqualToString:@"COPY"];
            if (isCopy) {
                XCTAssertEqualObjects([NSData dataWithContentsOfFile:sourcePath], source);
            } else {
                XCTAssertFalse([fm fileExistsAtPath:sourcePath]);
            }
            if (!isDelete) {
                XCTAssertEqualObjects([NSData dataWithContentsOfFile:destinationPath], source);
            }
            NSArray<NSString *> *const expectedFiles = isDelete ? @[] : (isCopy ? @[@"destination.txt", @"source.txt"] : @[@"destination.txt"]);
            XCTAssertEqualObjects([[fm contentsOfDirectoryAtPath:dir error:NULL] sortedArrayUsingSelector:@selector(compare:)], expectedFiles);
            [server stop];
            [fm removeItemAtPath:dir error:NULL];
        }
    }
}

// A final recheck alone still leaves a check-to-commit window. Pause after that check while
// PUT has reached authorization: mutation commits must serialize, but GET must remain live.
// The final source/destination bodies detect a missing shared lock, independent of the bounded
// wait that gives the competing PUT an opportunity to complete on an unfixed implementation.
- (void)testDAVMutationCommitsSerializeWithPutWhileReadsProceed {
    for (NSString *const method in @[@"DELETE", @"MOVE", @"COPY"]) {
        NSFileManager *const fm = [NSFileManager defaultManager];
        NSString *const dir = MakeTempDirectory();
        NSString *const sourcePath = [dir stringByAppendingPathComponent:@"source.txt"];
        NSString *const destinationPath = [dir stringByAppendingPathComponent:@"destination.txt"];
        NSData *const original = UTF8Data(@"original-A");
        NSData *const replacement = UTF8Data(@"replacement-B-after-commit");
        XCTAssertTrue([original writeToFile:sourcePath atomically:YES]);
        dispatch_semaphore_t const checked = dispatch_semaphore_create(0);
        dispatch_semaphore_t const putAuthorized = dispatch_semaphore_create(0);
        dispatch_group_t const release = dispatch_group_create();
        dispatch_group_enter(release);
        __block NSUInteger checks = 0;
        __block long resumed = -1;
        WSKGatedMutationDAVServer *const server = [[WSKGatedMutationDAVServer alloc] initWithUploadDirectory:dir];
        server.mutationPreconditionChecked = ^(WSKRequest *request) {
            if ([request.method isEqualToString:method] && (++checks == 2)) {
                dispatch_semaphore_signal(checked);
                resumed = dispatch_group_wait(release, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)));
            }
        };
        server.uploadAuthorization = ^BOOL(NSString *path, NSString *temporaryPath) {
            dispatch_semaphore_signal(putAuthorized);
            return YES;
        };
        NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
        XCTAssertTrue([server startWithOptions:options error:NULL]);
        NSUInteger const port = server.port;
        NSString *const etag = DAVReplyETag(SendRawRequest(port, @"HEAD /source.txt HTTP/1.1\r\nHost: localhost\r\n\r\n"));
        XCTAssertNotNil(etag);
        BOOL const isDelete = [method isEqualToString:@"DELETE"];
        NSString *const destinationHeaders = isDelete ? @"" : @"Destination: /destination.txt\r\nOverwrite: T\r\n";
        NSString *const request = [NSString stringWithFormat:@"%@ /source.txt HTTP/1.1\r\nHost: localhost\r\nIf-Match: %@\r\n%@\r\n", method, etag, destinationHeaders];
        __block NSString *mutationReply = nil;
        dispatch_group_t const mutationClient = dispatch_group_create();
        dispatch_group_async(mutationClient, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            mutationReply = SendRawRequest(port, request);
        });
        long const parked = dispatch_semaphore_wait(checked, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));
        __block NSString *putReply = nil;
        dispatch_group_t const putClient = dispatch_group_create();
        dispatch_group_async(putClient, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            putReply = DAVMetadataPut(port, @"/source.txt", @"replacement-B-after-commit", @"");
        });
        long const authorized = dispatch_semaphore_wait(putAuthorized, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));
        long const completedBeforeRelease = dispatch_group_wait(putClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)));
        __block NSString *getReply = nil;
        dispatch_group_t const getClient = dispatch_group_create();
        dispatch_group_async(getClient, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            getReply = SendRawRequest(port, @"GET /source.txt HTTP/1.1\r\nHost: localhost\r\n\r\n");
        });
        long const readWhileParked = dispatch_group_wait(getClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
        dispatch_group_leave(release);
        XCTAssertEqual(parked, 0L, @"%@ must have a final precondition check before committing", method);
        XCTAssertEqual(authorized, 0L, @"PUT body receipt and authorization must stay outside the mutation lock");
        XCTAssertNotEqual(completedBeforeRelease, 0L, @"PUT must wait for the %@ transaction to finish", method);
        XCTAssertEqual(readWhileParked, 0L, @"GET must not wait for a mutation transaction");
        XCTAssertEqual(dispatch_group_wait(getClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))), 0L);
        XCTAssertEqual(dispatch_group_wait(mutationClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))), 0L);
        XCTAssertEqual(dispatch_group_wait(putClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))), 0L);
        XCTAssertEqual(resumed, 0L, @"the test must release the gate before its safety deadline");
        XCTAssertTrue(ReplyHasStatus(getReply, 200), @"%@", getReply);
        XCTAssertTrue([getReply hasSuffix:@"\r\n\r\noriginal-A"], @"readers must see the unchanged source before %@ commits: %@", method, getReply);
        XCTAssertTrue(ReplyHasStatus(mutationReply, isDelete ? 204 : 201), @"%@", mutationReply);
        BOOL const isCopy = [method isEqualToString:@"COPY"];
        XCTAssertTrue(ReplyHasStatus(putReply, isCopy ? 204 : 201), @"PUT must observe the completed %@: %@", method, putReply);
        XCTAssertEqualObjects([NSData dataWithContentsOfFile:sourcePath], replacement, @"the later PUT must remain at the source name");
        if (!isDelete) {
            XCTAssertEqualObjects([NSData dataWithContentsOfFile:destinationPath], original, @"%@ must act on the representation whose validator it checked", method);
        }
        NSArray<NSString *> *const expectedFiles = isDelete ? @[@"source.txt"] : @[@"destination.txt", @"source.txt"];
        XCTAssertEqualObjects([[fm contentsOfDirectoryAtPath:dir error:NULL] sortedArrayUsingSelector:@selector(compare:)], expectedFiles, @"serialized commits must leave no staging residue");
        [server stop];
        [fm removeItemAtPath:dir error:NULL];
    }
}

// PUT's sibling staging file is not a DAV resource. A concurrent MOVE of its parent must not
// carry that staging file away, make PUT fail, and expose an abandoned hidden upload afterward.
- (void)testDAVMovingParentWaitsForPutCommitAndCarriesNoStagingFile {
    NSFileManager *const fm = [NSFileManager defaultManager];
    NSString *const dir = MakeTempDirectory();
    NSString *const parentPath = [dir stringByAppendingPathComponent:@"collection"];
    NSString *const sourcePath = [parentPath stringByAppendingPathComponent:@"source.txt"];
    XCTAssertTrue([fm createDirectoryAtPath:parentPath withIntermediateDirectories:NO attributes:nil error:NULL]);
    XCTAssertTrue([UTF8Data(@"original-A") writeToFile:sourcePath atomically:YES]);
    dispatch_semaphore_t const copied = dispatch_semaphore_create(0);
    dispatch_semaphore_t const moveAuthorized = dispatch_semaphore_create(0);
    dispatch_group_t const release = dispatch_group_create();
    dispatch_group_enter(release);
    __block long resumed = -1;
    WSKGatedMutationDAVServer *const server = [[WSKGatedMutationDAVServer alloc] initWithUploadDirectory:dir];
    server.afterPropertyCopy = ^{
        dispatch_semaphore_signal(copied);
        resumed = dispatch_group_wait(release, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)));
    };
    server.mutationAuthorization = ^BOOL(NSString *method, NSString *fromPath, NSString *toPath) {
        dispatch_semaphore_signal(moveAuthorized);
        return YES;
    };
    NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);
    NSUInteger const port = server.port;
    __block NSString *putReply = nil;
    dispatch_group_t const putClient = dispatch_group_create();
    dispatch_group_async(putClient, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        putReply = DAVMetadataPut(port, @"/collection/source.txt", @"replacement-B-before-move", @"");
    });
    long const parked = dispatch_semaphore_wait(copied, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));
    NSArray<NSString *> *const stagedFiles = [fm contentsOfDirectoryAtPath:parentPath error:NULL];
    XCTAssertEqual(stagedFiles.count, (NSUInteger)2, @"the PUT must already own a sibling staging file when MOVE starts");
    __block NSString *moveReply = nil;
    dispatch_group_t const moveClient = dispatch_group_create();
    dispatch_group_async(moveClient, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        moveReply = SendRawRequest(port, @"MOVE /collection HTTP/1.1\r\nHost: localhost\r\nDestination: /moved\r\n\r\n");
    });
    long const authorized = dispatch_semaphore_wait(moveAuthorized, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));
    long const completedBeforeRelease = dispatch_group_wait(moveClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)));
    dispatch_group_leave(release);
    XCTAssertEqual(parked, 0L, @"PUT must have staged its body before MOVE reaches authorization");
    XCTAssertEqual(authorized, 0L, @"MOVE authorization must remain outside the mutation lock");
    XCTAssertNotEqual(completedBeforeRelease, 0L, @"the parent MOVE must wait for its child's PUT commit");
    XCTAssertEqual(dispatch_group_wait(putClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))), 0L);
    XCTAssertEqual(dispatch_group_wait(moveClient, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))), 0L);
    XCTAssertEqual(resumed, 0L);
    XCTAssertTrue(ReplyHasStatus(putReply, 204), @"the staged PUT must commit before its parent moves: %@", putReply);
    XCTAssertTrue(ReplyHasStatus(moveReply, 201), @"%@", moveReply);
    NSString *const movedPath = [dir stringByAppendingPathComponent:@"moved/source.txt"];
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:movedPath], UTF8Data(@"replacement-B-before-move"));
    NSArray<NSString *> *const expectedFiles = @[@"moved", @"moved/source.txt"];
    XCTAssertEqualObjects([[fm subpathsOfDirectoryAtPath:dir error:NULL] sortedArrayUsingSelector:@selector(compare:)], expectedFiles, @"MOVE must carry only the committed resource, never PUT's hidden staging file");
    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// libxml2 parses with XML_PARSE_RECOVER (a settled choice), so a property element whose namespace
// prefix was never declared survives parsing with the prefix baked into its LOCAL NAME — node->name
// is literally "Z:note" and node->ns is NULL. Nothing downstream noticed: the name was stored under
// that key and echoed back as <Z:note/>, with no declaration for Z anywhere in the response.
//
// That is not a cosmetic defect. The response is not XML — a conformant client cannot parse it at
// all — and once such a property is STORED the damage is persistent and spreads: every allprop
// PROPFIND of that resource is unparseable from then on, including the Depth:1 listing of its
// PARENT, so one poisoned file takes out the whole folder's listing. Three paths were affected
// (the PROPPATCH response, the allprop readback, and a PROPFIND naming such a property).
//
// A prefixed name with no declaration is not well-formed XML in the first place — only RECOVER let
// it through — so the request is refused rather than half-honoured.
- (void)testDAVRefusesAPropertyNameWithAnUndeclaredNamespacePrefix {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    XCTAssertTrue([@"data" writeToFile:[dir stringByAppendingPathComponent:@"f.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString * (^send)(NSString *, NSString *) = ^(NSString *method, NSString *body) {
        return SendRawRequest(server.port, [NSString stringWithFormat:@"%@ /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", method, (unsigned long)body.length, body]);
    };
    // Every namespace prefix an element uses must be declared somewhere in the same document.
    // NSXMLParser is NOT the oracle here: it accepts an undeclared prefix even with
    // shouldProcessNamespaces set, so it stays green against the very defect this pins (measured).
    BOOL (^bodyParses)(NSString *) = ^(NSString *reply) {
        NSRange const split = [reply rangeOfString:@"\r\n\r\n"];
        if (split.location == NSNotFound) {
            return NO;
        }
        NSString *const body = [reply substringFromIndex:NSMaxRange(split)];
        NSRegularExpression *const uses = [NSRegularExpression regularExpressionWithPattern:@"</?([A-Za-z_][A-Za-z0-9_.-]*):" options:0 error:NULL];

        for (NSTextCheckingResult *match in [uses matchesInString:body options:0 range:NSMakeRange(0, body.length)]) {
            NSString *const prefix = [body substringWithRange:[match rangeAtIndex:1]];
            NSString *const declaration = [NSString stringWithFormat:@"xmlns:%@=", prefix];

            if (![body containsString:declaration]) {
                return NO;  // An element names a prefix the document never declares: not XML.
            }
        }

        return YES;
    };

    // Storing one must be refused outright, not stored and reported as applied.
    NSString *stored = send(@"PROPPATCH", @"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\"><D:set><D:prop><Z:note>v</Z:note></D:prop></D:set></D:propertyupdate>");
    XCTAssertTrue([stored hasPrefix:@"HTTP/1.1 400"], @"a property name with an undeclared prefix must be refused: %@", [stored substringToIndex:MIN((NSUInteger)40, stored.length)]);

    // Nothing was stored, so an ordinary listing stays parseable — the property that matters most,
    // because this is the one that used to spread to the parent directory.
    NSString *readback = SendRawRequest(server.port, @"PROPFIND /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue(bodyParses(readback), @"allprop PROPFIND is not well-formed XML after the refusal: %@", readback);
    XCTAssertFalse([readback containsString:@"Z:note"], @"the refused property was stored anyway: %@", readback);

    NSString *listing = SendRawRequest(server.port, @"PROPFIND / HTTP/1.1\r\nHost: localhost\r\nDepth: 1\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue(bodyParses(listing), @"the parent listing is not well-formed XML: %@", listing);

    // Asking for one in a PROPFIND is the same malformed name in the same position.
    NSString *asked = send(@"PROPFIND", @"<?xml version=\"1.0\"?><D:propfind xmlns:D=\"DAV:\"><D:prop><Q:thing/></D:prop></D:propfind>");
    XCTAssertTrue([asked hasPrefix:@"HTTP/1.1 400"], @"asking for an undeclared-prefix property must be refused: %@", [asked substringToIndex:MIN((NSUInteger)40, asked.length)]);

    // What must keep working: a properly DECLARED foreign namespace, which is the ordinary case.
    NSString *declared = send(@"PROPPATCH", @"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\" xmlns:Z=\"urn:example\"><D:set><D:prop><Z:note>v</Z:note></D:prop></D:set></D:propertyupdate>");
    XCTAssertTrue([declared containsString:@"200 OK"], @"a declared foreign namespace must still store: %@", declared);
    XCTAssertTrue(bodyParses(declared), @"the PROPPATCH response is not well-formed XML: %@", declared);

    NSString *declaredBack = SendRawRequest(server.port, @"PROPFIND /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue(bodyParses(declaredBack), @"the readback of a declared property is not well-formed: %@", declaredBack);
    XCTAssertTrue([declaredBack containsString:@"urn:example"], @"the stored property lost its namespace: %@", declaredBack);

    // A property in NO namespace at all carries no prefix and stays representable.
    NSString *bare = send(@"PROPPATCH", @"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\"><D:set><D:prop><plain>v</plain></D:prop></D:set></D:propertyupdate>");
    XCTAssertTrue([bare containsString:@"200 OK"], @"a no-namespace property must still store: %@", bare);
    XCTAssertTrue(bodyParses(bare), @"the no-namespace response is not well-formed XML: %@", bare);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// The sibling of the undeclared-prefix defect above, one field over: that one validated the LOCAL
// NAME, this one is the NAMESPACE URI. A dead property is keyed "{href}localname" and read back by
// splitting at the FIRST "}", so a namespace URI that itself contains "}" splits in the wrong
// place: xmlns:Z="urn:a}b" stores {urn:a}b}note and is emitted as <W:b}note xmlns:W="urn:a"/>.
// The prefix IS declared, so the previous test's oracle passes it — but "b}note" is not a legal
// XML name, so the document is not well-formed, and being stored in an xattr the damage is
// persistent and takes the PARENT directory's Depth:1 listing with it. Recurring shapes 2 (a class
// closed at only some of the sites it applies to) and 13 (storing what cannot be read back).
//
// The second half is a round trip that libxml2 quietly breaks: it escapes "&" to "&#38;" inside
// ns->href and nothing else does (measured across &, <, >, ", ', tab and newline), so a namespace
// containing an ampersand was stored mangled and echoed back as "urn:a&amp;#38;b" — well-formed,
// but not the namespace the client asked for, so the property it stored can never be named again.
- (void)testDAVRefusesAPropertyNamespaceThatCannotBeWrittenBack {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *path = [dir stringByAppendingPathComponent:@"f.txt"];
    XCTAssertTrue([@"data" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString * (^send)(NSString *, NSString *, NSString *) = ^(NSString *method, NSString *target, NSString *body) {
        return SendRawRequest(server.port, [NSString stringWithFormat:@"%@ %@ HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", method, target, (unsigned long)body.length, body]);
    };
    // An element NAME cannot be escaped into legality, so the previous test's prefix-declaration
    // rule cannot see this defect: parse the body properly. Proven sensitive by running every
    // assertion here against the unfixed source first.
    BOOL (^bodyIsXML)(NSString *) = ^(NSString *reply) {
        NSRange const split = [reply rangeOfString:@"\r\n\r\n"];
        if (split.location == NSNotFound) {
            return NO;
        }
        NSData *const body = [[reply substringFromIndex:NSMaxRange(split)] dataUsingEncoding:NSUTF8StringEncoding];
        NSXMLParser *const parser = [[NSXMLParser alloc] initWithData:body];
        parser.shouldProcessNamespaces = YES;
        return [parser parse];
    };

    // Storing one must be refused, not stored and reported as applied.
    NSString *const poison = @"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\" xmlns:Z=\"urn:a}b\"><D:set><D:prop><Z:note>v</Z:note></D:prop></D:set></D:propertyupdate>";
    NSString *stored = send(@"PROPPATCH", @"/f.txt", poison);
    XCTAssertTrue([stored hasPrefix:@"HTTP/1.1 400"], @"a namespace URI containing \"}\" must be refused: %@", [stored substringToIndex:MIN((NSUInteger)40, stored.length)]);

    NSString *readback = SendRawRequest(server.port, @"PROPFIND /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue(bodyIsXML(readback), @"allprop PROPFIND is not well-formed XML after the refusal: %@", readback);

    NSString *listing = SendRawRequest(server.port, @"PROPFIND / HTTP/1.1\r\nHost: localhost\r\nDepth: 1\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue(bodyIsXML(listing), @"the parent listing is not well-formed XML: %@", listing);

    // Both parsers must judge it alike, or the one that does not becomes the way in.
    NSString *asked = send(@"PROPFIND", @"/f.txt", @"<?xml version=\"1.0\"?><D:propfind xmlns:D=\"DAV:\" xmlns:Z=\"urn:a}b\"><D:prop><Z:note/></D:prop></D:propfind>");
    XCTAssertTrue([asked hasPrefix:@"HTTP/1.1 400"], @"asking for a property in such a namespace must be refused: %@", [asked substringToIndex:MIN((NSUInteger)40, asked.length)]);

    // A store poisoned by an OLDER build must heal rather than stay unreadable: the key is skipped
    // when writing the response, so one property is lost instead of the whole listing.
    // Keys an OLDER build could have written, each of which the derived-name check has to catch.
    // The last two came from re-fuzzing the property functions: "{" is no more a legal XML name
    // character than ":" or "}" and the blacklist did not have it, and a NUL made -UTF8String
    // validate a PREFIX while the whole string was emitted — the truncation class, seventh
    // recurrence, in a validator written the day before.
    NSString *const withNUL = [NSString stringWithFormat:@"{urn:ok}na%Cme", (unichar)0];
    NSDictionary *const legacy = @{@"{urn:a}b}note": @"v", @"{urn:ok}fine": @"w", @"{urn:a}b{c": @"x", withNUL: @"y"};
    NSData *const plist = [NSPropertyListSerialization dataWithPropertyList:legacy format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    XCTAssertEqual(setxattr([path fileSystemRepresentation], "com.webserverkit.dav.deadproperties", plist.bytes, plist.length, 0, 0), 0);

    NSString *healed = SendRawRequest(server.port, @"PROPFIND /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue(bodyIsXML(healed), @"a store poisoned by an older build must not make the response unparseable: %@", healed);
    XCTAssertTrue([healed containsString:@"urn:ok"], @"the readable properties beside it must still be published: %@", healed);

    NSString *healedListing = SendRawRequest(server.port, @"PROPFIND / HTTP/1.1\r\nHost: localhost\r\nDepth: 1\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue(bodyIsXML(healedListing), @"the parent listing must survive a legacy poisoned entry: %@", healedListing);
    XCTAssertEqual(removexattr([path fileSystemRepresentation], "com.webserverkit.dav.deadproperties", 0), 0);

    // A namespace carrying an ampersand is ordinary and legal; it must come back as it went in.
    NSString *amp = send(@"PROPPATCH", @"/f.txt", @"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\" xmlns:Z=\"urn:a&amp;b\"><D:set><D:prop><Z:note>v</Z:note></D:prop></D:set></D:propertyupdate>");
    XCTAssertTrue([amp containsString:@"200 OK"], @"a namespace containing \"&\" must still store: %@", amp);

    NSString *ampBack = SendRawRequest(server.port, @"PROPFIND /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue(bodyIsXML(ampBack), @"the readback is not well-formed XML: %@", ampBack);
    XCTAssertTrue([ampBack containsString:@"xmlns:W=\"urn:a&amp;b\""], @"the namespace did not round-trip: %@", ampBack);
    XCTAssertFalse([ampBack containsString:@"&amp;#38;"], @"libxml2's escaped ampersand was published verbatim: %@", ampBack);

    // "{" was accepted when this test was written, on the reasoning that only "}" breaks the KEY
    // encoding. That reasoning was right and the conclusion wrong: RFC 3986 excludes "{" from a URI
    // and NSXMLDocument refuses the whole 207 because of it, so it is refused now too — see
    // testDAVRefusesAPropertyNamespaceThatIsNotAValidURI.
    NSString *brace = send(@"PROPPATCH", @"/f.txt", @"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\" xmlns:Z=\"urn:a{b\"><D:set><D:prop><Z:kept>v</Z:kept></D:prop></D:set></D:propertyupdate>");
    XCTAssertTrue([brace hasPrefix:@"HTTP/1.1 400"], @"a namespace excluded from a URI must be refused: %@", [brace substringToIndex:MIN((NSUInteger)40, brace.length)]);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// Honouring Range and ADVERTISING it are two different promises. This surface has always honoured
// it, but said nothing, so a client that decides whether to even ATTEMPT a resume by looking for
// Accept-Ranges — which is what the header is for (RFC 9110 §14.3) — restarts a multi-hundred-MB
// build from zero instead. Only the base-path handler advertised; DAV GET and the uploader's
// download surfaces did not. The plain GET matters most: that is the response a client sees BEFORE
// it has any reason to send a Range.
- (void)testDAVGetAdvertisesByteRangeSupport {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    XCTAssertTrue([@"0123456789" writeToFile:[dir stringByAppendingPathComponent:@"f.bin"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *plain = SendRawRequest(server.port, @"GET /f.bin HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertTrue([plain hasPrefix:@"HTTP/1.1 200"], @"%@", [plain substringToIndex:MIN((NSUInteger)40, plain.length)]);
    XCTAssertTrue([plain rangeOfString:@"Accept-Ranges: bytes" options:NSCaseInsensitiveSearch].location != NSNotFound,
                  @"a plain DAV GET must advertise range support — that is when a client decides whether resume is possible: %@",
                  plain);

    // The ranged and unsatisfiable answers advertise too, matching the base-path handler.
    NSString *ranged = SendRawRequest(server.port, @"GET /f.bin HTTP/1.1\r\nHost: localhost\r\nRange: bytes=2-5\r\n\r\n");
    XCTAssertTrue([ranged hasPrefix:@"HTTP/1.1 206"], @"%@", [ranged substringToIndex:MIN((NSUInteger)40, ranged.length)]);
    XCTAssertTrue([ranged rangeOfString:@"Accept-Ranges: bytes" options:NSCaseInsensitiveSearch].location != NSNotFound, @"the 206 must advertise too: %@", ranged);

    NSString *unsatisfiable = SendRawRequest(server.port, @"GET /f.bin HTTP/1.1\r\nHost: localhost\r\nRange: bytes=999-\r\n\r\n");
    XCTAssertTrue([unsatisfiable hasPrefix:@"HTTP/1.1 416"], @"%@", [unsatisfiable substringToIndex:MIN((NSUInteger)40, unsatisfiable.length)]);
    XCTAssertTrue([unsatisfiable rangeOfString:@"Accept-Ranges: bytes" options:NSCaseInsensitiveSearch].location != NSNotFound, @"the 416 must advertise too: %@", unsatisfiable);

    // Ranges still WORK — the point is the advertisement, not a behaviour change.
    XCTAssertTrue([ranged hasSuffix:@"2345"], @"the ranged body must still be the requested bytes: %@", ranged);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// A DELETE of a collection must be one observable event: either the collection is gone and the
// client is told 204, or nothing was touched and the client is told why. -removeItemAtPath: cannot
// promise that — it deletes as it WALKS, so a member another client creates after
// WSKFirstUnremovableItemAtPath has vetted the tree, and before the walk reaches its directory,
// makes rmdir(2) answer ENOTEMPTY and abandons the walk keeping everything already destroyed.
//
// Measured on the wire before the fix: a PUT into an 800-member collection ~45 ms into its DELETE
// left 161 members and answered 500, with Foundation reporting ENOTEMPTY as "you don't have
// permission to access it" (NSFileWriteNoPermissionError 513) — a diagnostic that sends the
// operator to audit file modes. Both servers share the walk, so both shared the window.
//
// The removability walk is a snapshot, and a snapshot cannot close a window against a concurrent
// writer; renaming the tree aside first can, because afterwards no path the server serves leads
// into it. Recurring shapes 6 and 7, inside the guard built to prevent exactly this.
- (void)testDAVDeleteOfACollectionIsAtomicAgainstAConcurrentWriter {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *collection = [dir stringByAppendingPathComponent:@"big"];
    NSString *subdirectory = [collection stringByAppendingPathComponent:@"sub"];
    XCTAssertTrue([fm createDirectoryAtPath:subdirectory withIntermediateDirectories:YES attributes:nil error:NULL]);

    NSUInteger const kMembers = 400;
    for (NSUInteger i = 0; i < kMembers; i++) {
        NSString *name = [NSString stringWithFormat:@"m%03lu.txt", (unsigned long)i];
        XCTAssertTrue([@"member" writeToFile:[collection stringByAppendingPathComponent:name] atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
        XCTAssertTrue([@"member" writeToFile:[subdirectory stringByAppendingPathComponent:name] atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
    }

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    // A second client writing into the collection for as long as the DELETE runs. Writing straight
    // to the filesystem rather than through the server keeps the test about the removal, not about
    // which of two requests wins; the window it opens is the same one a racing PUT opens.
    __block BOOL finished = NO;
    NSLock *const lock = [[NSLock alloc] init];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        for (NSUInteger i = 0;; i++) {
            [lock lock];
            BOOL const done = finished;
            [lock unlock];
            if (done) {
                break;
            }
            NSString *name = [NSString stringWithFormat:@"late%04lu.txt", (unsigned long)i];
            [@"late" writeToFile:[subdirectory stringByAppendingPathComponent:name] atomically:NO encoding:NSUTF8StringEncoding error:NULL];
            usleep(200);  // Paced: an unpaced writer starves the server on a loaded machine and the
                          // request never completes, which failed this test twice in CI-like
                          // conditions while passing 3/3 quiet. The race is unchanged — a member
                          // still lands inside the walk — it just no longer monopolises a core.
        }
    });

    NSString *reply = SendRawRequest(server.port, @"DELETE /big HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n");
    [lock lock];
    finished = YES;
    [lock unlock];

    NSString *const status = [reply substringToIndex:MIN((NSUInteger)40, reply.length)];
    XCTAssertTrue([reply hasPrefix:@"HTTP/1.1 204"], @"a raced DELETE must still succeed, not report a server fault: %@", status);
    XCTAssertFalse([fm fileExistsAtPath:collection], @"the collection survived a 2xx DELETE");

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// The same window, the same walk, the other server — and the uploader's _fileOperationLock cannot
// help, because the racing writer is the WebDAV server on the same folder: the two-server-one-
// folder composition this library recommends. Swept together because a class closed at only some
// of its sites is this project's most-repeated defect shape.
- (void)testUploaderDeleteOfADirectoryIsAtomicAgainstAConcurrentWriter {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString *collection = [dir stringByAppendingPathComponent:@"big"];
    NSString *subdirectory = [collection stringByAppendingPathComponent:@"sub"];
    XCTAssertTrue([fm createDirectoryAtPath:subdirectory withIntermediateDirectories:YES attributes:nil error:NULL]);

    for (NSUInteger i = 0; i < 400; i++) {
        NSString *name = [NSString stringWithFormat:@"m%03lu.txt", (unsigned long)i];
        [@"member" writeToFile:[collection stringByAppendingPathComponent:name] atomically:NO encoding:NSUTF8StringEncoding error:NULL];
        [@"member" writeToFile:[subdirectory stringByAppendingPathComponent:name] atomically:NO encoding:NSUTF8StringEncoding error:NULL];
    }

    WSKWebUploader *server = [[WSKWebUploader alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    __block BOOL finished = NO;
    NSLock *const lock = [[NSLock alloc] init];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        for (NSUInteger i = 0;; i++) {
            [lock lock];
            BOOL const done = finished;
            [lock unlock];
            if (done) {
                break;
            }
            NSString *name = [NSString stringWithFormat:@"late%04lu.txt", (unsigned long)i];
            [@"late" writeToFile:[subdirectory stringByAppendingPathComponent:name] atomically:NO encoding:NSUTF8StringEncoding error:NULL];
            usleep(200);  // Paced: an unpaced writer starves the server on a loaded machine and the
                          // request never completes, which failed this test twice in CI-like
                          // conditions while passing 3/3 quiet. The race is unchanged — a member
                          // still lands inside the walk — it just no longer monopolises a core.
        }
    });

    NSString *const body = @"path=%2Fbig";
    NSString *request = [NSString stringWithFormat:@"POST /delete HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)body.length, body];
    NSString *reply = SendRawRequest(server.port, request);
    [lock lock];
    finished = YES;
    [lock unlock];

    NSString *const status = [reply substringToIndex:MIN((NSUInteger)40, reply.length)];
    XCTAssertTrue([reply hasPrefix:@"HTTP/1.1 200"], @"a raced delete must still succeed, not report a server fault: %@", status);
    XCTAssertFalse([fm fileExistsAtPath:collection], @"the directory survived a successful delete");

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// Losing a race is not a server fault. Two clients deleting the same resource, or a DELETE whose
// target another client removed first, answered 500 — which tells the client to retry something
// that can never succeed, and blames the server for a race it did not cause. 404 is the honest
// answer, and is what a DELETE of a resource that is simply absent already gets.
- (void)testDAVDeleteOfAVanishedResourceIsNotAServerFault {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    // Deleting the same file from many connections at once: exactly one may claim to have removed
    // it, and none may answer 5xx.
    NSUInteger fiveHundreds = 0;
    for (NSUInteger round = 0; round < 12; round++) {
        NSString *path = [dir stringByAppendingPathComponent:@"raced.txt"];
        XCTAssertTrue([@"data" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

        NSMutableArray<NSString *> *replies = [NSMutableArray array];
        NSLock *const lock = [[NSLock alloc] init];
        dispatch_group_t group = dispatch_group_create();
        for (NSUInteger i = 0; i < 4; i++) {
            dispatch_group_async(group, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                NSString *reply = SendRawRequest(server.port, @"DELETE /raced.txt HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n");
                NSString *const recorded = (reply != nil) ? reply : @"";
                [lock lock];
                [replies addObject:recorded];
                [lock unlock];
            });
        }
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);

        for (NSString *reply in replies) {
            if ([reply hasPrefix:@"HTTP/1.1 5"]) {
                fiveHundreds++;
            }
        }
        XCTAssertFalse([fm fileExistsAtPath:path], @"the file survived four concurrent DELETEs");
    }

    XCTAssertEqual(fiveHundreds, (NSUInteger)0, @"a DELETE that lost a race answered 5xx instead of 404");

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// The sibling of the "}" refusal above, and the same lesson as the one before it: that fix asked
// only whether the LOCAL NAME could be written back, this one asks it of the NAMESPACE, and the
// first version of THIS check asked only about "}" — so a namespace URI containing a space was
// still stored and published.
//
// The blast radius is a real client, not a purist's reading. Measured over 19 spellings against a
// live server: NSXMLDocument — what a Cocoa client parses a 207 with — REFUSES the entire document
// for a namespace containing a space, tab, newline, NBSP, ">", "%", "^", "`", "{", "|", "\" or any
// non-ASCII character, so one such property makes the resource's allprop AND its parent's Depth:1
// listing unreadable to that client while it exists. NSXMLParser, WebDAVFS, neon and rclone all
// tolerate it, which is why nothing noticed.
//
// The rule is not "no whitespace" — that was the shape the finding was first written in, and it
// covers six of the twelve breaking spellings. A namespace name is required to be a URI reference,
// so the honest question is whether it IS one, and libxml2's own xmlParseURI answers exactly that.
// Measured against the Cocoa oracle on all 19: they agree on 17, and the two where xmlParseURI is
// stricter ("<" and a bare quote) are characters RFC 3986 excludes anyway.
- (void)testDAVRefusesAPropertyNamespaceThatIsNotAValidURI {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    XCTAssertTrue([@"data" writeToFile:[dir stringByAppendingPathComponent:@"f.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString * (^propPatch)(NSString *) = ^(NSString *namespaceHref) {
        NSString *const body = [NSString stringWithFormat:@"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\" xmlns:Z=\"%@\"><D:set><D:prop><Z:note>v</Z:note></D:prop></D:set></D:propertyupdate>", namespaceHref];
        return SendRawRequest(server.port, [NSString stringWithFormat:@"PROPPATCH /f.txt HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)body.length, body]);
    };
    // The oracle a Cocoa client actually uses. NSXMLParser is NOT usable here: it tolerates every
    // one of these, which is how the class stayed open through the previous fix.
    BOOL (^bodyParsesAsCocoaXML)(NSString *) = ^(NSString *reply) {
        NSRange const split = [reply rangeOfString:@"\r\n\r\n"];
        if (split.location == NSNotFound) {
            return NO;
        }
        NSData *const body = [[reply substringFromIndex:NSMaxRange(split)] dataUsingEncoding:NSUTF8StringEncoding];
        return (BOOL)([[NSXMLDocument alloc] initWithData:body options:0 error:NULL] != nil);
    };

    NSArray<NSString *> *const refused = @[@"urn:a b", @"urn:a\tb", @"urn:a\nb", @" urn:a", @"urn:a ", @"urn:a b", @"urn:a>b", @"urn:a%b", @"urn:a^b", @"urn:a`b", @"urn:a{b", @"urn:a|b", @"urn:a\\b", @"urn:café"];
    for (NSString *href in refused) {
        NSString *reply = propPatch(href);
        NSString *const status = [reply substringToIndex:MIN((NSUInteger)40, reply.length)];
        XCTAssertTrue([reply hasPrefix:@"HTTP/1.1 400"], @"namespace \"%@\" is not a URI and must be refused: %@", href, status);
    }

    // Nothing was stored, so both listings stay readable to the client that would have choked.
    NSString *readback = SendRawRequest(server.port, @"PROPFIND /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue(bodyParsesAsCocoaXML(readback), @"NSXMLDocument cannot parse the resource's allprop: %@", readback);

    NSString *listing = SendRawRequest(server.port, @"PROPFIND / HTTP/1.1\r\nHost: localhost\r\nDepth: 1\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue(bodyParsesAsCocoaXML(listing), @"NSXMLDocument cannot parse the parent listing: %@", listing);

    // What must keep working — the ordinary shapes, including the two the previous fix pinned.
    NSArray<NSString *> *const accepted = @[@"urn:example", @"urn:a&amp;b", @"http://x/?a=1&amp;b=2", @"http://example.com/ns/", @"urn:a'b"];
    for (NSString *href in accepted) {
        NSString *reply = propPatch(href);
        XCTAssertTrue([reply containsString:@"200 OK"], @"namespace \"%@\" is a valid URI and must still store: %@", href, [reply substringToIndex:MIN((NSUInteger)40, reply.length)]);
    }

    NSString *acceptedBack = SendRawRequest(server.port, @"PROPFIND /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Length: 0\r\n\r\n");
    XCTAssertTrue(bodyParsesAsCocoaXML(acceptedBack), @"the stored valid namespaces broke the readback: %@", acceptedBack);
    XCTAssertTrue([acceptedBack containsString:@"urn:a&amp;b"], @"the ampersand round trip regressed: %@", acceptedBack);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// DELETE was taught that a dangling alias exists; MOVE and COPY were not, so the same name stayed
// wedged for every other verb. Both existence tests in performCOPY:isMove: used -fileExistsAtPath:,
// which follows the final link, so a link whose target is gone read as absent: MOVE and COPY of it
// answered 404, and MOVE ONTO it answered 403 (renamex_np EEXIST) with Overwrite: T and 403 rather
// than 412 without. A dangling alias is the ordinary end state of publish-by-symlink — replace the
// build and the alias outlives it — and it is invisible in listings, so a client cannot tell why.
- (void)testDAVMoveAndCopyTreatADanglingAliasAsTheEntryItIs {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    NSString * (^dangling)(NSString *) = ^(NSString *name) {
        NSString *target = [dir stringByAppendingPathComponent:@"gone.bin"];
        [@"build" writeToFile:target atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        NSString *link = [dir stringByAppendingPathComponent:name];
        [fm removeItemAtPath:link error:NULL];
        XCTAssertTrue([fm createSymbolicLinkAtPath:link withDestinationPath:@"gone.bin" error:NULL]);
        [fm removeItemAtPath:target error:NULL];
        return link;
    };

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString * (^send)(NSString *, NSString *, NSString *, NSString *) = ^(NSString *method, NSString *target, NSString *destination, NSString *extra) {
        NSString *request = [NSString stringWithFormat:@"%@ %@ HTTP/1.1\r\nHost: localhost\r\nDestination: http://localhost/%@\r\n%@Content-Length: 0\r\n\r\n", method, target, destination, extra];
        return SendRawRequest(server.port, request);
    };

    // Moving the alias somewhere else: it exists, so this is a rename of the link itself.
    NSString *link = dangling(@"latest");
    NSString *moved = send(@"MOVE", @"/latest", @"moved", @"Overwrite: T\r\n");
    XCTAssertTrue([moved hasPrefix:@"HTTP/1.1 2"], @"moving a dangling alias must succeed: %@", [moved substringToIndex:MIN((NSUInteger)40, moved.length)]);
    XCTAssertFalse([fm fileExistsAtPath:link], @"the alias was left behind");
    NSString *movedLink = [dir stringByAppendingPathComponent:@"moved"];
    XCTAssertNotNil([fm destinationOfSymbolicLinkAtPath:movedLink error:NULL], @"the destination must be the link, not its target");
    [fm removeItemAtPath:movedLink error:NULL];

    // Copying it likewise yields a link, never the vanished target's bytes.
    link = dangling(@"latest");
    NSString *copied = send(@"COPY", @"/latest", @"copy", @"Overwrite: T\r\n");
    XCTAssertTrue([copied hasPrefix:@"HTTP/1.1 2"], @"copying a dangling alias must succeed: %@", [copied substringToIndex:MIN((NSUInteger)40, copied.length)]);
    XCTAssertNotNil([fm destinationOfSymbolicLinkAtPath:[dir stringByAppendingPathComponent:@"copy"] error:NULL], @"COPY produced something other than a link");
    [fm removeItemAtPath:[dir stringByAppendingPathComponent:@"copy"] error:NULL];

    // Publishing over it: the whole point of the pattern. Without Overwrite the destination
    // EXISTS, so 412 is owed — not the 403 that renamex_np's EEXIST used to produce.
    link = dangling(@"latest");
    [@"new build" writeToFile:[dir stringByAppendingPathComponent:@"new.bin"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    NSString *refused = send(@"MOVE", @"/new.bin", @"latest", @"");
    XCTAssertTrue([refused hasPrefix:@"HTTP/1.1 412"], @"MOVE onto an existing dangling alias without Overwrite must be 412: %@", [refused substringToIndex:MIN((NSUInteger)40, refused.length)]);

    NSString *replaced = send(@"MOVE", @"/new.bin", @"latest", @"Overwrite: T\r\n");
    XCTAssertTrue([replaced hasPrefix:@"HTTP/1.1 2"], @"MOVE onto a dangling alias with Overwrite: T must replace it: %@", [replaced substringToIndex:MIN((NSUInteger)40, replaced.length)]);
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:link encoding:NSUTF8StringEncoding error:NULL], @"new build", @"the alias was not replaced by the new build");

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// PROPPATCH is a read-modify-write of one xattr plist: read at the top, merged, written at the
// bottom. Nothing serialised it, so two clients patching the same resource both answered 200 and
// one write vanished — 198 of 200 lost when measured against a live server, which is what a Finder
// and a phone touching the same folder look like. The lock is per server; PROPPATCH is rare and a
// per-path table would be more machinery than the problem is worth.
- (void)testDAVConcurrentPropPatchesDoNotLoseUpdates {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    XCTAssertTrue([@"data" writeToFile:[dir stringByAppendingPathComponent:@"f.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSUInteger const kPatches = 60;
    __block NSUInteger accepted = 0;
    NSLock *const lock = [[NSLock alloc] init];
    dispatch_apply(kPatches, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^(size_t i) {
        @autoreleasepool {
            NSString *body = [NSString stringWithFormat:@"<?xml version=\"1.0\"?><D:propertyupdate xmlns:D=\"DAV:\" xmlns:Z=\"urn:t\"><D:set><D:prop><Z:p%zu>v</Z:p%zu></D:prop></D:set></D:propertyupdate>", i, i];
            NSString *request = [NSString stringWithFormat:@"PROPPATCH /f.txt HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)body.length, body];
            NSString *reply = SendRawRequest(server.port, request);
            if ([reply hasPrefix:@"HTTP/1.1 207"]) {
                [lock lock];
                accepted += 1;
                [lock unlock];
            }
        }
    });

    // Every property the server said it stored must be readable back.
    NSString *readback = SendRawRequest(server.port, @"PROPFIND /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nContent-Length: 0\r\n\r\n");
    NSUInteger stored = 0;
    for (NSUInteger i = 0; i < kPatches; i++) {
        NSString *name = [NSString stringWithFormat:@":p%lu>", (unsigned long)i];
        if ([readback containsString:name]) {
            stored += 1;
        }
    }

    [server stop];
    [fm removeItemAtPath:dir error:NULL];

    XCTAssertEqual(accepted, kPatches, @"only %lu of %lu PROPPATCHes were accepted", (unsigned long)accepted, (unsigned long)kPatches);
    XCTAssertEqual(stored, accepted, @"the server reported %lu stored properties but only %lu survived: concurrent patches are losing writes", (unsigned long)accepted, (unsigned long)stored);
}


- (void)testDAVStrictPropertyUpdatesRetainMarkupAndIgnoreExtensions {
    NSString *const dir = MakeTempDirectory();
    NSString *const path = [dir stringByAppendingPathComponent:@"f.txt"];
    WSKWebDAVServer *const server = [self _davMetadataServerAtDirectory:dir];
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/f.txt", @"first", @""), 201));
    NSString *const instructions = @"<D:set xml:lang=\"fr\"><D:prop><X:note kind=\"book\">before <X:b xml:lang=\"de\">Grün &amp; Blau</X:b> after</X:note></D:prop></D:set>"
                                   "<X:set><D:prop><X:foreign>ignored</X:foreign></D:prop></X:set>";
    XCTAssertTrue([DAVMetadataPatch(server.port, instructions, @"") containsString:@"200 OK"]);
    NSData *const original = DAVDeadPropertyBytes(path);
    XCTAssertNotNil(original);
    NSString *const reply = DAVPropertyFind(server.port, @"/f.txt", 0, @"<D:prop xmlns:X=\"urn:put-metadata\"><X:note/><X:note/><X:missing/><X:missing/></D:prop>");
    NSString *const xml = [reply componentsSeparatedByString:@"\r\n\r\n"].lastObject;
    NSXMLDocument *const document = [[NSXMLDocument alloc] initWithXMLString:xml options:0 error:NULL];
    XCTAssertNotNil(document);
    NSXMLNode *const resource = DAVDirectChildren(document.rootElement, @"response").firstObject;
    NSArray *const groups = DAVDirectChildren(resource, @"propstat");
    NSXMLElement *const available = (NSXMLElement *)DAVDirectChildren(groups.firstObject, @"prop").firstObject;
    NSXMLElement *const missing = (NSXMLElement *)DAVDirectChildren(groups.lastObject, @"prop").firstObject;
    NSArray<NSXMLElement *> *const notes = [available elementsForLocalName:@"note" URI:@"urn:put-metadata"];
    XCTAssertEqual(notes.count, 1U, @"%@", xml);
    XCTAssertEqual([missing elementsForLocalName:@"missing" URI:@"urn:put-metadata"].count, 1U);
    NSXMLElement *const note = notes.firstObject;
    XCTAssertEqualObjects([note attributeForName:@"kind"].stringValue, @"book");
    XCTAssertEqualObjects([note attributeForName:@"xml:lang"].stringValue, @"fr");
    XCTAssertEqualObjects(note.stringValue, @"before Grün & Blau after");
    XCTAssertEqualObjects([note elementsForLocalName:@"b" URI:@"urn:put-metadata"].firstObject.stringValue, @"Grün & Blau");
    XCTAssertFalse([DAVMetadataFind(server.port) containsString:@"ignored"]);

    NSArray *const invalid = @[
        @"<D:propertyupdate xmlns:D=\"DAV:\"><D:set><D:prop><note>lost</note></D:prop></D:set>",
        @"<propertyupdate xmlns=\"urn:other\"><set><prop><note/></prop></set></propertyupdate>",
        @"<D:propertyupdate xmlns:D=\"DAV:\"><D:set><prop><note/></prop></D:set></D:propertyupdate>",
        @"<D:propertyupdate xmlns:D=\"DAV:\"><D:set><D:prop><note><X:bad/></note></D:prop></D:set></D:propertyupdate>"
    ];
    for (NSString *body in invalid) {
        NSString *const request = [NSString stringWithFormat:@"PROPPATCH /f.txt HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/xml\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)UTF8Data(body).length, body];
        XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, request), 400));
        XCTAssertEqualObjects(DAVDeadPropertyBytes(path), original);
    }
    [server stop];
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
}

- (void)testDAVUnreadableMetadataSurvivesProppatch {
    NSString *const dir = MakeTempDirectory();
    NSString *const path = [dir stringByAppendingPathComponent:@"f.txt"];
    WSKWebDAVServer *const server = [self _davMetadataServerAtDirectory:dir];
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/f.txt", @"first", @""), 201));
    NSData *(^plist)(NSDictionary *) = ^NSData *(NSDictionary *dictionary) {
        return [NSPropertyListSerialization dataWithPropertyList:dictionary format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    };
    NSArray *const corrupt = @[[NSData data], UTF8Data(@"opaque"), plist(@{@"note": @42}), plist(@{@"note": UTF8Data(@"<other/>")}), (NSData * _Nonnull)[NSMutableData dataWithLength:65537]];
    for (NSData *bytes in corrupt) {
        XCTAssertEqual(setxattr(path.fileSystemRepresentation, "com.webserverkit.dav.deadproperties", bytes.bytes, bytes.length, 0, 0), 0);
        NSString *const reply = DAVMetadataPatch(server.port, @"<D:set><D:prop><X:name>new</X:name></D:prop></D:set>", @"");
        XCTAssertTrue(ReplyHasStatus(reply, 500), @"%@", reply);
        XCTAssertEqualObjects(DAVDeadPropertyBytes(path), bytes);
        XCTAssertTrue(ReplyHasStatus(DAVMetadataFind(server.port), 207));
    }
    [server stop];
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
}

- (void)testDAVDepthZeroSkipsMembersAndDepthOneBoundsExpandedListing {
    NSFileManager *const files = NSFileManager.defaultManager;
    NSString *const dir = MakeTempDirectory();
    WSKWebDAVServer *const server = [self _davMetadataServerAtDirectory:dir];
    NSString *const folder = [dir stringByAppendingPathComponent:@"folder"];
    NSString *const path = [folder stringByAppendingPathComponent:@"entry"];
    XCTAssertTrue([UTF8Data(@"data") writeToFile:path atomically:YES]);
    // Link the same metadata into many entries. Only the expanded listing
    // exceeds the budget. A single resource and a names-only listing fit.
    NSString *const large = [@"<note>" stringByPaddingToLength:62000 withString:@"x" startingAtIndex:0];
    NSData *const plist = [NSPropertyListSerialization dataWithPropertyList:@{@"note": UTF8Data([large stringByAppendingString:@"</note>"])} format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    XCTAssertEqual(setxattr(path.fileSystemRepresentation, "com.webserverkit.dav.deadproperties", plist.bytes, plist.length, 0, 0), 0);
    for (NSUInteger index = 0; index < 140; index++) {
        NSString *const name = [NSString stringWithFormat:@"item-%lu", (unsigned long)index];
        XCTAssertTrue([files linkItemAtPath:path toPath:[folder stringByAppendingPathComponent:name] error:NULL]);
    }
    XCTAssertTrue(ReplyHasStatus(DAVPropertyFind(server.port, @"/folder", 1, @"<D:allprop/>"), 507));
    XCTAssertTrue(ReplyHasStatus(DAVPropertyFind(server.port, @"/folder", 1, @"<D:propname/>"), 207));
    XCTAssertTrue([files setAttributes:@{NSFilePosixPermissions: @0111} ofItemAtPath:folder error:NULL]);
    NSString *const shallow = DAVPropertyFind(server.port, @"/folder", 0, @"<D:allprop/>");
    XCTAssertTrue(ReplyHasStatus(shallow, 207));
    XCTAssertFalse([shallow containsString:@"item-0"]);
    XCTAssertTrue([files setAttributes:@{NSFilePosixPermissions: @0700} ofItemAtPath:folder error:NULL]);
    [server stop];
    [files removeItemAtPath:dir error:NULL];
}

- (void)testDAVWriteHeadersBeforeMutation {
    NSString *const dir = MakeTempDirectory();
    WSKWebDAVServer *const server = [self _davMetadataServerAtDirectory:dir];
    NSFileManager *const files = NSFileManager.defaultManager;
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"MKCOL /new HTTP/1.1\r\nHost: localhost\r\nIf-Match: *\r\n\r\n"), 412));
    XCTAssertFalse([files fileExistsAtPath:[dir stringByAppendingPathComponent:@"new"]]);
    NSString *const path = [dir stringByAppendingPathComponent:@"f.txt"];
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/f.txt", @"whole", @"Range: bytes=0-1\r\n"), 201));
    for (NSString *method in @[@"COPY", @"MOVE"]) {
        for (NSString *header in @[@"false", @"T, F", @"yes", @"F\r\nOverwrite: T"]) {
            NSString *const request = [NSString stringWithFormat:@"%@ /known.css HTTP/1.1\r\nHost: localhost\r\nDestination: /f.txt\r\nOverwrite: %@\r\n\r\n", method, header];
            XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, request), 400), @"%@", request);
            XCTAssertEqualObjects([NSData dataWithContentsOfFile:path], UTF8Data(@"whole"));
            XCTAssertTrue([files fileExistsAtPath:[dir stringByAppendingPathComponent:@"known.css"]]);
        }
    }
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"MOVE /known.css HTTP/1.1\r\nHost: localhost\r\nDestination: /f.txt\r\n\r\n"), 412));
    server.allowedFileExtensions = @[@"txt"];
    NSString *const reply = SendRawRequest(server.port, @"PUT /upload.bin HTTP/1.1\r\nHost: localhost\r\nExpect: 100-continue\r\nContent-Length: 50000\r\n\r\n");
    XCTAssertTrue(ReplyHasStatus(reply, 403), @"%@", reply);
    [server stop];
    [files removeItemAtPath:dir error:NULL];
}

- (void)testDAVFailedOverwritesKeepBytesAndPropertiesAtBothOriginalPaths {
    NSFileManager *const fm = [NSFileManager defaultManager];
    NSString *const dir = MakeTempDirectory();
    NSString *const source = [dir stringByAppendingPathComponent:@"source.txt"];
    NSString *const destination = [dir stringByAppendingPathComponent:@"f.txt"];
    WSKFailingRenameDAVServer *const server = [[WSKFailingRenameDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/source.txt", @"source", @""), 201));
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/f.txt", @"original", @""), 201));
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPatch(server.port, @"<D:set><D:prop><X:n>old</X:n></D:prop></D:set>", @""), 207));
    NSData *const metadata = DAVDeadPropertyBytes(destination);
    XCTAssertNotNil(metadata);
    NSString *const originalTag = DAVReplyETag(SendRawRequest(server.port, @"HEAD /f.txt HTTP/1.1\r\nHost: localhost\r\n\r\n"));
    XCTAssertNotNil(originalTag);
    NSDictionary<NSNumber *, NSNumber *> *const statuses = @{@(EIO): @500, @(ENOSPC): @507, @(EACCES): @403};
    for (NSNumber *failure in statuses) {
        server.renameFailure = failure.intValue;
        for (NSString *method in @[@"PUT", @"COPY", @"MOVE"]) {
            NSString *const request = [NSString stringWithFormat:@"%@ /source.txt HTTP/1.1\r\nHost: localhost\r\nDestination: /f.txt\r\nOverwrite: T\r\n\r\n", method];
            NSString *const reply = [method isEqualToString:@"PUT"] ? DAVMetadataPut(server.port, @"/f.txt", @"replacement", @"") : SendRawRequest(server.port, request);
            XCTAssertTrue(ReplyHasStatus(reply, statuses[failure].integerValue), @"%@ with errno %@: %@", method, failure, reply);
            XCTAssertEqualObjects([NSData dataWithContentsOfFile:source], UTF8Data(@"source"));
            XCTAssertEqualObjects([NSData dataWithContentsOfFile:destination], UTF8Data(@"original"));
            XCTAssertEqualObjects(DAVDeadPropertyBytes(destination), metadata);
            XCTAssertEqualObjects(DAVReplyETag(SendRawRequest(server.port, @"HEAD /f.txt HTTP/1.1\r\nHost: localhost\r\n\r\n")), originalTag);
            XCTAssertEqualObjects([[fm contentsOfDirectoryAtPath:dir error:NULL] sortedArrayUsingSelector:@selector(compare:)], (@[@"f.txt", @"source.txt"]));
        }
    }
    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

- (void)testDAVReplacingCollectionsRefusesAncestorsAndPreservesBothTreesOnExchangeFailure {
    NSFileManager *const fm = [NSFileManager defaultManager];
    NSString *const dir = MakeTempDirectory();
    NSString *const child = [dir stringByAppendingPathComponent:@"parent/child"];
    NSString *const other = [dir stringByAppendingPathComponent:@"other"];
    NSString *const source = [child stringByAppendingPathComponent:@"source.txt"];
    NSString *const sibling = [dir stringByAppendingPathComponent:@"parent/sibling.txt"];
    NSString *const destination = [other stringByAppendingPathComponent:@"old.txt"];
    XCTAssertTrue([fm createDirectoryAtPath:child withIntermediateDirectories:YES attributes:nil error:NULL]);
    XCTAssertTrue([fm createDirectoryAtPath:other withIntermediateDirectories:NO attributes:nil error:NULL]);
    XCTAssertTrue([UTF8Data(@"new") writeToFile:source atomically:YES]);
    XCTAssertTrue([UTF8Data(@"unrelated") writeToFile:sibling atomically:YES]);
    XCTAssertTrue([UTF8Data(@"prior") writeToFile:destination atomically:YES]);
    NSArray *const original = [[fm subpathsOfDirectoryAtPath:dir error:NULL] sortedArrayUsingSelector:@selector(compare:)];
    WSKFailingRenameDAVServer *const server = [[WSKFailingRenameDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *const options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);
    for (NSString *method in @[@"COPY", @"MOVE"]) {
        NSString *(^replace)(NSString *) = ^NSString *(NSString *target) {
            NSString *const overwrite = [method isEqualToString:@"MOVE"] ? @"Overwrite: T\r\n" : @"";
            return SendRawRequest(server.port, [NSString stringWithFormat:@"%@ /parent/child HTTP/1.1\r\nHost: localhost\r\nDestination: /%@\r\n%@\r\n", method, target, overwrite]);
        };
        for (NSNumber *failure in @[@0, @(EIO), @(ENOTSUP)]) {
            server.exchangeFailure = failure.intValue;
            NSString *const reply = replace(failure.intValue ? @"other" : @"parent");
            XCTAssertTrue(ReplyHasStatus(reply, failure.intValue == EIO ? 500 : 403), @"%@ failed with %@", method, reply);
            XCTAssertEqualObjects([[fm subpathsOfDirectoryAtPath:dir error:NULL] sortedArrayUsingSelector:@selector(compare:)], original);
            XCTAssertEqualObjects([NSData dataWithContentsOfFile:source], UTF8Data(@"new"));
            XCTAssertEqualObjects([NSData dataWithContentsOfFile:sibling], UTF8Data(@"unrelated"));
            XCTAssertEqualObjects([NSData dataWithContentsOfFile:destination], UTF8Data(@"prior"));
        }
    }
    server.exchangeFailure = 0;
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"COPY /parent/child HTTP/1.1\r\nHost: localhost\r\nDestination: /other\r\n\r\n"), 204));
    XCTAssertEqualObjects([fm contentsOfDirectoryAtPath:other error:NULL], @[@"source.txt"]);
    XCTAssertTrue([fm fileExistsAtPath:source]);
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"MOVE /parent/child HTTP/1.1\r\nHost: localhost\r\nDestination: /other\r\nOverwrite: T\r\n\r\n"), 204));
    XCTAssertFalse([fm fileExistsAtPath:child]);
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:[other stringByAppendingPathComponent:@"source.txt"]], UTF8Data(@"new"));
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:sibling], UTF8Data(@"unrelated"));
    XCTAssertEqualObjects([[fm contentsOfDirectoryAtPath:dir error:NULL] sortedArrayUsingSelector:@selector(compare:)], (@[@"other", @"parent"]));
    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

- (void)testDAVDownloadCallbackCountsOnlyCompletedFullAndPartialGET {
    NSString *const dir = MakeTempDirectory();
    WSKWebDAVServer *const server = [self _davMetadataServerAtDirectory:dir];
    WSKDAVDownloadDelegate *const delegate = [WSKDAVDownloadDelegate new];
    delegate.paths = [NSMutableArray array];
    delegate.finished = [self expectationWithDescription:@"Completed file bodies"];
    delegate.finished.expectedFulfillmentCount = 2;
    delegate.finished.assertForOverFulfill = YES;
    server.delegate = delegate;
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"HEAD /known.css HTTP/1.1\r\nHost: localhost\r\n\r\n"), 200));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"GET /known.css HTTP/1.1\r\nHost: localhost\r\nIf-None-Match: *\r\n\r\n"), 304));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"GET /known.css HTTP/1.1\r\nHost: localhost\r\nIf-Match: \"stale\"\r\n\r\n"), 412));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"GET /known.css HTTP/1.1\r\nHost: localhost\r\nRange: bytes=200-300\r\n\r\n"), 416));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"GET /future HTTP/1.1\r\nHost: localhost\r\n\r\n"), 200));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"GET /known.css HTTP/1.1\r\nHost: localhost\r\nRange: bytes=0-2\r\n\r\n"), 206));
    [self waitForExpectations:@[delegate.finished] timeout:3];
    XCTAssertEqualObjects(delegate.paths, (@[@"future", @"known.css"]));
    [server stop];
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
}

- (void)testDAVLockOwnerSurvivesDiscoveryAndRefreshAndStaleConditionsDoNotReleaseTheLock {
    NSString *const dir = MakeTempDirectory();
    WSKWebDAVServer *const server = [self _davMetadataServerAtDirectory:dir];
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/f.txt", @"first", @""), 201));
    NSString *const tag = DAVReplyETag(SendRawRequest(server.port, @"HEAD /f.txt HTTP/1.1\r\nHost: localhost\r\n\r\n"));
    XCTAssertNotNil(tag);
    for (NSString *owner in @[@"Alex &amp; Kim", @"before <X:team id=\"1\">Sam</X:team> and <D:href>urn:example</D:href> after"]) {
        NSString *const body = [NSString stringWithFormat:@"<D:lockinfo xmlns:D=\"DAV:\" xmlns:X=\"urn:team\" xml:lang=\"en\"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype><D:owner>%@</D:owner></D:lockinfo>", owner];
        NSString *const request = [NSString stringWithFormat:@"LOCK /f.txt HTTP/1.1\r\nHost: localhost\r\nUser-Agent: WebDAVFS/3.0\r\nDepth: 0\r\nContent-Type: application/xml\r\nX-WebServerKit-LockToken: urn:uuid:OWNER\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)UTF8Data(body).length, body];
        NSString *const locked = SendRawRequest(server.port, request);
        XCTAssertTrue(ReplyHasStatus(locked, 200));
        XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"PROPFIND /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nIf-Match: \"stale\"\r\nContent-Length: 0\r\n\r\n"), 412));
        NSString *const find = SendRawRequest(server.port, [NSString stringWithFormat:@"PROPFIND /f.txt HTTP/1.1\r\nHost: localhost\r\nDepth: 0\r\nIf-Match: %@\r\nContent-Length: 0\r\n\r\n", tag]);
        XCTAssertTrue(ReplyHasStatus(find, 207));
        NSString *const refreshed = SendRawRequest(server.port, @"LOCK /f.txt HTTP/1.1\r\nHost: localhost\r\nUser-Agent: WebDAVFS/3.0\r\nIf: (<urn:uuid:OWNER>)\r\nContent-Length: 0\r\n\r\n");
        XCTAssertTrue(ReplyHasStatus(refreshed, 200));
        for (NSString *xml in @[locked, find, refreshed]) {
            XCTAssertTrue([xml containsString:owner], @"%@", xml);
            XCTAssertTrue([xml containsString:@"xml:lang=\"en\""]);
            if ([owner containsString:@"X:team"]) {
                XCTAssertTrue([xml containsString:@"xmlns:X=\"urn:team\""]);
            }
        }
        XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"UNLOCK /f.txt HTTP/1.1\r\nHost: localhost\r\nUser-Agent: WebDAVFS/3.0\r\nLock-Token: <urn:uuid:OWNER>\r\nIf-Match: \"stale\"\r\n\r\n"), 412));
        XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/f.txt", @"denied", @""), 423));
        XCTAssertTrue([DAVMetadataFind(server.port) containsString:owner]);
        NSString *const unlock = [NSString stringWithFormat:@"UNLOCK /f.txt HTTP/1.1\r\nHost: localhost\r\nUser-Agent: WebDAVFS/3.0\r\nLock-Token: <urn:uuid:OWNER>\r\nIf-Match: %@\r\n\r\n", tag];
        XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, unlock), 204));
    }
    [server stop];
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
}

- (void)testDAVFinderLocksGuardEveryMutationAndRequireMatchingToken {
    NSString *const dir = MakeTempDirectory();
    WSKWebDAVServer *const server = [self _davMetadataServerAtDirectory:dir];
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/f.txt", @"first", @""), 201));
    NSString *const body = @"<D:lockinfo xmlns:D=\"DAV:\"><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>";
    NSString *const request = [NSString stringWithFormat:@"LOCK /f.txt HTTP/1.1\r\nHost: localhost\r\nUser-Agent: WebDAVFS/3.0\r\nDepth: 0\r\nContent-Type: application/xml\r\nX-WebServerKit-LockToken: urn:uuid:LOCKED\r\nContent-Length: %lu\r\n\r\n%@", (unsigned long)body.length, body];
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, request), 200));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, request), 423));
    XCTAssertTrue([DAVMetadataFind(server.port) containsString:@"urn:uuid:LOCKED"]);
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/f.txt", @"lost", @""), 423));
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPatch(server.port, @"<D:set><D:prop><X:n/></D:prop></D:set>", @""), 423));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"DELETE /f.txt HTTP/1.1\r\nHost: localhost\r\n\r\n"), 423));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"MOVE /f.txt HTTP/1.1\r\nHost: localhost\r\nDestination: /other\r\n\r\n"), 423));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"COPY /known.css HTTP/1.1\r\nHost: localhost\r\nDestination: /f.txt\r\nOverwrite: T\r\n\r\n"), 423));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"UNLOCK /f.txt HTTP/1.1\r\nHost: localhost\r\nUser-Agent: WebDAVFS/3.0\r\nLock-Token: <urn:uuid:wrong>\r\n\r\n"), 409));
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/f.txt", @"lost", @"If: (<urn:uuid:wrong>)\r\n"), 412));
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/f.txt", @"lost", @"If: (Not <urn:uuid:LOCKED>)\r\n"), 412));
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/f.txt", @"lost", @"If: (<urn:uuid:LOCKED> [\"stale\"])\r\n"), 412));
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"f.txt"]], UTF8Data(@"first"));
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/f.txt", @"authorized", @"If: (<urn:uuid:LOCKED>)\r\n"), 204));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"LOCK /f.txt HTTP/1.1\r\nHost: localhost\r\nUser-Agent: WebDAVFS/3.0\r\nIf: (<urn:uuid:LOCKED>)\r\nContent-Length: 0\r\n\r\n"), 200));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"COPY /known.css HTTP/1.1\r\nHost: localhost\r\nDestination: /f.txt\r\nOverwrite: T\r\nIf: <http://localhost/f.txt> (<urn:uuid:LOCKED>)\r\n\r\n"), 204));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"UNLOCK /f.txt HTTP/1.1\r\nHost: localhost\r\nUser-Agent: WebDAVFS/3.0\r\nLock-Token: <urn:uuid:LOCKED>\r\n\r\n"), 204));
    XCTAssertTrue(ReplyHasStatus(DAVMetadataPut(server.port, @"/f.txt", @"ok", @""), 204));
    [server stop];
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
}

@end

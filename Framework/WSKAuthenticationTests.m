// Basic and Digest auth, and the Host allow-list that makes an Origin check mean anything.
//
// Split out of the single Tests.m that held all 159 tests; the grouping is by subject, not by
// the pass that added each test.

#import "TestsSupport.h"

@interface WSKAuthenticationTests : XCTestCase
@end

@implementation WSKAuthenticationTests

// A misspelled AuthenticationMethod must fail closed (refuse to start) rather than
// silently run the server with no authentication at all.
- (void)testUnknownAuthenticationMethodFailsClosed {
    WSKWebServer *server = [[WSKWebServer alloc] init];
    [server addDefaultHandlerForMethod:@"GET"
                          requestClass:[WSKRequest class]
                          processBlock:^WSKResponse *(WSKRequest *request) {
                              return [WSKDataResponse responseWithText:@"ok"];
                          }];

    NSError *error = nil;
    BOOL started = [server startWithOptions:@{
        WSKOption_Port: @(0),
        WSKOption_BindToLocalhost: @(YES),
        WSKOption_AuthenticationMethod: @"Digest",  // typo for "DigestAccess"
        WSKOption_AuthenticationAccounts: @{@"user": @"password"}
    }
                                      error:&error];
    XCTAssertFalse(started);
    XCTAssertNotNil(error);
    if (started) {
        [server stop];
    }

    // The correctly-spelled method still starts.
    NSError *validError = nil;
    BOOL validStarted = [server startWithOptions:@{
        WSKOption_Port: @(0),
        WSKOption_BindToLocalhost: @(YES),
        WSKOption_AuthenticationMethod: WSKAuthenticationMethod_DigestAccess,
        WSKOption_AuthenticationAccounts: @{@"user": @"password"}
    }
                                           error:&validError];
    XCTAssertTrue(validStarted);
    if (validStarted) {
        [server stop];
    }
}

- (void)testBasicAuthEnforcedOverConnection {
    WSKWebServer *server = [[WSKWebServer alloc] init];
    [server addDefaultHandlerForMethod:@"GET"
                          requestClass:[WSKRequest class]
                          processBlock:^WSKResponse *(WSKRequest *request) {
                              WSKResponse *const response = [WSKDataResponse responseWithText:@"secret-body"];
                              response.cacheControlMaxAge = 60;
                              response.eTag = @"\"private\"";
                              return response;
                          }];
    NSDictionary *options = @{
        WSKOption_Port: @0,
        WSKOption_BindToLocalhost: @YES,
        WSKOption_AuthenticationMethod: WSKAuthenticationMethod_Basic,
        WSKOption_AuthenticationAccounts: @{@"user": @"pass"}
    };
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    // No credentials: expect 401 with a challenge, and the body must not leak.
    int fd = ConnectToLocalhostPort(server.port);
    XCTAssertGreaterThan(fd, 0);
    const char *anonRequest = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n";
    XCTAssertEqual(send(fd, anonRequest, strlen(anonRequest), 0), (ssize_t)strlen(anonRequest));
    BOOL sawEOF = NO;
    NSString *anonReply = [[NSString alloc] initWithData:ReadToEOF(fd, &sawEOF) encoding:NSUTF8StringEncoding];
    XCTAssertTrue(ReplyHasStatus(anonReply, 401), @"expected 401 without credentials, got: %@", anonReply);
    XCTAssertNotEqual([anonReply rangeOfString:@"WWW-Authenticate" options:NSCaseInsensitiveSearch].location, (NSUInteger)NSNotFound, @"expected a challenge, got: %@", anonReply);  // CFNetwork normalizes the header case
    XCTAssertFalse([anonReply containsString:@"secret-body"], @"body leaked without authentication");
    close(fd);

    // Correct credentials: expect 200 with the body.
    int authFd = ConnectToLocalhostPort(server.port);
    XCTAssertGreaterThan(authFd, 0);
    NSString *credentials = [[@"user:pass" dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
    NSString *authRequest = [NSString stringWithFormat:@"GET / HTTP/1.1\r\nHost: localhost\r\nAuthorization: Basic %@\r\n\r\n", credentials];
    const char *authRequestBytes = [authRequest UTF8String];
    XCTAssertEqual(send(authFd, authRequestBytes, strlen(authRequestBytes), 0), (ssize_t)strlen(authRequestBytes));
    BOOL authSawEOF = NO;
    NSString *authReply = [[NSString alloc] initWithData:ReadToEOF(authFd, &authSawEOF) encoding:NSUTF8StringEncoding];
    XCTAssertTrue(ReplyHasStatus(authReply, 200), @"expected 200 with valid credentials, got: %@", authReply);
    XCTAssertTrue([authReply containsString:@"secret-body"], @"expected the body with valid credentials, got: %@", authReply);
    XCTAssertTrue([authReply.lowercaseString containsString:@"cache-control: max-age=60, private"]);
    NSString *const conditional = [NSString stringWithFormat:@"GET / HTTP/1.1\r\nHost: localhost\r\nAuthorization: bAsIC %@\r\nIf-None-Match: *\r\n\r\n", credentials];
    NSString *const cached = SendRawRequest(server.port, conditional);
    XCTAssertTrue(ReplyHasStatus(cached, 304));
    XCTAssertTrue([cached.lowercaseString containsString:@"cache-control: max-age=60, private"]);
    close(authFd);

    [server stop];
}

// Digest auth must (a) work end-to-end and (b) bind the credential to the actual
// request target: a response computed for one URI must not authenticate a request for
// a different URI (the "uri" directive was previously never checked against the
// request line, so a captured header authenticated any same-method resource).
- (void)testDigestAuthRoundTripAndURIBinding {
    WSKWebServer *server = [[WSKWebServer alloc] init];
    [server addDefaultHandlerForMethod:@"GET"
                          requestClass:[WSKRequest class]
                          processBlock:^WSKResponse *(WSKRequest *request) {
                              return [WSKDataResponse responseWithText:@"secret-body"];
                          }];
    NSDictionary *options = @{
        WSKOption_Port: @0,
        WSKOption_BindToLocalhost: @YES,
        WSKOption_AuthenticationMethod: WSKAuthenticationMethod_DigestAccess,
        WSKOption_AuthenticationRealm: @"test",
        WSKOption_AuthenticationAccounts: @{@"user": @"pass"}
    };
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    // Anonymous request -> 401 with a Digest challenge; capture the server-issued nonce.
    NSString *challenge = SendRawRequest(server.port, @"GET /secret HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertTrue(ReplyHasStatus(challenge, 401), @"expected 401 challenge, got: %@", challenge);
    NSString *nonce = QuotedParam(challenge, @"nonce");
    XCTAssertNotNil(nonce, @"no nonce in challenge: %@", challenge);

    // Compute a valid Digest response for GET /secret and authenticate.
    NSString *ha1 = WSKComputeMD5Digest(@"%@:%@:%@", @"user", @"test", @"pass");
    NSString *ha2Secret = WSKComputeMD5Digest(@"%@:%@", @"GET", @"/secret");
    NSString *response = WSKComputeMD5Digest(@"%@:%@:%@", ha1, nonce, ha2Secret);
    NSString *authForSecret = [NSString stringWithFormat:@"Authorization: Digest username=\"user\", realm=\"test\", nonce=\"%@\", uri=\"/secret\", response=\"%@\"", nonce, response];

    NSString *ok = SendRawRequest(server.port, [NSString stringWithFormat:@"GET /secret HTTP/1.1\r\nHost: localhost\r\n%@\r\n\r\n", authForSecret]);
    XCTAssertTrue(ReplyHasStatus(ok, 200), @"valid digest credentials should authenticate, got: %@", ok);
    XCTAssertTrue([ok containsString:@"secret-body"], @"expected body with valid credentials, got: %@", ok);

    // Replay the exact same Authorization header (computed for /secret) against a
    // different resource: must be rejected because the uri no longer matches.
    NSString *replay = SendRawRequest(server.port, [NSString stringWithFormat:@"GET /other HTTP/1.1\r\nHost: localhost\r\n%@\r\n\r\n", authForSecret]);
    XCTAssertTrue(ReplyHasStatus(replay, 401), @"a header computed for /secret must not authenticate /other, got: %@", replay);
    XCTAssertFalse([replay containsString:@"secret-body"], @"cross-resource replay leaked the body: %@", replay);

    [server stop];
}

// The challenge offered no "qop", which makes it the RFC 2069 form RFC 7616 §3.3 calls obsolete.
// curl and macOS's own WebDAVFS accept it, so every in-house probe passed — but every neon-based
// client refuses it outright rather than falling back ("legacy Digest challenge not supported"),
// which is cadaver, davfs2, sitecopy and litmus: the conformance suite this project reaches for
// could not even authenticate. Offering qop="auth" also gives the exchange its nc and cnonce, so
// the response is no longer a value that depends on nothing the client contributes.
//
// The legacy form must keep working beside it: a client that ignores the qop we offer is still
// entitled to the RFC 2069 computation (§3.4.6 selects the form by whether the CLIENT sent qop).
- (void)testDigestOffersAndVerifiesQualityOfProtection {
    WSKWebServer *server = [[WSKWebServer alloc] init];
    [server addDefaultHandlerForMethod:@"GET"
                          requestClass:[WSKRequest class]
                          processBlock:^WSKResponse *(WSKRequest *request) {
                              return [WSKDataResponse responseWithText:@"secret-body"];
                          }];
    NSDictionary *options = @{
        WSKOption_Port: @0,
        WSKOption_BindToLocalhost: @YES,
        WSKOption_AuthenticationMethod: WSKAuthenticationMethod_DigestAccess,
        WSKOption_AuthenticationRealm: @"test",
        WSKOption_AuthenticationAccounts: @{@"user": @"pass"}
    };
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *challenge = SendRawRequest(server.port, @"GET /secret HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertTrue(ReplyHasStatus(challenge, 401), @"expected a 401 challenge, got: %@", challenge);
    XCTAssertTrue([challenge containsString:@"qop=\"auth\""], @"the challenge must offer qop=\"auth\": %@", challenge);
    XCTAssertTrue([challenge containsString:@"algorithm=MD5"], @"the challenge must name its algorithm: %@", challenge);

    NSString *nonce = QuotedParam(challenge, @"nonce");
    XCTAssertNotNil(nonce, @"no nonce in challenge: %@", challenge);

    NSString *const ha1 = WSKComputeMD5Digest(@"%@:%@:%@", @"user", @"test", @"pass");
    NSString *const ha2 = WSKComputeMD5Digest(@"%@:%@", @"GET", @"/secret");
    // Exactly the header shape a real client sends: qop and nc UNQUOTED, cnonce quoted, every
    // parameter comma-separated. The unquoted ones are what make this more than a hashing change —
    // an unquoted value does not stop at a comma, so "auth," and "00000001," reach the digest
    // unless the Digest reader cuts them there.
    NSString * (^authorization)(NSString *, NSString *, NSString *) = ^(NSString *nc, NSString *cnonce, NSString *digest) {
        return [NSString stringWithFormat:@"Authorization: Digest username=\"user\", realm=\"test\", nonce=\"%@\", uri=\"/secret\", qop=auth, nc=%@, cnonce=\"%@\", response=\"%@\"", nonce, nc, cnonce, digest];
    };
    NSString * (^get)(NSString *) = ^(NSString *header) {
        return SendRawRequest(server.port, [NSString stringWithFormat:@"GET /secret HTTP/1.1\r\nHost: localhost\r\n%@\r\n\r\n", header]);
    };

    NSString *const qopResponse = WSKComputeMD5Digest(@"%@:%@:%@:%@:%@:%@", ha1, nonce, @"00000001", @"0a4f113b", @"auth", ha2);
    NSString *ok = get(authorization(@"00000001", @"0a4f113b", qopResponse));
    XCTAssertTrue(ReplyHasStatus(ok, 200), @"an RFC 7616 qop=auth credential must authenticate, got: %@", ok);
    XCTAssertTrue([ok containsString:@"secret-body"], @"expected the body with valid credentials, got: %@", ok);

    XCTAssertTrue(ReplyHasStatus(get(authorization(@"00000001", @"0a4f113b", qopResponse)), 401));
    BOOL sawTwo = NO;
    for (NSString *count in @[@"00000003", @"00000002", @"00000002", @"00000000", @"4"]) {
        NSString *const proof = WSKComputeMD5Digest(@"%@:%@:%@:%@:%@:%@", ha1, nonce, count, @"0a4f113b", @"auth", ha2);
        NSString *const header = [authorization(count, @"0a4f113b", proof) stringByReplacingOccurrencesOfString:@"Digest " withString:@"dIgEsT "];
        BOOL const valid = [count isEqualToString:@"00000003"] || ([count isEqualToString:@"00000002"] && !sawTwo);
        sawTwo = sawTwo || [count isEqualToString:@"00000002"];
        XCTAssertTrue(ReplyHasStatus(get(header), valid ? 200 : 401), @"Unexpected result for count %@", count);
    }

    // The nonce count and client nonce must be part of what is hashed, not decoration: a header
    // whose nc says one thing while the digest was computed over another must not authenticate.
    NSString *wrongCount = get(authorization(@"00000002", @"0a4f113b", qopResponse));
    XCTAssertTrue(ReplyHasStatus(wrongCount, 401), @"the nonce count is not bound into the digest: %@", wrongCount);

    NSString *wrongClientNonce = get(authorization(@"00000001", @"deadbeef", qopResponse));
    XCTAssertTrue(ReplyHasStatus(wrongClientNonce, 401), @"the client nonce is not bound into the digest: %@", wrongClientNonce);

    // The password still has to be right, with qop in play as without it.
    NSString *const wrongHA1 = WSKComputeMD5Digest(@"%@:%@:%@", @"user", @"test", @"wrong");
    NSString *const wrongDigest = WSKComputeMD5Digest(@"%@:%@:%@:%@:%@:%@", wrongHA1, nonce, @"00000001", @"0a4f113b", @"auth", ha2);
    NSString *wrongPassword = get(authorization(@"00000001", @"0a4f113b", wrongDigest));
    XCTAssertTrue(ReplyHasStatus(wrongPassword, 401), @"a wrong password authenticated under qop: %@", wrongPassword);

    // A client that sends no qop of its own still gets the RFC 2069 computation it used.
    NSString *const legacyResponse = WSKComputeMD5Digest(@"%@:%@:%@", ha1, nonce, ha2);
    NSString *legacyHeader = [NSString stringWithFormat:@"Authorization: Digest username=\"user\", realm=\"test\", nonce=\"%@\", uri=\"/secret\", response=\"%@\"", nonce, legacyResponse];
    NSString *legacy = get(legacyHeader);
    XCTAssertTrue(ReplyHasStatus(legacy, 200), @"the RFC 2069 form must keep working beside qop: %@", legacy);

    XCTAssertTrue(ReplyHasStatus(get(legacyHeader), 401));

    // A qop this server never offered cannot be honoured: auth-int hashes the body, which is not
    // what HA2 above is, so accepting it would be authenticating against the wrong digest.
    NSString *authIntHeader = [NSString stringWithFormat:@"Authorization: Digest username=\"user\", realm=\"test\", nonce=\"%@\", uri=\"/secret\", qop=auth-int, nc=00000001, cnonce=\"0a4f113b\", response=\"%@\"", nonce, qopResponse];
    NSString *authInt = get(authIntHeader);
    XCTAssertTrue(ReplyHasStatus(authInt, 401), @"an unoffered qop must not authenticate: %@", authInt);

    [server stop];
}

// HEAD is mapped to GET before anything else runs — that is what WSKOption_AutomaticallyMapHEADToGET
// is for, and it defaults to YES — so by the time preflight computes HA2 the request's method reads
// "GET" while the client hashed the "HEAD" it actually sent. The two digests can never agree, so a
// HEAD with perfectly good credentials was answered 401, re-challenged, and answered 401 again:
// unauthenticable, permanently, on every Digest deployment. It fails closed, but it fails a method
// clients lean on — `curl -I`, and the probe a WebDAV or sync client issues before a large download.
//
// HA2 must therefore be computed over the method that arrived on the WIRE. -isVirtualHEAD is what
// the request keeps that distinction in.
- (void)testDigestAuthenticatesAHEADMappedToGET {
    WSKWebServer *server = [[WSKWebServer alloc] init];
    [server addDefaultHandlerForMethod:@"GET"
                          requestClass:[WSKRequest class]
                          processBlock:^WSKResponse *(WSKRequest *request) {
                              return [WSKDataResponse responseWithText:@"secret-body"];
                          }];
    NSDictionary *options = @{
        WSKOption_Port: @0,
        WSKOption_BindToLocalhost: @YES,
        WSKOption_AuthenticationMethod: WSKAuthenticationMethod_DigestAccess,
        WSKOption_AuthenticationRealm: @"test",
        WSKOption_AuthenticationAccounts: @{@"user": @"pass"}
    };
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *challenge = SendRawRequest(server.port, @"HEAD /secret HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertTrue(ReplyHasStatus(challenge, 401), @"an unauthenticated HEAD is challenged: %@", challenge);
    NSString *nonce = QuotedParam(challenge, @"nonce");
    XCTAssertNotNil(nonce, @"no nonce in challenge: %@", challenge);

    // What every conformant client computes for this request: RFC 7616 §3.4.3 makes A2 the method
    // as sent, so "HEAD:/secret".
    NSString *ha1 = WSKComputeMD5Digest(@"%@:%@:%@", @"user", @"test", @"pass");
    NSString *ha2 = WSKComputeMD5Digest(@"%@:%@", @"HEAD", @"/secret");
    NSString *response = WSKComputeMD5Digest(@"%@:%@:%@", ha1, nonce, ha2);
    NSString *authorization = [NSString stringWithFormat:@"Authorization: Digest username=\"user\", realm=\"test\", nonce=\"%@\", uri=\"/secret\", response=\"%@\"", nonce, response];

    NSString *reply = SendRawRequest(server.port, [NSString stringWithFormat:@"HEAD /secret HTTP/1.1\r\nHost: localhost\r\n%@\r\n\r\n", authorization]);
    XCTAssertTrue(ReplyHasStatus(reply, 200), @"a HEAD digest hashed over HEAD must authenticate: %@", reply);
    XCTAssertFalse([reply containsString:@"secret-body"], @"…and a HEAD still carries no body: %@", reply);

    // The mirror: a digest computed over GET must NOT authenticate a HEAD once the wire method is
    // what binds, or the fix would just move the mismatch rather than close it.
    NSString *ha2AsGet = WSKComputeMD5Digest(@"%@:%@", @"GET", @"/secret");
    NSString *responseAsGet = WSKComputeMD5Digest(@"%@:%@:%@", ha1, nonce, ha2AsGet);
    NSString *mismatched = [NSString stringWithFormat:@"Authorization: Digest username=\"user\", realm=\"test\", nonce=\"%@\", uri=\"/secret\", response=\"%@\"", nonce, responseAsGet];
    NSString *refused = SendRawRequest(server.port, [NSString stringWithFormat:@"HEAD /secret HTTP/1.1\r\nHost: localhost\r\n%@\r\n\r\n", mismatched]);
    XCTAssertTrue(ReplyHasStatus(refused, 401), @"a GET-computed digest must not authenticate a HEAD: %@", refused);

    // And the GET path itself is untouched.
    NSString *getReply = SendRawRequest(server.port, [NSString stringWithFormat:@"GET /secret HTTP/1.1\r\nHost: localhost\r\n%@\r\n\r\n", mismatched]);
    XCTAssertTrue([getReply containsString:@"secret-body"], @"GET with a GET-computed digest must still work: %@", getReply);

    [server stop];
}

// The binding check compared only the PATH of the client's "uri" against request.path, and
// request.path never carries a query — so the query string was covered by nothing. RFC 7616 §3.4.6
// requires the server to verify that the uri directive designates the same resource as the request
// line, and on the uploader every operation names its target in exactly the part that went
// unchecked: /list?path=, /download?path=. One captured exchange therefore authorized that endpoint
// against ANY argument for as long as the nonce lived.
//
// This is the same class as the cross-resource replay the test above pins, in the spelling that
// escaped it.
- (void)testDigestBindsTheQueryStringNotJustThePath {
    WSKWebServer *server = [[WSKWebServer alloc] init];
    [server addDefaultHandlerForMethod:@"GET"
                          requestClass:[WSKRequest class]
                          processBlock:^WSKResponse *(WSKRequest *request) {
                              NSString *const file = request.query[@"file"];
                              return [WSKDataResponse responseWithText:[NSString stringWithFormat:@"served:%@", file ? file : @"none"]];
                          }];
    NSDictionary *options = @{
        WSKOption_Port: @0,
        WSKOption_BindToLocalhost: @YES,
        WSKOption_AuthenticationMethod: WSKAuthenticationMethod_DigestAccess,
        WSKOption_AuthenticationRealm: @"test",
        WSKOption_AuthenticationAccounts: @{@"user": @"pass"}
    };
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *challenge = SendRawRequest(server.port, @"GET /read?file=mine HTTP/1.1\r\nHost: localhost\r\n\r\n");
    NSString *nonce = QuotedParam(challenge, @"nonce");
    XCTAssertNotNil(nonce, @"no nonce in challenge: %@", challenge);

    // A credential computed for the whole target, exactly as a conformant client computes it.
    NSString *ha1 = WSKComputeMD5Digest(@"%@:%@:%@", @"user", @"test", @"pass");
    NSString *ha2 = WSKComputeMD5Digest(@"%@:%@", @"GET", @"/read?file=mine");
    NSString *response = WSKComputeMD5Digest(@"%@:%@:%@", ha1, nonce, ha2);
    NSString *authorization = [NSString stringWithFormat:@"Authorization: Digest username=\"user\", realm=\"test\", nonce=\"%@\", uri=\"/read?file=mine\", response=\"%@\"", nonce, response];

    // It must authenticate the request it was computed for — the half a binding fix can break.
    NSString *ok = SendRawRequest(server.port, [NSString stringWithFormat:@"GET /read?file=mine HTTP/1.1\r\nHost: localhost\r\n%@\r\n\r\n", authorization]);
    XCTAssertTrue(ReplyHasStatus(ok, 200), @"a digest covering the full target must authenticate it: %@", ok);
    XCTAssertTrue([ok containsString:@"served:mine"], @"…and reach the handler with its own arguments: %@", ok);

    // Replayed verbatim with a substituted argument: same path, same method, different resource.
    NSString *substituted = SendRawRequest(server.port, [NSString stringWithFormat:@"GET /read?file=yours HTTP/1.1\r\nHost: localhost\r\n%@\r\n\r\n", authorization]);
    XCTAssertTrue(ReplyHasStatus(substituted, 401), @"a digest computed for one query must not authenticate another: %@", substituted);
    XCTAssertFalse([substituted containsString:@"served:yours"], @"the substituted argument reached the handler: %@", substituted);

    // A query stripped entirely is also a different resource.
    NSString *stripped = SendRawRequest(server.port, [NSString stringWithFormat:@"GET /read HTTP/1.1\r\nHost: localhost\r\n%@\r\n\r\n", authorization]);
    XCTAssertTrue(ReplyHasStatus(stripped, 401), @"dropping the query must not authenticate either: %@", stripped);

    // And a target with no query at all still works, computed over just the path.
    NSString *plainHa2 = WSKComputeMD5Digest(@"%@:%@", @"GET", @"/read");
    NSString *plainResponse = WSKComputeMD5Digest(@"%@:%@:%@", ha1, nonce, plainHa2);
    NSString *plainAuthorization = [NSString stringWithFormat:@"Authorization: Digest username=\"user\", realm=\"test\", nonce=\"%@\", uri=\"/read\", response=\"%@\"", nonce, plainResponse];
    NSString *plain = SendRawRequest(server.port, [NSString stringWithFormat:@"GET /read HTTP/1.1\r\nHost: localhost\r\n%@\r\n\r\n", plainAuthorization]);
    XCTAssertTrue(ReplyHasStatus(plain, 200), @"a query-less target must still authenticate: %@", plain);

    [server stop];
}

// A header parameter name must match at a token boundary. A plain substring search finds
// "name=" inside "filename=" and "nonce=" inside "cnonce=", so a client could pick which
// value the server read just by reordering the parameters — which broke Digest auth for
// any RFC 2617 client sending cnonce before nonce.
- (void)testHeaderValueParameterMatchesOnlyAtTokenBoundary {
    XCTAssertEqualObjects(WSKExtractHeaderValueParameter(@"form-data; filename=\"EVIL.txt\"; name=\"upload\"", @"name"), @"upload");
    XCTAssertEqualObjects(WSKExtractHeaderValueParameter(@"Digest realm=\"r\", cnonce=\"CLIENT\", nonce=\"REAL\"", @"nonce"), @"REAL");
    XCTAssertEqualObjects(WSKExtractHeaderValueParameter(@"Digest realm=\"r\", nonce=\"N\", myuri=\"/shadow\", uri=\"/real\"", @"uri"), @"/real");
    XCTAssertNil(WSKExtractHeaderValueParameter(@"form-data; filename=\"only.txt\"", @"name"));
    NSString *const digest = @"Digest realm=\"test \\\"name\\\", qop=ignore\", qop=auth,nc=00000001,cnonce=\"A,B\"";
    XCTAssertEqualObjects(WSKExtractHeaderValueParameter(digest, @"qop"), @"auth");
    XCTAssertEqualObjects(WSKExtractHeaderValueParameter(digest, @"nc"), @"00000001");
    XCTAssertEqualObjects(WSKExtractHeaderValueParameter(digest, @"cnonce"), @"A,B");

    // Ordinary cases must be unaffected.
    XCTAssertEqualObjects(WSKExtractHeaderValueParameter(@"form-data; name=\"upload\"; filename=\"a.txt\"", @"name"), @"upload");
    XCTAssertEqualObjects(WSKExtractHeaderValueParameter(@"form-data; name=\"upload\"; filename=\"a.txt\"", @"filename"), @"a.txt");
    XCTAssertEqualObjects(WSKExtractHeaderValueParameter(@"multipart/form-data; boundary=ABC", @"boundary"), @"ABC");
    XCTAssertEqualObjects(WSKExtractHeaderValueParameter(@"text/plain; charset=utf-8", @"charset"), @"utf-8");
    XCTAssertEqualObjects(WSKExtractHeaderValueParameter(@"form-data; name=upload; filename=a.txt", @"name"), @"upload");

    // RFC 2046 allows "," in a boundary, so an unquoted value must NOT terminate there —
    // truncating "ab,cd" to "ab" makes every upload from such a client fail to parse.
    XCTAssertEqualObjects(WSKExtractHeaderValueParameter(@"multipart/form-data; boundary=ab,cd", @"boundary"), @"ab,cd");
    XCTAssertEqualObjects(WSKExtractHeaderValueParameter(@"multipart/form-data; boundary=ab,cd; charset=utf-8", @"boundary"), @"ab,cd");
}

// The MD5 helper hashed via -UTF8String + strlen, so an embedded NUL (which survives from
// the wire into request.headers) ended the hashed input early — for a Digest nonce that
// meant the per-process secret never reached the digest and its tag became forgeable.
- (void)testMD5DigestHashesPastEmbeddedNUL {
    unichar nul = 0;
    NSString *withNUL = [NSString stringWithFormat:@"abc%@def", [NSString stringWithCharacters:&nul length:1]];
    XCTAssertNotEqualObjects(WSKComputeMD5Digest(@"%@", withNUL), WSKComputeMD5Digest(@"%@", @"abc"), @"input must not be truncated at the first NUL");
}

// A page on evil.example that repoints its DNS at this server is, to the browser, genuinely
// same-origin: CORS, Origin comparison and CSRF tokens are all satisfied. The one thing that
// still differs is the name the browser puts in Host, which is why this check exists and why
// nothing else substitutes for it.
- (void)testHostValidationRefusesRebindingButAllowsRealNames {
    WSKWebServer *server = [[WSKWebServer alloc] init];
    [server addDefaultHandlerForMethod:@"GET"
                          requestClass:[WSKRequest class]
                          processBlock:^WSKResponse *(WSKRequest *request) {
                              return [WSKDataResponse responseWithText:@"served"];
                          }];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString * (^get)(NSString *) = ^(NSString *host) {
        return SendRawRequest(server.port, [NSString stringWithFormat:@"GET / HTTP/1.1\r\nHost: %@\r\n\r\n", host]);
    };

    // Names and literals this server genuinely answers to.
    for (NSString *host in @[@"localhost", @"LOCALHOST", @"127.0.0.1", @"192.168.1.42", @"[::1]"]) {
        XCTAssertTrue([get(host) containsString:@"served"], @"legitimate host \"%@\" was refused", host);
    }
    XCTAssertTrue([get([NSString stringWithFormat:@"localhost:%lu", (unsigned long)server.port]) containsString:@"served"], @"matching port was refused");

    // The rebinding case, and near-misses around it.
    for (NSString *host in @[@"evil.example", @"localhost.evil.com", @"attacker.localhost.evil.com"]) {
        XCTAssertTrue(ReplyHasStatus(get(host), 421), @"host \"%@\" should have been refused", host);
    }
    // A mismatched port is deliberately NOT refused any more, and this assertion was inverted on
    // purpose — see testHostValidationMatchesAnyPortUnlessAnEntryPinsOne. It used to be refused,
    // which contradicted WSKOption_AllowedHostNames' own documentation and broke every deployment
    // behind a port-translating hop. It protected nothing: Host is derived from the request URL,
    // not from the page's origin, so a browser fetching this server can only ever state THIS
    // server's port — a differing one comes from a forwarder, or from a non-browser client that
    // could state any Host it liked and for which rebinding (which needs a browser) does not apply.
    // The name is what carries the defence, and the assertions above still prove it does.
    XCTAssertFalse(ReplyHasStatus(get([NSString stringWithFormat:@"localhost:%lu", (unsigned long)server.port + 1]), 421), @"a differing port on an accepted name should no longer be refused");

    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"GET / HTTP/1.1\r\n\r\n"), 400));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"GET / HTTP/1.1\r\nHost: \t\r\n\r\n"), 400));
    XCTAssertTrue(ReplyHasStatus(SendRawRequest(server.port, @"GET http://localhost/ HTTP/1.1\r\n\r\n"), 400));
    XCTAssertTrue([SendRawRequest(server.port, @"GET / HTTP/1.0\r\n\r\n") containsString:@"served"], @"a request with no Host should be allowed");

    [server stop];
}

// The check lives in the connection layer precisely so WebDAV inherits it — WebDAV has no
// origin check of its own, so an uploader-only fix would leave the more capable API exposed.
- (void)testHostValidationCoversWebDAV {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    XCTAssertTrue([@"secret" writeToFile:[dir stringByAppendingPathComponent:@"a.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);

    WSKWebDAVServer *server = [[WSKWebDAVServer alloc] initWithUploadDirectory:dir];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *rebound = SendRawRequest(server.port, @"GET /a.txt HTTP/1.1\r\nHost: evil.example\r\n\r\n");
    XCTAssertTrue(ReplyHasStatus(rebound, 421), @"WebDAV did not inherit host validation: %@", rebound);
    XCTAssertFalse([rebound containsString:@"secret"], @"WebDAV served file contents to a rebound host");

    NSString *legitimate = SendRawRequest(server.port, @"GET /a.txt HTTP/1.1\r\nHost: localhost\r\n\r\n");
    XCTAssertTrue([legitimate containsString:@"secret"], @"host validation broke a legitimate WebDAV read: %@", legitimate);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

// The escape hatch for anyone reached under another name — a reverse proxy, a custom DNS
// entry. Entries may pin their own port.
// WSKOption_AllowedHostNames documents that an entry "may include a port ... without one, any port
// matches". The code did the opposite: a Host stating ANY port was refused unless that port equalled
// the one the connection arrived on, checked before the name was even consulted. Every deployment
// behind a port-translating hop was therefore 421 for every request — which is the priority
// deployment, since Tailscale Serve terminates TLS on 443 and forwards to a local port.
//
// Dropping the comparison costs no security: the DNS-rebinding defence turns entirely on the NAME,
// and an attacker controls the port he targets either way. An entry that DOES pin a port is still
// honoured verbatim, which this pins in both directions.
- (void)testHostValidationMatchesAnyPortUnlessAnEntryPinsOne {
    NSString *dir = MakeTempDirectory();
    WSKWebServer *server = [[WSKWebServer alloc] init];
    [server addGETHandlerForBasePath:@"/" directoryPath:dir indexFilename:nil cacheAge:0 allowRangeRequests:NO];
    NSDictionary *options = @{
        WSKOption_Port: @0,
        WSKOption_BindToLocalhost: @YES,
        WSKOption_AllowedHostNames: @[@"files.example", @"pinned.example:9999"]
    };
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString * (^get)(NSString *) = ^(NSString *host) {
        return SendRawRequest(server.port, [NSString stringWithFormat:@"GET / HTTP/1.1\r\nHost: %@\r\n\r\n", host]);
    };

    // An entry with no port matches whatever port the client states, including none.
    for (NSString *host in @[@"files.example", @"files.example:80", @"files.example:443", @"files.example:8080"]) {
        XCTAssertFalse([get(host) hasPrefix:@"HTTP/1.1 421"], @"an unpinned entry should match any port, but \"%@\" was refused", host);
    }

    // The same for the names accepted without configuration — a forwarded localhost or IP literal
    // arrives carrying the port the client dialled, not the one being listened on.
    for (NSString *host in @[@"localhost", @"localhost:8080", @"127.0.0.1:8080", @"[::1]:8080"]) {
        XCTAssertFalse([get(host) hasPrefix:@"HTTP/1.1 421"], @"\"%@\" should be accepted whatever port it states", host);
    }

    // An entry that pins a port still means it, and a name not on the list is still refused —
    // the rebinding defence must be exactly as strong as before.
    XCTAssertFalse([get(@"pinned.example:9999") hasPrefix:@"HTTP/1.1 421"], @"a pinned entry should match its own port");
    XCTAssertTrue([get(@"pinned.example:1234") hasPrefix:@"HTTP/1.1 421"], @"a pinned entry must not match a different port");
    XCTAssertTrue([get(@"evil.example") hasPrefix:@"HTTP/1.1 421"], @"an unlisted name must still be refused");
    XCTAssertTrue([get(@"evil.example:8080") hasPrefix:@"HTTP/1.1 421"], @"an unlisted name must still be refused whatever port it states");
    // A syntactically impossible port is a malformed Host, and since the eighteenth pass it is
    // answered as one: 400 per RFC 9112 §3.2, not the 421 that covers a well-formed name this
    // server does not serve. Still a refusal either way — the rebinding defence is unchanged.
    XCTAssertTrue([get(@"files.example:notaport") hasPrefix:@"HTTP/1.1 400"], @"a non-numeric port is a malformed Host and owes 400");

    [server stop];
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
}

- (void)testHostValidationHonoursConfiguredNames {
    WSKWebServer *server = [[WSKWebServer alloc] init];
    [server addDefaultHandlerForMethod:@"GET"
                          requestClass:[WSKRequest class]
                          processBlock:^WSKResponse *(WSKRequest *request) {
                              return [WSKDataResponse responseWithText:@"served"];
                          }];
    NSDictionary *options = @{
        WSKOption_Port: @0,
        WSKOption_BindToLocalhost: @YES,
        WSKOption_AllowedHostNames: @[@"files.example", @"pinned.example:8080"]
    };
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString * (^get)(NSString *) = ^(NSString *host) {
        return SendRawRequest(server.port, [NSString stringWithFormat:@"GET / HTTP/1.1\r\nHost: %@\r\n\r\n", host]);
    };

    XCTAssertTrue([get(@"files.example") containsString:@"served"]);
    XCTAssertTrue([get(@"FILES.EXAMPLE") containsString:@"served"], @"configured names should match case-insensitively");
    XCTAssertTrue([get(@"pinned.example:8080") containsString:@"served"], @"an entry may pin its own port");
    XCTAssertTrue(ReplyHasStatus(get(@"other.example"), 421), @"an unconfigured name should still be refused");
    XCTAssertTrue([get(@"localhost") containsString:@"served"], @"the defaults should survive adding names");

    // A trailing dot is the DNS root label, so "name." is the same host as "name". A user
    // typing a fully-qualified name, a canonicalizing client, or curl all send it, and
    // refusing it presented as the server simply not working.
    // Assert on the status line, not the word "served": the 421 body itself says "is not
    // served here", so containsString:@"served" matches a refusal too — which is exactly
    // how these three first passed against code that had no root-label handling at all.
    XCTAssertTrue([get(@"files.example.") hasPrefix:@"HTTP/1.1 200"], @"a fully-qualified name should be accepted: %@", get(@"files.example."));
    XCTAssertTrue([get(@"localhost.") hasPrefix:@"HTTP/1.1 200"], @"a fully-qualified default should be accepted");
    XCTAssertTrue([get(@"pinned.example.:8080") hasPrefix:@"HTTP/1.1 200"], @"root label plus a pinned port");
    XCTAssertTrue([get(@"other.example.") hasPrefix:@"HTTP/1.1 421"], @"stripping the root label must not accept an unknown name");

    [server stop];
}

// The two sides of the Host allow-list disagreed: the CHECK side strips the DNS root label from
// the incoming header, the CONFIG side did not strip it from a WSKOption_AllowedHostNames entry.
// So an entry written as a fully-qualified name matched NOTHING — not even its own spelling — and
// every request answered 421. That is the one option a Tailscale deployment is required to set.
- (void)testAllowedHostNameEntryIsHonouredWithOrWithoutItsRootLabel {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = MakeTempDirectory();
    [@"served" writeToFile:[dir stringByAppendingPathComponent:@"x.txt"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];

    WSKWebServer *server = [[WSKWebServer alloc] init];
    [server addGETHandlerForBasePath:@"/" directoryPath:dir indexFilename:nil cacheAge:0 allowRangeRequests:YES];
    NSDictionary *options = @{WSKOption_Port: @0, WSKOption_BindToLocalhost: @YES, WSKOption_AllowedHostNames: @[@"puck.tailnet.ts.net."]};
    XCTAssertTrue([server startWithOptions:options error:NULL]);

    NSString *dotted = SendRawRequest(server.port, @"GET /x.txt HTTP/1.1\r\nHost: puck.tailnet.ts.net.\r\n\r\n");
    XCTAssertTrue([dotted containsString:@" 200"], @"the entry's own spelling must be admitted: %@", [dotted substringToIndex:MIN((NSUInteger)40, dotted.length)]);

    NSString *plain = SendRawRequest(server.port, @"GET /x.txt HTTP/1.1\r\nHost: puck.tailnet.ts.net\r\n\r\n");
    XCTAssertTrue([plain containsString:@" 200"], @"the spelling browsers send must be admitted: %@", [plain substringToIndex:MIN((NSUInteger)40, plain.length)]);

    // A name that is genuinely not on the list must still be refused, or this passes by admitting all.
    NSString *other = SendRawRequest(server.port, @"GET /x.txt HTTP/1.1\r\nHost: evil.example\r\n\r\n");
    XCTAssertTrue([other containsString:@" 421"], @"an unlisted name must still be refused: %@", [other substringToIndex:MIN((NSUInteger)40, other.length)]);

    [server stop];
    [fm removeItemAtPath:dir error:NULL];
}

@end

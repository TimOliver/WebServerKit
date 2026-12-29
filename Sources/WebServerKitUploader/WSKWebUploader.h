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

#if __has_include(<WebServerKit/WSKWebServer.h>)
#import <WebServerKit/WSKWebServer.h>
#else
#import "WSKWebServer.h"
#endif

NS_ASSUME_NONNULL_BEGIN

@class WSKWebUploader;

/**
 *  Delegate methods for WSKWebUploader.
 *
 *  @warning These methods are always called on the main thread in a serialized way.
 */
@protocol WSKWebUploaderDelegate <WSKDelegate>
@optional

/**
 *  Called after the server finishes writing a file or requested byte range.
 *  HEAD, conditional responses without a body and failed transfers are excluded.
 */
- (void)webUploader:(WSKWebUploader *)uploader didDownloadFileAtPath:(NSString *)path;

/**
 *  This method is called whenever a file has been uploaded.
 */
- (void)webUploader:(WSKWebUploader *)uploader didUploadFileAtPath:(NSString *)path;

/**
 *  This method is called whenever a file or directory has been moved.
 */
- (void)webUploader:(WSKWebUploader *)uploader didMoveItemFromPath:(NSString *)fromPath toPath:(NSString *)toPath;

/**
 *  This method is called whenever a file or directory has been deleted.
 */
- (void)webUploader:(WSKWebUploader *)uploader didDeleteItemAtPath:(NSString *)path;

/**
 *  This method is called whenever a directory has been created.
 */
- (void)webUploader:(WSKWebUploader *)uploader didCreateDirectoryAtPath:(NSString *)path;

@end

/**
 *  The WSKWebUploader subclass of WSKWebServer implements an HTML 5 web browser
 *  interface for uploading or downloading files, and moving or deleting files
 *  or directories.
 *
 *  See the README.md file for more information about the features of WSKWebUploader.
 *
 *  @warning For WSKWebUploader to work, "WSKWebUploader.bundle" must be added
 *  to the resources of the Xcode target.
 */
@interface WSKWebUploader : WSKWebServer

/**
 *  Returns the upload directory as specified when the uploader was initialized.
 */
@property (nonatomic, readonly) NSString *uploadDirectory;

/**
 *  Sets the delegate for the uploader.
 */
@property (nonatomic, weak, nullable) id<WSKWebUploaderDelegate> delegate;

/**
 *  Sets which files are allowed to be operated on depending on their extension.
 *
 *  The default value is nil i.e. all file extensions are allowed.
 */
@property (atomic, copy, nullable) NSArray<NSString *> *allowedFileExtensions;

/**
 *  Sets if files and directories whose name start with a period are allowed to
 *  be operated on.
 *
 *  The default value is NO.
 */
@property (nonatomic) BOOL allowHiddenItems;

/**
 *  Sets if "/delete" is refused unless the request also sends "confirmed=1".
 *  The bundled page sends it once its delete prompt has been answered.
 *
 *  Turn this on if your app has ever shipped a version older than 4.0.1. Those
 *  pages delete on a single click, and a browser can still have one open, or
 *  still have its script cached, after the app has been updated.
 *
 *  The default value is NO, so that other clients can keep deleting without it.
 */
@property (atomic) BOOL requiresDeletionConfirmation;

/**
 *  Sets if Server-Sent Events (SSE) are enabled for live browser updates
 *  when files change on the device.
 *
 *  The default value is YES.
 */
@property (nonatomic) BOOL serverSentEventsEnabled;

/**
 *  Sets the "Cache-Control" max-age, in seconds, sent with file bodies served
 *  from "/download" and "/preview".
 *
 *  The default value is 0, which sends "no-cache". That does not mean "do not
 *  store": a browser still keeps the body and revalidates it with
 *  "If-None-Match", so an unchanged file costs a 304 rather than a transfer.
 *  Setting a non-zero age removes the revalidation request itself, which is
 *  worth doing for a media-rich interface vending many small images.
 *
 *  @warning A shared directory is mutable, and files are uploaded, moved and
 *  deleted through this very interface. For the duration of the age you set, a
 *  browser may serve content the share no longer holds without making any
 *  request that would reveal it. Prefer a short age, or address content by a
 *  URL that changes when the content does.
 */
@property (nonatomic) NSUInteger fileCacheControlMaxAge;

/**
 *  Directory for resumable upload sessions. Set before starting the uploader.
 *  It must be outside the served directory. The default (nil) uses an app cache
 *  directory scoped to the resolved share path. Cache eviction may discard an
 *  unfinished upload; clients can then start a new session.
 *  If sessions are on a different volume, publication requires a writable parent
 *  of the share on the destination volume for a private sibling staging directory.
 *
 *  Sessions contain partial files and completion receipts. The directory also
 *  holds up to 128 empty cancellation markers to reject delayed creation requests.
 *  Reuse this directory and the same share to resume after recreating the server.
 */
@property (atomic, copy, nullable) NSString *resumableUploadDirectory;

/**
 *  Lifetime of a resumable session after its last successful upload progress.
 *  Defaults to 24 hours. Set a finite positive value before starting the server.
 *  Cancellation markers have the same lifetime, starting at cancellation.
 *  Expired sessions and markers are reclaimed on access and periodically while serving.
 */
@property (nonatomic) NSTimeInterval resumableUploadTimeout;

/**
 *  Sets the title for the uploader web interface.
 *
 *  The default value is the application name.
 *
 *  @warning Any reserved HTML characters in the string value for this property
 *  must have been replaced by character entities e.g. "&" becomes "&amp;".
 */
@property (atomic, copy, nullable) NSString *title;

/**
 *  Sets the header for the uploader web interface.
 *
 *  The default value is the same as the title property.
 *
 *  @warning Any reserved HTML characters in the string value for this property
 *  must have been replaced by character entities e.g. "&" becomes "&amp;".
 */
@property (atomic, copy, nullable) NSString *header;

/**
 *  Sets the prologue for the uploader web interface.
 *
 *  The default value is a short help text.
 *
 *  @warning The string value for this property must be raw HTML
 *  e.g. "<p>Some text</p>"
 */
@property (atomic, copy, nullable) NSString *prologue;

/**
 *  Sets the epilogue for the uploader web interface.
 *
 *  The default value is nil i.e. no epilogue.
 *
 *  @warning The string value for this property must be raw HTML
 *  e.g. "<p>Some text</p>"
 */
@property (atomic, copy, nullable) NSString *epilogue;

/**
 *  Sets the footer for the uploader web interface.
 *
 *  The default value is the application name and version.
 *
 *  @warning Any reserved HTML characters in the string value for this property
 *  must have been replaced by character entities e.g. "&" becomes "&amp;".
 */
@property (atomic, copy, nullable) NSString *footer;

/**
 *  This method is the designated initializer for the class.
 */
- (instancetype)initWithUploadDirectory:(NSString *)path NS_DESIGNATED_INITIALIZER;

/**
 *  A uploader without an upload directory has nothing to serve; use
 *  -initWithUploadDirectory:.
 */
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

@end

/**
 *  Hooks to customize the behavior of WSKWebUploader.
 *
 *  @warning These methods can be called on any GCD thread.
 */
@interface WSKWebUploader (Subclassing)

/**
 *  This method is called to check if a file upload is allowed to complete.
 *  The uploaded file is available for inspection at "tempPath".
 *
 *  The default implementation returns YES.
 */
- (BOOL)shouldUploadFileAtPath:(NSString *)path withTemporaryFile:(NSString *)tempPath;

/**
 *  This method is called to check if a file or directory is allowed to be moved.
 *
 *  The default implementation returns YES.
 */
- (BOOL)shouldMoveItemFromPath:(NSString *)fromPath toPath:(NSString *)toPath;

/**
 *  This method is called to check if a file or directory is allowed to be deleted.
 *
 *  The default implementation returns YES.
 */
- (BOOL)shouldDeleteItemAtPath:(NSString *)path;

/**
 *  This method is called to check if a directory is allowed to be created.
 *
 *  The default implementation returns YES.
 */
- (BOOL)shouldCreateDirectoryAtPath:(NSString *)path;

@end

NS_ASSUME_NONNULL_END

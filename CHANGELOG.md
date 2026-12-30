# Changelog

[English](CHANGELOG.md) | [中文](CHANGELOG_zh.md)

## 1.5.4 - 2026-12-30

- **V4 & V1 signing correctness & Web forbidden-header compliance**: Sort V4 `CanonicalQueryString` by `(encodedKey, encodedValue)` tuples instead of raw `'key=value'` strings (fixing 403 `SignatureDoesNotMatch` on prefix-related query keys like `a` and `a-b`); add missing OSS V1 signed subresources (`continuation-token`, `tagging`, `symlink`, `restore`, `x-oss-traffic-limit`); keep `host` in Web V4 signatures without writing forbidden `Host`/`Date`/`content-length` HTTP headers on Web.
- **Resumable upload authority & stream/HEAD clock-skew hardening**: Rebuild `resumableUpload` progress from remote `_listAllUploadedParts` truth with per-part size validation, validate `effectivePartSize > 0` before division, validate `OSSMultipartUploadCheckpoint` (`bucketName`/`endpoint`/normalized `objectKey`/`fromJson`), and isolate `onCheckpoint` persistence errors from part network retries; add `OSSException.fromDioExceptionAsync` for `ResponseBody` stream error XML parsing & clock-skew retry, support HEAD 403 clock-skew calibration with ±7-day bounds and shared per-endpoint offset cache.
- **Cancellation, logging & modular refactor**: Prevent STS refresh failure storms via `CancelToken`-aware `_CredentialsRefreshCoordinator`, fix `cancelRequest(ossObjectKey)` for multipart uploads, normalize `PartInfo.eTag` quotes, validate `listObjectsV2` prefix/startAfter by UTF-8 bytes, sanitize `OSSLogInterceptor` bodies, split `multipart_upload_impl.dart` into <=800L part modules, and add `tool/check_architecture_boundary.dart`.

## 1.5.3 - 2026-12-30

- **External `Dio` isolation & secret redaction**: When `OSSConfig.dio` is supplied, reuse only `externalDio.httpClientAdapter` and base timeout options without inheriting host `externalDio.interceptors` (preventing business auth/pre-handle interceptors from polluting OSS signatures or leaking internal headers); sanitize exception logs in `OSSRequestHandler` through `OSSLogInterceptor.sanitizeText` instead of passing raw `DioException` objects to `dart:developer` `log`; default `OSSConfig.toJson({bool includeSecrets = false})` to redacting `accessKeySecret` and `securityToken` as `'***'` (preserving plaintext only when `includeSecrets: true`).
- **Full-lifecycle multipart STS refresh**: Generalize single-flight STS credential refresh via `_runWithStsRefresh` across `initiateMultipartUpload`, `listParts`, `_uploadPartWithRetry`, `completeMultipartUpload`, and `_abortUploadSafely` (recognizing `403` `SecurityTokenExpired`, `InvalidAccessKeyId`, and `SignatureDoesNotMatch`), preventing orphaned multipart parts when STS tokens expire mid-upload.
- **Scalability, stream cancellation & clock-skew self-healing**: Replace `List.removeAt(0)` with `dart:collection` `Queue.removeFirst()` in `Semaphore` and `Lock` to eliminate $O(N^2)$ waiter queue overhead; replace `await for` in `multipartUploadFromStream` with a `StreamSubscription` + `CancelTokenLink` so cancelling a slow or stalled stream aborts immediately without hanging; switch `resumableUpload` and indexed multipart uploads to a fixed `maxConcurrency` worker pool instead of pre-allocating up to 10,000 closures/futures; add automatic `403 RequestTimeTooSkewed` clock-offset calibration and single retry using a pure-Dart RFC 1123 HTTP date parser (`DateFormatter.parseHttpDate`, Wasm/Web-safe, configurable via `OSSConfig.enableClockSkewRetry`, default `true`).

## 1.5.2 - 2026-12-29

- **Multipart upload reliability & progress**: Add optional `partRetryCount` (default `2`) with cancellable exponential backoff for transient network/5xx/timeout part errors (failing immediately on cancellation or 4xx), aggregate real-time per-part `onSendProgress` via `partSentBytes`, skip redundant `listParts` RTT on fresh `resumableUpload` calls without an existing checkpoint, and add optional `onCredentialsExpired` STS refresh callback serialized across concurrent parts.
- **Web/Wasm streaming & header compatibility**: Add `multipartUploadFromBytes` and `multipartUploadFromStream` without local `File` dependency; omit the browser-forbidden `Date` request header on Web/Wasm targets while keeping `x-oss-date` and identical V1/V4 signatures.
- **Async IO, cancellation leak fix & config validation**: Replace sync file checks in async `multipartUpload`/`resumableUpload`/`putObject` paths with async `exists()`/`length()`/`stat()` (adding `fromFileAsync` & `matchesFileAsync` on `OSSMultipartUploadCheckpoint`); replace accumulating `parentToken.whenCancel.then(...)` closures with an `Expando`-backed detachable `CancelTokenLink` disposed in `finally`; validate required and optional fields in `OSSConfig.fromJson` with clear `ArgumentError` messages.

## 1.5.1 - 2026-12-29

- **V1 & V4 signing fixes**: Properly decode segment characters (`+`, `#`, `?`, `&`, `=`, `%`), unconditionally prepend `/$bucket`, omit empty `CanonicalizedOSSHeaders` newline, normalize V4 `additionalHeaders` casing & leading `/` across all signing/URL builders, and deduplicate `Date`/`Authorization`/`x-oss-*` headers case-insensitively.
- **Cancellation, multipart & lifecycle hardening**: Track per-request `CancelToken` sets per `fileKey` and bind `getObjectStream` cancellation to stream completion; allow `< 100KB` single-part multipart uploads, abort sibling parts on first failure, emit spec-compliant `CompleteMultipartUpload` XML (`<PartNumber>` + `<ETag>` only), and merge caller `queryParameters` across multipart APIs.
- **STS, error mapping & logging security**: Preserve dynamic STS providers in `OSSConfig.copyWith()`, avoid closing borrowed `Dio` adapters on `dispose(force: true)`, unify `OSSException.fromDioException` error wrapping & `getObjectMeta` 404 vs parse-error handling, default `enableLogInterceptor = false`, and redact presigned query secrets in error logs.

## 1.5.0 - 2026-12-24

- **Web/WASM cross-platform support**: Isolate `dart:io` behind conditional exports (`io_shim_io.dart` default / `if (dart.library.js_interop) io_shim_stub.dart`) and replace `HttpDate.format` with pure Dart `DateFormatter.formatHttpDate`.
- **Robust XML parsing**: Migrate XML response parsing from regular expressions to `package:xml` (`xml_utils.dart`), supporting namespaces/entities and fixing multi `<CommonPrefixes>` parsing in `ListMultipartUploadsResult`.
- **Streaming upload & Dio isolation**: Fix empty `params` dropping cancel tokens and progress callbacks; refactor `_uploadPartStreaming` to an `async*` streaming generator with `try/finally` cleanup; derive an isolated `Dio` instance when an external client is supplied and clear matching `_defaultInstance` on `dispose()`.
- Add `test/wave1_fixes_regression_test.dart` and `test/wave2_web_and_xml_test.dart`.

## 1.4.4 - 2026-12-14

- Mount `config.interceptors` onto the SDK `Dio` instance during `OSSClient` initialization.
- Redact sensitive presigned query parameters (`Signature`, `x-oss-security-token`, `OSSAccessKeyId`, `x-oss-credential`, etc.) and `x-oss-security-token` headers in `OSSLogInterceptor` and `OSSException.toString()`, and guard `OSSConfig.toString()` against short keys (`< 3` chars).
- Fix `OSSRequestManager.getToken()` reusing already-cancelled tokens, use fresh uncancelled `CancelToken` instances when aborting failed multipart/resumable uploads, guard `StreamController` state on cancellation, and serialize checkpoint updates with `Lock`.
- Include `versionId` in V1 subresource canonicalization and look up default V4 signed headers case-insensitively without losing header values; fix `InitiateMultipartUploadImpl` safe `DioException` type check.
- Add `test/ali_yun_oss_fixes_regression_test.dart` regression suite.

## 1.4.3 - 2026-10-08

- Exclude generated `build/` output from Pub archives, including the test cache inadvertently included in 1.4.2. Runtime code is unchanged.

## 1.4.2 - 2026-10-07

- Await upload and interceptor requests before handling their outcome, so asynchronous errors and cancellation propagate with request state cleaned up.
- Add upload failure, cancellation, and state cleanup regressions.

## 1.4.1

### 🐛 Fixes
- Fix potential nullability type promotion loss across `await` boundary in `multipart_upload_impl.dart` under Dart 3.13 strict type inference.

## 1.4.0

### ✨ Enhancements
- Add true multi-instance support for `OSSClient`, allowing separate clients for different buckets, regions, custom domains, or credentials.
- Add the recommended `OSSClient(config)` construction style while keeping `OSSClient.init(config)` for backward compatibility.
- Keep `OSSClient.instance` as a compatibility default instance that points to the latest client created via `OSSClient.init(config)`.
- Add `OSSClient.dispose()` to cancel requests owned by the current client and release SDK-owned HTTP resources.

### 🧪 Tests
- Add regression coverage for multiple independent clients, signing isolation, default instance compatibility, request manager isolation, and `dispose()` behavior.

### 📚 Docs
- Update English and Chinese README examples to recommend explicit `OSSClient(config)` instances.

### 🔄 Compatibility
- Backward compatible for projects that initialize once and use the returned client or `OSSClient.instance`.
- Behavior note: repeated `OSSClient.init(config)` calls now create separate clients and update `OSSClient.instance` to the most recent one instead of failing with `LateInitializationError`.

## 1.3.1

### 📦 Dependencies
- Relax the `xml` dependency constraint to `>=6.6.1 <8.0.0`, allowing projects that still resolve `xml` 6.x to use this package while remaining compatible with `xml` 7.x.

### 🔄 Compatibility
- Backward compatible: dependency constraint adjustment only, no API or behavior changes.

## 1.3.0

### 🐛 Fixes
- Fix OSS V1/V4 signed URLs and request signing for object keys containing spaces, plus signs, parentheses, and non-ASCII characters.
- Fix V4 canonical query sorting to use OSS UriEncode output, matching Aliyun OSS signature verification rules.
- Fix V1 canonical resource generation so only OSS subresources and response override parameters are included in the signature.
- Fix bucket-root requests such as object listing to sign the bucket resource path correctly.
- Fix `getObjectMeta` to use `HEAD` consistently.
- Fix multipart part uploads to send byte data as a stream.
- Prevent `OSSRequestParams.queryParameters` and direct query parameter maps from being mutated during signing.

### ✨ Enhancements
- Add shared OSS UriEncode handling for request URLs and signing code.
- Export `ListBucketResultV2` and `ObjectMeta` from the public models barrel.
- Add regression tests for signature encoding, bucket-root signing, and query parameter immutability.
- Add opt-in live OSS integration tests that require explicit environment variables and do not read local credential files.

### 📦 Dependencies
- Update `crypto` to `^3.0.7`, `dio` to `^5.9.2`, `xml` to `^7.0.1`, `lints` to `^6.1.0`, and `test` to `^1.31.1`.

### 🔄 Compatibility
- Backward compatible: fixes signature correctness and URL encoding behavior without API-breaking changes.

## 1.2.3

### ✨ Enhancements
- OSSLogInterceptor: Switch to grouped logs per request/response/error to reduce console noise.
- Add `groupPrint` parameter (default: true). Set `groupPrint: false` to revert legacy per-line logging.
- Increase default `maxLogLength` from 500 to 4000 to reduce truncation.
- Keep sensitive header masking and size-only prints for binary bodies.
- Default logging function restored to `print`.

### 🔄 Compatibility
- Backward compatible: additive behavior only, no breaking changes.

## 1.2.2

### 🐛 Fixes
- Fix: 403 on V4 header-signing requests when using STS.
  - Explicitly include `host` in AdditionalHeaders for header signing.
  - Ensure `x-oss-security-token` is signed when STS is present.
  - Canonical headers now auto-include existing `x-oss-*`, `content-type`, and `content-md5` per Aliyun docs.
  - Related: #6.

### 🔄 Compatibility
- Backward compatible: behavioral convergence to spec, no breaking changes.

### 📚 Docs
- Reference: Aliyun OSS "Add signatures to URLs (V4)".

## 1.2.1

### ✨ Enhancements
- Add: object deletion implementation (`deleteObject`).
- Add: Objects Listing V2 (`listObjectsV2`) with pagination, prefix and delimiter; introduce result model `ListBucketResultV2`.
- Add: Object metadata model `ObjectMeta` for richer object info parsing.
- Add: `Service` interface and error type extensions for unified service APIs and error semantics.
- Improve: `getObject` implementation robustness.
- Docs/Example: update `example/example.dart` to showcase new capabilities.

### 🔄 Compatibility
- Backward compatible: additive changes only, no breaking changes.

### 📚 Docs
- Update CHANGELOG for 1.2.1.

## 1.2.0

### ✨ Major New Features

#### 🌐 Custom Domain (CNAME) Support
- **Enterprise-Grade Domain Customization**: Full support for custom domain names (CNAME) configuration
  - Added `cname` parameter to `OSSConfig` class for seamless custom domain integration
  - Enhanced `buildOssUri` method to automatically select appropriate domain format
  - Complete V1 and V4 signature algorithm support for custom domains
  - Signed URL generation fully compatible with custom domain configurations
  - Resolves **GitHub Issue #3**: 【功能请求】支持一下自定义域名

#### 🔧 Advanced Query Parameters Support
- **Flexible URL Query Parameter Handling**: Enhanced V4 signature URLs with custom query parameter support
  - Added `queryParameters` support for image processing and other advanced OSS features
  - Example: `?x-oss-process=image/resize,l_100` for image transformation
  - Built-in parameter conflict detection to prevent OSS reserved parameter conflicts
  - Maintained API consistency by adding equivalent functionality to V1 signatures
  - Comprehensive validation and error handling for parameter safety
  - Resolves **GitHub Issue #5**: 【功能请求】url请求的v4签名增加自定义queryParams

### 🛠️ Technical Implementation

#### Custom Domain Architecture
- **Backward Compatible Design**: Default `cname=false` preserves existing behavior
- **Flexible URI Construction**: Smart domain selection based on configuration
- **Complete Signature Support**: Both V1 and V4 algorithms handle custom domains seamlessly
- **Enterprise Ready**: Perfect for brand consistency and corporate requirements

#### Query Parameters Enhancement
- **Type-Safe Parameter Handling**: Robust validation prevents configuration conflicts
- **Comprehensive Testing**: Full test coverage for all parameter combinations
- **Developer-Friendly API**: Intuitive parameter passing with clear error messages
- **Performance Optimized**: Efficient parameter processing without overhead

### 📚 Documentation & Examples
- **Complete CNAME Documentation**: Detailed setup guides in both English and Chinese README
- **Dedicated Example Programs**:
  - `example/cname_demo.dart` - Complete CNAME functionality demonstration
  - `example/query_params_example.dart` - Advanced query parameter usage examples
- **Integrated Main Examples**: Enhanced `example/example.dart` with new feature demonstrations
- **Comprehensive Code Comments**: Detailed inline documentation for all new features

### 🧪 Testing & Quality Assurance
- **Extensive Test Coverage**:
  - `test/cname_test.dart` - Complete CNAME functionality testing
  - `test/query_params_test.dart` - Comprehensive query parameter validation
- **Backward Compatibility Verified**: All existing functionality remains unchanged
- **Cross-Platform Testing**: Validated on multiple Dart/Flutter environments
- **Performance Benchmarking**: Ensured no performance regression with new features

### 🔄 Migration & Compatibility
- **Zero Breaking Changes**: Existing code continues to work without modifications
- **Optional Feature Adoption**: New features are opt-in, maintaining stability
- **Clear Upgrade Path**: Simple configuration changes to enable new capabilities
- **Production Ready**: Thoroughly tested for enterprise deployment scenarios

## 1.1.0

### ✨ Major New Features

#### 🔐 Dynamic Credential Management
- **Dynamic AccessKey/Secret/STS Token Support**: Enhanced `OSSConfig` to support dynamic credential retrieval
  - Added `accessKeyIdProvider`, `accessKeySecretProvider`, and `securityTokenProvider` functions
  - Enables automatic STS token refresh without client reinitialization
  - Maintains backward compatibility with static credential configuration via `OSSConfig.static()`
  - Perfect for production environments requiring automatic credential rotation

#### 📤 Extended Upload Methods
- **Multi-Type Upload Support**: Added convenient upload methods for different data types
  - `putObjectFromString()` - Upload string content with automatic UTF-8 encoding
  - `putObjectFromBytes()` - Upload byte array data directly
  - Maintains full compatibility with existing `putObject()` for file uploads
  - Implemented as extension methods in implementation classes, keeping interfaces clean

### 📚 Documentation & Examples
- **Enhanced STS Documentation**: Complete examples for both static and dynamic STS token management
- **Comprehensive Examples**: Added examples for all upload types in `example.dart`
- **README Synchronization**: Ensured complete correspondence between English and Chinese versions

### 🧪 Testing & Quality
- **Comprehensive Test Coverage**: Added extensive unit tests for new functionality
- **All Tests Passing**: 21/21 tests pass, including new multi-type upload tests
- **Signature Compatibility**: Verified compatibility with both V1 and V4 signature algorithms

## 1.0.4

### Bug Fixes
- 🐛 Fixed type mismatch in `createSignedHeaders` method
- 🔨 Improved header content-type extraction to avoid runtime type errors

## 1.0.3

### Code Refactoring and Interface Improvements
- ✨ Bump version to 1.0.3
- 🔨 Optimized createSignedHeaders method

## 1.0.2

### Code Refactoring and Interface Improvements
- Added queryParameters parameter to OSSRequestParams class for unified query parameter handling
- Refactored URI building logic into a dedicated buildOssUri method
- Improved handling of complex query parameter types using jsonEncode
- Updated all implementation classes to use the unified query parameter approach
- Removed redundant URI construction code across implementation classes
- Optimized createSignedHeaders method by removing uri parameter and adding queryParameters support

### Bug Fixes
- Updated repository links in package metadata

## 1.0.1

### Interface Improvements
- Unified progress callback parameters by moving all to OSSRequestParams class
- Added onSendProgress parameter to OSSRequestParams class
- Removed standalone onSendProgress/onProgress parameters from methods
- Updated all network requests to use the unified progress callback approach
- Updated example code to use the new parameter passing approach
- Simplified progress display format

### Package Discoverability
- Improved package metadata for better discoverability on pub.dev
- Updated package description and keywords
- Added proper license references

### OSS Signature Improvements
- Fixed V1 and V4 signature URL generation to ensure compatibility with Alibaba Cloud API
- Added signature version selection feature for all example methods
- Optimized code structure by moving signature URL implementation to separate files
- Added DateFormatter utility class for unified date format handling

## 1.0.0

- Initial release
- Support for file upload and download
- Support for large file multipart upload
- Support for upload and download progress monitoring
- Support for multipart upload management operations (list, abort, etc.)
- Support for both V1 and V4 signature algorithms

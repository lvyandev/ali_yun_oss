import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_aliyun_oss/dart_aliyun_oss.dart';
import 'package:dart_aliyun_oss/src/client/request_handler.dart';
import 'package:dart_aliyun_oss/src/client/request_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

typedef _AdapterHandler = Future<ResponseBody> Function(
  RequestOptions options,
  Stream<Uint8List>? requestStream,
  Future<void>? cancelFuture,
);

class _MockAdapter implements HttpClientAdapter {
  _MockAdapter(this.handler);

  final _AdapterHandler handler;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    return handler(options, requestStream, cancelFuture);
  }
}

class _HeaderInjectingInterceptor extends Interceptor {
  _HeaderInjectingInterceptor({
    required this.headerName,
    required this.headerValue,
  });

  final String headerName;
  final String headerValue;
  int requestCount = 0;

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    requestCount++;
    options.headers[headerName] = headerValue;
    handler.next(options);
  }
}

ResponseBody _xmlBody(
  String xml, {
  int statusCode = 200,
  Map<String, List<String>>? extraHeaders,
}) {
  return ResponseBody.fromString(
    xml,
    statusCode,
    headers: <String, List<String>>{
      Headers.contentTypeHeader: <String>['application/xml'],
      ...?extraHeaders,
    },
  );
}

OSSClient _createClient(
  HttpClientAdapter adapter, {
  OSSConfig? config,
}) {
  final Dio dio = Dio()..httpClientAdapter = adapter;
  final OSSConfig effectiveConfig = (config ??
          OSSConfig.static(
            accessKeyId: 'ak-v153',
            accessKeySecret: 'sk-v153',
            bucketName: 'test-bucket',
            endpoint: 'oss-cn-hangzhou.aliyuncs.com',
            region: 'cn-hangzhou',
          ))
      .copyWith(dio: dio);
  return OSSClient(effectiveConfig);
}

Future<int> _drainLength(Stream<Uint8List>? stream) async {
  if (stream == null) {
    return 0;
  }
  int total = 0;
  await for (final Uint8List chunk in stream) {
    total += chunk.length;
  }
  return total;
}

Future<String> _drainString(Stream<Uint8List>? stream) async {
  if (stream == null) {
    return '';
  }
  final List<int> bytes = <int>[];
  await for (final Uint8List chunk in stream) {
    bytes.addAll(chunk);
  }
  return utf8.decode(bytes);
}

void main() {
  group('v1.5.3 [P0-5] 外部 Dio 拦截器隔离、日志脱敏与配置密钥保护', () {
    test('OSSClient 传入带业务拦截器的 externalDio 时绝不执行外部拦截器，仅复用适配器与基础超时', () async {
      final _HeaderInjectingInterceptor hostBusinessInterceptor =
          _HeaderInjectingInterceptor(
        headerName: 'X-Host-Biz-Token',
        headerValue: 'secret-biz-jwt',
      );
      final _HeaderInjectingInterceptor explicitOssInterceptor =
          _HeaderInjectingInterceptor(
        headerName: 'X-OSS-Explicit',
        headerValue: 'allowed',
      );

      RequestOptions? capturedOptions;
      final Dio externalDio = Dio(
        BaseOptions(
          connectTimeout: const Duration(seconds: 7),
          receiveTimeout: const Duration(seconds: 19),
          sendTimeout: const Duration(seconds: 23),
          headers: <String, dynamic>{
            'X-Host-Default-Header': 'must-not-leak',
          },
        ),
      )
        ..httpClientAdapter = _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          capturedOptions = options;
          return ResponseBody.fromBytes(<int>[1, 2, 3], 200);
        })
        ..interceptors.add(hostBusinessInterceptor);

      final OSSClient client = OSSClient(
        OSSConfig.static(
          accessKeyId: 'ak-iso',
          accessKeySecret: 'sk-iso',
          bucketName: 'test-bucket',
          endpoint: 'oss-cn-hangzhou.aliyuncs.com',
          region: 'cn-hangzhou',
          dio: externalDio,
          interceptors: <Interceptor>[explicitOssInterceptor],
        ),
      );
      addTearDown(() {
        client.dispose();
        externalDio.close(force: true);
      });

      await client.getObject('isolated.bin');

      expect(hostBusinessInterceptor.requestCount, 0);
      expect(explicitOssInterceptor.requestCount, 1);
      expect(capturedOptions, isNotNull);
      expect(capturedOptions!.headers.containsKey('X-Host-Biz-Token'), isFalse);
      expect(
        capturedOptions!.headers.containsKey('X-Host-Default-Header'),
        isFalse,
      );
      expect(capturedOptions!.headers['X-OSS-Explicit'], 'allowed');
      expect(capturedOptions!.connectTimeout, const Duration(seconds: 7));
      expect(capturedOptions!.receiveTimeout, const Duration(seconds: 19));
      expect(capturedOptions!.sendTimeout, const Duration(seconds: 23));
    });

    test('OSSRequestHandler 日志异常前统一经过 OSSLogInterceptor.sanitizeText 脱敏', () async {
      final List<(String, Object?)> recordedLogs = <(String, Object?)>[];
      final OSSRequestHandler handler = OSSRequestHandler(
        Dio(),
        OSSRequestManager(),
        logger: (String message, {Object? error, StackTrace? stackTrace}) {
          recordedLogs.add((message, error));
        },
      );

      const String leakyUrl =
          'https://test-bucket.oss-cn-hangzhou.aliyuncs.com/secret.pdf'
          '?OSSAccessKeyId=AK_LEAK_001'
          '&Signature=SIG_LEAK_002%3D'
          '&x-oss-security-token=STS_LEAK_003'
          '&x-oss-credential=CRED_LEAK_004';

      await expectLater(
        handler.executeRequest<void>('upload-key', null, (_) async {
          throw DioException(
            requestOptions: RequestOptions(
              path: leakyUrl,
              method: 'PUT',
              headers: <String, dynamic>{
                'Authorization': 'OSS AK_LEAK_001:RAW_HEADER_SIG',
                'x-oss-security-token': 'STS_HEADER_LEAK_005',
              },
            ),
            message:
                'Upload failed for $leakyUrl Authorization: OSS AK_LEAK_001:RAW_HEADER_SIG',
            response: Response<dynamic>(
              requestOptions: RequestOptions(path: leakyUrl),
              statusCode: 403,
            ),
          );
        }),
        throwsA(isA<DioException>()),
      );

      final Iterable<(String, Object?)> errorEntries =
          recordedLogs.where(((String, Object?) e) => e.$2 != null);
      expect(errorEntries, isNotEmpty);
      final Object loggedError = errorEntries.first.$2!;
      // 绝不将原始 DioException 裸传给日志回调
      expect(loggedError, isA<String>());
      expect(loggedError, isNot(isA<DioException>()));

      final String loggedText = loggedError as String;
      expect(loggedText, isNot(contains('AK_LEAK_001')));
      expect(loggedText, isNot(contains('SIG_LEAK_002')));
      expect(loggedText, isNot(contains('STS_LEAK_003')));
      expect(loggedText, isNot(contains('CRED_LEAK_004')));
      expect(loggedText, isNot(contains('RAW_HEADER_SIG')));
      expect(loggedText, contains('***MASKED***'));
    });

    test('OSSConfig.toJson() 默认隐匿 accessKeySecret 与 securityToken，includeSecrets: true 保留明文', () {
      final OSSConfig config = OSSConfig.static(
        accessKeyId: 'ak-public-id',
        accessKeySecret: 'super-secret-key',
        securityToken: 'sts-super-secret-token',
        bucketName: 'test-bucket',
        endpoint: 'oss-cn-hangzhou.aliyuncs.com',
        region: 'cn-hangzhou',
      );

      final Map<String, dynamic> defaultJson = config.toJson();
      expect(defaultJson['accessKeyId'], 'ak-public-id');
      expect(defaultJson['accessKeySecret'], '***');
      expect(defaultJson['securityToken'], '***');
      expect(defaultJson['enableClockSkewRetry'], isTrue);

      final Map<String, dynamic> fullJson =
          config.toJson(includeSecrets: true);
      expect(fullJson['accessKeySecret'], 'super-secret-key');
      expect(fullJson['securityToken'], 'sts-super-secret-token');

      final OSSConfig roundTrip = OSSConfig.fromJson(fullJson);
      expect(roundTrip.accessKeySecret, 'super-secret-key');
      expect(roundTrip.securityToken, 'sts-super-secret-token');
    });
  });

  group('v1.5.3 [P0-5] 分片上传全生命周期 STS 过期刷新（initiate / listParts / complete / abort）', () {
    test('initiate 与 complete 阶段遭遇 403 SecurityTokenExpired 自动单飞刷新并成功完成', () async {
      String token = 'token-v1';
      int refreshCount = 0;
      int initAttempts = 0;
      int completeAttempts = 0;

      final OSSConfig dynamicConfig = OSSConfig(
        accessKeyIdProvider: () => 'ak-sts',
        accessKeySecretProvider: () => 'sk-sts',
        securityTokenProvider: () => token,
        bucketName: 'test-bucket',
        endpoint: 'oss-cn-hangzhou.aliyuncs.com',
        region: 'cn-hangzhou',
      );

      final OSSClient client = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          final String method = options.method.toUpperCase();
          final Map<String, String> qp = options.uri.queryParameters;
          final String? currentToken =
              options.headers['x-oss-security-token']?.toString();

          if (method == 'POST' && qp.containsKey('uploads')) {
            initAttempts++;
            if (currentToken == 'token-v1') {
              return _xmlBody(
                '<Error><Code>SecurityTokenExpired</Code></Error>',
                statusCode: 403,
              );
            }
            return _xmlBody(
              '<InitiateMultipartUploadResult>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>lifecycle.bin</Key>'
              '<UploadId>up-lifecycle</UploadId>'
              '</InitiateMultipartUploadResult>',
            );
          }

          if (method == 'PUT' && qp.containsKey('partNumber')) {
            await _drainLength(requestStream);
            return ResponseBody.fromString(
              '',
              200,
              headers: <String, List<String>>{
                'ETag': <String>['"etag-${qp['partNumber']}"'],
              },
            );
          }

          if (method == 'POST' && qp.containsKey('uploadId')) {
            await _drainString(requestStream);
            completeAttempts++;
            // 模拟大文件上传耗时接近 15 分钟，complete 阶段 token-v2 再次过期
            if (currentToken == 'token-v2') {
              return _xmlBody(
                '<Error><Code>SecurityTokenExpired</Code></Error>',
                statusCode: 403,
              );
            }
            return _xmlBody(
              '<CompleteMultipartUploadResult>'
              '<Location>https://test-bucket.oss-cn-hangzhou.aliyuncs.com/lifecycle.bin</Location>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>lifecycle.bin</Key>'
              '<ETag>"etag-complete"</ETag>'
              '</CompleteMultipartUploadResult>',
            );
          }

          return _xmlBody('<Error/>', statusCode: 501);
        }),
        config: dynamicConfig,
      );
      addTearDown(client.dispose);

      final Response<CompleteMultipartUploadResult> res =
          await client.multipartUploadFromBytes(
        Uint8List(240 * 1024),
        'lifecycle.bin',
        numberOfParts: 2,
        maxConcurrency: 2,
        onCredentialsExpired: () async {
          refreshCount++;
          token = 'token-v${refreshCount + 1}';
        },
      );

      expect(res.data?.key, 'lifecycle.bin');
      expect(initAttempts, 2);
      expect(completeAttempts, 2);
      expect(refreshCount, 2);
    });

    test('abort 清理阶段遭遇 403 SecurityTokenExpired 自动续签并成功中止避免孤儿分片', () async {
      String token = 'token-initial';
      int refreshCount = 0;
      int abortAttempts = 0;
      bool abortSucceeded = false;

      final OSSConfig dynamicConfig = OSSConfig(
        accessKeyIdProvider: () => 'ak-sts',
        accessKeySecretProvider: () => 'sk-sts',
        securityTokenProvider: () => token,
        bucketName: 'test-bucket',
        endpoint: 'oss-cn-hangzhou.aliyuncs.com',
        region: 'cn-hangzhou',
      );

      final OSSClient client = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          final String method = options.method.toUpperCase();
          final Map<String, String> qp = options.uri.queryParameters;
          final String? currentToken =
              options.headers['x-oss-security-token']?.toString();

          if (method == 'POST' && qp.containsKey('uploads')) {
            return _xmlBody(
              '<InitiateMultipartUploadResult>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>abort-sts.bin</Key>'
              '<UploadId>up-abort-sts</UploadId>'
              '</InitiateMultipartUploadResult>',
            );
          }

          if (method == 'PUT' && qp.containsKey('partNumber')) {
            await _drainLength(requestStream);
            // 返回不可重试的 400 触发整个上传失败并进入 _abortUploadSafely
            return _xmlBody(
              '<Error><Code>InvalidPart</Code></Error>',
              statusCode: 400,
            );
          }

          if (method == 'DELETE' && qp.containsKey('uploadId')) {
            abortAttempts++;
            if (currentToken == 'token-initial') {
              return _xmlBody(
                '<Error><Code>SecurityTokenExpired</Code></Error>',
                statusCode: 403,
              );
            }
            abortSucceeded = true;
            return ResponseBody.fromString('', 204);
          }

          return _xmlBody('<Error/>', statusCode: 501);
        }),
        config: dynamicConfig,
      );
      addTearDown(client.dispose);

      await expectLater(
        client.multipartUploadFromBytes(
          Uint8List(120 * 1024),
          'abort-sts.bin',
          partRetryCount: 0,
          onCredentialsExpired: () async {
            refreshCount++;
            token = 'token-refreshed-for-abort';
          },
        ),
        throwsA(isA<OSSException>()),
      );

      expect(abortAttempts, 2);
      expect(abortSucceeded, isTrue);
      expect(refreshCount, 1);
    });

    test('resumableUpload 在 listParts 阶段遇到 403 InvalidAccessKeyId 自动刷新并继续上传', () async {
      final Directory tempDir = await Directory.systemTemp.createTemp(
        'oss-v153-listparts-',
      );
      addTearDown(() async {
        if (tempDir.existsSync()) {
          await tempDir.delete(recursive: true);
        }
      });

      final File file = File('${tempDir.path}/resume.bin');
      await file.writeAsBytes(List<int>.filled(240 * 1024, 7));

      final OSSMultipartUploadCheckpoint existingCheckpoint =
          await OSSMultipartUploadCheckpoint.fromFileAsync(
        file: file,
        objectKey: 'resume.bin',
        uploadId: 'up-resume-sts',
        partSize: 120 * 1024,
      );

      String token = 'stale-token';
      int listPartsAttempts = 0;
      int refreshCount = 0;

      final OSSConfig dynamicConfig = OSSConfig(
        accessKeyIdProvider: () => 'ak-sts',
        accessKeySecretProvider: () => 'sk-sts',
        securityTokenProvider: () => token,
        bucketName: 'test-bucket',
        endpoint: 'oss-cn-hangzhou.aliyuncs.com',
        region: 'cn-hangzhou',
      );

      final OSSClient client = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          final String method = options.method.toUpperCase();
          final Map<String, String> qp = options.uri.queryParameters;
          final String? currentToken =
              options.headers['x-oss-security-token']?.toString();

          if (method == 'GET' && qp.containsKey('uploadId')) {
            listPartsAttempts++;
            if (currentToken == 'stale-token') {
              return _xmlBody(
                '<Error><Code>InvalidAccessKeyId</Code></Error>',
                statusCode: 403,
              );
            }
            return _xmlBody(
              '<ListPartsResult>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>resume.bin</Key>'
              '<UploadId>up-resume-sts</UploadId>'
              '<PartNumberMarker>0</PartNumberMarker>'
              '<MaxParts>1000</MaxParts>'
              '<IsTruncated>false</IsTruncated>'
              '<Part><PartNumber>1</PartNumber><ETag>"etag-1"</ETag><Size>${120 * 1024}</Size></Part>'
              '</ListPartsResult>',
            );
          }

          if (method == 'PUT' && qp.containsKey('partNumber')) {
            await _drainLength(requestStream);
            return ResponseBody.fromString(
              '',
              200,
              headers: <String, List<String>>{
                'ETag': <String>['"etag-${qp['partNumber']}"'],
              },
            );
          }

          if (method == 'POST' && qp.containsKey('uploadId')) {
            await _drainString(requestStream);
            return _xmlBody(
              '<CompleteMultipartUploadResult>'
              '<Location>https://test-bucket.oss-cn-hangzhou.aliyuncs.com/resume.bin</Location>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>resume.bin</Key>'
              '<ETag>"resume-done"</ETag>'
              '</CompleteMultipartUploadResult>',
            );
          }

          return _xmlBody('<Error/>', statusCode: 501);
        }),
        config: dynamicConfig,
      );
      addTearDown(client.dispose);

      final Response<CompleteMultipartUploadResult> res =
          await client.resumableUpload(
        file,
        'resume.bin',
        checkpoint: existingCheckpoint,
        maxConcurrency: 2,
        onCredentialsExpired: () async {
          refreshCount++;
          token = 'fresh-token';
        },
      );

      expect(res.data?.key, 'resume.bin');
      expect(listPartsAttempts, 2);
      expect(refreshCount, 1);
    });
  });

  group('v1.5.3 [P1-5] 慢流即时取消、队列 FIFO 并发与 Worker 池', () {
    test('multipartUploadFromStream 遇到永不发数据的慢流在 cancelToken.cancel() 后立即终止不挂起', () async {
      bool upstreamCancelled = false;
      int abortCount = 0;
      final Completer<void> initDone = Completer<void>();

      final StreamController<List<int>> stalledController =
          StreamController<List<int>>(
        onCancel: () {
          upstreamCancelled = true;
        },
      );
      addTearDown(() async {
        if (!stalledController.isClosed) {
          await stalledController.close();
        }
      });

      final OSSClient client = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          final String method = options.method.toUpperCase();
          final Map<String, String> qp = options.uri.queryParameters;
          if (method == 'POST' && qp.containsKey('uploads')) {
            if (!initDone.isCompleted) {
              initDone.complete();
            }
            return _xmlBody(
              '<InitiateMultipartUploadResult>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>stalled.bin</Key>'
              '<UploadId>up-stalled</UploadId>'
              '</InitiateMultipartUploadResult>',
            );
          }
          if (method == 'DELETE' && qp.containsKey('uploadId')) {
            abortCount++;
            return ResponseBody.fromString('', 204);
          }
          return _xmlBody('<Error/>', statusCode: 501);
        }),
      );
      addTearDown(client.dispose);

      final CancelToken cancelToken = CancelToken();
      final Future<Response<CompleteMultipartUploadResult>> uploadFuture =
          client.multipartUploadFromStream(
        stalledController.stream,
        256 * 1024,
        'stalled.bin',
        cancelToken: cancelToken,
      );

      // 等待初始化完成并进入上游流监听态
      await initDone.future;
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final Stopwatch sw = Stopwatch()..start();
      cancelToken.cancel('user aborted stalled stream');

      await expectLater(
        uploadFuture.timeout(const Duration(seconds: 2)),
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.requestCancelled,
          ),
        ),
      );
      sw.stop();

      expect(sw.elapsedMilliseconds, lessThan(1000));
      expect(upstreamCancelled, isTrue);
      expect(abortCount, 1);
    });

    test('Semaphore 与 Lock 高并发 FIFO 顺序释放正确且严格遵守并发上限', () async {
      // 1. Semaphore: maxCount = 1 时按严格 FIFO 顺序唤醒 200 个等待者
      final Semaphore binarySem = Semaphore(1);
      final List<int> semOrder = <int>[];
      await binarySem.acquire();
      final List<Future<void>> semWaiters = List<Future<void>>.generate(
        200,
        (int i) => binarySem.acquire().then((_) {
          semOrder.add(i);
          binarySem.release();
        }),
      );
      binarySem.release();
      await Future.wait(semWaiters);
      expect(semOrder, List<int>.generate(200, (int i) => i));

      // 2. Semaphore: maxCount = 4 高并发压力测试不超并发上限
      final Semaphore poolSem = Semaphore(4);
      int inFlight = 0;
      int peakInFlight = 0;
      await Future.wait(
        List<Future<void>>.generate(100, (int i) async {
          await poolSem.acquire();
          try {
            inFlight++;
            if (inFlight > peakInFlight) {
              peakInFlight = inFlight;
            }
            await Future<void>.delayed(Duration.zero);
          } finally {
            inFlight--;
            poolSem.release();
          }
        }),
      );
      expect(peakInFlight, lessThanOrEqualTo(4));
      expect(inFlight, 0);

      // 3. Lock: 200 个并发临界区调用按 FIFO 串行执行无重入
      final Lock lock = Lock();
      final List<int> lockOrder = <int>[];
      int lockActive = 0;
      int lockPeak = 0;
      await Future.wait(
        List<Future<void>>.generate(
          200,
          (int i) => lock.synchronized(() async {
            lockActive++;
            if (lockActive > lockPeak) {
              lockPeak = lockActive;
            }
            lockOrder.add(i);
            await Future<void>.delayed(Duration.zero);
            lockActive--;
          }),
        ),
      );
      expect(lockPeak, 1);
      expect(lockOrder, List<int>.generate(200, (int i) => i));
    });

    test('Worker 池分片并发调度严格受 maxConcurrency 限制并按需拉取全部分片', () async {
      int activeUploads = 0;
      int peakActiveUploads = 0;
      final Set<int> uploadedPartNumbers = <int>{};

      final OSSClient client = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          final String method = options.method.toUpperCase();
          final Map<String, String> qp = options.uri.queryParameters;
          if (method == 'POST' && qp.containsKey('uploads')) {
            return _xmlBody(
              '<InitiateMultipartUploadResult>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>pool.bin</Key>'
              '<UploadId>up-pool</UploadId>'
              '</InitiateMultipartUploadResult>',
            );
          }
          if (method == 'PUT' && qp.containsKey('partNumber')) {
            activeUploads++;
            if (activeUploads > peakActiveUploads) {
              peakActiveUploads = activeUploads;
            }
            try {
              await _drainLength(requestStream);
              await Future<void>.delayed(const Duration(milliseconds: 5));
              final int pn = int.parse(qp['partNumber']!);
              uploadedPartNumbers.add(pn);
              return ResponseBody.fromString(
                '',
                200,
                headers: <String, List<String>>{
                  'ETag': <String>['"etag-$pn"'],
                },
              );
            } finally {
              activeUploads--;
            }
          }
          if (method == 'POST' && qp.containsKey('uploadId')) {
            await _drainString(requestStream);
            return _xmlBody(
              '<CompleteMultipartUploadResult>'
              '<Location>https://test-bucket.oss-cn-hangzhou.aliyuncs.com/pool.bin</Location>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>pool.bin</Key>'
              '<ETag>"pool-done"</ETag>'
              '</CompleteMultipartUploadResult>',
            );
          }
          return _xmlBody('<Error/>', statusCode: 501);
        }),
      );
      addTearDown(client.dispose);

      // 12 个分片，maxConcurrency = 3
      final Uint8List data = Uint8List(12 * 100 * 1024);
      final Response<CompleteMultipartUploadResult> res =
          await client.multipartUploadFromBytes(
        data,
        'pool.bin',
        numberOfParts: 12,
        maxConcurrency: 3,
      );

      expect(res.data?.key, 'pool.bin');
      expect(peakActiveUploads, lessThanOrEqualTo(3));
      expect(peakActiveUploads, greaterThanOrEqualTo(2));
      expect(uploadedPartNumbers.length, 12);
    });
  });

  group('v1.5.3 [P1-5] 时钟偏移自愈（403 RequestTimeTooSkewed + 纯 Dart RFC1123 解析）', () {
    test('DateFormatter.parseHttpDate 纯 Dart 解析 RFC1123/RFC850/asctime 并拒绝非法日期', () {
      final DateTime expected = DateTime.utc(2026, 12, 30, 12, 34, 56);
      final String formatted = DateFormatter.formatHttpDate(expected);
      expect(formatted, 'Wed, 30 Dec 2026 12:34:56 GMT');
      expect(DateFormatter.parseHttpDate(formatted), expected);
      expect(
        DateFormatter.parseHttpDate('Wednesday, 30-Dec-26 12:34:56 GMT'),
        expected,
      );
      expect(
        DateFormatter.parseHttpDate('Wed Dec 30 12:34:56 2026'),
        expected,
      );
      expect(DateFormatter.parseHttpDate('not-a-date'), isNull);
      expect(
        DateFormatter.parseHttpDate('Mon, 30 Feb 2026 12:34:56 GMT'),
        isNull,
      );
    });

    test('403 RequestTimeTooSkewed 配合响应 Date 头自动校准偏移、重签重试并被后续请求复用', () async {
      // 模拟服务端时钟比本机快 25 分钟
      final DateTime simulatedServerNow =
          DateTime.now().toUtc().add(const Duration(minutes: 25));
      final List<String?> seenOssDates = <String?>[];
      final List<String?> seenAuthHeaders = <String?>[];
      int getAttempts = 0;

      final OSSClient client = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          getAttempts++;
          final String? dateHeader = options.headers['date']?.toString();
          final String? ossDateHeader =
              options.headers['x-oss-date']?.toString();
          seenOssDates.add(ossDateHeader);
          seenAuthHeaders.add(options.headers['authorization']?.toString());

          final DateTime? reqTime = dateHeader != null
              ? DateFormatter.parseHttpDate(dateHeader)
              : null;
          final bool isSkewed = reqTime == null ||
              reqTime.difference(simulatedServerNow).abs() >
                  const Duration(minutes: 5);

          if (isSkewed) {
            return _xmlBody(
              '<Error>'
              '<Code>RequestTimeTooSkewed</Code>'
              '<Message>The difference between the request time and the current time is too large.</Message>'
              '</Error>',
              statusCode: 403,
              extraHeaders: <String, List<String>>{
                'date': <String>[
                  DateFormatter.formatHttpDate(simulatedServerNow),
                ],
              },
            );
          }

          return ResponseBody.fromBytes(utf8.encode('skew-recovered'), 200);
        }),
      );
      addTearDown(client.dispose);

      expect(client.clockOffset, Duration.zero);

      final Response<dynamic> firstResponse =
          await client.getObject('skewed.txt');
      expect(utf8.decode(firstResponse.data as List<int>), 'skew-recovered');
      expect(getAttempts, 2);
      expect(seenOssDates.length, 2);
      expect(seenOssDates[0], isNot(equals(seenOssDates[1])));
      expect(seenAuthHeaders[0], isNot(equals(seenAuthHeaders[1])));
      // 客户端记录的 _clockOffset 应接近 +25 分钟（允许几秒执行误差）
      expect(
        (client.clockOffset - const Duration(minutes: 25)).abs(),
        lessThan(const Duration(seconds: 10)),
      );

      // 后续请求直接复用已校准的偏移量，一次成功不再触发 403
      final Response<dynamic> secondResponse =
          await client.getObject('skewed-2.txt');
      expect(utf8.decode(secondResponse.data as List<int>), 'skew-recovered');
      expect(getAttempts, 3);
    });

    test('OSSConfig.enableClockSkewRetry = false 时不自动校准也不重试', () async {
      int attempts = 0;
      final OSSClient client = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          attempts++;
          return _xmlBody(
            '<Error><Code>RequestTimeTooSkewed</Code></Error>',
            statusCode: 403,
            extraHeaders: <String, List<String>>{
              'date': <String>[
                DateFormatter.formatHttpDate(
                  DateTime.now().toUtc().add(const Duration(minutes: 30)),
                ),
              ],
            },
          );
        }),
        config: OSSConfig.static(
          accessKeyId: 'ak-noskew',
          accessKeySecret: 'sk-noskew',
          bucketName: 'test-bucket',
          endpoint: 'oss-cn-hangzhou.aliyuncs.com',
          region: 'cn-hangzhou',
          enableClockSkewRetry: false,
        ),
      );
      addTearDown(client.dispose);

      await expectLater(
        client.getObject('no-retry.txt'),
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.ossErrorCode,
            'ossErrorCode',
            'RequestTimeTooSkewed',
          ),
        ),
      );
      expect(attempts, 1);
      expect(client.clockOffset, Duration.zero);
    });
  });
}

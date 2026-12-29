import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_aliyun_oss/dart_aliyun_oss.dart';
import 'package:dart_aliyun_oss/src/utils/cancel_token_link.dart';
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

ResponseBody _xmlBody(String xml, [int statusCode = 200]) {
  return ResponseBody.fromString(
    xml,
    statusCode,
    headers: <String, List<String>>{
      Headers.contentTypeHeader: <String>['application/xml'],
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
            accessKeyId: 'ak-test',
            accessKeySecret: 'sk-test',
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
  group('v1.5.2 OSSConfig.fromJson 校验', () {
    Map<String, dynamic> validJson() => <String, dynamic>{
          'accessKeyId': 'ak-123',
          'accessKeySecret': 'sk-123',
          'bucketName': 'my-bucket',
          'endpoint': 'oss-cn-hangzhou.aliyuncs.com',
          'region': 'cn-hangzhou',
        };

    test('缺少必填字段或为空字符串时抛出 ArgumentError', () {
      for (final String field in <String>[
        'accessKeyId',
        'accessKeySecret',
        'bucketName',
        'endpoint',
        'region',
      ]) {
        final Map<String, dynamic> missing = validJson()..remove(field);
        expect(
          () => OSSConfig.fromJson(missing),
          throwsA(
            isA<ArgumentError>().having(
              (ArgumentError e) => e.name,
              'name',
              field,
            ),
          ),
          reason: 'missing $field should throw ArgumentError',
        );

        final Map<String, dynamic> nullField = validJson()..[field] = null;
        expect(
          () => OSSConfig.fromJson(nullField),
          throwsA(isA<ArgumentError>()),
          reason: 'null $field should throw ArgumentError',
        );

        final Map<String, dynamic> blankField = validJson()..[field] = '   ';
        expect(
          () => OSSConfig.fromJson(blankField),
          throwsA(isA<ArgumentError>()),
          reason: 'blank $field should throw ArgumentError',
        );

        final Map<String, dynamic> wrongType = validJson()..[field] = 123;
        expect(
          () => OSSConfig.fromJson(wrongType),
          throwsA(isA<ArgumentError>()),
          reason: 'non-string $field should throw ArgumentError',
        );
      }
    });

    test('endpoint 仅含协议前缀或可选字段类型/范围非法时抛出 ArgumentError', () {
      expect(
        () => OSSConfig.fromJson(validJson()..['endpoint'] = 'https:///'),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => OSSConfig.fromJson(validJson()..['securityToken'] = 42),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => OSSConfig.fromJson(validJson()..['cname'] = 'true'),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => OSSConfig.fromJson(validJson()..['enableLogInterceptor'] = 1),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => OSSConfig.fromJson(validJson()..['maxConcurrency'] = 0),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  group('v1.5.2 分片重试、指数退避与 STS 刷新', () {
    test('单片遇到 5xx 与超时会按指数退避重试并最终成功', () async {
      final Map<int, int> attempts = <int, int>{};
      final List<DateTime> part2Timestamps = <DateTime>[];
      int abortCount = 0;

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
              '<Key>retry.bin</Key>'
              '<UploadId>up-retry</UploadId>'
              '</InitiateMultipartUploadResult>',
            );
          }
          if (method == 'PUT' && qp.containsKey('partNumber')) {
            final int partNumber = int.parse(qp['partNumber']!);
            final int count = (attempts[partNumber] ?? 0) + 1;
            attempts[partNumber] = count;
            await _drainLength(requestStream);
            if (partNumber == 2) {
              part2Timestamps.add(DateTime.now());
              if (count == 1) {
                return _xmlBody('<Error><Code>InternalError</Code></Error>', 503);
              }
              if (count == 2) {
                throw DioException.connectionTimeout(
                  requestOptions: options,
                  timeout: const Duration(seconds: 1),
                );
              }
            }
            return ResponseBody.fromString(
              '',
              200,
              headers: <String, List<String>>{
                'ETag': <String>['"etag-$partNumber"'],
              },
            );
          }
          if (method == 'POST' && qp.containsKey('uploadId')) {
            await _drainString(requestStream);
            return _xmlBody(
              '<CompleteMultipartUploadResult>'
              '<Location>https://test-bucket.oss-cn-hangzhou.aliyuncs.com/retry.bin</Location>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>retry.bin</Key>'
              '<ETag>"done"</ETag>'
              '</CompleteMultipartUploadResult>',
            );
          }
          if (method == 'DELETE' && qp.containsKey('uploadId')) {
            abortCount++;
            return ResponseBody.fromString('', 204);
          }
          return _xmlBody('<Error/>', 501);
        }),
      );
      addTearDown(client.dispose);

      final Uint8List data = Uint8List(240 * 1024);
      final Response<CompleteMultipartUploadResult> res =
          await client.multipartUploadFromBytes(
        data,
        'retry.bin',
        numberOfParts: 2,
        maxConcurrency: 1,
        retryBaseDelay: const Duration(milliseconds: 25),
      );

      expect(res.data?.key, 'retry.bin');
      expect(attempts[1], 1);
      expect(attempts[2], 3);
      expect(abortCount, 0);
      expect(part2Timestamps.length, 3);
      // 第二次退避 (50ms) 应长于第一次退避 (25ms)
      final int firstGap =
          part2Timestamps[1].difference(part2Timestamps[0]).inMilliseconds;
      final int secondGap =
          part2Timestamps[2].difference(part2Timestamps[1]).inMilliseconds;
      expect(firstGap, greaterThanOrEqualTo(15));
      expect(secondGap, greaterThanOrEqualTo(35));
    });

    test('单片遇到 4xx 或取消立即终止，不触发重试', () async {
      for (final int statusCode in <int>[400, 403, 404]) {
        int putAttempts = 0;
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
                '<Key>fail.bin</Key>'
                '<UploadId>up-4xx</UploadId>'
                '</InitiateMultipartUploadResult>',
              );
            }
            if (method == 'PUT' && qp.containsKey('partNumber')) {
              putAttempts++;
              await _drainLength(requestStream);
              return _xmlBody(
                '<Error><Code>InvalidRequest</Code></Error>',
                statusCode,
              );
            }
            if (method == 'DELETE' && qp.containsKey('uploadId')) {
              return ResponseBody.fromString('', 204);
            }
            return _xmlBody('<Error/>', 501);
          }),
        );

        await expectLater(
          client.multipartUploadFromBytes(
            Uint8List(16 * 1024),
            'fail.bin',
            retryBaseDelay: const Duration(milliseconds: 1),
          ),
          throwsA(isA<OSSException>()),
        );
        expect(putAttempts, 1, reason: 'HTTP $statusCode must not retry');
        client.dispose();
      }
    });

    test('并发分片遇到 SecurityTokenExpired 时仅刷新一次 STS 并使用新凭据重试成功', () async {
      String currentToken = 'expired-token';
      int refreshCalls = 0;
      final List<String?> seenTokens = <String?>[];

      final OSSConfig dynamicConfig = OSSConfig(
        accessKeyIdProvider: () => 'ak-dyn',
        accessKeySecretProvider: () => 'sk-dyn',
        securityTokenProvider: () => currentToken,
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
          if (method == 'POST' && qp.containsKey('uploads')) {
            return _xmlBody(
              '<InitiateMultipartUploadResult>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>sts.bin</Key>'
              '<UploadId>up-sts</UploadId>'
              '</InitiateMultipartUploadResult>',
            );
          }
          if (method == 'PUT' && qp.containsKey('partNumber')) {
            await _drainLength(requestStream);
            final String? token =
                options.headers['x-oss-security-token']?.toString();
            seenTokens.add(token);
            if (token == 'expired-token') {
              await Future<void>.delayed(const Duration(milliseconds: 10));
              return _xmlBody(
                '<Error><Code>SecurityTokenExpired</Code></Error>',
                403,
              );
            }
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
              '<Location>https://test-bucket.oss-cn-hangzhou.aliyuncs.com/sts.bin</Location>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>sts.bin</Key>'
              '<ETag>"sts-done"</ETag>'
              '</CompleteMultipartUploadResult>',
            );
          }
          return _xmlBody('<Error/>', 501);
        }),
        config: dynamicConfig,
      );
      addTearDown(client.dispose);

      final Response<CompleteMultipartUploadResult> res =
          await client.multipartUploadFromBytes(
        Uint8List(240 * 1024),
        'sts.bin',
        numberOfParts: 2,
        maxConcurrency: 2,
        partRetryCount: 0,
        onCredentialsExpired: () async {
          refreshCalls++;
          await Future<void>.delayed(const Duration(milliseconds: 15));
          currentToken = 'fresh-token';
        },
      );

      expect(res.data?.key, 'sts.bin');
      expect(refreshCalls, 1);
      expect(seenTokens.where((String? t) => t == 'fresh-token').length, 2);
    });
  });

  group('v1.5.2 实时聚合字节进度与字节流分片上传', () {
    test('partSentBytes 实时聚合多片在途字节进度并在重试时回退失败片进度', () async {
      final List<(int, int)> totalProgress = <(int, int)>[];
      int part2Attempt = 0;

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
              '<Key>prog.bin</Key>'
              '<UploadId>up-prog</UploadId>'
              '</InitiateMultipartUploadResult>',
            );
          }
          if (method == 'PUT' && qp.containsKey('partNumber')) {
            final int partNumber = int.parse(qp['partNumber']!);
            final int partLen = await _drainLength(requestStream);
            options.onSendProgress?.call(partLen ~/ 2, partLen);
            if (partNumber == 2 && ++part2Attempt == 1) {
              return _xmlBody('<Error><Code>InternalError</Code></Error>', 500);
            }
            options.onSendProgress?.call(partLen, partLen);
            return ResponseBody.fromString(
              '',
              200,
              headers: <String, List<String>>{
                'ETag': <String>['"etag-$partNumber"'],
              },
            );
          }
          if (method == 'POST' && qp.containsKey('uploadId')) {
            await _drainString(requestStream);
            return _xmlBody(
              '<CompleteMultipartUploadResult>'
              '<Location>https://test-bucket.oss-cn-hangzhou.aliyuncs.com/prog.bin</Location>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>prog.bin</Key>'
              '<ETag>"prog-done"</ETag>'
              '</CompleteMultipartUploadResult>',
            );
          }
          return _xmlBody('<Error/>', 501);
        }),
      );
      addTearDown(client.dispose);

      const int totalSize = 240 * 1024;
      await client.multipartUploadFromBytes(
        Uint8List(totalSize),
        'prog.bin',
        numberOfParts: 2,
        maxConcurrency: 1,
        retryBaseDelay: Duration.zero,
        params: OSSRequestParams(
          onSendProgress: (int sent, int total) {
            totalProgress.add((sent, total));
          },
        ),
      );

      // 包含分片内部 50% 的实时中间进度（而非仅整片 0 / 120KB / 240KB 跳变）
      expect(
        totalProgress.any(((int, int) p) => p.$1 == 60 * 1024 && p.$2 == totalSize),
        isTrue,
      );
      expect(
        totalProgress.any(((int, int) p) => p.$1 == 180 * 1024 && p.$2 == totalSize),
        isTrue,
      );
      expect(totalProgress.last, (totalSize, totalSize));
    });

    test('multipartUploadFromStream 支持任意分块大小、重试与内容一致性，并在长度不匹配时中止', () async {
      final List<int> payload = List<int>.generate(
        260 * 1024,
        (int i) => i % 251,
      );
      final Map<int, List<int>> receivedParts = <int, List<int>>{};
      int part2Attempts = 0;
      int abortCount = 0;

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
              '<Key>stream.bin</Key>'
              '<UploadId>up-stream</UploadId>'
              '</InitiateMultipartUploadResult>',
            );
          }
          if (method == 'PUT' && qp.containsKey('partNumber')) {
            final int partNumber = int.parse(qp['partNumber']!);
            final List<int> partBytes = <int>[];
            if (requestStream != null) {
              await for (final Uint8List chunk in requestStream) {
                partBytes.addAll(chunk);
              }
            }
            if (partNumber == 2 && ++part2Attempts == 1) {
              return _xmlBody('<Error><Code>InternalError</Code></Error>', 502);
            }
            receivedParts[partNumber] = partBytes;
            return ResponseBody.fromString(
              '',
              200,
              headers: <String, List<String>>{
                'ETag': <String>['"etag-$partNumber"'],
              },
            );
          }
          if (method == 'POST' && qp.containsKey('uploadId')) {
            await _drainString(requestStream);
            return _xmlBody(
              '<CompleteMultipartUploadResult>'
              '<Location>https://test-bucket.oss-cn-hangzhou.aliyuncs.com/stream.bin</Location>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>stream.bin</Key>'
              '<ETag>"stream-done"</ETag>'
              '</CompleteMultipartUploadResult>',
            );
          }
          if (method == 'DELETE' && qp.containsKey('uploadId')) {
            abortCount++;
            return ResponseBody.fromString('', 204);
          }
          return _xmlBody('<Error/>', 501);
        }),
      );
      addTearDown(client.dispose);

      // 使用非对齐分片边界的大/小混合 chunk 模拟真实网络流
      Stream<List<int>> irregularChunks() async* {
        int offset = 0;
        final List<int> sizes = <int>[3333, 170000, 12345, 80000];
        int i = 0;
        while (offset < payload.length) {
          final int take = sizes[i % sizes.length];
          final int end =
              (offset + take > payload.length) ? payload.length : offset + take;
          yield payload.sublist(offset, end);
          offset = end;
          i++;
        }
      }

      final Response<CompleteMultipartUploadResult> res =
          await client.multipartUploadFromStream(
        irregularChunks(),
        payload.length,
        'stream.bin',
        numberOfParts: 2,
        maxConcurrency: 2,
        retryBaseDelay: Duration.zero,
      );

      expect(res.data?.key, 'stream.bin');
      expect(part2Attempts, 2);
      final List<int> reassembled = <int>[
        ...receivedParts[1]!,
        ...receivedParts[2]!,
      ];
      expect(reassembled, equals(payload));

      // 声明长度大于实际流长度时应抛出 invalidArgument 并 abort
      await expectLater(
        client.multipartUploadFromStream(
          Stream<List<int>>.value(Uint8List(1024)),
          2048,
          'stream.bin',
        ),
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.invalidArgument,
          ),
        ),
      );
      expect(abortCount, 1);
    });
  });

  group('v1.5.2 resumableUpload 跳过冗余 listParts 与异步检查点', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('oss-v152-resumable-');
    });

    tearDown(() async {
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('新建 resumableUpload (checkpoint == null) 跳过 listParts RTT', () async {
      final File file = File('${tempDir.path}/fresh.bin');
      await file.writeAsBytes(List<int>.filled(240 * 1024, 9));

      int listPartsRequests = 0;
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
              '<Key>fresh.bin</Key>'
              '<UploadId>up-fresh</UploadId>'
              '</InitiateMultipartUploadResult>',
            );
          }
          if (method == 'GET' && qp.containsKey('uploadId')) {
            listPartsRequests++;
            return _xmlBody(
              '<ListPartsResult>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>fresh.bin</Key>'
              '<UploadId>up-fresh</UploadId>'
              '<PartNumberMarker>0</PartNumberMarker>'
              '<MaxParts>1000</MaxParts>'
              '<IsTruncated>false</IsTruncated>'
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
              '<Location>https://test-bucket.oss-cn-hangzhou.aliyuncs.com/fresh.bin</Location>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>fresh.bin</Key>'
              '<ETag>"fresh-done"</ETag>'
              '</CompleteMultipartUploadResult>',
            );
          }
          return _xmlBody('<Error/>', 501);
        }),
      );
      addTearDown(client.dispose);

      await client.resumableUpload(file, 'fresh.bin', partSize: 120 * 1024);
      expect(listPartsRequests, 0);

      // 异步 checkpoint 创建与校验
      final OSSMultipartUploadCheckpoint cp =
          await OSSMultipartUploadCheckpoint.fromFileAsync(
        file: file,
        objectKey: 'fresh.bin',
        uploadId: 'up-fresh',
        partSize: 120 * 1024,
      );
      expect(await cp.matchesFileAsync(file, 'fresh.bin'), isTrue);
      expect(await cp.matchesFileAsync(file, 'other.bin'), isFalse);
    });
  });

  group('v1.5.2 父 CancelToken 复用无闭包/监听泄漏', () {
    test('多次复用同一父 CancelToken 完成或失败后活跃监听数归零，进行中取消仍生效', () async {
      bool failPart = false;
      final OSSClient client = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          final String method = options.method.toUpperCase();
          final Map<String, String> qp = options.uri.queryParameters;
          if (method == 'GET') {
            return ResponseBody(
              Stream<Uint8List>.value(Uint8List.fromList(<int>[1, 2, 3])),
              200,
            );
          }
          if (method == 'POST' && qp.containsKey('uploads')) {
            return _xmlBody(
              '<InitiateMultipartUploadResult>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>leak.bin</Key>'
              '<UploadId>up-leak</UploadId>'
              '</InitiateMultipartUploadResult>',
            );
          }
          if (method == 'PUT' && qp.containsKey('partNumber')) {
            await _drainLength(requestStream);
            if (failPart) {
              return _xmlBody('<Error><Code>AccessDenied</Code></Error>', 403);
            }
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
              '<Location>https://test-bucket.oss-cn-hangzhou.aliyuncs.com/leak.bin</Location>'
              '<Bucket>test-bucket</Bucket>'
              '<Key>leak.bin</Key>'
              '<ETag>"leak-done"</ETag>'
              '</CompleteMultipartUploadResult>',
            );
          }
          if (method == 'DELETE' && qp.containsKey('uploadId')) {
            return ResponseBody.fromString('', 204);
          }
          return _xmlBody('<Error/>', 501);
        }),
      );
      addTearDown(client.dispose);

      final CancelToken sharedParent = CancelToken();

      for (int i = 0; i < 20; i++) {
        await client.multipartUploadFromBytes(
          Uint8List(12 * 1024),
          'leak.bin',
          cancelToken: sharedParent,
        );
        expect(CancelTokenLink.activeListenerCountFor(sharedParent), 0);

        final Response<Stream<List<int>>> streamRes =
            await client.getObjectStream(
          'leak.bin',
          params: OSSRequestParams(cancelToken: sharedParent),
        );
        await streamRes.data!.drain<void>();
        expect(CancelTokenLink.activeListenerCountFor(sharedParent), 0);
      }

      failPart = true;
      for (int i = 0; i < 5; i++) {
        await expectLater(
          client.multipartUploadFromBytes(
            Uint8List(12 * 1024),
            'leak.bin',
            cancelToken: sharedParent,
          ),
          throwsA(isA<OSSException>()),
        );
        expect(CancelTokenLink.activeListenerCountFor(sharedParent), 0);
      }

      // 进行中的流在父令牌取消后仍能立即收到取消异常并清空监听
      final StreamController<Uint8List> liveController =
          StreamController<Uint8List>();
      final OSSClient liveClient = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          return ResponseBody(liveController.stream, 200);
        }),
      );
      addTearDown(liveClient.dispose);

      final Response<Stream<List<int>>> liveRes =
          await liveClient.getObjectStream(
        'live.bin',
        params: OSSRequestParams(cancelToken: sharedParent),
      );
      expect(CancelTokenLink.activeListenerCountFor(sharedParent), 1);

      final Completer<Object> errCompleter = Completer<Object>();
      liveRes.data!.listen(
        (_) {},
        onError: (Object err) {
          if (!errCompleter.isCompleted) {
            errCompleter.complete(err);
          }
        },
      );

      sharedParent.cancel('user cancelled');
      final Object err = await errCompleter.future;
      expect(
        err,
        isA<OSSException>().having(
          (OSSException e) => e.type,
          'type',
          OSSErrorType.requestCancelled,
        ),
      );
      expect(CancelTokenLink.activeListenerCountFor(sharedParent), 0);
      await liveController.close();
    });
  });
}

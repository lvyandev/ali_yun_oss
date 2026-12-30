import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dart_aliyun_oss/dart_aliyun_oss.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

void main() {
  const String accessKeyId = 'ak-audit-test';
  const String accessKeySecret = 'sk-audit-test';
  const String endpoint = 'oss-cn-hangzhou.aliyuncs.com';
  const String region = 'cn-hangzhou';
  const String bucket = 'my-bucket';
  final DateTime fixedTime = DateTime.utc(2026, 12, 29, 8, 30);

  group('1. V1 签名边界回归测试', () {
    test('路径段按 decodeComponent 还原 + # ? & = % 字符参与签名', () {
      const String key = 'dir/a+b#c?d&e=f%20g.txt';
      final OSSClient client = OSSClient(
        OSSConfig.static(
          accessKeyId: accessKeyId,
          accessKeySecret: accessKeySecret,
          bucketName: bucket,
          endpoint: endpoint,
          region: region,
        ),
      );
      addTearDown(client.dispose);

      final Uri uri = client.buildOssUri(fileKey: key);
      final String auth = AliOssV1SignUtils.signature(
        accessKeyId: accessKeyId,
        accessKeySecret: accessKeySecret,
        method: 'GET',
        bucket: bucket,
        uri: uri,
        dateTime: fixedTime,
      );

      final String expected = _v1Sign(
        accessKeySecret,
        <String>[
          'GET',
          '',
          '',
          DateFormatter.formatHttpDate(fixedTime),
          '/$bucket/$key',
        ].join('\n'),
      );
      expect(auth, 'OSS $accessKeyId:$expected');
    });

    test('对象键以 bucket 名开头时始终无条件前置 /bucket', () {
      const String key = '$bucket/nested/file.txt';
      final Uri uri = Uri.parse('https://$bucket.$endpoint/$key');

      final String auth = AliOssV1SignUtils.signature(
        accessKeyId: accessKeyId,
        accessKeySecret: accessKeySecret,
        method: 'GET',
        bucket: bucket,
        uri: uri,
        dateTime: fixedTime,
      );

      final String expected = _v1Sign(
        accessKeySecret,
        <String>[
          'GET',
          '',
          '',
          DateFormatter.formatHttpDate(fixedTime),
          '/$bucket/$bucket/nested/file.txt',
        ].join('\n'),
      );
      expect(auth, 'OSS $accessKeyId:$expected');
    });

    test('无 x-oss-* 头时不拼多余空行，有 x-oss-* 头时正常拼接且大小写去重', () {
      final Uri uri = Uri.parse('https://$bucket.$endpoint/plain.txt');

      final String authWithoutOssHeaders = AliOssV1SignUtils.signature(
        accessKeyId: accessKeyId,
        accessKeySecret: accessKeySecret,
        method: 'PUT',
        bucket: bucket,
        uri: uri,
        contentType: 'text/plain',
        dateTime: fixedTime,
      );
      final String expectedWithout = _v1Sign(
        accessKeySecret,
        <String>[
          'PUT',
          '',
          'text/plain',
          DateFormatter.formatHttpDate(fixedTime),
          '/$bucket/plain.txt',
        ].join('\n'),
      );
      expect(authWithoutOssHeaders, 'OSS $accessKeyId:$expectedWithout');

      final String authWithOssHeaders = AliOssV1SignUtils.signature(
        accessKeyId: accessKeyId,
        accessKeySecret: accessKeySecret,
        method: 'PUT',
        bucket: bucket,
        uri: uri,
        contentType: 'text/plain',
        ossHeaders: <String, dynamic>{
          'X-OSS-Meta-Author': 'old',
          'x-oss-meta-author': 'alice',
          'X-OSS-Security-Token': 'stale-token',
        },
        securityToken: 'fresh-token',
        dateTime: fixedTime,
      );
      final String expectedWith = _v1Sign(
        accessKeySecret,
        <String>[
          'PUT',
          '',
          'text/plain',
          DateFormatter.formatHttpDate(fixedTime),
          'x-oss-meta-author:alice\nx-oss-security-token:fresh-token',
          '/$bucket/plain.txt',
        ].join('\n'),
      );
      expect(authWithOssHeaders, 'OSS $accessKeyId:$expectedWith');
    });

    test('V1 signedHeaders 大小写不敏感去重 Date/Authorization 且不被调用方旧值覆盖', () {
      final Uri uri = Uri.parse('https://$bucket.$endpoint/doc.txt');
      final Map<String, dynamic> headers = AliOssV1SignUtils.signedHeaders(
        accessKeyId: accessKeyId,
        accessKeySecret: accessKeySecret,
        method: 'PUT',
        bucket: bucket,
        uri: uri,
        contentType: 'text/plain',
        contentLength: 12,
        dateTime: fixedTime,
        headers: <String, dynamic>{
          'date': 'Thu, 01 Jan 1970 00:00:00 GMT',
          'Date': 'Thu, 01 Jan 1970 00:00:00 GMT',
          'authorization': 'OSS stale:invalid',
          'Authorization': 'OSS stale:invalid',
          'Content-Type': 'wrong/type',
          'Content-Length': 999,
          'X-Custom': 'keep-me',
        },
      );

      final List<String> dateKeys = headers.keys
          .where((String k) => k.toLowerCase() == 'date')
          .toList();
      final List<String> authKeys = headers.keys
          .where((String k) => k.toLowerCase() == 'authorization')
          .toList();
      final List<String> ctKeys = headers.keys
          .where((String k) => k.toLowerCase() == 'content-type')
          .toList();
      final List<String> clKeys = headers.keys
          .where((String k) => k.toLowerCase() == 'content-length')
          .toList();

      expect(dateKeys, <String>['Date']);
      expect(authKeys, <String>['Authorization']);
      expect(ctKeys, <String>['content-type']);
      expect(clKeys, <String>['content-length']);
      expect(headers['Date'], DateFormatter.formatHttpDate(fixedTime));
      expect(headers['Authorization'], startsWith('OSS $accessKeyId:'));
      expect(headers['Authorization'], isNot('OSS stale:invalid'));
      expect(headers['content-type'], 'text/plain');
      expect(headers['content-length'], 12);
      expect(headers['X-Custom'], 'keep-me');
    });

    test('V1 signatureUri 正确处理 ossHeaders，不污染 URL query 且纳入待签名头', () {
      const int expires = 600;
      final Uri uri = AliOssV1SignUtils.signatureUri(
        accessKeyId: accessKeyId,
        accessKeySecret: accessKeySecret,
        endpoint: endpoint,
        method: 'PUT',
        bucket: bucket,
        key: '/folder/upload.txt',
        expires: expires,
        dateTime: fixedTime,
        securityToken: 'sts-token',
        ossHeaders: <String, dynamic>{
          'Content-Type': 'text/plain',
          'X-OSS-Meta-Owner': 'alice',
          'x-oss-meta-null': null,
          'x-oss-security-token': 'ignored-in-favor-of-query-sts',
        },
      );

      expect(uri.path, '/folder/upload.txt');
      expect(uri.queryParameters.containsKey('x-oss-meta-owner'), isFalse);
      expect(uri.queryParameters.containsKey('x-oss-meta-null'), isFalse);
      expect(uri.queryParameters['security-token'], 'sts-token');

      final int expiresTs = fixedTime.millisecondsSinceEpoch ~/ 1000 + expires;
      final String expectedSig = _v1Sign(
        accessKeySecret,
        <String>[
          'PUT',
          '',
          'text/plain',
          expiresTs.toString(),
          'x-oss-meta-owner:alice',
          '/$bucket/folder/upload.txt?security-token=sts-token',
        ].join('\n'),
      );
      expect(uri.queryParameters['Signature'], expectedSig);
    });
  });

  group('2. V4 签名边界回归测试', () {
    test('signature() 将 additionalHeaders 转小写、去重、过滤默认头并排序', () {
      final Uri uri = Uri.parse('https://$bucket.$endpoint/a.txt');
      final Map<String, dynamic> headers = <String, dynamic>{
        'Host': '$bucket.$endpoint',
        'Content-Type': 'text/plain',
        'X-Custom-B': 'b',
        'X-Custom-A': 'a',
      };

      final String authMixedCase = AliOssV4SignUtils.signature(
        accessKeyId: accessKeyId,
        accessKeySecret: accessKeySecret,
        endpoint: endpoint,
        region: region,
        method: 'PUT',
        bucket: bucket,
        key: 'a.txt',
        uri: uri,
        headers: headers,
        additionalHeaders: <String>{
          'Host',
          'X-OSS-Security-Token',
          'Content-Type',
          'X-Custom-B',
          'x-custom-a',
        },
        securityToken: 'sts-1',
        dateTime: fixedTime,
      );

      final String authLowerCase = AliOssV4SignUtils.signature(
        accessKeyId: accessKeyId,
        accessKeySecret: accessKeySecret,
        endpoint: endpoint,
        region: region,
        method: 'PUT',
        bucket: bucket,
        key: 'a.txt',
        uri: uri,
        headers: headers,
        additionalHeaders: <String>{'host', 'x-custom-a', 'x-custom-b'},
        securityToken: 'sts-1',
        dateTime: fixedTime,
      );

      expect(
        authMixedCase,
        contains('AdditionalHeaders=host;x-custom-a;x-custom-b,'),
      );
      expect(authMixedCase, equals(authLowerCase));
    });

    test('前导 / 在 buildOssUri、signedUrl、createSignedHeaders、getObject 保持一致',
        () async {
      final List<RequestOptions> captured = <RequestOptions>[];
      final Dio dio = Dio()
        ..httpClientAdapter = _CallbackAdapter((
          RequestOptions options,
          Stream<Uint8List>? stream,
          Future<void>? cancelFuture,
        ) async {
          captured.add(options);
          return ResponseBody.fromBytes(Uint8List.fromList(<int>[1, 2, 3]), 200);
        });
      addTearDown(() => dio.close(force: true));

      final OSSClient client = OSSClient(
        OSSConfig.static(
          accessKeyId: accessKeyId,
          accessKeySecret: accessKeySecret,
          bucketName: bucket,
          endpoint: endpoint,
          region: region,
          dio: dio,
        ),
      );
      addTearDown(client.dispose);

      expect(
        client.buildOssUri(fileKey: '/dir/file.txt').toString(),
        client.buildOssUri(fileKey: 'dir/file.txt').toString(),
      );
      expect(
        client.signedUrl('/dir/file.txt', dateTime: fixedTime, isV1Signature: false),
        client.signedUrl('dir/file.txt', dateTime: fixedTime, isV1Signature: false),
      );
      expect(
        client.signedUrl('/dir/file.txt', dateTime: fixedTime),
        client.signedUrl('dir/file.txt', dateTime: fixedTime),
      );

      final Map<String, dynamic> h1 = client.createSignedHeaders(
        method: 'GET',
        fileKey: '/dir/file.txt',
        baseHeaders: <String, dynamic>{},
        dateTime: fixedTime,
      );
      final Map<String, dynamic> h2 = client.createSignedHeaders(
        method: 'GET',
        fileKey: 'dir/file.txt',
        baseHeaders: <String, dynamic>{},
        dateTime: fixedTime,
      );
      expect(h1['Authorization'], h2['Authorization']);

      await client.getObject('/dir/file.txt');
      expect(captured.single.uri.path, '/dir/file.txt');
    });

    test('V4 signedHeaders 大小写不敏感去重 Date/Host/Authorization', () {
      final OSSClient client = OSSClient(
        OSSConfig.static(
          accessKeyId: accessKeyId,
          accessKeySecret: accessKeySecret,
          bucketName: bucket,
          endpoint: endpoint,
          region: region,
        ),
      );
      addTearDown(client.dispose);

      final Map<String, dynamic> headers = client.createSignedHeaders(
        method: 'GET',
        fileKey: 'doc.txt',
        baseHeaders: <String, dynamic>{
          'date': 'Thu, 01 Jan 1970 00:00:00 GMT',
          'host': 'stale.example.com',
          'authorization': 'stale',
        },
        dateTime: fixedTime,
      );

      expect(
        headers.keys.where((String k) => k.toLowerCase() == 'date').toList(),
        <String>['Date'],
      );
      expect(
        headers.keys.where((String k) => k.toLowerCase() == 'host').toList(),
        <String>['Host'],
      );
      expect(
        headers.keys
            .where((String k) => k.toLowerCase() == 'authorization')
            .toList(),
        <String>['Authorization'],
      );
      expect(headers['Date'], DateFormatter.formatHttpDate(fixedTime));
      expect(headers['Host'], '$bucket.$endpoint');
    });
  });

  group('3. 并发请求取消与 getObjectStream 生命周期', () {
    test('同 fileKey 并发请求互不覆盖或误删 CancelToken', () async {
      final Completer<void> firstGate = Completer<void>();
      final Completer<void> secondCancelled = Completer<void>();
      int callIndex = 0;

      final Dio dio = Dio()
        ..httpClientAdapter = _CallbackAdapter((
          RequestOptions options,
          Stream<Uint8List>? stream,
          Future<void>? cancelFuture,
        ) async {
          final int current = ++callIndex;
          if (current == 1) {
            await firstGate.future;
            return ResponseBody.fromBytes(Uint8List.fromList(<int>[1]), 200);
          }
          cancelFuture?.then((_) {
            if (!secondCancelled.isCompleted) {
              secondCancelled.complete();
            }
          });
          await secondCancelled.future;
          throw DioException.requestCancelled(
            requestOptions: options,
            reason: 'cancelled second request',
          );
        });
      addTearDown(() => dio.close(force: true));

      final OSSClient client = OSSClient(
        OSSConfig.static(
          accessKeyId: accessKeyId,
          accessKeySecret: accessKeySecret,
          bucketName: bucket,
          endpoint: endpoint,
          region: region,
          dio: dio,
        ),
      );
      addTearDown(client.dispose);

      final Future<Response<dynamic>> req1 = client.getObject('same.bin');
      final Future<Response<dynamic>> req2 = client.getObject('same.bin');
      await Future<void>.delayed(Duration.zero);

      expect(client.requestManager.isRequestActive('same.bin'), isTrue);
      expect(client.requestManager.getActiveRequestCount(), 2);

      // 第一个请求先完成，不能误删第二个请求的令牌
      firstGate.complete();
      await req1;
      expect(client.requestManager.isRequestActive('same.bin'), isTrue);
      expect(client.requestManager.getActiveRequestCount(), 1);

      // 此时取消同 key 仍能精准取消第二个请求
      client.cancelRequest('same.bin');
      await expectLater(
        req2,
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.requestCancelled,
          ),
        ),
      );
      expect(client.requestManager.isRequestActive('same.bin'), isFalse);
      expect(client.requestManager.getActiveRequestCount(), 0);
    });

    test('getObjectStream 响应头返回后令牌保持活跃，流中 cancelRequest 可中止流并清理令牌', () async {
      final StreamController<Uint8List> upstream =
          StreamController<Uint8List>();
      bool upstreamCancelled = false;
      upstream.onCancel = () {
        upstreamCancelled = true;
      };

      final Dio dio = Dio()
        ..httpClientAdapter = _CallbackAdapter((
          RequestOptions options,
          Stream<Uint8List>? stream,
          Future<void>? cancelFuture,
        ) async {
          return ResponseBody(upstream.stream, 200);
        });
      addTearDown(() => dio.close(force: true));

      final OSSClient client = OSSClient(
        OSSConfig.static(
          accessKeyId: accessKeyId,
          accessKeySecret: accessKeySecret,
          bucketName: bucket,
          endpoint: endpoint,
          region: region,
          dio: dio,
        ),
      );
      addTearDown(client.dispose);

      final Response<Stream<List<int>>> response =
          await client.getObjectStream('video.mp4');

      // 响应头已返回，但流未结束，令牌仍应保持活跃
      expect(client.requestManager.isRequestActive('video.mp4'), isTrue);

      final List<int> received = <int>[];
      final Completer<Object> streamError = Completer<Object>();
      response.data!.listen(
        received.addAll,
        onError: (Object err) {
          if (!streamError.isCompleted) {
            streamError.complete(err);
          }
        },
      );

      upstream.add(Uint8List.fromList(<int>[10, 20]));
      await Future<void>.delayed(Duration.zero);
      expect(received, <int>[10, 20]);
      expect(client.requestManager.isRequestActive('video.mp4'), isTrue);

      // 中途取消请求
      client.cancelRequest('video.mp4');
      final Object error = await streamError.future;
      expect(
        error,
        isA<OSSException>().having(
          (OSSException e) => e.type,
          'type',
          OSSErrorType.requestCancelled,
        ),
      );
      expect(upstreamCancelled, isTrue);
      expect(client.requestManager.isRequestActive('video.mp4'), isFalse);
      await upstream.close();
    });

    test('getObjectStream 正常消费完成后自动清理令牌', () async {
      final Dio dio = Dio()
        ..httpClientAdapter = _CallbackAdapter((
          RequestOptions options,
          Stream<Uint8List>? stream,
          Future<void>? cancelFuture,
        ) async {
          return ResponseBody(
            Stream<Uint8List>.fromIterable(<Uint8List>[
              Uint8List.fromList(<int>[1, 2]),
              Uint8List.fromList(<int>[3, 4]),
            ]),
            200,
          );
        });
      addTearDown(() => dio.close(force: true));

      final OSSClient client = OSSClient(
        OSSConfig.static(
          accessKeyId: accessKeyId,
          accessKeySecret: accessKeySecret,
          bucketName: bucket,
          endpoint: endpoint,
          region: region,
          dio: dio,
        ),
      );
      addTearDown(client.dispose);

      final Response<Stream<List<int>>> response =
          await client.getObjectStream('done.bin');
      expect(client.requestManager.isRequestActive('done.bin'), isTrue);

      final List<int> bytes = await response.data!
          .expand((List<int> chunk) => chunk)
          .toList();
      expect(bytes, <int>[1, 2, 3, 4]);
      expect(client.requestManager.isRequestActive('done.bin'), isFalse);
    });
  });

  group('4. 分片上传：小于100KB单片、兄弟分片级联取消、标准 Complete XML', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('oss-audit-multipart-');
    });

    tearDown(() async {
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('允许小于 100KB 的单分片文件完成 multipartUpload 且 Complete XML 仅含 PartNumber/ETag',
        () async {
      final File smallFile = File('${tempDir.path}/small.bin');
      await smallFile.writeAsBytes(List<int>.filled(16 * 1024, 42));

      String? capturedCompleteXml;
      int uploadedPartCount = 0;

      final Dio dio = Dio()
        ..httpClientAdapter = _CallbackAdapter((
          RequestOptions options,
          Stream<Uint8List>? stream,
          Future<void>? cancelFuture,
        ) async {
          final String method = options.method.toUpperCase();
          final Map<String, String> qp = options.uri.queryParameters;
          if (method == 'POST' && qp.containsKey('uploads')) {
            return ResponseBody.fromString(
              '<InitiateMultipartUploadResult>'
              '<Bucket>$bucket</Bucket>'
              '<Key>small.bin</Key>'
              '<UploadId>up-small</UploadId>'
              '</InitiateMultipartUploadResult>',
              200,
            );
          }
          if (method == 'PUT' && qp.containsKey('partNumber')) {
            uploadedPartCount++;
            await stream?.drain<void>();
            return ResponseBody.fromString(
              '',
              200,
              headers: <String, List<String>>{
                'ETag': <String>['"etag-small-1"'],
              },
            );
          }
          if (method == 'POST' && qp.containsKey('uploadId')) {
            capturedCompleteXml = await _readStreamAsString(stream);
            return ResponseBody.fromString(
              '<CompleteMultipartUploadResult>'
              '<Location>https://$bucket.$endpoint/small.bin</Location>'
              '<Bucket>$bucket</Bucket>'
              '<Key>small.bin</Key>'
              '<ETag>"final-etag"</ETag>'
              '</CompleteMultipartUploadResult>',
              200,
            );
          }
          return ResponseBody.fromString('', 501);
        });
      addTearDown(() => dio.close(force: true));

      final OSSClient client = OSSClient(
        OSSConfig.static(
          accessKeyId: accessKeyId,
          accessKeySecret: accessKeySecret,
          bucketName: bucket,
          endpoint: endpoint,
          region: region,
          dio: dio,
        ),
      );
      addTearDown(client.dispose);

      final Response<CompleteMultipartUploadResult> res =
          await client.multipartUpload(smallFile, 'small.bin');

      expect(res.data?.key, 'small.bin');
      expect(uploadedPartCount, 1);
      expect(capturedCompleteXml, isNotNull);
      expect(capturedCompleteXml, contains('<PartNumber>1</PartNumber>'));
      expect(capturedCompleteXml, contains('<ETag>"etag-small-1"</ETag>'));
      expect(capturedCompleteXml, isNot(contains('<LastModified>')));
      expect(capturedCompleteXml, isNot(contains('<Size>')));
    });

    test('任一分片失败立即取消并发兄弟分片并保留原始错误类型与执行 abort', () async {
      final File multiPartFile = File('${tempDir.path}/multi.bin');
      await multiPartFile.writeAsBytes(List<int>.filled(360 * 1024, 7));

      final Completer<void> siblingStarted = Completer<void>();
      final List<int> cancelledSiblings = <int>[];
      int abortCount = 0;

      final Dio dio = Dio()
        ..httpClientAdapter = _CallbackAdapter((
          RequestOptions options,
          Stream<Uint8List>? stream,
          Future<void>? cancelFuture,
        ) async {
          final String method = options.method.toUpperCase();
          final Map<String, String> qp = options.uri.queryParameters;
          if (method == 'POST' && qp.containsKey('uploads')) {
            return ResponseBody.fromString(
              '<InitiateMultipartUploadResult>'
              '<Bucket>$bucket</Bucket>'
              '<Key>multi.bin</Key>'
              '<UploadId>up-sibling</UploadId>'
              '</InitiateMultipartUploadResult>',
              200,
            );
          }
          if (method == 'PUT' && qp.containsKey('partNumber')) {
            final int partNum = int.parse(qp['partNumber']!);
            if (partNum == 1) {
              // 等兄弟分片启动后返回 403
              await siblingStarted.future;
              await stream?.drain<void>();
              return ResponseBody.fromString(
                '<Error><Code>AccessDenied</Code></Error>',
                403,
              );
            }
            if (!siblingStarted.isCompleted) {
              siblingStarted.complete();
            }
            // 兄弟分片模拟长传，必须被级联子 CancelToken 中止
            final Completer<ResponseBody> completer = Completer<ResponseBody>();
            cancelFuture?.then((_) {
              cancelledSiblings.add(partNum);
              if (!completer.isCompleted) {
                completer.completeError(
                  DioException.requestCancelled(
                    requestOptions: options,
                    reason: 'sibling cancelled',
                  ),
                );
              }
            });
            return completer.future;
          }
          if (method == 'DELETE' && qp.containsKey('uploadId')) {
            abortCount++;
            return ResponseBody.fromString('', 204);
          }
          return ResponseBody.fromString('', 501);
        });
      addTearDown(() => dio.close(force: true));

      final OSSClient client = OSSClient(
        OSSConfig.static(
          accessKeyId: accessKeyId,
          accessKeySecret: accessKeySecret,
          bucketName: bucket,
          endpoint: endpoint,
          region: region,
          dio: dio,
          maxConcurrency: 3,
        ),
      );
      addTearDown(client.dispose);

      await expectLater(
        client.multipartUpload(
          multiPartFile,
          'multi.bin',
          numberOfParts: 3,
          maxConcurrency: 3,
        ),
        throwsA(
          isA<OSSException>()
              .having(
                (OSSException e) => e.type,
                'type',
                OSSErrorType.accessDenied,
              )
              .having(
                (OSSException e) => e.ossErrorCode,
                'ossErrorCode',
                'AccessDenied',
              ),
        ),
      );

      expect(cancelledSiblings, isNotEmpty);
      expect(abortCount, 1);
    });
  });

  group('5. 统一错误封装与 getObjectMeta 行为', () {
    test('各接口正确保留 403/404/Cancel 与 OSS XML 错误码', () async {
      int statusToReturn = 403;
      String xmlCode = 'AccessDenied';

      final Dio dio = Dio()
        ..httpClientAdapter = _CallbackAdapter((
          RequestOptions options,
          Stream<Uint8List>? stream,
          Future<void>? cancelFuture,
        ) async {
          await stream?.drain<void>();
          return ResponseBody.fromString(
            '<Error><Code>$xmlCode</Code><Message>denied</Message></Error>',
            statusToReturn,
            headers: <String, List<String>>{
              Headers.contentTypeHeader: <String>['application/xml'],
            },
          );
        });
      addTearDown(() => dio.close(force: true));

      final OSSClient client = OSSClient(
        OSSConfig.static(
          accessKeyId: accessKeyId,
          accessKeySecret: accessKeySecret,
          bucketName: bucket,
          endpoint: endpoint,
          region: region,
          dio: dio,
        ),
      );
      addTearDown(client.dispose);

      Matcher isOssError(OSSErrorType type, String code) => isA<OSSException>()
          .having((OSSException e) => e.type, 'type', type)
          .having((OSSException e) => e.ossErrorCode, 'ossErrorCode', code);

      // 403 AccessDenied
      await expectLater(
        client.getObject('secret.bin'),
        throwsA(isOssError(OSSErrorType.accessDenied, 'AccessDenied')),
      );
      await expectLater(
        client.deleteObject('secret.bin'),
        throwsA(isOssError(OSSErrorType.accessDenied, 'AccessDenied')),
      );
      await expectLater(
        client.putObjectFromBytes(Uint8List.fromList(<int>[1]), 'secret.bin'),
        throwsA(isOssError(OSSErrorType.accessDenied, 'AccessDenied')),
      );
      await expectLater(
        client.initiateMultipartUpload('secret.bin'),
        throwsA(isOssError(OSSErrorType.accessDenied, 'AccessDenied')),
      );
      await expectLater(
        client.listParts('secret.bin', 'up-1'),
        throwsA(isOssError(OSSErrorType.accessDenied, 'AccessDenied')),
      );
      await expectLater(
        client.uploadPart('secret.bin', <int>[1, 2], 1, 'up-1'),
        throwsA(isOssError(OSSErrorType.accessDenied, 'AccessDenied')),
      );
      await expectLater(
        client.completeMultipartUpload(
          'secret.bin',
          'up-1',
          <PartInfo>[PartInfo.forComplete(1, '"etag"')],
        ),
        throwsA(isOssError(OSSErrorType.accessDenied, 'AccessDenied')),
      );

      // 404 NoSuchKey / NoSuchUpload
      statusToReturn = 404;
      xmlCode = 'NoSuchUpload';
      await expectLater(
        client.listParts('missing.bin', 'up-missing'),
        throwsA(isOssError(OSSErrorType.notFound, 'NoSuchUpload')),
      );
      await expectLater(
        client.completeMultipartUpload(
          'missing.bin',
          'up-missing',
          <PartInfo>[PartInfo.forComplete(1, '"etag"')],
        ),
        throwsA(isOssError(OSSErrorType.notFound, 'NoSuchUpload')),
      );
    });

    test('getObjectMeta 使用 ResponseType.plain，区分 404 返回 null 与 CORS/头缺失抛异常',
        () async {
      ResponseType? capturedResponseType;
      int nextStatus = 404;
      Map<String, List<String>> nextHeaders = <String, List<String>>{};

      final Dio dio = Dio()
        ..httpClientAdapter = _CallbackAdapter((
          RequestOptions options,
          Stream<Uint8List>? stream,
          Future<void>? cancelFuture,
        ) async {
          capturedResponseType = options.responseType;
          return ResponseBody.fromString('', nextStatus, headers: nextHeaders);
        });
      addTearDown(() => dio.close(force: true));

      final OSSClient client = OSSClient(
        OSSConfig.static(
          accessKeyId: accessKeyId,
          accessKeySecret: accessKeySecret,
          bucketName: bucket,
          endpoint: endpoint,
          region: region,
          dio: dio,
        ),
      );
      addTearDown(client.dispose);

      // 404 -> null
      final ObjectMeta? notFoundMeta = await client.getObjectMeta('gone.txt');
      expect(notFoundMeta, isNull);
      expect(capturedResponseType, ResponseType.plain);

      // 200 但缺失 ETag / Last-Modified（典型 Web CORS 未配置 Expose-Headers）-> 抛 invalidResponse
      nextStatus = 200;
      nextHeaders = <String, List<String>>{
        Headers.contentLengthHeader: <String>['123'],
      };
      await expectLater(
        client.getObjectMeta('cors-blocked.txt'),
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.invalidResponse,
          ),
        ),
      );

      // 403 -> 抛 accessDenied，绝不伪装成 null
      nextStatus = 403;
      nextHeaders = <String, List<String>>{};
      await expectLater(
        client.getObjectMeta('forbidden.txt'),
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.accessDenied,
          ),
        ),
      );

      // 200 完整头 -> 正常解析 ObjectMeta
      nextStatus = 200;
      nextHeaders = <String, List<String>>{
        Headers.contentLengthHeader: <String>['512'],
        'ETag': <String>['"abc123"'],
        'Last-Modified': <String>['Tue, 29 Dec 2026 08:30:00 GMT'],
      };
      final ObjectMeta? okMeta = await client.getObjectMeta('ok.txt');
      expect(okMeta, isNotNull);
      expect(okMeta!.contentLength, 512);
      expect(okMeta.eTag, '"abc123"');
    });
  });

  group('6. OSSConfig 与 OSSClient 生命周期安全', () {
    test('copyWith 保留动态 STS provider 闭包不提前冻结', () {
      int invokeCount = 0;
      String ak = 'ak-v1';
      String sk = 'sk-v1';
      String? token = 'sts-v1';

      final OSSConfig original = OSSConfig(
        accessKeyIdProvider: () {
          invokeCount++;
          return ak;
        },
        accessKeySecretProvider: () => sk,
        securityTokenProvider: () => token,
        bucketName: bucket,
        endpoint: endpoint,
        region: region,
      );

      final OSSConfig copied = original.copyWith(maxConcurrency: 8);
      // copyWith 不应调用动态 provider
      expect(invokeCount, 0);
      expect(copied.maxConcurrency, 8);
      expect(copied.accessKeyId, 'ak-v1');
      expect(copied.securityToken, 'sts-v1');

      // STS 轮换后，copied 同样读取到最新凭据
      ak = 'ak-v2';
      sk = 'sk-v2';
      token = 'sts-v2';
      expect(copied.accessKeyId, 'ak-v2');
      expect(copied.accessKeySecret, 'sk-v2');
      expect(copied.securityToken, 'sts-v2');
    });

    test('动态 STS 配置的 == 和 hashCode 不触发调用、不修改状态且不抛出异常', () {
      int callCount = 0;
      String throwingProvider() {
        callCount++;
        throw StateError('STS not initialized yet');
      }

      final OSSConfig dynamicA = OSSConfig(
        accessKeyIdProvider: throwingProvider,
        accessKeySecretProvider: throwingProvider,
        securityTokenProvider: throwingProvider,
        bucketName: bucket,
        endpoint: endpoint,
        region: region,
      );
      final OSSConfig dynamicB = dynamicA.copyWith();

      expect(() => dynamicA == dynamicB, returnsNormally);
      expect(dynamicA == dynamicB, isTrue);
      expect(() => dynamicA.hashCode, returnsNormally);
      expect(dynamicA.hashCode, dynamicB.hashCode);
      expect(callCount, 0);
    });

    test('dispose(force: true) 不关闭外部借用 Dio 的 httpClientAdapter', () {
      final _CloseTrackingAdapter externalAdapter = _CloseTrackingAdapter();
      final Dio externalDio = Dio()..httpClientAdapter = externalAdapter;

      final OSSClient client = OSSClient(
        OSSConfig.static(
          accessKeyId: accessKeyId,
          accessKeySecret: accessKeySecret,
          bucketName: bucket,
          endpoint: endpoint,
          region: region,
          dio: externalDio,
        ),
      );

      client.requestManager.getToken('pending-key');
      client.dispose(force: true);

      expect(client.requestManager.isRequestActive('pending-key'), isFalse);
      expect(externalAdapter.closeCalls, 0);

      externalDio.close(force: true);
      expect(externalAdapter.closeCalls, 1);
    });

    test('校验 maxConcurrency >= 1 并规范化 endpoint 中的 http(s):// 前缀', () {
      final OSSConfig httpsConfig = OSSConfig.static(
        accessKeyId: accessKeyId,
        accessKeySecret: accessKeySecret,
        bucketName: bucket,
        endpoint: 'https://oss-cn-hangzhou.aliyuncs.com/',
        region: region,
      );
      expect(httpsConfig.endpoint, 'oss-cn-hangzhou.aliyuncs.com');

      final OSSConfig httpConfig = OSSConfig.static(
        accessKeyId: accessKeyId,
        accessKeySecret: accessKeySecret,
        bucketName: bucket,
        endpoint: '  http://img.example.com///  ',
        region: region,
        cname: true,
      );
      expect(httpConfig.endpoint, 'img.example.com');

      final OSSClient client = OSSClient(httpsConfig);
      addTearDown(client.dispose);
      expect(
        client.buildOssUri(fileKey: 'a.txt').toString(),
        'https://$bucket.oss-cn-hangzhou.aliyuncs.com/a.txt',
      );

      expect(
        () => OSSClient(
          OSSConfig.static(
            accessKeyId: accessKeyId,
            accessKeySecret: accessKeySecret,
            bucketName: bucket,
            endpoint: endpoint,
            region: region,
            maxConcurrency: 0,
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => OSSClient(
          OSSConfig.static(
            accessKeyId: accessKeyId,
            accessKeySecret: accessKeySecret,
            bucketName: bucket,
            endpoint: 'https://',
            region: region,
          ),
        ),
        throwsArgumentError,
      );
    });
  });

  group('7. 日志安全脱敏', () {
    test('OSSConfig.enableLogInterceptor 默认为 false', () {
      final OSSConfig staticCfg = OSSConfig.static(
        accessKeyId: accessKeyId,
        accessKeySecret: accessKeySecret,
        bucketName: bucket,
        endpoint: endpoint,
        region: region,
      );
      final OSSConfig dynamicCfg = OSSConfig(
        accessKeyIdProvider: () => accessKeyId,
        accessKeySecretProvider: () => accessKeySecret,
        bucketName: bucket,
        endpoint: endpoint,
        region: region,
      );
      final OSSConfig jsonCfg = OSSConfig.fromJson(<String, dynamic>{
        'accessKeyId': accessKeyId,
        'accessKeySecret': accessKeySecret,
        'bucketName': bucket,
        'endpoint': endpoint,
        'region': region,
      });

      expect(staticCfg.enableLogInterceptor, isFalse);
      expect(dynamicCfg.enableLogInterceptor, isFalse);
      expect(jsonCfg.enableLogInterceptor, isFalse);
    });

    test('OSSLogInterceptor.onError 脱敏 err.toString 中的预签名查询参数与敏感头', () async {
      for (final bool groupPrint in <bool>[true, false]) {
        final List<String> logs = <String>[];
        final OSSLogInterceptor interceptor = OSSLogInterceptor(
          groupPrint: groupPrint,
          responseBody: true,
          logPrint: (Object obj) => logs.add(obj.toString()),
        );
        const String rawUrl =
            'https://$bucket.$endpoint/a.pdf'
            '?OSSAccessKeyId=LEAKED_AK_123'
            '&Signature=LEAKED_SIG_456%3D'
            '&x-oss-security-token=LEAKED_STS_789'
            '&x-oss-signature=LEAKED_V4_SIG_000'
            '&x-oss-credential=LEAKED_CRED_111';
        final Dio dio = Dio()
          ..httpClientAdapter = _CallbackAdapter((
            RequestOptions options,
            Stream<Uint8List>? stream,
            Future<void>? cancelFuture,
          ) async {
            throw DioException(
              requestOptions: options,
              message:
                  'Request failed for $rawUrl with Authorization: OSS ak:secret',
              error: 'Underlying URI: $rawUrl',
              response: Response<dynamic>(
                requestOptions: options,
                statusCode: 403,
                data: 'Error referencing $rawUrl',
              ),
            );
          })
          ..interceptors.add(interceptor);
        addTearDown(() => dio.close(force: true));

        await expectLater(
          dio.getUri<dynamic>(Uri.parse(rawUrl)),
          throwsA(isA<DioException>()),
        );
        final String output = logs.join('\n');

        expect(output, isNot(contains('LEAKED_AK_123')));
        expect(output, isNot(contains('LEAKED_SIG_456')));
        expect(output, isNot(contains('LEAKED_STS_789')));
        expect(output, isNot(contains('LEAKED_V4_SIG_000')));
        expect(output, isNot(contains('LEAKED_CRED_111')));
        expect(output, isNot(contains('OSS ak:secret')));
        expect(output, contains('***MASKED***'));
      }
    });
  });

  group('8. 6 个分片接口查询参数合并与 uploadPartStream 参数校验', () {
    test('所有 6 个分片接口保留并合并调用方 queryParameters 且不原地污染', () async {
      final List<Uri> capturedUris = <Uri>[];

      final Dio dio = Dio()
        ..httpClientAdapter = _CallbackAdapter((
          RequestOptions options,
          Stream<Uint8List>? stream,
          Future<void>? cancelFuture,
        ) async {
          capturedUris.add(options.uri);
          await stream?.drain<void>();
          final String method = options.method.toUpperCase();
          final Map<String, String> qp = options.uri.queryParameters;
          if (method == 'POST' && qp.containsKey('uploads')) {
            return ResponseBody.fromString(
              '<InitiateMultipartUploadResult>'
              '<Bucket>$bucket</Bucket><Key>k.bin</Key><UploadId>up-q</UploadId>'
              '</InitiateMultipartUploadResult>',
              200,
            );
          }
          if (method == 'PUT' && qp.containsKey('partNumber')) {
            return ResponseBody.fromString(
              '',
              200,
              headers: <String, List<String>>{
                'ETag': <String>['"etag-q"'],
              },
            );
          }
          if (method == 'POST' && qp.containsKey('uploadId')) {
            return ResponseBody.fromString(
              '<CompleteMultipartUploadResult>'
              '<Location>https://$bucket.$endpoint/k.bin</Location>'
              '<Bucket>$bucket</Bucket><Key>k.bin</Key><ETag>"e"</ETag>'
              '</CompleteMultipartUploadResult>',
              200,
            );
          }
          if (method == 'DELETE' && qp.containsKey('uploadId')) {
            return ResponseBody.fromString('', 204);
          }
          if (method == 'GET' && qp.containsKey('uploadId')) {
            return ResponseBody.fromString(
              '<ListPartsResult>'
              '<Bucket>$bucket</Bucket><Key>k.bin</Key><UploadId>up-q</UploadId>'
              '<MaxParts>1000</MaxParts><IsTruncated>false</IsTruncated>'
              '</ListPartsResult>',
              200,
            );
          }
          if (method == 'GET' && qp.containsKey('uploads')) {
            return ResponseBody.fromString(
              '<ListMultipartUploadsResult>'
              '<Bucket>$bucket</Bucket><MaxUploads>1000</MaxUploads>'
              '<IsTruncated>false</IsTruncated>'
              '</ListMultipartUploadsResult>',
              200,
            );
          }
          return ResponseBody.fromString('', 501);
        });
      addTearDown(() => dio.close(force: true));

      final OSSClient client = OSSClient(
        OSSConfig.static(
          accessKeyId: accessKeyId,
          accessKeySecret: accessKeySecret,
          bucketName: bucket,
          endpoint: endpoint,
          region: region,
          dio: dio,
        ),
      );
      addTearDown(client.dispose);

      final Map<String, dynamic> callerQuery = <String, dynamic>{
        'customTag': 'keep-me',
      };
      final OSSRequestParams params = OSSRequestParams(
        queryParameters: callerQuery,
      );

      await client.initiateMultipartUpload('k.bin', params: params);
      await client.uploadPart('k.bin', <int>[1, 2], 1, 'up-q', params: params);
      await client.uploadPartStream(
        'k.bin',
        Stream<List<int>>.value(<int>[3, 4]),
        2,
        2,
        'up-q',
        params: params,
      );
      await client.completeMultipartUpload(
        'k.bin',
        'up-q',
        <PartInfo>[PartInfo.forComplete(1, '"etag-q"')],
        params: params,
      );
      await client.abortMultipartUpload('k.bin', 'up-q', params: params);
      await client.listParts('k.bin', 'up-q', params: params);
      await client.listMultipartUploads(params: params);

      expect(capturedUris, hasLength(7));
      for (final Uri uri in capturedUris) {
        expect(uri.queryParameters['customTag'], 'keep-me');
      }
      expect(capturedUris[0].queryParameters.containsKey('uploads'), isTrue);
      expect(capturedUris[1].queryParameters['partNumber'], '1');
      expect(capturedUris[1].queryParameters['uploadId'], 'up-q');
      expect(capturedUris[2].queryParameters['partNumber'], '2');
      expect(capturedUris[2].queryParameters['uploadId'], 'up-q');
      expect(capturedUris[3].queryParameters['uploadId'], 'up-q');
      expect(capturedUris[4].queryParameters['uploadId'], 'up-q');
      expect(capturedUris[5].queryParameters['uploadId'], 'up-q');
      expect(capturedUris[6].queryParameters.containsKey('uploads'), isTrue);
      // 调用方原始 Map 不应被原地修改
      expect(callerQuery, <String, dynamic>{'customTag': 'keep-me'});
    });

    test('uploadPartStream 校验 fileKey、partNumber(1..10000)、uploadId 与 contentLength',
        () async {
      final OSSClient client = OSSClient(OSSConfig.forTest());
      addTearDown(client.dispose);

      Matcher isInvalidArg() => isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.invalidArgument,
          );

      await expectLater(
        client.uploadPartStream(
          '',
          const Stream<List<int>>.empty(),
          10,
          1,
          'up-1',
        ),
        throwsA(isInvalidArg()),
      );
      await expectLater(
        client.uploadPartStream(
          'k.bin',
          const Stream<List<int>>.empty(),
          10,
          0,
          'up-1',
        ),
        throwsA(isInvalidArg()),
      );
      await expectLater(
        client.uploadPartStream(
          'k.bin',
          const Stream<List<int>>.empty(),
          10,
          10001,
          'up-1',
        ),
        throwsA(isInvalidArg()),
      );
      await expectLater(
        client.uploadPartStream(
          'k.bin',
          const Stream<List<int>>.empty(),
          10,
          1,
          '',
        ),
        throwsA(isInvalidArg()),
      );
      await expectLater(
        client.uploadPartStream(
          'k.bin',
          const Stream<List<int>>.empty(),
          0,
          1,
          'up-1',
        ),
        throwsA(isInvalidArg()),
      );
    });
  });
}

String _v1Sign(String secret, String stringToSign) {
  final Hmac hmac = Hmac(sha1, utf8.encode(secret));
  final Digest digest = hmac.convert(utf8.encode(stringToSign));
  return base64.encode(digest.bytes);
}

Future<String> _readStreamAsString(Stream<Uint8List>? stream) async {
  if (stream == null) {
    return '';
  }
  final List<int> bytes = <int>[];
  await for (final Uint8List chunk in stream) {
    bytes.addAll(chunk);
  }
  return utf8.decode(bytes);
}

class _CallbackAdapter implements HttpClientAdapter {
  _CallbackAdapter(this._handler);

  final Future<ResponseBody> Function(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) _handler;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    return _handler(options, requestStream, cancelFuture);
  }
}

class _CloseTrackingAdapter implements HttpClientAdapter {
  int closeCalls = 0;

  @override
  void close({bool force = false}) {
    closeCalls++;
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody.fromString('', 200);
  }
}

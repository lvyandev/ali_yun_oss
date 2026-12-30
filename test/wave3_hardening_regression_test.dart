import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart';
import 'package:dart_aliyun_oss/dart_aliyun_oss.dart';
import 'package:dart_aliyun_oss/src/platform/io_shim.dart' as io_shim;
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
            accessKeyId: 'ak-wave3',
            accessKeySecret: 'sk-wave3',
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

String _v1Hmac(String secret, String stringToSign) {
  final Hmac hmac = Hmac(sha1, utf8.encode(secret));
  return base64.encode(hmac.convert(utf8.encode(stringToSign)).bytes);
}

List<int> _hmacSha256(List<int> key, String data) {
  return Hmac(sha256, key).convert(utf8.encode(data)).bytes;
}

String _v4ExpectedHeaderSignature({
  required String accessKeySecret,
  required String region,
  required String method,
  required String canonicalUri,
  required String canonicalQuery,
  required String canonicalHeaders,
  required String additionalHeaders,
  required DateTime dateTime,
}) {
  final DateTime utc = dateTime.toUtc();
  final String signDate = DateFormatter.formatYYYYMMDD(utc);
  final String signTime = '${DateFormatter.formatYYYYMMDDTHHMMSS(utc)}Z';
  final String scope = '$signDate/$region/oss/aliyun_v4_request';
  final String canonicalRequest = <String>[
    method.toUpperCase(),
    canonicalUri,
    canonicalQuery,
    canonicalHeaders,
    additionalHeaders,
    'UNSIGNED-PAYLOAD',
  ].join('\n');
  final String stringToSign = <String>[
    'OSS4-HMAC-SHA256',
    signTime,
    scope,
    sha256.convert(utf8.encode(canonicalRequest)).toString(),
  ].join('\n');
  final List<int> dateKey = _hmacSha256(
    utf8.encode('aliyun_v4$accessKeySecret'),
    signDate,
  );
  final List<int> regionKey = _hmacSha256(dateKey, region);
  final List<int> serviceKey = _hmacSha256(regionKey, 'oss');
  final List<int> signingKey = _hmacSha256(serviceKey, 'aliyun_v4_request');
  return hex.encode(_hmacSha256(signingKey, stringToSign));
}

void main() {
  const String accessKeyId = 'ak-wave3';
  const String accessKeySecret = 'sk-wave3';
  const String endpoint = 'oss-cn-hangzhou.aliyuncs.com';
  const String region = 'cn-hangzhou';
  const String bucket = 'test-bucket';
  final DateTime fixedTime = DateTime.utc(2026, 12, 30, 8, 30, 15);

  setUp(() {
    OSSClient.clearClockOffsetCache();
    io_shim.debugOverrideIsWeb = null;
  });

  tearDown(() {
    OSSClient.clearClockOffsetCache();
    io_shim.debugOverrideIsWeb = null;
  });

  group('P0-4: V4 CanonicalQuery 二元组排序（修复前缀参数 403）', () {
    test('a=1 与 a-b=2 / a.b=3 / a1=4 / a b=5 按 (encodedKey, encodedValue) 排序', () {
      // ASCII: '%' (37) < '-' (45) < '.' (46) < '1' (49) < '=' (61)
      // 旧实现先拼接再排序会把 'a-b=2' 排在 'a=1' 前面；正确顺序应先比 encodedKey，a 在最前。
      final Uri uri = Uri.parse(
        'https://$bucket.$endpoint/item.txt?a-b=2&a=1&a.b=3&a1=4&a%20b=5',
      );

      final String auth = AliOssV4SignUtils.signature(
        accessKeyId: accessKeyId,
        accessKeySecret: accessKeySecret,
        endpoint: endpoint,
        region: region,
        method: 'GET',
        bucket: bucket,
        key: 'item.txt',
        uri: uri,
        headers: <String, dynamic>{'host': '$bucket.$endpoint'},
        additionalHeaders: <String>{'host'},
        dateTime: fixedTime,
      );

      const String expectedCanonicalQuery =
          'a=1&a%20b=5&a-b=2&a.b=3&a1=4';
      final String expectedSig = _v4ExpectedHeaderSignature(
        accessKeySecret: accessKeySecret,
        region: region,
        method: 'GET',
        canonicalUri: '/$bucket/item.txt',
        canonicalQuery: expectedCanonicalQuery,
        canonicalHeaders: 'content-type:\n'
            'host:$bucket.$endpoint\n'
            'x-oss-content-sha256:UNSIGNED-PAYLOAD\n'
            'x-oss-date:20261230T083015Z\n',
        additionalHeaders: 'host',
        dateTime: fixedTime,
      );

      expect(auth, contains('Signature=$expectedSig'));
    });

    test('同键多值与空值按 (encodedKey, encodedValue) 排序，且 signatureUri 与实际 query 一致', () {
      final Uri multiValueUri = Uri.parse(
        'https://$bucket.$endpoint/item.txt?k=2&k=&k=1&k-x=0',
      );
      final String auth = AliOssV4SignUtils.signature(
        accessKeyId: accessKeyId,
        accessKeySecret: accessKeySecret,
        endpoint: endpoint,
        region: region,
        method: 'GET',
        bucket: bucket,
        key: 'item.txt',
        uri: multiValueUri,
        headers: <String, dynamic>{'host': '$bucket.$endpoint'},
        additionalHeaders: <String>{'host'},
        dateTime: fixedTime,
      );

      const String expectedCanonicalQuery = 'k&k=1&k=2&k-x=0';
      final String expectedSig = _v4ExpectedHeaderSignature(
        accessKeySecret: accessKeySecret,
        region: region,
        method: 'GET',
        canonicalUri: '/$bucket/item.txt',
        canonicalQuery: expectedCanonicalQuery,
        canonicalHeaders: 'content-type:\n'
            'host:$bucket.$endpoint\n'
            'x-oss-content-sha256:UNSIGNED-PAYLOAD\n'
            'x-oss-date:20261230T083015Z\n',
        additionalHeaders: 'host',
        dateTime: fixedTime,
      );
      expect(auth, contains('Signature=$expectedSig'));

      // 预签名 URL 中包含前缀冲突参数 a=1 与 a-b=2，URL 顺序与签名计算必须严格一致
      final Uri signedUrl = AliOssV4SignUtils.signatureUri(
        accessKeyId: accessKeyId,
        accessKeySecret: accessKeySecret,
        endpoint: endpoint,
        region: region,
        method: 'GET',
        bucket: bucket,
        key: 'item.txt',
        dateTime: fixedTime,
        queryParameters: <String, String>{
          'a-b': '2',
          'a': '1',
        },
      );
      final int idxA = signedUrl.query.indexOf('a=1');
      final int idxAB = signedUrl.query.indexOf('a-b=2');
      expect(idxA, greaterThanOrEqualTo(0));
      expect(idxAB, greaterThan(idxA));

      final String expectedUrlSig = _v4ExpectedHeaderSignature(
        accessKeySecret: accessKeySecret,
        region: region,
        method: 'GET',
        canonicalUri: '/$bucket/item.txt',
        canonicalQuery: 'a=1&a-b=2&'
            'x-oss-additional-headers=host&'
            'x-oss-credential=${OSSUtils.ossUriEncode('$accessKeyId/20261230/$region/oss/aliyun_v4_request')}&'
            'x-oss-date=20261230T083015Z&'
            'x-oss-expires=3600&'
            'x-oss-signature-version=OSS4-HMAC-SHA256',
        canonicalHeaders: 'host:$bucket.$endpoint\n',
        additionalHeaders: 'host',
        dateTime: fixedTime,
      );
      expect(signedUrl.queryParameters['x-oss-signature'], expectedUrlSig);
    });
  });

  group('P0-5: resumableUpload 远端真源、partSize 边界、checkpoint 校验与回调隔离', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('oss-wave3-resumable-');
    });

    tearDown(() async {
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('存在 checkpoint 时以远端 ListParts 为唯一权威真源，不与本地幻影分片做并集', () async {
      final File file = File('${tempDir.path}/phantom.bin');
      await file.writeAsBytes(List<int>.filled(300 * 1024, 5));

      final List<int> uploadedParts = <int>[];
      String? capturedCompleteXml;
      final List<OSSMultipartUploadCheckpoint> savedCheckpoints =
          <OSSMultipartUploadCheckpoint>[];

      final OSSClient client = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          final String method = options.method.toUpperCase();
          final Map<String, String> qp = options.uri.queryParameters;
          if (method == 'GET' && qp.containsKey('uploadId')) {
            // 远端仅有分片 1（100KB），分片 2 在本地属于幻影分片
            return _xmlBody('''
<ListPartsResult>
  <Bucket>$bucket</Bucket>
  <Key>phantom.bin</Key>
  <UploadId>up-phantom</UploadId>
  <PartNumberMarker>0</PartNumberMarker>
  <MaxParts>1000</MaxParts>
  <IsTruncated>false</IsTruncated>
  <Part>
    <PartNumber>1</PartNumber>
    <LastModified>2026-12-30T00:00:00.000Z</LastModified>
    <ETag>"remote-etag-1"</ETag>
    <Size>${100 * 1024}</Size>
  </Part>
</ListPartsResult>
''');
          }
          if (method == 'PUT' && qp.containsKey('partNumber')) {
            await _drainLength(requestStream);
            final int pn = int.parse(qp['partNumber']!);
            uploadedParts.add(pn);
            return ResponseBody.fromString(
              '',
              200,
              headers: <String, List<String>>{
                'ETag': <String>['"uploaded-etag-$pn"'],
              },
            );
          }
          if (method == 'POST' && qp.containsKey('uploadId')) {
            capturedCompleteXml = await _drainString(requestStream);
            return _xmlBody(
              '<CompleteMultipartUploadResult>'
              '<Location>https://$bucket.$endpoint/phantom.bin</Location>'
              '<Bucket>$bucket</Bucket>'
              '<Key>phantom.bin</Key>'
              '<ETag>"done"</ETag>'
              '</CompleteMultipartUploadResult>',
            );
          }
          return _xmlBody('<Error/>', statusCode: 501);
        }),
      );
      addTearDown(client.dispose);

      // 本地检查点谎称分片 1 和分片 2 都已上传
      final OSSMultipartUploadCheckpoint checkpoint =
          await OSSMultipartUploadCheckpoint.fromFileAsync(
        file: file,
        objectKey: 'phantom.bin',
        uploadId: 'up-phantom',
        partSize: 100 * 1024,
        uploadedParts: <PartInfo>[
          PartInfo.forComplete(1, '"local-etag-1"'),
          PartInfo.forComplete(2, '"phantom-local-etag-2"'),
        ],
      );

      await client.resumableUpload(
        file,
        'phantom.bin',
        checkpoint: checkpoint,
        maxConcurrency: 1,
        onCheckpoint: savedCheckpoints.add,
      );

      // 幻影分片 2 必须被重传，绝不复用本地幻影分片
      expect(uploadedParts, <int>[2, 3]);
      // 首次同步后的检查点仅包含远端真源分片 1
      expect(
        savedCheckpoints.first.uploadedParts
            .map((PartInfo p) => p.partNumber)
            .toList(),
        <int>[1],
      );
      expect(capturedCompleteXml, contains('<ETag>"remote-etag-1"</ETag>'));
      expect(capturedCompleteXml, contains('<ETag>"uploaded-etag-2"</ETag>'));
      expect(capturedCompleteXml, contains('<ETag>"uploaded-etag-3"</ETag>'));
      expect(
        capturedCompleteXml,
        isNot(contains('phantom-local-etag-2')),
      );
    });

    test('远端分片尺寸与期望分片长度不匹配时丢弃并重新上传该分片', () async {
      final File file = File('${tempDir.path}/mismatch_size.bin');
      // 总长 250KB, partSize 100KB -> 期望分片大小分别为 100KB, 100KB, 50KB
      await file.writeAsBytes(List<int>.filled(250 * 1024, 3));

      final List<int> uploadedParts = <int>[];
      final OSSClient client = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          final String method = options.method.toUpperCase();
          final Map<String, String> qp = options.uri.queryParameters;
          if (method == 'GET' && qp.containsKey('uploadId')) {
            return _xmlBody('''
<ListPartsResult>
  <Bucket>$bucket</Bucket>
  <Key>mismatch_size.bin</Key>
  <UploadId>up-size</UploadId>
  <PartNumberMarker>0</PartNumberMarker>
  <MaxParts>1000</MaxParts>
  <IsTruncated>false</IsTruncated>
  <Part>
    <PartNumber>1</PartNumber>
    <LastModified>2026-12-30T00:00:00.000Z</LastModified>
    <ETag>"etag-1"</ETag>
    <Size>${100 * 1024}</Size>
  </Part>
  <Part>
    <PartNumber>2</PartNumber>
    <LastModified>2026-12-30T00:00:00.000Z</LastModified>
    <ETag>"etag-2-bad-size"</ETag>
    <Size>${64 * 1024}</Size>
  </Part>
  <Part>
    <PartNumber>3</PartNumber>
    <LastModified>2026-12-30T00:00:00.000Z</LastModified>
    <ETag>"etag-3-tail-ok"</ETag>
    <Size>${50 * 1024}</Size>
  </Part>
</ListPartsResult>
''');
          }
          if (method == 'PUT' && qp.containsKey('partNumber')) {
            await _drainLength(requestStream);
            final int pn = int.parse(qp['partNumber']!);
            uploadedParts.add(pn);
            return ResponseBody.fromString(
              '',
              200,
              headers: <String, List<String>>{
                'ETag': <String>['"reuploaded-$pn"'],
              },
            );
          }
          if (method == 'POST' && qp.containsKey('uploadId')) {
            await _drainString(requestStream);
            return _xmlBody(
              '<CompleteMultipartUploadResult>'
              '<Location>https://$bucket.$endpoint/mismatch_size.bin</Location>'
              '<Bucket>$bucket</Bucket>'
              '<Key>mismatch_size.bin</Key>'
              '<ETag>"done"</ETag>'
              '</CompleteMultipartUploadResult>',
            );
          }
          return _xmlBody('<Error/>', statusCode: 501);
        }),
      );
      addTearDown(client.dispose);

      final OSSMultipartUploadCheckpoint checkpoint =
          await OSSMultipartUploadCheckpoint.fromFileAsync(
        file: file,
        objectKey: 'mismatch_size.bin',
        uploadId: 'up-size',
        partSize: 100 * 1024,
      );

      await client.resumableUpload(
        file,
        'mismatch_size.bin',
        checkpoint: checkpoint,
        maxConcurrency: 1,
      );

      // 分片 1(100KB) 与尾片 3(50KB) 尺寸正确被跳过，分片 2(64KB != 100KB) 必须重传
      expect(uploadedParts, <int>[2]);
    });

    test('partSize <= 0 校验前移，抛 OSSException(invalidArgument) 而非 UnsupportedError(Infinity)',
        () async {
      final File file = File('${tempDir.path}/bad_part_size.bin');
      await file.writeAsBytes(List<int>.filled(200 * 1024, 1));

      final OSSClient client = OSSClient(OSSConfig.forTest());
      addTearDown(client.dispose);

      for (final int invalidPartSize in <int>[0, -1, -1024]) {
        await expectLater(
          client.resumableUpload(
            file,
            'bad.bin',
            partSize: invalidPartSize,
          ),
          throwsA(
            isA<OSSException>().having(
              (OSSException e) => e.type,
              'type',
              OSSErrorType.invalidArgument,
            ),
          ),
          reason: 'partSize=$invalidPartSize 应抛 OSSException(invalidArgument)',
        );
      }

      // checkpoint.partSize == 0 同样受保护
      final OSSMultipartUploadCheckpoint brokenCp =
          await OSSMultipartUploadCheckpoint.fromFileAsync(
        file: file,
        objectKey: 'bad.bin',
        uploadId: 'up-zero',
        partSize: 0,
      );
      await expectLater(
        client.resumableUpload(file, 'bad.bin', checkpoint: brokenCp),
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.invalidArgument,
          ),
        ),
      );
    });

    test('OSSMultipartUploadCheckpoint 规范化 objectKey、校验 bucketName/endpoint 与 fromJson 合法性',
        () async {
      final File file = File('${tempDir.path}/cp_meta.bin');
      await file.writeAsBytes(List<int>.filled(120 * 1024, 2));

      final OSSMultipartUploadCheckpoint cp =
          await OSSMultipartUploadCheckpoint.fromFileAsync(
        file: file,
        objectKey: '/dir/cp_meta.bin',
        uploadId: 'up-meta',
        partSize: 100 * 1024,
        bucketName: 'bucket-a',
        endpoint: 'https://OSS-CN-HANGZHOU.ALIYUNCS.COM/',
      );

      // objectKey 前导 / 归一化匹配
      expect(await cp.matchesFileAsync(file, 'dir/cp_meta.bin'), isTrue);
      expect(cp.matchesFile(file, 'dir/cp_meta.bin'), isTrue);

      // bucketName / endpoint 匹配（endpoint 自动规范化与大小写不敏感）
      expect(
        await cp.matchesFileAsync(
          file,
          'dir/cp_meta.bin',
          expectedBucketName: 'bucket-a',
          expectedEndpoint: 'oss-cn-hangzhou.aliyuncs.com',
        ),
        isTrue,
      );
      expect(
        await cp.matchesFileAsync(
          file,
          'dir/cp_meta.bin',
          expectedBucketName: 'bucket-b',
          expectedEndpoint: 'oss-cn-hangzhou.aliyuncs.com',
        ),
        isFalse,
      );
      expect(
        await cp.matchesFileAsync(
          file,
          'dir/cp_meta.bin',
          expectedBucketName: 'bucket-a',
          expectedEndpoint: 'oss-cn-beijing.aliyuncs.com',
        ),
        isFalse,
      );

      // resumableUpload 在跨 bucket/endpoint 复用检查点时应拒绝
      final OSSClient wrongBucketClient = OSSClient(
        OSSConfig.forTest(bucketName: 'bucket-b'),
      );
      addTearDown(wrongBucketClient.dispose);
      await expectLater(
        wrongBucketClient.resumableUpload(
          file,
          'dir/cp_meta.bin',
          checkpoint: cp,
        ),
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.invalidArgument,
          ),
        ),
      );

      // toJson / fromJson 合法往返
      final Map<String, dynamic> validJson = cp.toJson();
      final OSSMultipartUploadCheckpoint restored =
          OSSMultipartUploadCheckpoint.fromJson(validJson);
      expect(restored.bucketName, 'bucket-a');
      expect(restored.endpoint, 'OSS-CN-HANGZHOU.ALIYUNCS.COM');

      // fromJson 非法类型与非正整数校验
      Map<String, dynamic> baseValid() => <String, dynamic>{
            'objectKey': 'dir/a.bin',
            'uploadId': 'up-1',
            'fileSize': 1024,
            'fileLastModified': 1700000000000,
            'partSize': 100 * 1024,
            'uploadedParts': <Map<String, dynamic>>[
              <String, dynamic>{
                'partNumber': 1,
                'eTag': 'abc',
                'size': 1024,
                'lastModified': '2026-12-30T00:00:00Z',
              },
            ],
          };

      final List<Map<String, dynamic>> invalidPayloads = <Map<String, dynamic>>[
        baseValid()..['objectKey'] = '///',
        baseValid()..['uploadId'] = '   ',
        baseValid()..['fileSize'] = 0,
        baseValid()..['fileSize'] = '1024',
        baseValid()..['fileLastModified'] = -1,
        baseValid()..['partSize'] = 0,
        baseValid()..['partSize'] = -100,
        baseValid()..['bucketName'] = '',
        baseValid()..['endpoint'] = 'https:///',
        baseValid()..['uploadedParts'] = 'not-a-list',
        baseValid()..['uploadedParts'] = <dynamic>['not-a-map'],
        baseValid()
          ..['uploadedParts'] = <Map<String, dynamic>>[
            <String, dynamic>{'partNumber': 0, 'eTag': '"e"'},
          ],
        baseValid()
          ..['uploadedParts'] = <Map<String, dynamic>>[
            <String, dynamic>{'partNumber': 10001, 'eTag': '"e"'},
          ],
        baseValid()
          ..['uploadedParts'] = <Map<String, dynamic>>[
            <String, dynamic>{'partNumber': 1, 'eTag': '  '},
          ],
        baseValid()
          ..['uploadedParts'] = <Map<String, dynamic>>[
            <String, dynamic>{'partNumber': 1, 'eTag': '"e"', 'size': -5},
          ],
      ];

      for (final Map<String, dynamic> bad in invalidPayloads) {
        expect(
          () => OSSMultipartUploadCheckpoint.fromJson(bad),
          throwsArgumentError,
          reason: 'invalid payload should throw ArgumentError: $bad',
        );
      }

      // fromJson 应将未带引号的 part eTag 统一规范为双引号包裹
      final OSSMultipartUploadCheckpoint normalized =
          OSSMultipartUploadCheckpoint.fromJson(baseValid());
      expect(normalized.uploadedParts.single.eTag, '"abc"');
    });

    test('onCheckpoint 回调抛出异常时与分片重试隔离，不重传已成功分片且不误杀整次续传', () async {
      final File file = File('${tempDir.path}/cb_error.bin');
      await file.writeAsBytes(List<int>.filled(300 * 1024, 8));

      final Map<int, int> uploadCounts = <int, int>{};
      int abortCount = 0;
      int checkpointAttempts = 0;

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
              '<Bucket>$bucket</Bucket>'
              '<Key>cb_error.bin</Key>'
              '<UploadId>up-cb</UploadId>'
              '</InitiateMultipartUploadResult>',
            );
          }
          if (method == 'PUT' && qp.containsKey('partNumber')) {
            await _drainLength(requestStream);
            final int pn = int.parse(qp['partNumber']!);
            uploadCounts[pn] = (uploadCounts[pn] ?? 0) + 1;
            return ResponseBody.fromString(
              '',
              200,
              headers: <String, List<String>>{
                'ETag': <String>['"etag-$pn"'],
              },
            );
          }
          if (method == 'POST' && qp.containsKey('uploadId')) {
            await _drainString(requestStream);
            return _xmlBody(
              '<CompleteMultipartUploadResult>'
              '<Location>https://$bucket.$endpoint/cb_error.bin</Location>'
              '<Bucket>$bucket</Bucket>'
              '<Key>cb_error.bin</Key>'
              '<ETag>"cb-done"</ETag>'
              '</CompleteMultipartUploadResult>',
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

      final Response<CompleteMultipartUploadResult> res =
          await client.resumableUpload(
        file,
        'cb_error.bin',
        partSize: 100 * 1024,
        maxConcurrency: 2,
        partRetryCount: 3,
        abortOnError: true,
        onCheckpoint: (OSSMultipartUploadCheckpoint cp) async {
          checkpointAttempts++;
          // 刻意抛出可重试类型的网络异常，验证绝不会触发网络重试或中断续传
          throw DioException.connectionError(
            requestOptions: RequestOptions(path: '/local-disk'),
            reason: 'Disk full while persisting checkpoint',
          );
        },
      );

      expect(res.data?.key, 'cb_error.bin');
      expect(checkpointAttempts, 4); // 1 次 init + 3 个分片成功
      expect(uploadCounts, <int, int>{1: 1, 2: 1, 3: 1});
      expect(abortCount, 0);
    });
  });

  group('P1-8: 流式错误解码与时钟自愈、HEAD 403 校准、跨实例共享缓存、Web 头与 V1 子资源', () {
    test('getObjectStream 遇到 403 ResponseBody RequestTimeTooSkewed 读取 XML、关闭流、校准并重试成功',
        () async {
      final DateTime serverNow =
          DateTime.now().toUtc().add(const Duration(minutes: 20));
      int attempts = 0;
      bool firstErrorStreamClosed = false;

      final OSSClient client = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          attempts++;
          if (attempts == 1) {
            final StreamController<Uint8List> errStream =
                StreamController<Uint8List>(
              onCancel: () {
                firstErrorStreamClosed = true;
              },
            );
            errStream.add(
              Uint8List.fromList(
                utf8.encode(
                  '<Error><Code>RequestTimeTooSkewed</Code>'
                  '<Message>skewed</Message></Error>',
                ),
              ),
            );
            unawaited(errStream.close());
            return ResponseBody(
              errStream.stream,
              403,
              headers: <String, List<String>>{
                'date': <String>[DateFormatter.formatHttpDate(serverNow)],
              },
            );
          }
          return ResponseBody(
            Stream<Uint8List>.value(
              Uint8List.fromList(utf8.encode('stream-ok')),
            ),
            200,
          );
        }),
      );
      addTearDown(client.dispose);

      final Response<Stream<List<int>>> response =
          await client.getObjectStream('skewed-stream.txt');
      final List<int> data =
          await response.data!.expand((List<int> c) => c).toList();

      expect(utf8.decode(data), 'stream-ok');
      expect(attempts, 2);
      expect(firstErrorStreamClosed, isTrue);
      expect(
        (client.clockOffset - const Duration(minutes: 20)).abs(),
        lessThan(const Duration(seconds: 10)),
      );
    });

    test('getObjectStream 解码 404 流式 XML 错误码，且对超大/挂起错误流执行 8KB 上限与短超时显式关闭',
        () async {
      bool hugeStreamCancelled = false;
      final OSSClient client = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          if (options.uri.path.endsWith('missing.bin')) {
            return ResponseBody(
              Stream<Uint8List>.value(
                Uint8List.fromList(
                  utf8.encode('<Error><Code>NoSuchKey</Code></Error>'),
                ),
              ),
              404,
            );
          }
          // 模拟持续发送超大非 XML 垃圾数据的流
          final StreamController<Uint8List> hugeController =
              StreamController<Uint8List>(
            onCancel: () {
              hugeStreamCancelled = true;
            },
          );
          Timer.periodic(const Duration(milliseconds: 5), (Timer t) {
            if (hugeController.isClosed || hugeStreamCancelled) {
              t.cancel();
              return;
            }
            hugeController.add(Uint8List(4 * 1024));
          });
          return ResponseBody(hugeController.stream, 500);
        }),
      );
      addTearDown(client.dispose);

      await expectLater(
        client.getObjectStream('missing.bin'),
        throwsA(
          isA<OSSException>()
              .having((OSSException e) => e.type, 'type', OSSErrorType.notFound)
              .having(
                (OSSException e) => e.ossErrorCode,
                'ossErrorCode',
                'NoSuchKey',
              ),
        ),
      );

      await expectLater(
        client.getObjectStream('huge-error.bin'),
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.serverError,
          ),
        ),
      );
      expect(hugeStreamCancelled, isTrue);

      // 短超时保护：永不产生数据且永不关闭的错误流
      bool stalledCancelled = false;
      final StreamController<Uint8List> stalledController =
          StreamController<Uint8List>(
        onCancel: () {
          stalledCancelled = true;
        },
      );
      addTearDown(() async {
        if (!stalledController.isClosed) {
          await stalledController.close();
        }
      });
      final RequestOptions req = RequestOptions(path: '/stalled');
      final DioException stalledDioError = DioException(
        requestOptions: req,
        response: Response<dynamic>(
          requestOptions: req,
          statusCode: 403,
          data: ResponseBody(stalledController.stream, 403),
        ),
      );
      final Stopwatch sw = Stopwatch()..start();
      final OSSException ex = await OSSException.fromDioExceptionAsync(
        stalledDioError,
        readTimeout: const Duration(milliseconds: 80),
      );
      sw.stop();
      expect(ex.type, OSSErrorType.accessDenied);
      expect(stalledCancelled, isTrue);
      expect(sw.elapsedMilliseconds, lessThan(800));
    });

    test('getObjectMeta (HEAD) 收到 403 且 Date 偏差 > 5 分钟触发校准并重试；<= 5 分钟不误重试',
        () async {
      final DateTime serverNow =
          DateTime.now().toUtc().add(const Duration(minutes: 12));
      int headAttempts = 0;

      final OSSClient client = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          headAttempts++;
          if (options.uri.path.endsWith('skewed-meta.bin') &&
              headAttempts == 1) {
            return ResponseBody.fromString(
              '',
              403,
              headers: <String, List<String>>{
                'Date': <String>[DateFormatter.formatHttpDate(serverNow)],
              },
            );
          }
          if (options.uri.path.endsWith('real-denied.bin')) {
            // 与当前校准后的时钟一致（偏差 0 分钟 <= 5 分钟），属于真实权限 403
            return ResponseBody.fromString(
              '',
              403,
              headers: <String, List<String>>{
                'Date': <String>[DateFormatter.formatHttpDate(serverNow)],
              },
            );
          }
          return ResponseBody.fromString(
            '',
            200,
            headers: <String, List<String>>{
              Headers.contentLengthHeader: <String>['256'],
              'ETag': <String>['"meta-etag"'],
              'Last-Modified': <String>[DateFormatter.formatHttpDate(serverNow)],
            },
          );
        }),
      );
      addTearDown(client.dispose);

      final ObjectMeta? meta = await client.getObjectMeta('skewed-meta.bin');
      expect(meta, isNotNull);
      expect(meta!.contentLength, 256);
      expect(headAttempts, 2);
      expect(
        (client.clockOffset - const Duration(minutes: 12)).abs(),
        lessThan(const Duration(seconds: 10)),
      );

      // 真实权限 403（时间差 <= 5 分钟）不应误触发重试
      final int attemptsBeforeDenied = headAttempts;
      await expectLater(
        client.getObjectMeta('real-denied.bin'),
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.accessDenied,
          ),
        ),
      );
      expect(headAttempts - attemptsBeforeDenied, 1);
    });

    test('时钟偏移超出 ±7 天上限被拒绝，且合法校准按规范化 endpoint 跨 OSSClient 实例共享', () async {
      // 1. 超过合理范围（如 1970 年 / +30 天）的 Date 头应被拒绝
      int badDateAttempts = 0;
      final OSSClient guardedClient = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          badDateAttempts++;
          return _xmlBody(
            '<Error><Code>RequestTimeTooSkewed</Code></Error>',
            statusCode: 403,
            extraHeaders: <String, List<String>>{
              'date': <String>['Thu, 01 Jan 1970 00:00:00 GMT'],
            },
          );
        }),
        config: OSSConfig.forTest(endpoint: 'oss-cn-shenzhen.aliyuncs.com'),
      );
      addTearDown(guardedClient.dispose);

      await expectLater(
        guardedClient.getObject('bad-date.txt'),
        throwsA(isA<OSSException>()),
      );
      expect(badDateAttempts, 1);
      expect(guardedClient.clockOffset, Duration.zero);

      // 2. 同规范化 endpoint 跨实例共享校准（模拟 STS 轮换重建 OSSClient）
      final DateTime serverNow =
          DateTime.now().toUtc().add(const Duration(minutes: 18));
      int clientBRequests = 0;

      final OSSClient clientA = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          final String? dateHeader = options.headers['date']?.toString();
          final DateTime? reqTime = dateHeader != null
              ? DateFormatter.parseHttpDate(dateHeader)
              : null;
          if (reqTime == null ||
              reqTime.difference(serverNow).abs() >
                  const Duration(minutes: 5)) {
            return _xmlBody(
              '<Error><Code>RequestTimeTooSkewed</Code></Error>',
              statusCode: 403,
              extraHeaders: <String, List<String>>{
                'date': <String>[DateFormatter.formatHttpDate(serverNow)],
              },
            );
          }
          return ResponseBody.fromBytes(utf8.encode('ok-a'), 200);
        }),
        config: OSSConfig.forTest(
          endpoint: 'https://OSS-CN-BEIJING.ALIYUNCS.COM/',
        ),
      );
      addTearDown(clientA.dispose);

      await clientA.getObject('a.txt');
      expect(
        (clientA.clockOffset - const Duration(minutes: 18)).abs(),
        lessThan(const Duration(seconds: 10)),
      );

      // STS 轮换后新建客户端（同规范化 endpoint），应自动复用偏移，首请求即成功
      final OSSClient clientB = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          clientBRequests++;
          final DateTime reqTime =
              DateFormatter.parseHttpDate(options.headers['date']!.toString())!;
          expect(
            reqTime.difference(serverNow).abs(),
            lessThan(const Duration(minutes: 1)),
          );
          return ResponseBody.fromBytes(utf8.encode('ok-b'), 200);
        }),
        config: OSSConfig.forTest(
          endpoint: 'oss-cn-beijing.aliyuncs.com',
          securityToken: 'rotated-sts-token',
        ),
      );
      addTearDown(clientB.dispose);

      // 不同 endpoint 保持隔离
      final OSSClient clientC = OSSClient(
        OSSConfig.forTest(endpoint: 'oss-cn-shanghai.aliyuncs.com'),
      );
      addTearDown(clientC.dispose);
      expect(clientC.clockOffset, Duration.zero);

      await clientB.getObject('b.txt');
      expect(clientBRequests, 1);
      expect(clientB.clockOffset, clientA.clockOffset);

      // 清理入口可精准按 endpoint 清除
      OSSClient.clearClockOffsetCache('https://oss-cn-beijing.aliyuncs.com/');
      expect(clientA.clockOffset, Duration.zero);
      expect(clientB.clockOffset, Duration.zero);
    });

    test('isWeb == true 时不写入 Host / Date / content-length，但 host 仍参与 V4 签名计算',
        () {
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

      // 先在非 Web 下生成 V4 签名作为基准
      io_shim.debugOverrideIsWeb = false;
      final Map<String, dynamic> nativeV4 = client.createSignedHeaders(
        method: 'PUT',
        fileKey: 'web-upload.bin',
        contentLength: 1024,
        baseHeaders: <String, dynamic>{
          'Content-Type': 'application/octet-stream',
          'X-Custom': 'v',
        },
        dateTime: fixedTime,
      );
      expect(nativeV4['Host'], '$bucket.$endpoint');
      expect(nativeV4['Date'], isNotNull);
      expect(nativeV4['content-length'], 1024);

      // 切换到 Web 模式
      io_shim.debugOverrideIsWeb = true;
      final Map<String, dynamic> webV4 = client.createSignedHeaders(
        method: 'PUT',
        fileKey: 'web-upload.bin',
        contentLength: 1024,
        baseHeaders: <String, dynamic>{
          'Content-Type': 'application/octet-stream',
          'Content-Length': 1024,
          'Host': 'forged.host',
          'Date': 'Thu, 01 Jan 1970 00:00:00 GMT',
          'X-Custom': 'v',
        },
        dateTime: fixedTime,
      );

      final Set<String> webV4LowerKeys =
          webV4.keys.map((String k) => k.toLowerCase()).toSet();
      expect(webV4LowerKeys, isNot(contains('host')));
      expect(webV4LowerKeys, isNot(contains('date')));
      expect(webV4LowerKeys, isNot(contains('content-length')));
      expect(webV4['x-oss-date'], '20261230T083015Z');
      // 关键断言：Web 下虽不写入 Host 头，但 host 仍参与 V4 签名计算，Authorization 字节级一致
      expect(webV4['Authorization'], equals(nativeV4['Authorization']));

      // Web 下 V1 签名同样不含 Forbidden Headers
      final Map<String, dynamic> webV1 = client.createSignedHeaders(
        method: 'PUT',
        fileKey: 'web-upload.bin',
        contentLength: 1024,
        baseHeaders: <String, dynamic>{
          'Content-Type': 'application/octet-stream',
          'Host': 'forged.host',
        },
        dateTime: fixedTime,
        isV1Signature: true,
      );
      final Set<String> webV1LowerKeys =
          webV1.keys.map((String k) => k.toLowerCase()).toSet();
      expect(webV1LowerKeys, isNot(contains('host')));
      expect(webV1LowerKeys, isNot(contains('date')));
      expect(webV1LowerKeys, isNot(contains('content-length')));
      expect(webV1LowerKeys, contains('x-oss-date'));
    });

    test('V1 _signedSubresources 补齐 continuation-token / tagging / symlink / restore / x-oss-traffic-limit',
        () {
      // 1. Header 签名包含全部新增官方子资源，同时过滤普通业务 query
      final Uri uri = Uri.https(
        '$bucket.$endpoint',
        '/doc.txt',
        <String, String>{
          'continuation-token': 'tok-123',
          'tagging': '',
          'symlink': '',
          'restore': '',
          'x-oss-traffic-limit': '819200',
          'biz-ignored': 'skip',
        },
      );

      final String auth = AliOssV1SignUtils.signature(
        accessKeyId: accessKeyId,
        accessKeySecret: accessKeySecret,
        method: 'GET',
        bucket: bucket,
        uri: uri,
        dateTime: fixedTime,
      );

      final String expectedSig = _v1Hmac(
        accessKeySecret,
        <String>[
          'GET',
          '',
          '',
          DateFormatter.formatHttpDate(fixedTime),
          '/$bucket/doc.txt?continuation-token=tok-123&restore&symlink&tagging&x-oss-traffic-limit=819200',
        ].join('\n'),
      );
      expect(auth, 'OSS $accessKeyId:$expectedSig');

      // 2. V1 预签名 URL 同样将 x-oss-traffic-limit 纳入 CanonicalizedResource
      final Uri signedUri = AliOssV1SignUtils.signatureUri(
        accessKeyId: accessKeyId,
        accessKeySecret: accessKeySecret,
        endpoint: endpoint,
        method: 'GET',
        bucket: bucket,
        key: 'doc.txt',
        expires: 600,
        dateTime: fixedTime,
        queryParameters: <String, String>{
          'x-oss-traffic-limit': '819200',
        },
      );
      final int expiresTs = fixedTime.millisecondsSinceEpoch ~/ 1000 + 600;
      final String expectedUrlSig = _v1Hmac(
        accessKeySecret,
        <String>[
          'GET',
          '',
          '',
          expiresTs.toString(),
          '/$bucket/doc.txt?x-oss-traffic-limit=819200',
        ].join('\n'),
      );
      expect(signedUri.queryParameters['Signature'], expectedUrlSig);
    });
  });

  group('P2-1: STS 取消防雪崩、cancelRequest(ossObjectKey)、ETag 规范、UTF-8 1024B 与日志脱敏',
      () {
    test('并发分片同时 STS 过期且首次刷新失败时，加锁后先判取消不触发并发刷新雪崩', () async {
      int refreshCalls = 0;
      final Completer<void> allPartsExpired = Completer<void>();
      int expiredCount = 0;

      final OSSConfig dynamicConfig = OSSConfig(
        accessKeyIdProvider: () => 'ak-sts',
        accessKeySecretProvider: () => 'sk-sts',
        securityTokenProvider: () => 'expired-token',
        bucketName: bucket,
        endpoint: endpoint,
        region: region,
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
              '<Bucket>$bucket</Bucket>'
              '<Key>avalanche.bin</Key>'
              '<UploadId>up-avalanche</UploadId>'
              '</InitiateMultipartUploadResult>',
            );
          }
          if (method == 'PUT' && qp.containsKey('partNumber')) {
            await _drainLength(requestStream);
            expiredCount++;
            if (expiredCount == 3 && !allPartsExpired.isCompleted) {
              allPartsExpired.complete();
            }
            await allPartsExpired.future;
            return _xmlBody(
              '<Error><Code>SecurityTokenExpired</Code></Error>',
              statusCode: 403,
            );
          }
          if (method == 'DELETE' && qp.containsKey('uploadId')) {
            return ResponseBody.fromString('', 204);
          }
          return _xmlBody('<Error/>', statusCode: 501);
        }),
        config: dynamicConfig,
      );
      addTearDown(client.dispose);

      await expectLater(
        client.multipartUploadFromBytes(
          Uint8List(360 * 1024),
          'avalanche.bin',
          numberOfParts: 3,
          maxConcurrency: 3,
          partRetryCount: 0,
          onCredentialsExpired: () async {
            refreshCalls++;
            await Future<void>.delayed(const Duration(milliseconds: 30));
            throw StateError('STS refresh service unavailable');
          },
        ),
        throwsA(isA<OSSException>()),
      );

      // 3 个并发分片同时 403 且首次刷新失败，严格只调用 1 次刷新回调
      expect(refreshCalls, 1);

      // 验证：排队等待锁期间若外部 CancelToken 被取消，后续分片获得锁后不重复触发刷新
      final CancelToken userToken = CancelToken();
      int cancelRaceRefreshes = 0;
      final Completer<void> firstInRefresh = Completer<void>();
      final Completer<void> releaseFirstRefresh = Completer<void>();

      final OSSClient cancelRaceClient = _createClient(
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
              '<Bucket>$bucket</Bucket>'
              '<Key>cancel-refresh.bin</Key>'
              '<UploadId>up-cancel-refresh</UploadId>'
              '</InitiateMultipartUploadResult>',
            );
          }
          if (method == 'PUT' && qp.containsKey('partNumber')) {
            await _drainLength(requestStream);
            return _xmlBody(
              '<Error><Code>SecurityTokenExpired</Code></Error>',
              statusCode: 403,
            );
          }
          if (method == 'DELETE' && qp.containsKey('uploadId')) {
            return ResponseBody.fromString('', 204);
          }
          return _xmlBody('<Error/>', statusCode: 501);
        }),
        config: dynamicConfig,
      );
      addTearDown(cancelRaceClient.dispose);

      final Future<Response<CompleteMultipartUploadResult>> cancelRaceFuture =
          cancelRaceClient.multipartUploadFromBytes(
        Uint8List(240 * 1024),
        'cancel-refresh.bin',
        numberOfParts: 2,
        maxConcurrency: 2,
        partRetryCount: 0,
        cancelToken: userToken,
        onCredentialsExpired: () async {
          cancelRaceRefreshes++;
          if (!firstInRefresh.isCompleted) {
            firstInRefresh.complete();
          }
          await releaseFirstRefresh.future;
          throw StateError('aborted while refreshing');
        },
      );

      await firstInRefresh.future;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      userToken.cancel('user cancelled during sts refresh');
      releaseFirstRefresh.complete();

      await expectLater(cancelRaceFuture, throwsA(isA<OSSException>()));
      expect(cancelRaceRefreshes, 1);
    });

    test('multipartUploadFromBytes / multipartUploadFromStream / resumableUpload 支持 client.cancelRequest(ossObjectKey)',
        () async {
      final Directory tempDir = await Directory.systemTemp.createTemp(
        'oss-wave3-cancel-',
      );
      addTearDown(() async {
        if (tempDir.existsSync()) {
          await tempDir.delete(recursive: true);
        }
      });
      final File file = File('${tempDir.path}/cancel_target.bin');
      await file.writeAsBytes(List<int>.filled(240 * 1024, 6));

      final Completer<void> partStarted = Completer<void>();
      Completer<void>? bytesPartStarted;
      Completer<void>? streamInitStarted;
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
            if (options.uri.path.endsWith('cancel/stream.bin') &&
                streamInitStarted != null &&
                !streamInitStarted.isCompleted) {
              streamInitStarted.complete();
            }
            return _xmlBody(
              '<InitiateMultipartUploadResult>'
              '<Bucket>$bucket</Bucket>'
              '<Key>${options.uri.pathSegments.join('/')}</Key>'
              '<UploadId>up-cancel</UploadId>'
              '</InitiateMultipartUploadResult>',
            );
          }
          if (method == 'PUT' && qp.containsKey('partNumber')) {
            if (options.uri.path.endsWith('cancel/target.bin') &&
                !partStarted.isCompleted) {
              partStarted.complete();
            }
            if (options.uri.path.endsWith('cancel/bytes.bin') &&
                bytesPartStarted != null &&
                !bytesPartStarted.isCompleted) {
              bytesPartStarted.complete();
            }
            final Completer<ResponseBody> hanging = Completer<ResponseBody>();
            cancelFuture?.then((_) {
              if (!hanging.isCompleted) {
                hanging.completeError(
                  DioException.requestCancelled(
                    requestOptions: options,
                    reason: 'cancelled by ossObjectKey',
                  ),
                );
              }
            });
            return hanging.future;
          }
          if (method == 'DELETE' && qp.containsKey('uploadId')) {
            abortCount++;
            return ResponseBody.fromString('', 204);
          }
          return _xmlBody('<Error/>', statusCode: 501);
        }),
      );
      addTearDown(client.dispose);

      // 空 objectKey 必须依然抛出 OSSException(invalidArgument) 而非 ArgumentError
      await expectLater(
        client.multipartUploadFromBytes(Uint8List(1024), ''),
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.invalidArgument,
          ),
        ),
      );
      await expectLater(
        client.multipartUploadFromStream(const Stream<List<int>>.empty(), 1024, ''),
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.invalidArgument,
          ),
        ),
      );
      await expectLater(
        client.resumableUpload(file, ''),
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.invalidArgument,
          ),
        ),
      );

      // 1. 通过 ossObjectKey 取消进行中的 resumableUpload
      final Future<Response<CompleteMultipartUploadResult>> uploadFuture =
          client.resumableUpload(
        file,
        'cancel/target.bin',
        partSize: 120 * 1024,
        abortOnError: true,
      );
      await partStarted.future;
      expect(client.requestManager.isRequestActive('cancel/target.bin'), isTrue);

      client.cancelRequest('cancel/target.bin');
      await expectLater(
        uploadFuture,
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.requestCancelled,
          ),
        ),
      );
      expect(
        client.requestManager.isRequestActive('cancel/target.bin'),
        isFalse,
      );
      expect(abortCount, 1);

      // 2. 通过 ossObjectKey 取消进行中的 multipartUploadFromBytes
      bytesPartStarted = Completer<void>();
      final Future<Response<CompleteMultipartUploadResult>> bytesFuture =
          client.multipartUploadFromBytes(
        Uint8List(240 * 1024),
        'cancel/bytes.bin',
        numberOfParts: 2,
      );
      await bytesPartStarted.future;
      expect(client.requestManager.isRequestActive('cancel/bytes.bin'), isTrue);
      client.cancelRequest('cancel/bytes.bin');
      await expectLater(
        bytesFuture,
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.requestCancelled,
          ),
        ),
      );
      expect(abortCount, 2);

      // 3. 通过 ossObjectKey 取消进行中的 multipartUploadFromStream
      streamInitStarted = Completer<void>();
      final StreamController<List<int>> slowStream =
          StreamController<List<int>>();
      addTearDown(() async {
        if (!slowStream.isClosed) {
          await slowStream.close();
        }
      });
      final Future<Response<CompleteMultipartUploadResult>> streamFuture =
          client.multipartUploadFromStream(
        slowStream.stream,
        240 * 1024,
        'cancel/stream.bin',
      );
      await streamInitStarted.future;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      client.cancelRequest('cancel/stream.bin');
      await expectLater(
        streamFuture,
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.requestCancelled,
          ),
        ),
      );
      expect(abortCount, 3);
    });

    test('PartInfo.eTag 引号统一规范化（uploadPart / listParts / completeMultipartUpload 一致）',
        () {
      expect(PartInfo.normalizeETag('abc123'), '"abc123"');
      expect(PartInfo.normalizeETag('"abc123"'), '"abc123"');
      expect(PartInfo.normalizeETag('  ""abc123""  '), '"abc123"');
      expect(PartInfo.normalizeETag(''), '');
      expect(PartInfo.normalizeETag('""'), '');

      final PartInfo fromUnquoted = PartInfo.forComplete(1, 'deadbeef');
      expect(fromUnquoted.eTag, '"deadbeef"');
      expect(
        fromUnquoted.toCompleteXmlFragment(),
        contains('<ETag>"deadbeef"</ETag>'),
      );

      const PartInfo directUnquoted = PartInfo(
        partNumber: 2,
        eTag: 'cafebabe',
        lastModified: '',
        size: 100,
      );
      expect(
        directUnquoted.toCompleteXmlFragment(),
        contains('<ETag>"cafebabe"</ETag>'),
      );

      final PartInfo parsed = PartInfo.fromXmlFragment('''
<Part>
  <PartNumber>3</PartNumber>
  <LastModified>2026-12-30T00:00:00Z</LastModified>
  <ETag>unquoted-server-etag</ETag>
  <Size>1024</Size>
</Part>
''');
      expect(parsed.eTag, '"unquoted-server-etag"');
    });

    test('listBucketResultV2 按 UTF-8 字节长度校验 prefix 和 startAfter 的 1024 字节上限',
        () async {
      int networkCalls = 0;
      final OSSClient client = _createClient(
        _MockAdapter((
          RequestOptions options,
          Stream<Uint8List>? requestStream,
          Future<void>? cancelFuture,
        ) async {
          networkCalls++;
          return _xmlBody('''
<ListBucketResult>
  <Name>$bucket</Name>
  <KeyCount>0</KeyCount>
  <MaxKeys>100</MaxKeys>
  <IsTruncated>false</IsTruncated>
</ListBucketResult>
''');
        }),
      );
      addTearDown(client.dispose);

      // 342 个中文字符 = 342 UTF-16 code units，但 UTF-8 编码长度为 1026 字节 (>= 1024)
      final String tooLongUtf8 = '中' * 342;
      expect(tooLongUtf8.length, 342);
      expect(utf8.encode(tooLongUtf8).length, 1026);

      await expectLater(
        client.listBucketResultV2(prefix: tooLongUtf8),
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.invalidArgument,
          ),
        ),
      );
      await expectLater(
        client.listBucketResultV2(startAfter: tooLongUtf8),
        throwsA(
          isA<OSSException>().having(
            (OSSException e) => e.type,
            'type',
            OSSErrorType.invalidArgument,
          ),
        ),
      );
      expect(networkCalls, 0);

      // 341 个中文字符 = 1023 字节 (< 1024) 合法放行
      final String validUtf8 = '中' * 341;
      expect(utf8.encode(validUtf8).length, 1023);
      await client.listBucketResultV2(prefix: validUtf8, startAfter: validUtf8);
      expect(networkCalls, 1);
    });

    test('OSSLogInterceptor 对 requestBody / responseBody 补齐 sanitizeText 脱敏，且 OSSClient 默认不打印正文',
        () async {
      const String secretUrl =
          'https://test-bucket.oss-cn-hangzhou.aliyuncs.com/a.txt'
          '?OSSAccessKeyId=BODY_AK_111'
          '&Signature=BODY_SIG_222'
          '&x-oss-security-token=BODY_STS_333';

      for (final bool groupPrint in <bool>[true, false]) {
        final List<String> logs = <String>[];
        final OSSLogInterceptor interceptor = OSSLogInterceptor(
          requestBody: true,
          responseBody: true,
          groupPrint: groupPrint,
          logPrint: (Object obj) => logs.add(obj.toString()),
        );

        final Dio dio = Dio()
          ..httpClientAdapter = _MockAdapter((
            RequestOptions options,
            Stream<Uint8List>? requestStream,
            Future<void>? cancelFuture,
          ) async {
            await _drainLength(requestStream);
            return ResponseBody.fromString(
              '{"redirect":"$secretUrl","Authorization":"OSS BODY_AK_111:RAW_RESP_SIG"}',
              200,
              headers: <String, List<String>>{
                Headers.contentTypeHeader: <String>['text/plain'],
              },
            );
          })
          ..interceptors.add(interceptor);
        addTearDown(() => dio.close(force: true));

        await dio.post<String>(
          'https://test-bucket.oss-cn-hangzhou.aliyuncs.com/echo',
          data: <String, dynamic>{
            'signedUrl': secretUrl,
            'Authorization': 'OSS BODY_AK_111:RAW_REQ_SIG',
          },
        );

        final String combined = logs.join('\n');
        expect(combined, isNot(contains('BODY_AK_111')));
        expect(combined, isNot(contains('BODY_SIG_222')));
        expect(combined, isNot(contains('BODY_STS_333')));
        expect(combined, isNot(contains('RAW_REQ_SIG')));
        expect(combined, isNot(contains('RAW_RESP_SIG')));
        expect(combined, contains('***MASKED***'));
      }

      // 验证 OSSLogInterceptor 构造默认值不打印敏感正文
      const OSSLogInterceptor defaultInterceptor = OSSLogInterceptor();
      expect(defaultInterceptor.requestBody, isFalse);
      expect(defaultInterceptor.responseBody, isFalse);

      // 验证 OSSClient(enableLogInterceptor: true) 使用默认安全配置：绝不打印敏感响应正文
      final List<String> printedLines = <String>[];
      await runZoned<Future<void>>(
        () async {
          final OSSClient logEnabledClient = _createClient(
            _MockAdapter((
              RequestOptions options,
              Stream<Uint8List>? requestStream,
              Future<void>? cancelFuture,
            ) async {
              await _drainLength(requestStream);
              return ResponseBody.fromString(
                'SENSITIVE_RESPONSE_BODY_SECRET_999',
                200,
                headers: <String, List<String>>{
                  Headers.contentTypeHeader: <String>['text/plain'],
                },
              );
            }),
            config: OSSConfig.static(
              accessKeyId: accessKeyId,
              accessKeySecret: accessKeySecret,
              bucketName: bucket,
              endpoint: endpoint,
              region: region,
              enableLogInterceptor: true,
            ),
          );
          addTearDown(logEnabledClient.dispose);
          await logEnabledClient.putObjectFromString(
            'SENSITIVE_REQUEST_BODY_SECRET_888',
            'secret-doc.txt',
          );
        },
        zoneSpecification: ZoneSpecification(
          print: (Zone self, ZoneDelegate parent, Zone zone, String line) {
            printedLines.add(line);
          },
        ),
      );

      final String clientLogOutput = printedLines.join('\n');
      expect(clientLogOutput, contains('*** OSS Request ***'));
      expect(clientLogOutput, contains('*** OSS Response ***'));
      expect(
        clientLogOutput,
        isNot(contains('SENSITIVE_REQUEST_BODY_SECRET_888')),
      );
      expect(
        clientLogOutput,
        isNot(contains('SENSITIVE_RESPONSE_BODY_SECRET_999')),
      );
    });
  });
}

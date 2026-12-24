import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_aliyun_oss/dart_aliyun_oss.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

class _MultipartTestAdapter implements HttpClientAdapter {
  final List<int> partSizes = <int>[];
  final List<int> streamedBytesPerPart = <int>[];
  CancelToken? failCancelToken;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final Uri uri = options.uri;
    final String method = options.method.toUpperCase();
    if (method == 'POST' && uri.queryParameters.containsKey('uploads')) {
      return ResponseBody.fromString(
        '''
<InitiateMultipartUploadResult>
  <Bucket>test-bucket</Bucket>
  <Key>${uri.pathSegments.join('/')}</Key>
  <UploadId>wave1-upload-id</UploadId>
</InitiateMultipartUploadResult>
''',
        200,
        headers: <String, List<String>>{
          Headers.contentTypeHeader: <String>['application/xml'],
        },
      );
    }
    if (method == 'PUT' &&
        uri.queryParameters.containsKey('partNumber') &&
        uri.queryParameters.containsKey('uploadId')) {
      int total = 0;
      if (requestStream != null) {
        await for (final Uint8List chunk in requestStream) {
          total += chunk.length;
        }
      }
      streamedBytesPerPart.add(total);
      partSizes.add(int.parse(options.headers['Content-Length']?.toString() ?? '$total'));
      final int partNumber = int.parse(uri.queryParameters['partNumber']!);
      return ResponseBody.fromString(
        '',
        200,
        headers: <String, List<String>>{
          'ETag': <String>['"etag-$partNumber"'],
        },
      );
    }
    if (method == 'POST' && uri.queryParameters.containsKey('uploadId')) {
      await requestStream?.drain<void>();
      return ResponseBody.fromString(
        '''
<CompleteMultipartUploadResult>
  <Location>https://test-bucket.oss-cn-hangzhou.aliyuncs.com/${uri.pathSegments.join('/')}</Location>
  <Bucket>test-bucket</Bucket>
  <Key>${uri.pathSegments.join('/')}</Key>
  <ETag>"complete-etag"</ETag>
</CompleteMultipartUploadResult>
''',
        200,
        headers: <String, List<String>>{
          Headers.contentTypeHeader: <String>['application/xml'],
        },
      );
    }
    if (method == 'DELETE' && uri.queryParameters.containsKey('uploadId')) {
      return ResponseBody.fromString('', 204);
    }
    return ResponseBody.fromString(utf8.encode('<Error/>').toString(), 501);
  }
}

class _NoopInterceptor extends Interceptor {}

void main() {
  test('外部共享 Dio.interceptors 不被 OSSClient.init 污染', () {
    final Dio sharedDio = Dio();
    sharedDio.httpClientAdapter = _MultipartTestAdapter();
    final int before = sharedDio.interceptors.length;

    final OSSClient client = OSSClient.init(
      OSSConfig.static(
        accessKeyId: 'ak1234',
        accessKeySecret: 'sk1234',
        bucketName: 'test-bucket',
        endpoint: 'oss-cn-hangzhou.aliyuncs.com',
        region: 'cn-hangzhou',
        dio: sharedDio,
        interceptors: <Interceptor>[_NoopInterceptor()],
      ),
    );
    expect(sharedDio.interceptors.length, before);

    // dispose 默认单例后应释放引用，后续再次 init 不冲突。
    client.dispose();
    final OSSClient second = OSSClient.init(
      OSSConfig.static(
        accessKeyId: 'ak1234',
        accessKeySecret: 'sk1234',
        bucketName: 'test-bucket',
        endpoint: 'oss-cn-hangzhou.aliyuncs.com',
        region: 'cn-hangzhou',
        dio: sharedDio,
        enableLogInterceptor: false,
      ),
    );
    expect(identical(OSSClient.instance, second), isTrue);
    expect(sharedDio.interceptors.length, before);
    second.dispose();
  });

  test('multipartUpload 未传 params 时仍回调 onPartProgress 并完整流式上传分片', () async {
    final Directory tempDir = await Directory.systemTemp.createTemp(
      'oss-wave1-multipart-',
    );
    try {
      final File file = File('${tempDir.path}/sample.bin');
      final List<int> payload = List<int>.generate(250 * 1024, (int i) => i % 251);
      await file.writeAsBytes(payload);

      final _MultipartTestAdapter adapter = _MultipartTestAdapter();
      final Dio sharedDio = Dio()..httpClientAdapter = adapter;
      final OSSClient client = OSSClient.init(
        OSSConfig.static(
          accessKeyId: 'ak1234',
          accessKeySecret: 'sk1234',
          bucketName: 'test-bucket',
          endpoint: 'oss-cn-hangzhou.aliyuncs.com',
          region: 'cn-hangzhou',
          dio: sharedDio,
          enableLogInterceptor: false,
          maxConcurrency: 2,
        ),
      );

      final List<int> reportedParts = <int>[];
      final Response<CompleteMultipartUploadResult> response =
          await client.multipartUpload(
            file,
            'uploads/sample.bin',
            numberOfParts: 3,
            onPartProgress: (int partNumber, int count, int total) {
              reportedParts.add(partNumber);
            },
          );

      expect(response.data?.key, 'uploads/sample.bin');
      expect(adapter.streamedBytesPerPart.reduce((int a, int b) => a + b), payload.length);
      expect(reportedParts, isNotEmpty);
      client.dispose();
    } finally {
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    }
  });
}

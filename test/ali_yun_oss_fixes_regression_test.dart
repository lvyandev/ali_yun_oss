import 'package:dart_aliyun_oss/dart_aliyun_oss.dart';
import 'package:dart_aliyun_oss/src/client/request_manager.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

class _TrackingInterceptor extends Interceptor {
  int requestCount = 0;

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    requestCount++;
    handler.reject(
      DioException(
        requestOptions: options,
        type: DioExceptionType.cancel,
      ),
    );
  }
}

void main() {
  test('OSSConfig.toString 短密钥不抛出 RangeError', () {
    final OSSConfig config = OSSConfig.static(
      accessKeyId: 'ab',
      accessKeySecret: 'x',
      securityToken: 'tk',
      endpoint: 'oss-cn-hangzhou.aliyuncs.com',
      region: 'cn-hangzhou',
      bucketName: 'bucket',
    );

    final String text = config.toString();
    expect(text, contains('accessKeyId: ab***'));
    expect(text, contains('accessKeySecret: x***'));
    expect(text, contains('securityToken: tk***'));
  });

  test('OSSLogInterceptor 与 OSSException 自动脱敏安全令牌与预签名参数', () {
    final List<String> logs = <String>[];
    final OSSLogInterceptor interceptor = OSSLogInterceptor(
      logPrint: (Object obj) => logs.add(obj.toString()),
    );
    final RequestOptions options = RequestOptions(
      path:
          'https://bucket.oss-cn-hangzhou.aliyuncs.com/a.pdf?Signature=topsecret&x-oss-security-token=sts999&OSSAccessKeyId=ak123',
      headers: <String, dynamic>{
        'Authorization': 'OSS abc:def',
        'x-oss-security-token': 'raw-sts-token',
      },
    );

    interceptor.onRequest(options, RequestInterceptorHandler());
    final String joined = logs.join('\n');
    expect(joined, isNot(contains('topsecret')));
    expect(joined, isNot(contains('sts999')));
    expect(joined, isNot(contains('raw-sts-token')));
    expect(joined, contains('*** MASKED ***'));

    final OSSException ex = OSSException(
      type: OSSErrorType.network,
      message: 'failed',
      requestOptions: options,
    );
    expect(ex.toString(), isNot(contains('topsecret')));
    expect(ex.toString(), isNot(contains('sts999')));
  });

  test('OSSRequestManager.getToken 不复用已取消的令牌', () {
    final OSSRequestManager manager = OSSRequestManager();
    final CancelToken first = manager.getToken('file.pdf');
    first.cancel('cancelled');
    final CancelToken second = manager.getToken('file.pdf');
    expect(identical(first, second), isFalse);
    expect(second.isCancelled, isFalse);
  });

  test('V1 签名将 versionId 作为子资源纳入签名，V4 签名不注入 null content-type', () {
    final Uri v1Uri = Uri.parse(
      'https://bucket.oss-cn-hangzhou.aliyuncs.com/doc.pdf?versionId=v123',
    );
    final String auth = AliOssV1SignUtils.signature(
      accessKeyId: 'ak',
      accessKeySecret: 'sk',
      method: 'GET',
      bucket: 'bucket',
      uri: v1Uri,
      ossHeaders: <String, dynamic>{
        'Date': 'Thu, 01 Jan 1970 00:00:00 GMT',
      },
    );
    expect(auth, startsWith('OSS ak:'));

    final String v1WithoutVersion = AliOssV1SignUtils.signature(
      accessKeyId: 'ak',
      accessKeySecret: 'sk',
      method: 'GET',
      bucket: 'bucket',
      uri: Uri.parse('https://bucket.oss-cn-hangzhou.aliyuncs.com/doc.pdf'),
      ossHeaders: <String, dynamic>{
        'Date': 'Thu, 01 Jan 1970 00:00:00 GMT',
      },
    );
    expect(auth, isNot(equals(v1WithoutVersion)));

    final String authUpper = AliOssV4SignUtils.signature(
      accessKeyId: 'ak',
      accessKeySecret: 'sk',
      endpoint: 'oss-cn-hangzhou.aliyuncs.com',
      region: 'cn-hangzhou',
      method: 'PUT',
      bucket: 'bucket',
      key: 'doc.pdf',
      uri: Uri.parse('https://bucket.oss-cn-hangzhou.aliyuncs.com/doc.pdf'),
      headers: <String, dynamic>{
        'Content-Type': 'application/pdf',
        'host': 'bucket.oss-cn-hangzhou.aliyuncs.com',
      },
      dateTime: DateTime.utc(2026, 2, 3),
    );
    final String authLower = AliOssV4SignUtils.signature(
      accessKeyId: 'ak',
      accessKeySecret: 'sk',
      endpoint: 'oss-cn-hangzhou.aliyuncs.com',
      region: 'cn-hangzhou',
      method: 'PUT',
      bucket: 'bucket',
      key: 'doc.pdf',
      uri: Uri.parse('https://bucket.oss-cn-hangzhou.aliyuncs.com/doc.pdf'),
      headers: <String, dynamic>{
        'content-type': 'application/pdf',
        'host': 'bucket.oss-cn-hangzhou.aliyuncs.com',
      },
      dateTime: DateTime.utc(2026, 2, 3),
    );
    expect(authUpper, equals(authLower));
  });

  test('OSSClient.init 挂载 config.interceptors', () async {
    final _TrackingInterceptor tracker = _TrackingInterceptor();
    final OSSClient client = OSSClient.init(
      OSSConfig.static(
        accessKeyId: 'ak1234',
        accessKeySecret: 'sk1234',
        endpoint: 'oss-cn-hangzhou.aliyuncs.com',
        region: 'cn-hangzhou',
        bucketName: 'bucket',
        enableLogInterceptor: false,
        interceptors: <Interceptor>[tracker],
      ),
    );

    await expectLater(
      () => client.initiateMultipartUpload('a.txt'),
      throwsA(isA<OSSException>()),
    );
    expect(tracker.requestCount, 1);
  });
}

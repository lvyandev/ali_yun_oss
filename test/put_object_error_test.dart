import 'dart:io';
import 'dart:typed_data';

import 'package:dart_aliyun_oss/dart_aliyun_oss.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

void main() {
  for (final bool useFile in <bool>[false, true]) {
    for (final bool cancel in <bool>[false, true]) {
      test('${useFile ? '文件' : '字节'}异步${cancel ? '取消保持取消类型' : '网络失败保留原始错误'}',
          () async {
        final _FailureAdapter adapter = _FailureAdapter(cancel: cancel);
        final Dio dio = Dio()..httpClientAdapter = adapter;
        addTearDown(() => dio.close(force: true));
        final OSSClient client = OSSClient.init(
          OSSConfig.static(
            accessKeyId: 'test-key',
            accessKeySecret: 'test-secret',
            bucketName: 'test-bucket',
            endpoint: 'oss.invalid',
            region: 'test-region',
            dio: dio,
            enableLogInterceptor: false,
          ),
        );
        final Uint8List bytes = Uint8List.fromList(<int>[1, 2, 3]);
        Future<Response<dynamic>> request;
        if (useFile) {
          final Directory directory =
              await Directory.systemTemp.createTemp('oss-error-');
          addTearDown(() => directory.delete(recursive: true));
          final File file =
              await File('${directory.path}/file.bin').writeAsBytes(bytes);
          request = client.putObject(file, 'file.bin');
        } else {
          request = client.putObjectFromBytes(bytes, 'file.bin');
        }
        if (cancel) {
          await expectLater(
            request,
            throwsA(
              isA<DioException>().having(
                (DioException error) => error.type,
                'type',
                DioExceptionType.cancel,
              ),
            ),
          );
        } else {
          await expectLater(
            request,
            throwsA(
              isA<OSSException>()
                  .having(
                    (OSSException error) => error.type,
                    'type',
                    OSSErrorType.network,
                  )
                  .having(
                    (OSSException error) =>
                        identical(error.originalError, adapter.error),
                    'originalError preserved',
                    isTrue,
                  ),
            ),
          );
        }
        expect(adapter.calls, 1);
      });
    }
  }
}

class _FailureAdapter implements HttpClientAdapter {
  _FailureAdapter({required this.cancel});
  final bool cancel;
  late DioException error;
  int calls = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls++;
    await requestStream?.drain<void>();
    await Future<void>.delayed(Duration.zero);
    error = DioException(
      requestOptions: options,
      type: cancel ? DioExceptionType.cancel : DioExceptionType.connectionError,
      error: 'test failure after request was sent',
    );
    throw error;
  }

  @override
  void close({bool force = false}) {}
}

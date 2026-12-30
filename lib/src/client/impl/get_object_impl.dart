import 'dart:async';

import 'package:dart_aliyun_oss/src/client/client.dart';
import 'package:dart_aliyun_oss/src/exceptions/exceptions.dart';
import 'package:dart_aliyun_oss/src/interfaces/service.dart';
import 'package:dart_aliyun_oss/src/models/models.dart';
import 'package:dart_aliyun_oss/src/utils/cancel_token_link.dart';
import 'package:dart_aliyun_oss/src/utils/utils.dart';
import 'package:dio/dio.dart';

/// GetObjectImpl 是阿里云 OSS 获取对象操作的实现
///
/// 该 mixin 提供了从 OSS 下载对象的核心功能,主要特点：
/// - 支持流式下载,避免一次性加载大文件到内存
/// - 支持进度回调,可监控下载进度
/// - 支持自定义请求参数和请求头
/// - 支持取消下载操作
/// - 兼容 V1 和 V4 签名算法
///
/// 使用注意：
/// 1. 该 mixin 需要与 IOSSService 一起使用
/// 2. 实现类需要提供 requestHandler 和 config 成员
/// 3. 默认使用 application/octet-stream 作为 Accept 头
/// 4. 返回的响应数据类型为字节数组 (ResponseType.bytes)
///
/// 示例:
/// ```dart
/// final response = await client.getObject(
///   'example.zip',
///   params: OSSRequestParams(
///     onReceiveProgress: (count, total) {
///       print('Progress: ${count/total * 100}%');
///     },
///   ),
/// );
/// await File('local/path/example.zip').writeAsBytes(response.data);
/// ```
mixin GetObjectImpl on IOSSService {
  @override
  Future<Response<dynamic>> getObject(
    String fileKey, {
    OSSRequestParams? params,
  }) async {
    final String normalizedKey = OSSUtils.normalizeObjectKey(fileKey);
    // 参数验证
    if (normalizedKey.isEmpty) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: 'File key 不能为空',
      );
    }

    final OSSClient client = this as OSSClient;

    return client.requestHandler.executeRequest(fileKey, params?.cancelToken, (
      CancelToken cancelToken,
    ) async {
      // 更新请求参数
      final OSSRequestParams updatedParams = params ?? const OSSRequestParams();

      final Uri uri = client.buildOssUri(
        bucket: updatedParams.bucketName,
        fileKey: normalizedKey,
        queryParameters: updatedParams.queryParameters,
      );

      final Map<String, dynamic> baseHeaders = <String, dynamic>{
        'Accept': 'application/octet-stream',
        'Cache-Control': 'no-cache', // 添加缓存控制
        ...?updatedParams.options?.headers, // 使用空安全展开运算符
      };

      try {
        final Response<dynamic> response = await client.runWithClockSkewRetry(
          () {
            final Map<String, dynamic> headers = client.createSignedHeaders(
              method: 'GET',
              fileKey: normalizedKey,
              baseHeaders: baseHeaders,
              params: updatedParams,
            );
            final Options requestOptions = (params?.options ?? Options())
                .copyWith(headers: headers, responseType: ResponseType.bytes);
            return client.requestHandler.sendRequest(
              uri: uri,
              method: 'GET',
              options: requestOptions,
              cancelToken: cancelToken,
              onReceiveProgress: params?.onReceiveProgress,
              onSendProgress: params?.onSendProgress,
            );
          },
          explicitDateTime: updatedParams.dateTime,
        );

        return response;
      } catch (e, stackTrace) {
        if (e is OSSException) {
          rethrow;
        }
        Error.throwWithStackTrace(
          OSSException.fromError(
            e,
            message: '获取对象失败: ${e is DioException ? (e.message ?? e) : e}',
          ),
          stackTrace,
        );
      }
    });
  }

  /// 获取OSS对象元数据信息
  ///
  /// 该方法用于从阿里云OSS获取指定的对象元数据信息。
  /// 仅当对象不存在（HTTP 404）时返回 `null`；权限/网络/响应头缺失或 CORS
  /// 未暴露必需头（Content-Length / ETag / Last-Modified）时抛出 [OSSException]。
  ///
  /// 参数：
  /// - [fileKey] 要查询的文件对象的键值（路径）
  /// - [params] 可选的请求参数,包含进度回调、超时设置等
  @override
  Future<ObjectMeta?> getObjectMeta(
    String fileKey, {
    OSSRequestParams? params,
  }) {
    final String normalizedKey = OSSUtils.normalizeObjectKey(fileKey);
    // 参数验证
    if (normalizedKey.isEmpty) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: 'File key 不能为空',
      );
    }

    final OSSClient client = this as OSSClient;

    return client.requestHandler.executeRequest(fileKey, params?.cancelToken, (
      CancelToken cancelToken,
    ) async {
      // 更新请求参数。objectMeta 是本接口的 OSS 子资源参数，
      // 追加前复制 Map，避免污染调用方复用的 OSSRequestParams。
      OSSRequestParams updatedParams = params ?? const OSSRequestParams();
      final Map<String, dynamic> queryParameters = <String, dynamic>{
        ...?updatedParams.queryParameters,
      };
      queryParameters['objectMeta'] = '';
      updatedParams = updatedParams.copyWith(queryParameters: queryParameters);

      final Uri uri = client.buildOssUri(
        bucket: updatedParams.bucketName,
        fileKey: normalizedKey,
        queryParameters: updatedParams.queryParameters,
      );
      final Map<String, dynamic> baseHeaders = <String, dynamic>{
        ...?updatedParams.options?.headers, // 使用空安全展开运算符
      };

      final Response<dynamic> response;
      try {
        response = await client.runWithClockSkewRetry(
          () {
            final Map<String, dynamic> headers = client.createSignedHeaders(
              method: 'HEAD',
              fileKey: normalizedKey,
              baseHeaders: baseHeaders,
              params: updatedParams,
            );
            final Options requestOptions = (params?.options ?? Options())
                .copyWith(
              headers: headers,
              responseType: ResponseType.plain,
              validateStatus: (int? status) {
                status = status ?? 0;
                return status == 404 || (status >= 200 && status < 300);
              },
            );
            return client.requestHandler.sendRequest(
              uri: uri,
              method: 'HEAD',
              options: requestOptions,
              cancelToken: cancelToken,
              onReceiveProgress: params?.onReceiveProgress,
              onSendProgress: params?.onSendProgress,
            );
          },
          explicitDateTime: updatedParams.dateTime,
        );
      } catch (e, stackTrace) {
        if (e is OSSException) {
          rethrow;
        }
        Error.throwWithStackTrace(
          OSSException.fromError(
            e,
            message: '获取对象元数据失败: ${e is DioException ? (e.message ?? e) : e}',
          ),
          stackTrace,
        );
      }

      if (response.statusCode == 404) {
        // 对象不存在
        return null;
      }

      final String? lengthHeader =
          response.headers.value(Headers.contentLengthHeader);
      final int? contentLength =
          lengthHeader != null ? int.tryParse(lengthHeader.trim()) : null;
      final String? eTag = response.headers.value('ETag');
      final String? lastModified = response.headers.value('Last-Modified');

      if (contentLength == null || eTag == null || lastModified == null) {
        throw OSSException(
          type: OSSErrorType.invalidResponse,
          message:
              '无法解析对象元数据响应头（缺少或非法的 Content-Length / ETag / Last-Modified，请检查服务端或 CORS Expose-Headers 配置）',
          response: response,
          requestOptions: response.requestOptions,
        );
      }

      return ObjectMeta(
        contentLength: contentLength,
        eTag: eTag,
        transitionTime: response.headers.value('x-oss-transition-time'),
        lastAccessTime: response.headers.value('x-oss-last-access-time'),
        lastModified: lastModified,
        versionId: response.headers.value('x-oss-version-id'),
      );
    });
  }

  /// 流式下载对象,适用于大文件
  ///
  /// [fileKey] OSS对象的键值
  /// [params] 可选的请求参数,包含下载进度回调等配置
  /// 返回一个 [Response] 对象,其中包含文件内容的字节流。
  /// 若未提供外部 `cancelToken`，内部令牌将一直保持活跃直至流消费完毕或被取消。
  Future<Response<Stream<List<int>>>> getObjectStream(
    String fileKey, {
    OSSRequestParams? params,
  }) async {
    final String normalizedKey = OSSUtils.normalizeObjectKey(fileKey);
    // 参数验证
    if (normalizedKey.isEmpty) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: 'File key 不能为空',
      );
    }

    final OSSClient client = this as OSSClient;
    final bool managesInternalToken = params?.cancelToken == null;

    return client.requestHandler.executeRequest<Response<Stream<List<int>>>>(
      fileKey,
      params?.cancelToken,
      releaseTokenOnReturn: false,
      (CancelToken cancelToken) async {
        // 更新请求参数
        final OSSRequestParams updatedParams =
            params ?? const OSSRequestParams();

        final Uri uri = client.buildOssUri(
          bucket: updatedParams.bucketName,
          fileKey: normalizedKey,
          queryParameters: updatedParams.queryParameters,
        );

        final Map<String, dynamic> baseHeaders = <String, dynamic>{
          'Accept': 'application/octet-stream',
          'Cache-Control': 'no-cache',
          ...?updatedParams.options?.headers,
        };

        final ({
          Response<dynamic> response,
          LinkedCancelToken attemptLink,
        }) streamAttempt;
        try {
          streamAttempt = await client.runWithClockSkewRetry(
            () async {
              final LinkedCancelToken attemptLink =
                  CancelTokenLink.createChild(cancelToken);
              final CancelToken attemptToken = attemptLink.token;
              bool transferredToStream = false;
              try {
                final Map<String, dynamic> headers = client.createSignedHeaders(
                  method: 'GET',
                  fileKey: normalizedKey,
                  baseHeaders: baseHeaders,
                  params: updatedParams,
                );
                final Options requestOptions = (params?.options ?? Options())
                    .copyWith(
                  headers: headers,
                  responseType: ResponseType.stream,
                );
                final Response<dynamic> rawResponse =
                    await client.requestHandler.sendRequest(
                  uri: uri,
                  method: 'GET',
                  options: requestOptions,
                  cancelToken: attemptToken,
                  onReceiveProgress: params?.onReceiveProgress,
                  onSendProgress: params?.onSendProgress,
                );
                transferredToStream = true;
                return (response: rawResponse, attemptLink: attemptLink);
              } on DioException catch (dioError, stackTrace) {
                if (dioError.response?.data is ResponseBody) {
                  final OSSException decoded =
                      await OSSException.fromDioExceptionAsync(
                    dioError,
                    message: '流式获取对象失败: ${dioError.message ?? dioError}',
                  );
                  Error.throwWithStackTrace(decoded, stackTrace);
                }
                rethrow;
              } finally {
                if (!transferredToStream) {
                  // 显式取消本次尝试子令牌，触发 Dio handleResponseStream 释放底层
                  // ResponseBody 连接与 receiveTimeout 定时器，同时保持外层 cancelToken 完好以支持重试。
                  attemptLink.dispose();
                  if (!attemptToken.isCancelled) {
                    attemptToken.cancel('Close error response stream');
                  }
                  await Future<void>.microtask(() {});
                }
              }
            },
            explicitDateTime: updatedParams.dateTime,
          );
        } catch (e, stackTrace) {
          if (e is OSSException) {
            rethrow;
          }
          Error.throwWithStackTrace(
            OSSException.fromError(
              e,
              message: '流式获取对象失败: ${e is DioException ? (e.message ?? e) : e}',
            ),
            stackTrace,
          );
        }

        final Response<dynamic> response = streamAttempt.response;
        final LinkedCancelToken attemptLink = streamAttempt.attemptLink;
        final ResponseBody responseBody = response.data as ResponseBody;
        final Stream<List<int>> managedStream = _bindStreamLifecycle(
          sourceStream: responseBody.stream,
          cancelToken: attemptLink.token,
          requestOptions: response.requestOptions,
          onFinalize: () {
            attemptLink.dispose();
            if (!attemptLink.token.isCancelled) {
              attemptLink.token.cancel('Stream finalized');
            }
            if (managesInternalToken) {
              client.requestHandler.releaseToken(fileKey, cancelToken);
            }
          },
        );

        return Response<Stream<List<int>>>(
          data: managedStream,
          statusCode: response.statusCode,
          requestOptions: response.requestOptions,
          isRedirect: response.isRedirect,
          statusMessage: response.statusMessage,
          extra: response.extra,
          headers: response.headers,
        );
      },
    );
  }

  /// 将响应流生命周期与 [cancelToken] 及令牌清理回调绑定。
  ///
  /// - 流正常结束、发生错误或下游主动取消订阅时释放内部令牌；
  /// - 外部调用 `cancelRequest`/`cancelAll` 取消 [cancelToken] 时，立即中止上游订阅、
  ///   向下游抛出 `OSSErrorType.requestCancelled` 并关闭流控制器。
  Stream<List<int>> _bindStreamLifecycle({
    required Stream<List<int>> sourceStream,
    required CancelToken cancelToken,
    required RequestOptions requestOptions,
    required void Function() onFinalize,
  }) {
    late final StreamController<List<int>> controller;
    StreamSubscription<List<int>>? subscription;
    CancelTokenLink? cancelLink;
    bool finalized = false;

    void finalize() {
      if (finalized) {
        return;
      }
      finalized = true;
      cancelLink?.dispose();
      cancelLink = null;
      onFinalize();
    }

    void handleCancel(DioException cancelError) {
      final OSSException exception = OSSException.fromDioException(
        cancelError,
        message: '流式下载已取消',
      );
      final StreamSubscription<List<int>>? activeSub = subscription;
      subscription = null;
      if (activeSub != null) {
        unawaited(activeSub.cancel());
      } else if (!controller.hasListener && !controller.isClosed) {
        // 若取消发生在调用方 listen 之前，提前取消底层响应流释放连接；
        // 暂不关闭 controller，留待 onListen 触发时向监听者抛出取消异常。
        unawaited(
          sourceStream.listen((_) {}, onError: (Object _) {}).cancel(),
        );
      }
      if (controller.hasListener && !controller.isClosed) {
        controller.addError(exception);
        unawaited(controller.close());
      }
      finalize();
    }

    controller = StreamController<List<int>>(
      onListen: () {
        if (cancelToken.isCancelled) {
          final DioException cancelErr = cancelToken.cancelError ??
              DioException.requestCancelled(
                requestOptions: requestOptions,
                reason: 'Stream request cancelled',
              );
          handleCancel(cancelErr);
          return;
        }
        subscription = sourceStream.listen(
          (List<int> chunk) {
            if (!controller.isClosed) {
              controller.add(chunk);
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            if (!controller.isClosed) {
              final Object wrapped = error is OSSException
                  ? error
                  : OSSException.fromError(
                      error,
                      message:
                          '流式读取对象失败: ${error is DioException ? (error.message ?? error) : error}',
                    );
              controller.addError(wrapped, stackTrace);
            }
          },
          onDone: () {
            subscription = null;
            if (!controller.isClosed) {
              unawaited(controller.close());
            }
            finalize();
          },
        );
      },
      onPause: () => subscription?.pause(),
      onResume: () => subscription?.resume(),
      onCancel: () async {
        final StreamSubscription<List<int>>? activeSub = subscription;
        subscription = null;
        try {
          await activeSub?.cancel();
        } finally {
          finalize();
        }
      },
    );

    cancelLink = CancelTokenLink.listen(cancelToken, handleCancel);

    return controller.stream;
  }
}

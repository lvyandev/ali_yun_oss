import 'dart:convert';

import 'package:dart_aliyun_oss/src/client/client.dart';
import 'package:dart_aliyun_oss/src/exceptions/exceptions.dart';
import 'package:dart_aliyun_oss/src/interfaces/service.dart';
import 'package:dart_aliyun_oss/src/models/models.dart';
import 'package:dio/dio.dart';

/// 完成分片上传的实现类
///
/// 该类实现了分片上传完成的相关功能,用于将已上传的所有分片组合成最终的完整对象。
/// 主要功能包括：
/// - 验证并组合已上传的分片
/// - 生成完整的XML请求体
/// - 发送完成分片上传的请求
/// - 处理服务器响应
///
/// 注意事项：
/// 1. 所有分片必须已成功上传
/// 2. 分片号必须按升序排列
/// 3. 除最后一个分片外,其他分片大小必须大于等于100KB
/// 4. 一旦完成分片上传,该Upload ID将失效
///
/// 使用示例:
/// ```dart
/// final result = await client.completeMultipartUpload(
///   'example.zip',
///   'upload-id-xxx',
///   [part1, part2, part3],
/// );
/// ```
mixin CompleteMultipartUploadImpl on IOSSService {
  @override
  Future<Response<CompleteMultipartUploadResult>> completeMultipartUpload(
    String fileKey,
    String uploadId,
    List<PartInfo> parts, {
    String? encodingType,
    OSSRequestParams? params,
  }) async {
    // 添加参数验证
    if (fileKey.isEmpty) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: 'File key 不能为空',
      );
    }
    if (uploadId.isEmpty) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: 'Upload ID 不能为空',
      );
    }
    if (parts.isEmpty) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: '分片列表不能为空',
      );
    }

    // 验证分片顺序
    for (int i = 0; i < parts.length - 1; i++) {
      if (parts[i].partNumber >= parts[i + 1].partNumber) {
        throw const OSSException(
          type: OSSErrorType.invalidArgument,
          message: '分片必须按照分片号升序排列',
        );
      }
    }

    final OSSClient client = this as OSSClient;
    final String requestKey = '$fileKey-$uploadId-complete';
    return client.requestHandler.executeRequest(
      requestKey,
      params?.cancelToken,
      (CancelToken cancelToken) async {
        // 更新请求参数（合并调用方自定义查询参数）
        final OSSRequestParams updatedParams =
            params ?? const OSSRequestParams();
        final Map<String, dynamic> queryParams = <String, dynamic>{
          ...?updatedParams.queryParameters,
          'uploadId': uploadId,
          if (encodingType != null) 'encoding-type': encodingType,
        };
        final OSSRequestParams paramsWithQuery = updatedParams.copyWith(
          queryParameters: queryParams,
        );

        final Uri uri = client.buildOssUri(
          bucket: paramsWithQuery.bucketName,
          fileKey: fileKey,
          queryParameters: paramsWithQuery.queryParameters,
        );

        // XML 相关常量
        // <?xml version="1.0" encoding="UTF-8"?> 等
        // <CompleteMultipartUpload> 开闭标签
        // 每个分片信息的估算长度

        // 创建 StringBuffer（按 OSS 规范仅输出 <PartNumber> 和 <ETag>）
        final StringBuffer xmlBuffer = StringBuffer();
        xmlBuffer.writeln('<?xml version="1.0" encoding="UTF-8"?>');
        xmlBuffer.writeln('<CompleteMultipartUpload>');
        for (final PartInfo part in parts) {
          xmlBuffer.writeln(part.toCompleteXmlFragment());
        }
        xmlBuffer.writeln('</CompleteMultipartUpload>');
        final String xmlBody = xmlBuffer.toString();
        final List<int> xmlBodyBytes = utf8.encode(xmlBody);

        final Map<String, dynamic> baseHeaders = <String, dynamic>{
          'Content-Type': 'application/xml',
          ...(params?.options?.headers ?? <String, dynamic>{}),
        };

        try {
          final Response<dynamic> response = await client.runWithClockSkewRetry(
            () {
              final Map<String, dynamic> headers = client.createSignedHeaders(
                method: 'POST',
                fileKey: fileKey,
                contentLength: xmlBodyBytes.length,
                baseHeaders: baseHeaders,
                params: paramsWithQuery,
              );
              final Options requestOptions = (params?.options ?? Options())
                  .copyWith(headers: headers, responseType: ResponseType.plain);
              return client.requestHandler.sendRequest(
                uri: uri,
                method: 'POST',
                options: requestOptions,
                data: xmlBodyBytes,
                cancelToken: cancelToken,
              );
            },
            explicitDateTime: paramsWithQuery.dateTime,
          );

          final CompleteMultipartUploadResult result =
              CompleteMultipartUploadResult.fromXmlString(
            response.data as String,
          );

          // 验证响应结果
          if (result.location.isEmpty ||
              result.bucket.isEmpty ||
              result.key.isEmpty) {
            throw const OSSException(
              type: OSSErrorType.serverError,
              message: '服务器返回的结果不完整',
            );
          }

          return Response<CompleteMultipartUploadResult>(
            data: result,
            headers: response.headers,
            requestOptions: response.requestOptions,
            statusCode: response.statusCode,
            statusMessage: response.statusMessage,
            isRedirect: response.isRedirect,
            redirects: response.redirects,
            extra: response.extra,
          );
        } catch (e, stackTrace) {
          if (e is OSSException) {
            rethrow;
          }
          Error.throwWithStackTrace(
            OSSException.fromError(
              e,
              message:
                  '完成分片上传请求失败: ${e is DioException ? (e.message ?? e) : e}',
              type: OSSErrorType.completeMultipartFailed,
            ),
            stackTrace,
          );
        }
      },
    );
  }
}

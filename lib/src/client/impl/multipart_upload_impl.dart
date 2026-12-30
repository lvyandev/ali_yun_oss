import 'dart:async';
import 'dart:developer';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dart_aliyun_oss/src/client/client.dart';
import 'package:dart_aliyun_oss/src/exceptions/exceptions.dart';
import 'package:dart_aliyun_oss/src/interfaces/service.dart';
import 'package:dart_aliyun_oss/src/models/models.dart';
import 'package:dart_aliyun_oss/src/platform/io_shim.dart';
import 'package:dart_aliyun_oss/src/utils/cancel_token_link.dart';
import 'package:dart_aliyun_oss/src/utils/utils.dart';
import 'package:dio/dio.dart';

part 'multipart_upload_helpers.dart';
part 'multipart_upload_resumable.dart';
part 'multipart_upload_stream.dart';

mixin MultipartUploadImpl on IOSSService {
  /// 阿里云 OSS 分片上传实现
  ///
  /// 提供高效、可靠的大文件上传能力,自动处理分片逻辑,支持并发上传、
  /// 单片指数退避重试、实时聚合字节进度与可选的 STS 临时凭据刷新回调。
  @override
  Future<Response<CompleteMultipartUploadResult>> multipartUpload(
    File file,
    String ossObjectKey, {
    int? maxConcurrency,
    int? numberOfParts,
    int partRetryCount = 2,
    Duration retryBaseDelay = const Duration(milliseconds: 200),
    OSSCredentialsRefreshCallback? onCredentialsExpired,
    PartProgressCallback? onPartProgress,
    CancelToken? cancelToken,
    OSSRequestParams? params,
  }) async {
    final OSSClient client = this as OSSClient;
    final int effectiveMaxConcurrency =
        maxConcurrency ?? client.config.maxConcurrency;
    _validateCommonMultipartInput(
      ossObjectKey: ossObjectKey,
      maxConcurrency: effectiveMaxConcurrency,
      partRetryCount: partRetryCount,
    );

    final CancelToken? externalToken = cancelToken ?? params?.cancelToken;
    return client.requestHandler.executeRequest(ossObjectKey, externalToken, (
      CancelToken effectiveToken,
    ) async {
      // 1. 异步检查文件存在性与大小，避免阻塞事件循环。
      // ignore: avoid_slow_async_io
      if (!await file.exists()) {
        throw OSSException(
          type: OSSErrorType.fileSystem,
          message: '文件未找到: ${file.path}',
        );
      }

      final int totalFileSize = await file.length();
      if (totalFileSize == 0) {
        throw const OSSException(
          type: OSSErrorType.invalidArgument,
          message: '文件大小为0,不能进行分片上传',
        );
      }

      return _executeIndexedMultipartUpload(
        client: client,
        ossObjectKey: ossObjectKey,
        totalSize: totalFileSize,
        effectiveMaxConcurrency: effectiveMaxConcurrency,
        numberOfParts: numberOfParts,
        partRetryCount: partRetryCount,
        retryBaseDelay: retryBaseDelay,
        onCredentialsExpired: onCredentialsExpired,
        onPartProgress: onPartProgress,
        effectiveToken: effectiveToken,
        params: params,
        streamFactoryForPart: (
          int offset,
          int length,
          CancelToken partCancelToken,
        ) =>
            () => _filePartStream(file, offset, length, partCancelToken),
      );
    });
  }

  /// 面向 Web / Wasm 与内存数据的字节数组分片上传（不依赖本地 [File]）。
  Future<Response<CompleteMultipartUploadResult>> multipartUploadFromBytes(
    Uint8List bytes,
    String ossObjectKey, {
    int? maxConcurrency,
    int? numberOfParts,
    int partRetryCount = 2,
    Duration retryBaseDelay = const Duration(milliseconds: 200),
    OSSCredentialsRefreshCallback? onCredentialsExpired,
    PartProgressCallback? onPartProgress,
    CancelToken? cancelToken,
    OSSRequestParams? params,
  }) async {
    final OSSClient client = this as OSSClient;
    final int effectiveMaxConcurrency =
        maxConcurrency ?? client.config.maxConcurrency;
    _validateCommonMultipartInput(
      ossObjectKey: ossObjectKey,
      maxConcurrency: effectiveMaxConcurrency,
      partRetryCount: partRetryCount,
    );

    if (bytes.isEmpty) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: '字节数据为空,不能进行分片上传',
      );
    }

    final CancelToken? externalToken = cancelToken ?? params?.cancelToken;
    return client.requestHandler.executeRequest(ossObjectKey, externalToken, (
      CancelToken effectiveToken,
    ) async {
      return _executeIndexedMultipartUpload(
        client: client,
        ossObjectKey: ossObjectKey,
        totalSize: bytes.length,
        effectiveMaxConcurrency: effectiveMaxConcurrency,
        numberOfParts: numberOfParts,
        partRetryCount: partRetryCount,
        retryBaseDelay: retryBaseDelay,
        onCredentialsExpired: onCredentialsExpired,
        onPartProgress: onPartProgress,
        effectiveToken: effectiveToken,
        params: params,
        streamFactoryForPart: (
          int offset,
          int length,
          CancelToken _,
        ) {
          final Uint8List slice = Uint8List.sublistView(
            bytes,
            offset,
            offset + length,
          );
          return () => _chunkedBytesStream(slice, 64 * 1024);
        },
      );
    });
  }

  /// 面向 Web / Wasm 与流式数据源的字节流分片上传（不依赖本地 [File]）。
  ///
  /// 按分片大小逐块缓存当前在途分片，内存峰值受限于 `maxConcurrency * partSize`，
  /// 同时保持单片重试、实时聚合进度和级联取消能力。
  Future<Response<CompleteMultipartUploadResult>> multipartUploadFromStream(
    Stream<List<int>> stream,
    int contentLength,
    String ossObjectKey, {
    int? maxConcurrency,
    int? numberOfParts,
    int partRetryCount = 2,
    Duration retryBaseDelay = const Duration(milliseconds: 200),
    OSSCredentialsRefreshCallback? onCredentialsExpired,
    PartProgressCallback? onPartProgress,
    CancelToken? cancelToken,
    OSSRequestParams? params,
  }) {
    return _multipartUploadFromStreamImpl(
      stream,
      contentLength,
      ossObjectKey,
      maxConcurrency: maxConcurrency,
      numberOfParts: numberOfParts,
      partRetryCount: partRetryCount,
      retryBaseDelay: retryBaseDelay,
      onCredentialsExpired: onCredentialsExpired,
      onPartProgress: onPartProgress,
      cancelToken: cancelToken,
      params: params,
    );
  }

  /// 使用断点续传方式上传文件。
  @override
  Future<Response<CompleteMultipartUploadResult>> resumableUpload(
    File file,
    String ossObjectKey, {
    OSSMultipartUploadCheckpoint? checkpoint,
    int? partSize,
    int maxConcurrency = 5,
    int partRetryCount = 2,
    Duration retryBaseDelay = const Duration(milliseconds: 200),
    OSSCredentialsRefreshCallback? onCredentialsExpired,
    PartProgressCallback? onPartProgress,
    MultipartUploadCheckpointCallback? onCheckpoint,
    bool abortOnError = false,
    CancelToken? cancelToken,
    OSSRequestParams? params,
  }) {
    return _resumableUploadImpl(
      file,
      ossObjectKey,
      checkpoint: checkpoint,
      partSize: partSize,
      maxConcurrency: maxConcurrency,
      partRetryCount: partRetryCount,
      retryBaseDelay: retryBaseDelay,
      onCredentialsExpired: onCredentialsExpired,
      onPartProgress: onPartProgress,
      onCheckpoint: onCheckpoint,
      abortOnError: abortOnError,
      cancelToken: cancelToken,
      params: params,
    );
  }

  Future<Response<CompleteMultipartUploadResult>> _executeIndexedMultipartUpload({
    required OSSClient client,
    required String ossObjectKey,
    required int totalSize,
    required int effectiveMaxConcurrency,
    required int? numberOfParts,
    required int partRetryCount,
    required Duration retryBaseDelay,
    required OSSCredentialsRefreshCallback? onCredentialsExpired,
    required PartProgressCallback? onPartProgress,
    required CancelToken effectiveToken,
    required OSSRequestParams? params,
    required Stream<List<int>> Function() Function(
      int offset,
      int length,
      CancelToken partCancelToken,
    ) streamFactoryForPart,
  }) async {
    final OSSRequestParams effectiveParams =
        (params ?? const OSSRequestParams()).copyWith(
      cancelToken: effectiveToken,
    );
    final _CredentialsRefreshCoordinator? refreshCoordinator =
        onCredentialsExpired != null
            ? _CredentialsRefreshCoordinator(onCredentialsExpired)
            : null;
    String? uploadId;
    bool hasErrorOccurred = false;
    Object? firstError;
    StackTrace? firstStackTrace;

    try {
      final ({int numberOfParts, int partSize}) partConfig =
          _resolveAndValidatePartConfig(totalSize, numberOfParts);
      final int numParts = partConfig.numberOfParts;
      final int partSize = partConfig.partSize;

      log('分片上传配置: 数据大小=$totalSize字节, 分片数=$numParts, 分片大小=$partSize字节');

      final List<PartInfo?> uploadedPartsInfo =
          List<PartInfo?>.filled(numParts, null);
      final Map<int, int> partSentBytes = <int, int>{};

      void updatePartSentBytes(int partNumber, int sentBytes) {
        if (hasErrorOccurred) {
          return;
        }
        partSentBytes[partNumber] = sentBytes;
        int totalSent = 0;
        for (final int value in partSentBytes.values) {
          totalSent += value;
        }
        effectiveParams.onSendProgress?.call(
          totalSent.clamp(0, totalSize),
          totalSize,
        );
      }

      effectiveParams.onSendProgress?.call(0, totalSize);

      uploadId = await _initiateUploadOrThrow(
        client: client,
        ossObjectKey: ossObjectKey,
        params: effectiveParams,
        effectiveToken: effectiveToken,
        refreshCoordinator: refreshCoordinator,
        errorMessage: '初始化分片上传失败, uploadId 为 null 或为空。',
      );

      final LinkedCancelToken linkedCancelToken =
          CancelTokenLink.createChild(effectiveToken);
      final CancelToken partCancelToken = linkedCancelToken.token;

      void recordPartFailure(Object error, StackTrace stackTrace) {
        if (effectiveToken.isCancelled) {
          return;
        }
        if (hasErrorOccurred && _isCancellationError(error)) {
          return;
        }
        if (!hasErrorOccurred) {
          hasErrorOccurred = true;
          firstError = error;
          firstStackTrace = stackTrace;
          if (!partCancelToken.isCancelled) {
            partCancelToken.cancel('Sibling part upload failed');
          }
        }
      }

      // 固定 maxConcurrency 个 Worker 协程按需拉取下一个分片索引，避免一次性预建万级 Future/流闭包。
      int nextPartIndex = 0;
      final int workerCount = math.min(effectiveMaxConcurrency, numParts);

      Future<void> runWorker() async {
        while (true) {
          if (hasErrorOccurred ||
              partCancelToken.isCancelled ||
              effectiveToken.isCancelled) {
            return;
          }
          final int partIndex = nextPartIndex;
          if (partIndex >= numParts) {
            return;
          }
          nextPartIndex++;

          final int partNumber = partIndex + 1;
          final int offset = partIndex * partSize;
          final int readLength = math.min(partSize, totalSize - offset);
          if (readLength <= 0) {
            return;
          }

          final Stream<List<int>> Function() streamFactory =
              streamFactoryForPart(offset, readLength, partCancelToken);

          try {
            await _uploadPartWithRetry(
              client: client,
              streamFactory: streamFactory,
              length: readLength,
              ossObjectKey: ossObjectKey,
              partNumber: partNumber,
              uploadId: uploadId!,
              params: effectiveParams,
              effectiveToken: partCancelToken,
              partRetryCount: partRetryCount,
              retryBaseDelay: retryBaseDelay,
              refreshCoordinator: refreshCoordinator,
              onPartProgress: onPartProgress,
              onPartBytesChanged: updatePartSentBytes,
              onSuccess: (PartInfo partInfo) {
                uploadedPartsInfo[partIndex] = partInfo;
              },
              onError: (Object e, StackTrace s) {
                log(
                  '上传分片 $partNumber 时出错',
                  error: e,
                  stackTrace: s,
                  level: 1000,
                );
                recordPartFailure(e, s);
              },
            );
          } catch (e, s) {
            log('处理分片 $partNumber 时出错', error: e, stackTrace: s, level: 1000);
            recordPartFailure(e, s);
          }
        }
      }

      try {
        await Future.wait(
          List<Future<void>>.generate(workerCount, (_) => runWorker()),
        );
      } finally {
        linkedCancelToken.dispose();
      }

      if (effectiveToken.isCancelled) {
        throw const OSSException(
          type: OSSErrorType.requestCancelled,
          message: '分片上传在上传分片过程中被取消。',
        );
      }

      _rethrowFirstPartFailureIfAny(
        hasErrorOccurred: hasErrorOccurred,
        firstError: firstError,
        firstStackTrace: firstStackTrace,
        wrapMessagePrefix: '分片上传过程中发生错误',
        fallbackMessage: '分片上传过程中发生错误,上传已中止。',
      );

      final List<PartInfo> validParts =
          uploadedPartsInfo.whereType<PartInfo>().toList();
      if (validParts.length != numParts) {
        throw OSSException(
          type: OSSErrorType.uploadPartFailed,
          message: '部分分片上传失败,预期 $numParts 个分片,实际成功 ${validParts.length} 个。',
        );
      }

      final String finalizedUploadId = uploadId;
      return await _runWithStsRefresh(
        refreshCoordinator: refreshCoordinator,
        cancelToken: effectiveToken,
        action: () => client.completeMultipartUpload(
          ossObjectKey,
          finalizedUploadId,
          validParts,
          params: effectiveParams,
        ),
      );
    } catch (e, stackTrace) {
      await _abortUploadSafely(
        client: client,
        ossObjectKey: ossObjectKey,
        uploadId: uploadId,
        params: effectiveParams,
        refreshCoordinator: refreshCoordinator,
        logPrefix: '上传过程中出错,尝试中止分片上传',
      );
      _rethrowNormalizedError(e, stackTrace, '分片上传失败');
    }
  }
}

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

/// 串行化并发分片的 STS 凭据刷新回调，避免同时失效时触发刷新风暴。
class _CredentialsRefreshCoordinator {
  _CredentialsRefreshCoordinator(this._callback);

  final OSSCredentialsRefreshCallback _callback;
  final Lock _lock = Lock();
  int _generation = 0;

  int get generation => _generation;

  Future<void> refreshIfNeeded(int observedGeneration) {
    return _lock.synchronized(() async {
      if (_generation == observedGeneration) {
        await _callback();
        _generation++;
      }
    });
  }
}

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
    final String requestKey =
        'multipartUpload_${ossObjectKey}_${DateTime.now().millisecondsSinceEpoch}';

    return client.requestHandler.executeRequest(requestKey, cancelToken, (
      CancelToken effectiveToken,
    ) async {
      _validateCommonMultipartInput(
        ossObjectKey: ossObjectKey,
        maxConcurrency: maxConcurrency ?? client.config.maxConcurrency,
        partRetryCount: partRetryCount,
      );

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
        effectiveMaxConcurrency: maxConcurrency ?? client.config.maxConcurrency,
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
    final String requestKey =
        'multipartUploadFromBytes_${ossObjectKey}_${DateTime.now().millisecondsSinceEpoch}';

    return client.requestHandler.executeRequest(requestKey, cancelToken, (
      CancelToken effectiveToken,
    ) async {
      _validateCommonMultipartInput(
        ossObjectKey: ossObjectKey,
        maxConcurrency: maxConcurrency ?? client.config.maxConcurrency,
        partRetryCount: partRetryCount,
      );

      if (bytes.isEmpty) {
        throw const OSSException(
          type: OSSErrorType.invalidArgument,
          message: '字节数据为空,不能进行分片上传',
        );
      }

      return _executeIndexedMultipartUpload(
        client: client,
        ossObjectKey: ossObjectKey,
        totalSize: bytes.length,
        effectiveMaxConcurrency: maxConcurrency ?? client.config.maxConcurrency,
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
  }) async {
    final OSSClient client = this as OSSClient;
    final String requestKey =
        'multipartUploadFromStream_${ossObjectKey}_${DateTime.now().millisecondsSinceEpoch}';

    return client.requestHandler.executeRequest(requestKey, cancelToken, (
      CancelToken effectiveToken,
    ) async {
      final OSSRequestParams effectiveParams =
          (params ?? const OSSRequestParams()).copyWith(
        cancelToken: effectiveToken,
      );
      final _CredentialsRefreshCoordinator? refreshCoordinator =
          onCredentialsExpired != null
              ? _CredentialsRefreshCoordinator(onCredentialsExpired)
              : null;
      String? uploadId;

      try {
        final int effectiveMaxConcurrency =
            maxConcurrency ?? client.config.maxConcurrency;
        _validateCommonMultipartInput(
          ossObjectKey: ossObjectKey,
          maxConcurrency: effectiveMaxConcurrency,
          partRetryCount: partRetryCount,
        );
        if (contentLength <= 0) {
          throw const OSSException(
            type: OSSErrorType.invalidArgument,
            message: 'contentLength 必须大于 0',
          );
        }

        final ({int numberOfParts, int partSize}) partConfig =
            _resolveAndValidatePartConfig(contentLength, numberOfParts);
        final int numParts = partConfig.numberOfParts;
        final int partSize = partConfig.partSize;

        final Map<int, int> partSentBytes = <int, int>{};
        bool hasErrorOccurred = false;
        Object? firstError;
        StackTrace? firstStackTrace;

        void emitTotalProgress() {
          if (hasErrorOccurred) {
            return;
          }
          int sent = 0;
          for (final int value in partSentBytes.values) {
            sent += value;
          }
          effectiveParams.onSendProgress?.call(
            sent.clamp(0, contentLength),
            contentLength,
          );
        }

        void updatePartSentBytes(int partNumber, int sentBytes) {
          if (hasErrorOccurred) {
            return;
          }
          partSentBytes[partNumber] = sentBytes;
          emitTotalProgress();
        }

        effectiveParams.onSendProgress?.call(0, contentLength);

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
        final Semaphore semaphore = Semaphore(effectiveMaxConcurrency);
        final List<Future<void>> partTasks = <Future<void>>[];
        final List<PartInfo?> uploadedPartsInfo =
            List<PartInfo?>.filled(numParts, null);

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

        Future<void> launchPart(int partNumber, Uint8List partBytes) async {
          await semaphore.acquire();
          if (hasErrorOccurred ||
              partCancelToken.isCancelled ||
              effectiveToken.isCancelled) {
            semaphore.release();
            return;
          }

          final int partIndex = partNumber - 1;
          final Future<void> partTask = () async {
            try {
              await _uploadPartWithRetry(
                client: client,
                streamFactory: () => _chunkedBytesStream(partBytes, 64 * 1024),
                length: partBytes.length,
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
            } finally {
              semaphore.release();
            }
          }();

          partTasks.add(partTask);
        }

        // 使用可即时中断的 StreamSubscription + CancelTokenLink 消费上游数据流，
        // 避免慢流或卡死流在 cancelToken.cancel() 后因 await for 挂起。
        final Completer<void> streamReadCompleter = Completer<void>();
        StreamSubscription<List<int>>? subscription;
        CancelTokenLink? streamCancelLink;
        final BytesBuilder builder = BytesBuilder();
        int totalRead = 0;
        int nextPartNumber = 0;

        void triggerCancelSubscription() {
          final StreamSubscription<List<int>>? activeSub = subscription;
          subscription = null;
          if (activeSub != null) {
            unawaited(activeSub.cancel().catchError((Object _) {}));
          }
        }

        void completeStreamReadNormally() {
          if (!streamReadCompleter.isCompleted) {
            streamReadCompleter.complete();
          }
        }

        void completeStreamReadWithError(Object error, StackTrace stackTrace) {
          if (!streamReadCompleter.isCompleted) {
            streamReadCompleter.completeError(error, stackTrace);
          }
        }

        try {
          if (!hasErrorOccurred &&
              !partCancelToken.isCancelled &&
              !effectiveToken.isCancelled) {
            subscription = stream.listen(
              (List<int> chunk) {
                if (streamReadCompleter.isCompleted ||
                    hasErrorOccurred ||
                    partCancelToken.isCancelled ||
                    effectiveToken.isCancelled) {
                  triggerCancelSubscription();
                  completeStreamReadNormally();
                  return;
                }

                final StreamSubscription<List<int>>? currentSub = subscription;
                currentSub?.pause();

                () async {
                  try {
                    int chunkOffset = 0;
                    while (chunkOffset < chunk.length) {
                      if (hasErrorOccurred ||
                          partCancelToken.isCancelled ||
                          effectiveToken.isCancelled) {
                        triggerCancelSubscription();
                        completeStreamReadNormally();
                        return;
                      }
                      final int remainingChunk = chunk.length - chunkOffset;
                      if (totalRead + remainingChunk > contentLength) {
                        throw OSSException(
                          type: OSSErrorType.invalidArgument,
                          message:
                              '数据流实际长度超过声明的 contentLength ($contentLength 字节)',
                        );
                      }
                      final int take = math.min(
                        partSize - builder.length,
                        remainingChunk,
                      );
                      if (chunkOffset == 0 && take == chunk.length) {
                        builder.add(chunk);
                      } else {
                        builder.add(
                          chunk.sublist(chunkOffset, chunkOffset + take),
                        );
                      }
                      chunkOffset += take;
                      totalRead += take;

                      if (builder.length == partSize) {
                        final Uint8List partBytes = builder.takeBytes();
                        await launchPart(++nextPartNumber, partBytes);
                        if (hasErrorOccurred ||
                            partCancelToken.isCancelled ||
                            effectiveToken.isCancelled) {
                          triggerCancelSubscription();
                          completeStreamReadNormally();
                          return;
                        }
                      }
                    }

                    if (identical(subscription, currentSub) &&
                        !streamReadCompleter.isCompleted) {
                      currentSub?.resume();
                    }
                  } catch (error, stackTrace) {
                    triggerCancelSubscription();
                    completeStreamReadWithError(error, stackTrace);
                  }
                }();
              },
              onError: (Object error, StackTrace stackTrace) {
                triggerCancelSubscription();
                completeStreamReadWithError(error, stackTrace);
              },
              onDone: () {
                subscription = null;
                if (streamReadCompleter.isCompleted ||
                    hasErrorOccurred ||
                    partCancelToken.isCancelled ||
                    effectiveToken.isCancelled) {
                  completeStreamReadNormally();
                  return;
                }
                () async {
                  try {
                    if (builder.length > 0) {
                      final Uint8List partBytes = builder.takeBytes();
                      await launchPart(++nextPartNumber, partBytes);
                    }
                    if (!hasErrorOccurred &&
                        !partCancelToken.isCancelled &&
                        !effectiveToken.isCancelled &&
                        totalRead != contentLength) {
                      throw OSSException(
                        type: OSSErrorType.invalidArgument,
                        message:
                            '数据流实际长度 ($totalRead 字节) 与声明的 contentLength ($contentLength 字节) 不一致',
                      );
                    }
                    completeStreamReadNormally();
                  } catch (error, stackTrace) {
                    completeStreamReadWithError(error, stackTrace);
                  }
                }();
              },
              cancelOnError: true,
            );

            streamCancelLink = CancelTokenLink.listen(partCancelToken, (_) {
              triggerCancelSubscription();
              completeStreamReadNormally();
            });

            await streamReadCompleter.future;
          }
        } catch (error) {
          if (!partCancelToken.isCancelled) {
            partCancelToken.cancel('Stream read failed');
          }
          rethrow;
        } finally {
          streamCancelLink?.dispose();
          triggerCancelSubscription();
          await Future.wait(partTasks);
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
          logPrefix: '流式分片上传出错,尝试中止分片上传',
        );
        _rethrowNormalizedError(e, stackTrace, '分片上传失败');
      }
    });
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
  }) async {
    final OSSClient client = this as OSSClient;
    final String requestKey =
        'resumableUpload_${ossObjectKey}_${DateTime.now().millisecondsSinceEpoch}';

    return client.requestHandler.executeRequest(requestKey, cancelToken, (
      CancelToken effectiveToken,
    ) async {
      final OSSRequestParams effectiveParams =
          (params ?? const OSSRequestParams()).copyWith(
        cancelToken: effectiveToken,
      );
      final _CredentialsRefreshCoordinator? refreshCoordinator =
          onCredentialsExpired != null
              ? _CredentialsRefreshCoordinator(onCredentialsExpired)
              : null;
      String? uploadId = checkpoint?.uploadId;
      OSSMultipartUploadCheckpoint? currentCheckpoint = checkpoint;
      final bool hasExistingCheckpoint =
          checkpoint != null && uploadId != null && uploadId.isNotEmpty;

      try {
        final int totalFileSize = await _validateResumableUploadInput(
          file: file,
          ossObjectKey: ossObjectKey,
          maxConcurrency: maxConcurrency,
          partRetryCount: partRetryCount,
        );
        final int effectivePartSize = _resolveResumablePartSize(
          totalFileSize: totalFileSize,
          checkpoint: currentCheckpoint,
          partSize: partSize,
        );
        final int numberOfParts = (totalFileSize / effectivePartSize).ceil();

        _validateResumablePartConfig(
          partSize: effectivePartSize,
          numberOfParts: numberOfParts,
        );

        if (currentCheckpoint != null &&
            !await currentCheckpoint.matchesFileAsync(file, ossObjectKey)) {
          throw const OSSException(
            type: OSSErrorType.invalidArgument,
            message: '断点续传检查点与当前文件不匹配，请重新初始化上传。',
          );
        }

        if (uploadId == null || uploadId.isEmpty) {
          uploadId = await _initiateUploadOrThrow(
            client: client,
            ossObjectKey: ossObjectKey,
            params: effectiveParams,
            effectiveToken: effectiveToken,
            refreshCoordinator: refreshCoordinator,
            errorMessage: '初始化断点续传失败, uploadId 为 null 或为空。',
          );
          currentCheckpoint = await OSSMultipartUploadCheckpoint.fromFileAsync(
            file: file,
            objectKey: ossObjectKey,
            uploadId: uploadId,
            partSize: effectivePartSize,
          );
          await _notifyCheckpoint(onCheckpoint, currentCheckpoint);
        }

        final Map<int, PartInfo> uploadedPartsByNumber = <int, PartInfo>{};
        for (final PartInfo part in currentCheckpoint!.uploadedParts) {
          if (part.partNumber >= 1 && part.partNumber <= numberOfParts) {
            uploadedPartsByNumber[part.partNumber] = part;
          }
        }

        // 仅在加载到已有检查点时查询远端分片，避免新建 uploadId 后产生冗余 RTT。
        if (hasExistingCheckpoint) {
          final List<PartInfo> remoteParts = await _listAllUploadedParts(
            client: client,
            ossObjectKey: ossObjectKey,
            uploadId: uploadId,
            params: effectiveParams,
            refreshCoordinator: refreshCoordinator,
          );
          for (final PartInfo part in remoteParts) {
            if (part.partNumber >= 1 && part.partNumber <= numberOfParts) {
              uploadedPartsByNumber[part.partNumber] = part;
            }
          }

          currentCheckpoint = currentCheckpoint.copyWith(
            uploadedParts: _sortParts(uploadedPartsByNumber.values),
          );
          await _notifyCheckpoint(onCheckpoint, currentCheckpoint);
        }

        final Map<int, int> partSentBytes = <int, int>{};
        for (final int partNumber in uploadedPartsByNumber.keys) {
          final int offset = (partNumber - 1) * effectivePartSize;
          if (offset < totalFileSize) {
            partSentBytes[partNumber] = math.min(
              effectivePartSize,
              totalFileSize - offset,
            );
          }
        }

        bool hasErrorOccurred = false;
        Object? firstError;
        StackTrace? firstStackTrace;

        void emitTotalProgress() {
          if (hasErrorOccurred) {
            return;
          }
          int sent = 0;
          for (final int value in partSentBytes.values) {
            sent += value;
          }
          effectiveParams.onSendProgress?.call(
            sent.clamp(0, totalFileSize),
            totalFileSize,
          );
        }

        void updatePartSentBytes(int partNumber, int sentBytes) {
          if (hasErrorOccurred) {
            return;
          }
          partSentBytes[partNumber] = sentBytes;
          emitTotalProgress();
        }

        emitTotalProgress();

        final LinkedCancelToken linkedCancelToken =
            CancelTokenLink.createChild(effectiveToken);
        final CancelToken partCancelToken = linkedCancelToken.token;
        final Lock checkpointLock = Lock();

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

        // 固定 maxConcurrency 个 Worker 协程按需拉取待传分片，避免一次性预建万级 Future/闭包。
        int nextPartIndex = 0;
        int? takeNextPendingPartIndex() {
          while (nextPartIndex < numberOfParts) {
            final int candidate = nextPartIndex++;
            final int partNumber = candidate + 1;
            if (!uploadedPartsByNumber.containsKey(partNumber)) {
              return candidate;
            }
          }
          return null;
        }

        final int remainingParts = numberOfParts - uploadedPartsByNumber.length;
        final int workerCount = math.min(maxConcurrency, remainingParts);

        Future<void> runWorker() async {
          while (true) {
            if (hasErrorOccurred ||
                partCancelToken.isCancelled ||
                effectiveToken.isCancelled) {
              return;
            }
            final int? partIndex = takeNextPendingPartIndex();
            if (partIndex == null) {
              return;
            }

            final int partNumber = partIndex + 1;
            final int offset = partIndex * effectivePartSize;
            final int readLength = math.min(
              effectivePartSize,
              totalFileSize - offset,
            );

            try {
              await _uploadPartWithRetry(
                client: client,
                streamFactory: () => _filePartStream(
                  file,
                  offset,
                  readLength,
                  partCancelToken,
                ),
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
                onSuccess: (PartInfo partInfo) async {
                  await checkpointLock.synchronized(() async {
                    uploadedPartsByNumber[partNumber] = partInfo;
                    currentCheckpoint = currentCheckpoint!.copyWith(
                      uploadedParts: _sortParts(uploadedPartsByNumber.values),
                    );
                    await _notifyCheckpoint(onCheckpoint, currentCheckpoint!);
                  });
                },
                onError: recordPartFailure,
              );
            } catch (error, stackTrace) {
              recordPartFailure(error, stackTrace);
            }
          }
        }

        try {
          if (workerCount > 0) {
            await Future.wait(
              List<Future<void>>.generate(workerCount, (_) => runWorker()),
            );
          }
        } finally {
          linkedCancelToken.dispose();
        }

        if (effectiveToken.isCancelled) {
          throw const OSSException(
            type: OSSErrorType.requestCancelled,
            message: '断点续传上传被取消。',
          );
        }

        _rethrowFirstPartFailureIfAny(
          hasErrorOccurred: hasErrorOccurred,
          firstError: firstError,
          firstStackTrace: firstStackTrace,
          wrapMessagePrefix: '断点续传上传分片失败',
          fallbackMessage: '断点续传上传分片失败。',
        );

        final List<PartInfo> completedParts = _sortParts(
          uploadedPartsByNumber.values,
        );
        if (completedParts.length != numberOfParts) {
          throw OSSException(
            type: OSSErrorType.uploadPartFailed,
            message:
                '断点续传分片不完整,预期 $numberOfParts 个分片,实际 ${completedParts.length} 个。',
          );
        }

        final String finalizedUploadId = uploadId;
        return await _runWithStsRefresh(
          refreshCoordinator: refreshCoordinator,
          cancelToken: effectiveToken,
          action: () => client.completeMultipartUpload(
            ossObjectKey,
            finalizedUploadId,
            completedParts,
            params: effectiveParams,
          ),
        );
      } catch (error, stackTrace) {
        if (abortOnError) {
          await _abortUploadSafely(
            client: client,
            ossObjectKey: ossObjectKey,
            uploadId: uploadId,
            params: effectiveParams,
            refreshCoordinator: refreshCoordinator,
            logPrefix: '断点续传失败后清理 uploadId',
          );
        }
        _rethrowNormalizedError(error, stackTrace, '断点续传上传失败');
      }
    });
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

  void _validateCommonMultipartInput({
    required String ossObjectKey,
    required int maxConcurrency,
    required int partRetryCount,
  }) {
    if (ossObjectKey.isEmpty) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: 'OSS 对象键不能为空',
      );
    }
    if (maxConcurrency < 1) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: 'maxConcurrency 必须大于等于 1',
      );
    }
    if (partRetryCount < 0) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: 'partRetryCount 不能为负数',
      );
    }
  }

  ({int numberOfParts, int partSize}) _resolveAndValidatePartConfig(
    int totalSize,
    int? numberOfParts,
  ) {
    final ({int numberOfParts, int partSize}) partConfig =
        OSSUtils.calculatePartConfig(totalSize, numberOfParts);
    final int numParts = partConfig.numberOfParts;
    final int partSize = partConfig.partSize;

    if (numParts < 1 || numParts > 10000) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: '分片数量必须在 1 到 10000 之间',
      );
    }
    if (partSize > 5 * 1024 * 1024 * 1024 ||
        (numParts > 1 && partSize < 100 * 1024)) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: '分片大小必须在 100KB 到 5GB 之间',
      );
    }
    return partConfig;
  }

  Future<String> _initiateUploadOrThrow({
    required OSSClient client,
    required String ossObjectKey,
    required OSSRequestParams params,
    required CancelToken effectiveToken,
    required _CredentialsRefreshCoordinator? refreshCoordinator,
    required String errorMessage,
  }) async {
    final Response<InitiateMultipartUploadResult> initResponse =
        await _runWithStsRefresh(
      refreshCoordinator: refreshCoordinator,
      cancelToken: effectiveToken,
      action: () => client.initiateMultipartUpload(ossObjectKey, params: params),
    );
    final String? uploadId = initResponse.data?.uploadId;
    if (uploadId == null || uploadId.isEmpty) {
      throw OSSException(
        type: OSSErrorType.initiateMultipartFailed,
        message: errorMessage,
        response: initResponse,
        requestOptions: initResponse.requestOptions,
      );
    }
    if (effectiveToken.isCancelled) {
      throw OSSException(
        type: OSSErrorType.requestCancelled,
        message: '分片上传在初始化后被取消。',
        requestOptions: initResponse.requestOptions,
        originalError: DioException.requestCancelled(
          requestOptions: initResponse.requestOptions,
          reason: '分片上传在初始化后被取消。',
        ),
      );
    }
    return uploadId;
  }

  Future<int> _validateResumableUploadInput({
    required File file,
    required String ossObjectKey,
    required int maxConcurrency,
    required int partRetryCount,
  }) async {
    _validateCommonMultipartInput(
      ossObjectKey: ossObjectKey,
      maxConcurrency: maxConcurrency,
      partRetryCount: partRetryCount,
    );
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
        message: '文件大小为0,不能进行断点续传上传',
      );
    }
    return totalFileSize;
  }

  int _resolveResumablePartSize({
    required int totalFileSize,
    required OSSMultipartUploadCheckpoint? checkpoint,
    required int? partSize,
  }) {
    if (checkpoint != null) {
      if (partSize != null && checkpoint.partSize != partSize) {
        throw const OSSException(
          type: OSSErrorType.invalidArgument,
          message: '指定的 partSize 与断点续传检查点不一致',
        );
      }
      return checkpoint.partSize;
    }
    if (partSize != null) {
      return partSize;
    }
    return OSSUtils.calculatePartConfig(totalFileSize, null).partSize;
  }

  void _validateResumablePartConfig({
    required int partSize,
    required int numberOfParts,
  }) {
    if (numberOfParts < 1 || numberOfParts > 10000) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: '分片数量必须在 1 到 10000 之间',
      );
    }
    if (partSize > 5 * 1024 * 1024 * 1024) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: '分片大小不能超过 5GB',
      );
    }
    if (numberOfParts > 1 && partSize < 100 * 1024) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: '除最后一个分片外,分片大小必须大于等于 100KB',
      );
    }
  }

  Future<List<PartInfo>> _listAllUploadedParts({
    required OSSClient client,
    required String ossObjectKey,
    required String uploadId,
    required OSSRequestParams params,
    required _CredentialsRefreshCoordinator? refreshCoordinator,
  }) async {
    final List<PartInfo> parts = <PartInfo>[];
    int? partNumberMarker;
    do {
      final int? currentMarker = partNumberMarker;
      final Response<ListPartsResult> response = await _runWithStsRefresh(
        refreshCoordinator: refreshCoordinator,
        cancelToken: params.cancelToken,
        action: () => client.listParts(
          ossObjectKey,
          uploadId,
          maxParts: 1000,
          partNumberMarker: currentMarker,
          params: params,
        ),
      );
      final ListPartsResult? result = response.data;
      if (result == null) {
        break;
      }
      parts.addAll(result.parts);
      partNumberMarker =
          result.isTruncated ? result.nextPartNumberMarker : null;
    } while (partNumberMarker != null);
    return parts;
  }

  List<PartInfo> _sortParts(Iterable<PartInfo> parts) {
    final List<PartInfo> sortedParts = parts.toList();
    sortedParts.sort((PartInfo left, PartInfo right) {
      return left.partNumber.compareTo(right.partNumber);
    });
    return sortedParts;
  }

  Future<void> _notifyCheckpoint(
    MultipartUploadCheckpointCallback? onCheckpoint,
    OSSMultipartUploadCheckpoint checkpoint,
  ) async {
    if (onCheckpoint == null) {
      return;
    }
    await onCheckpoint(checkpoint);
  }

  Future<void> _abortUploadSafely({
    required OSSClient client,
    required String ossObjectKey,
    required String? uploadId,
    required OSSRequestParams params,
    required _CredentialsRefreshCoordinator? refreshCoordinator,
    required String logPrefix,
  }) async {
    if (uploadId == null || uploadId.isEmpty) {
      return;
    }
    try {
      log('$logPrefix: $uploadId');
      await _runWithStsRefresh<Response<dynamic>>(
        refreshCoordinator: refreshCoordinator,
        // 中止清理必须独立于已取消的上传令牌，避免原取消态阻止 STS 续签与清理。
        action: () => client.abortMultipartUpload(
          ossObjectKey,
          uploadId,
          // 使用全新的未取消 CancelToken，避免原取消态导致中止清理立即失败。
          params: params.copyWith(cancelToken: CancelToken()),
        ),
      );
      log('成功中止分片上传: $uploadId');
    } catch (abortError) {
      log('中止分片上传失败: $abortError');
    }
  }

  void _rethrowFirstPartFailureIfAny({
    required bool hasErrorOccurred,
    required Object? firstError,
    required StackTrace? firstStackTrace,
    required String wrapMessagePrefix,
    required String fallbackMessage,
  }) {
    if (!hasErrorOccurred) {
      return;
    }
    if (firstError is OSSException) {
      Error.throwWithStackTrace(firstError, firstStackTrace!);
    }
    if (firstError != null) {
      Error.throwWithStackTrace(
        OSSException.fromError(
          firstError,
          message: '$wrapMessagePrefix: $firstError',
          type: OSSErrorType.uploadPartFailed,
        ),
        firstStackTrace!,
      );
    }
    throw OSSException(
      type: OSSErrorType.uploadPartFailed,
      message: fallbackMessage,
    );
  }

  Never _rethrowNormalizedError(
    Object error,
    StackTrace stackTrace,
    String messagePrefix,
  ) {
    if (error is OSSException) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    Error.throwWithStackTrace(
      OSSException.fromError(
        error,
        message:
            '$messagePrefix: ${error is DioException ? (error.message ?? error) : error}',
      ),
      stackTrace,
    );
  }

  bool _isCancellationError(Object error) {
    return (error is OSSException &&
            error.type == OSSErrorType.requestCancelled) ||
        (error is DioException && CancelToken.isCancel(error));
  }

  static const Set<String> _stsExpiredErrorCodes = <String>{
    'SecurityTokenExpired',
    'InvalidAccessKeyId',
    'SignatureDoesNotMatch',
  };

  bool _isSecurityTokenExpired(Object error) {
    OSSException? ossError;
    if (error is OSSException) {
      ossError = error;
    } else if (error is DioException) {
      ossError = OSSException.fromDioException(error);
    }
    if (ossError == null) {
      return false;
    }
    final int? statusCode = ossError.statusCode;
    if (statusCode != null && statusCode != 403) {
      return false;
    }
    final String? code = ossError.ossErrorCode;
    if (code != null && _stsExpiredErrorCodes.contains(code)) {
      return true;
    }
    if (statusCode == 403) {
      final String combined =
          '${ossError.message} ${ossError.response?.data ?? ''}';
      for (final String keyword in _stsExpiredErrorCodes) {
        if (combined.contains(keyword)) {
          return true;
        }
      }
    }
    return false;
  }

  /// 通用单飞 STS 过期刷新与单次重试包装器。
  ///
  /// 供 `initiateMultipartUpload`、`listParts`、`_uploadPartWithRetry`、
  /// `completeMultipartUpload` 与 `_abortUploadSafely` 统一复用，
  /// 确保大文件分片上传全生命周期内任一阶段遭遇 STS 过期均可无缝续签。
  Future<T> _runWithStsRefresh<T>({
    required Future<T> Function() action,
    required _CredentialsRefreshCoordinator? refreshCoordinator,
    CancelToken? cancelToken,
    void Function()? onBeforeRetry,
  }) async {
    bool stsRefreshed = false;
    while (true) {
      final int observedGeneration = refreshCoordinator?.generation ?? 0;
      try {
        return await action();
      } catch (error) {
        if (cancelToken?.isCancelled == true || _isCancellationError(error)) {
          rethrow;
        }
        if (refreshCoordinator != null &&
            !stsRefreshed &&
            _isSecurityTokenExpired(error)) {
          stsRefreshed = true;
          onBeforeRetry?.call();
          await refreshCoordinator.refreshIfNeeded(observedGeneration);
          if (cancelToken?.isCancelled == true) {
            rethrow;
          }
          continue;
        }
        rethrow;
      }
    }
  }

  bool _shouldRetryPartError(Object error, CancelToken effectiveToken) {
    if (effectiveToken.isCancelled || _isCancellationError(error)) {
      return false;
    }

    final OSSException? ossError = error is OSSException ? error : null;
    final int? statusCode = ossError?.statusCode ??
        (error is DioException ? error.response?.statusCode : null);
    if (statusCode != null) {
      if (statusCode >= 400 && statusCode < 500) {
        return false;
      }
      if (statusCode >= 500) {
        return true;
      }
    }

    final DioException? dioError = error is DioException
        ? error
        : (ossError?.originalError is DioException
            ? ossError!.originalError! as DioException
            : null);
    if (dioError != null) {
      switch (dioError.type) {
        case DioExceptionType.connectionTimeout:
        case DioExceptionType.sendTimeout:
        case DioExceptionType.receiveTimeout:
        case DioExceptionType.connectionError:
        case DioExceptionType.unknown:
          return true;
        case DioExceptionType.cancel:
        case DioExceptionType.badCertificate:
        case DioExceptionType.badResponse:
          return false;
        default:
          return false;
      }
    }

    if (ossError != null) {
      return ossError.type == OSSErrorType.serverError ||
          ossError.type == OSSErrorType.network;
    }
    return false;
  }

  Future<void> _delayWithCancel(Duration delay, CancelToken cancelToken) async {
    if (delay <= Duration.zero || cancelToken.isCancelled) {
      return;
    }
    final Completer<void> completer = Completer<void>();
    final Timer timer = Timer(delay, () {
      if (!completer.isCompleted) {
        completer.complete();
      }
    });
    final CancelTokenLink link = CancelTokenLink.listen(cancelToken, (_) {
      timer.cancel();
      if (!completer.isCompleted) {
        completer.complete();
      }
    });
    try {
      await completer.future;
    } finally {
      timer.cancel();
      link.dispose();
    }
  }

  Stream<List<int>> _filePartStream(
    File file,
    int offset,
    int length,
    CancelToken effectiveToken,
  ) async* {
    final int bufferSize = math.min(length, 64 * 1024);
    final RandomAccessFile raf = await file.open();
    try {
      await raf.setPosition(offset);
      final Uint8List buffer = Uint8List(bufferSize);
      int totalBytesRead = 0;
      while (totalBytesRead < length && !effectiveToken.isCancelled) {
        final int remainingBytes = length - totalBytesRead;
        final int bytesToRead = math.min(bufferSize, remainingBytes);
        final int bytesRead = await raf.readInto(buffer, 0, bytesToRead);
        if (bytesRead <= 0 || effectiveToken.isCancelled) {
          break;
        }
        yield buffer.sublist(0, bytesRead);
        totalBytesRead += bytesRead;
      }
      if (totalBytesRead != length && !effectiveToken.isCancelled) {
        throw OSSException(
          type: OSSErrorType.fileSystem,
          message: '无法读取足够的数据：预期 $length 字节,实际读取 $totalBytesRead 字节',
        );
      }
    } finally {
      await raf.close();
    }
  }

  Stream<List<int>> _chunkedBytesStream(Uint8List bytes, int chunkSize) async* {
    final int effectiveChunkSize = math.max(1, chunkSize);
    for (int offset = 0; offset < bytes.length; offset += effectiveChunkSize) {
      final int end = math.min(offset + effectiveChunkSize, bytes.length);
      yield Uint8List.sublistView(bytes, offset, end);
    }
  }

  /// 上传单个分片，支持指数退避重试、实时字节进度汇总、时钟偏移自愈与可选的 STS 凭据刷新。
  Future<void> _uploadPartWithRetry({
    required OSSClient client,
    required Stream<List<int>> Function() streamFactory,
    required int length,
    required String ossObjectKey,
    required int partNumber,
    required String uploadId,
    required OSSRequestParams? params,
    required CancelToken effectiveToken,
    required int partRetryCount,
    required Duration retryBaseDelay,
    required _CredentialsRefreshCoordinator? refreshCoordinator,
    required PartProgressCallback? onPartProgress,
    required void Function(int partNumber, int sentBytes) onPartBytesChanged,
    required FutureOr<void> Function(PartInfo partInfo) onSuccess,
    required void Function(Object error, StackTrace stackTrace) onError,
  }) async {
    int attempt = 0;
    bool clockSkewRetried = false;

    while (true) {
      if (effectiveToken.isCancelled) {
        return;
      }

      try {
        final OSSRequestParams uploadParams =
            (params ?? const OSSRequestParams()).copyWith(
          cancelToken: effectiveToken,
          onSendProgress: (int count, int total) {
            final int clamped = count.clamp(0, length);
            onPartProgress?.call(partNumber, clamped, length);
            if (!effectiveToken.isCancelled) {
              onPartBytesChanged(partNumber, clamped);
            }
          },
        );

        final Response<dynamic> uploadResponse = await _runWithStsRefresh(
          refreshCoordinator: refreshCoordinator,
          cancelToken: effectiveToken,
          onBeforeRetry: () => onPartBytesChanged(partNumber, 0),
          action: () => client.uploadPartStream(
            ossObjectKey,
            streamFactory(),
            length,
            partNumber,
            uploadId,
            params: uploadParams,
          ),
        );

        final String? eTag = uploadResponse.headers.value('ETag');
        if (eTag == null || eTag.isEmpty) {
          throw OSSException(
            type: OSSErrorType.uploadPartFailed,
            message: '分片 $partNumber 上传响应中缺少或 ETag 为空。',
            response: uploadResponse,
            requestOptions: uploadResponse.requestOptions,
          );
        }

        final PartInfo partInfo = PartInfo(
          partNumber: partNumber,
          eTag: eTag.replaceAll('"', ''),
          size: length,
          lastModified: DateTime.now().toUtc().toIso8601String(),
        );

        if (!effectiveToken.isCancelled) {
          onPartProgress?.call(partNumber, length, length);
          onPartBytesChanged(partNumber, length);
        }
        await onSuccess(partInfo);
        return;
      } catch (e, s) {
        if (effectiveToken.isCancelled || _isCancellationError(e)) {
          log('分片 $partNumber 上传被取消。', level: 800);
          onError(e, s);
          rethrow;
        }

        if (!clockSkewRetried &&
            params?.dateTime == null &&
            client.tryAdjustClockOffsetFromError(e)) {
          clockSkewRetried = true;
          onPartBytesChanged(partNumber, 0);
          continue;
        }

        if (attempt < partRetryCount && _shouldRetryPartError(e, effectiveToken)) {
          attempt++;
          final Duration backoff = retryBaseDelay * (1 << (attempt - 1));
          log('分片 $partNumber 上传失败，准备第 $attempt/$partRetryCount 次重试（退避 ${backoff.inMilliseconds}ms）');
          onPartBytesChanged(partNumber, 0);
          await _delayWithCancel(backoff, effectiveToken);
          if (effectiveToken.isCancelled) {
            return;
          }
          continue;
        }

        onError(e, s);
        rethrow;
      }
    }
  }
}

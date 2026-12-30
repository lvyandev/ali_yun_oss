part of 'multipart_upload_impl.dart';

extension _MultipartUploadResumableHelper on MultipartUploadImpl {
  static const int _maxResumablePartSizeBytes = 5 * 1024 * 1024 * 1024;
  static const int _minResumablePartSizeBytes = 100 * 1024;

  Future<Response<CompleteMultipartUploadResult>> _resumableUploadImpl(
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
    _validateCommonMultipartInput(
      ossObjectKey: ossObjectKey,
      maxConcurrency: maxConcurrency,
      partRetryCount: partRetryCount,
    );

    final CancelToken? externalToken = cancelToken ?? params?.cancelToken;
    return client.requestHandler.executeRequest(ossObjectKey, externalToken, (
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
      final String effectiveBucket =
          effectiveParams.bucketName ?? client.config.bucketName;
      final String effectiveEndpoint = client.config.endpoint;
      String? uploadId = checkpoint?.uploadId;
      OSSMultipartUploadCheckpoint? currentCheckpoint = checkpoint;
      final bool hasExistingCheckpoint =
          checkpoint != null && uploadId != null && uploadId.isNotEmpty;

      try {
        final int totalFileSize = await _validateResumableFileInput(file);
        final int effectivePartSize = _resolveResumablePartSize(
          totalFileSize: totalFileSize,
          checkpoint: currentCheckpoint,
          partSize: partSize,
        );

        // 先校验 effectivePartSize 合法性与上限，再执行除法，避免 <= 0 触发 UnsupportedError(Infinity)。
        _validateResumablePartSizeBounds(effectivePartSize);
        final int numberOfParts = (totalFileSize / effectivePartSize).ceil();
        _validateResumablePartConfig(
          partSize: effectivePartSize,
          numberOfParts: numberOfParts,
        );

        if (currentCheckpoint != null &&
            !await currentCheckpoint.matchesFileAsync(
              file,
              ossObjectKey,
              expectedBucketName: effectiveBucket,
              expectedEndpoint: effectiveEndpoint,
            )) {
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
            bucketName: effectiveBucket,
            endpoint: effectiveEndpoint,
          );
          await _notifyCheckpointSafely(onCheckpoint, currentCheckpoint);
        }

        final Map<int, PartInfo> uploadedPartsByNumber = <int, PartInfo>{};

        // 存在 checkpoint 时，严格以远端 ListParts 为权威真源重建 uploadedPartsByNumber，
        // 绝不与本地幻影分片做并集，同时校验每片尺寸与当前分片边界一致。
        if (hasExistingCheckpoint) {
          final List<PartInfo> remoteParts = await _listAllUploadedParts(
            client: client,
            ossObjectKey: ossObjectKey,
            uploadId: uploadId,
            params: effectiveParams,
            refreshCoordinator: refreshCoordinator,
          );
          for (final PartInfo part in remoteParts) {
            if (part.partNumber < 1 || part.partNumber > numberOfParts) {
              continue;
            }
            final int offset = (part.partNumber - 1) * effectivePartSize;
            final int expectedPartLength = math.min(
              effectivePartSize,
              totalFileSize - offset,
            );
            final String normalizedETag = PartInfo.normalizeETag(part.eTag);
            if (part.size != expectedPartLength || normalizedETag.isEmpty) {
              log(
                '跳过远端异常分片 ${part.partNumber}: '
                'size=${part.size}, expected=$expectedPartLength',
                level: 900,
              );
              continue;
            }
            uploadedPartsByNumber[part.partNumber] = part.copyWith(
              eTag: normalizedETag,
            );
          }

          currentCheckpoint = currentCheckpoint!.copyWith(
            uploadedParts: _sortParts(uploadedPartsByNumber.values),
            bucketName: currentCheckpoint.bucketName ?? effectiveBucket,
            endpoint: currentCheckpoint.endpoint ?? effectiveEndpoint,
          );
          await _notifyCheckpointSafely(onCheckpoint, currentCheckpoint);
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
                    await _notifyCheckpointSafely(
                      onCheckpoint,
                      currentCheckpoint!,
                    );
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

  Future<int> _validateResumableFileInput(File file) async {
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

  void _validateResumablePartSizeBounds(int partSize) {
    if (partSize <= 0) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: '分片大小必须大于 0',
      );
    }
    if (partSize > _maxResumablePartSizeBytes) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: '分片大小不能超过 5GB',
      );
    }
  }

  void _validateResumablePartConfig({
    required int partSize,
    required int numberOfParts,
  }) {
    _validateResumablePartSizeBounds(partSize);
    if (numberOfParts < 1 || numberOfParts > 10000) {
      throw const OSSException(
        type: OSSErrorType.invalidArgument,
        message: '分片数量必须在 1 到 10000 之间',
      );
    }
    if (numberOfParts > 1 && partSize < _minResumablePartSizeBytes) {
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

  /// 安全通知检查点落盘回调，隔离本地存储异常避免中断续传或重传分片。
  Future<void> _notifyCheckpointSafely(
    MultipartUploadCheckpointCallback? onCheckpoint,
    OSSMultipartUploadCheckpoint checkpoint,
  ) async {
    if (onCheckpoint == null) {
      return;
    }
    try {
      await onCheckpoint(checkpoint);
    } catch (error, stackTrace) {
      log(
        '断点续传 onCheckpoint 回调执行异常（已隔离，继续上传）: $error',
        error: error,
        stackTrace: stackTrace,
        level: 900,
      );
    }
  }
}

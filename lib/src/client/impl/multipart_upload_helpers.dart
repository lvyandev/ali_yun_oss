part of 'multipart_upload_impl.dart';

/// 串行化并发分片的 STS 凭据刷新回调，避免同时失效时触发刷新风暴。
///
/// 支持透传 [CancelToken]：加锁前后均优先检查取消状态；若首个刷新失败，
/// 会在锁释放前同步调用 [onFailure] 触发兄弟级联取消，防止排队等待锁的并发分片
/// 继续重复调用刷新回调造成雪崩。
class _CredentialsRefreshCoordinator {
  _CredentialsRefreshCoordinator(this._callback);

  final OSSCredentialsRefreshCallback _callback;
  final Lock _lock = Lock();
  int _generation = 0;

  int get generation => _generation;

  Future<void> refreshIfNeeded(
    int observedGeneration, {
    CancelToken? cancelToken,
    void Function(Object error, StackTrace stackTrace)? onFailure,
  }) async {
    if (cancelToken?.isCancelled == true) {
      return;
    }
    await _lock.synchronized(() async {
      if (cancelToken?.isCancelled == true) {
        return;
      }
      if (_generation == observedGeneration) {
        try {
          await _callback();
          _generation++;
        } catch (error, stackTrace) {
          onFailure?.call(error, stackTrace);
          rethrow;
        }
      }
    });
  }
}

extension _MultipartUploadSharedHelpers on MultipartUploadImpl {
  static const Set<String> _stsExpiredErrorCodes = <String>{
    'SecurityTokenExpired',
    'InvalidAccessKeyId',
    'SignatureDoesNotMatch',
  };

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
    void Function(Object error, StackTrace stackTrace)? onRefreshFailure,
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
          await refreshCoordinator.refreshIfNeeded(
            observedGeneration,
            cancelToken: cancelToken,
            onFailure: onRefreshFailure,
          );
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
  ///
  /// 注意：[onSuccess] 回调（如本地断点落盘）与网络上传重试 `try` 块严格隔离，
  /// 防止本地落盘异常触发已成功分片重传或误杀整次分片上传。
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
    PartInfo? uploadedPart;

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
          onRefreshFailure: onError,
          action: () => client.uploadPartStream(
            ossObjectKey,
            streamFactory(),
            length,
            partNumber,
            uploadId,
            params: uploadParams,
          ),
        );

        final String? rawETag = uploadResponse.headers.value('ETag');
        final String normalizedETag =
            rawETag == null ? '' : PartInfo.normalizeETag(rawETag);
        if (normalizedETag.isEmpty) {
          throw OSSException(
            type: OSSErrorType.uploadPartFailed,
            message: '分片 $partNumber 上传响应中缺少或 ETag 为空。',
            response: uploadResponse,
            requestOptions: uploadResponse.requestOptions,
          );
        }

        uploadedPart = PartInfo(
          partNumber: partNumber,
          eTag: normalizedETag,
          size: length,
          lastModified: DateTime.now().toUtc().toIso8601String(),
        );
        break;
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

        if (attempt < partRetryCount &&
            _shouldRetryPartError(e, effectiveToken)) {
          attempt++;
          final Duration backoff = retryBaseDelay * (1 << (attempt - 1));
          log(
            '分片 $partNumber 上传失败，准备第 $attempt/$partRetryCount 次重试（退避 ${backoff.inMilliseconds}ms）',
          );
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

    if (effectiveToken.isCancelled) {
      return;
    }

    onPartProgress?.call(partNumber, length, length);
    onPartBytesChanged(partNumber, length);

    // 与分片网络上传重试块严格隔离：回调异常不应触发已成功分片重传或误杀整次续传。
    try {
      await onSuccess(uploadedPart);
    } catch (callbackError, callbackStackTrace) {
      log(
        '分片 $partNumber 上传已成功，但 onSuccess 回调异常（已隔离）: $callbackError',
        error: callbackError,
        stackTrace: callbackStackTrace,
        level: 900,
      );
    }
  }
}

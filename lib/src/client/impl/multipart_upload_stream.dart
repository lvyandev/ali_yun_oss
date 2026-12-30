part of 'multipart_upload_impl.dart';

extension _MultipartUploadStreamHelper on MultipartUploadImpl {
  Future<Response<CompleteMultipartUploadResult>>
      _multipartUploadFromStreamImpl(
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
      String? uploadId;

      try {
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
}

import 'package:dart_aliyun_oss/src/config/config.dart';
import 'package:dart_aliyun_oss/src/platform/io_shim.dart';
import 'package:dart_aliyun_oss/src/utils/utils.dart';

import 'part_info.dart';

/// 分片断点续传检查点。
///
/// OSS 的断点续传依赖客户端保存 [uploadId] 以及已成功上传分片的
/// [PartInfo.partNumber] 和 [PartInfo.eTag]。该模型只描述可序列化状态，
/// 不绑定具体的文件存储位置，调用方可以通过 [toJson] 和 [fromJson]
/// 自行保存到文件、数据库或偏好存储。
class OSSMultipartUploadCheckpoint {
  /// 创建断点续传检查点。
  const OSSMultipartUploadCheckpoint({
    required this.objectKey,
    required this.uploadId,
    required this.fileSize,
    required this.fileLastModified,
    required this.partSize,
    required this.uploadedParts,
    this.bucketName,
    this.endpoint,
  });

  /// 基于本地文件创建检查点。
  factory OSSMultipartUploadCheckpoint.fromFile({
    required File file,
    required String objectKey,
    required String uploadId,
    required int partSize,
    List<PartInfo> uploadedParts = const <PartInfo>[],
    String? bucketName,
    String? endpoint,
  }) {
    final FileStat stat = file.statSync();
    return OSSMultipartUploadCheckpoint(
      objectKey: objectKey,
      uploadId: uploadId,
      fileSize: stat.size,
      fileLastModified: stat.modified.toUtc().millisecondsSinceEpoch,
      partSize: partSize,
      uploadedParts: uploadedParts,
      bucketName: bucketName,
      endpoint:
          endpoint != null ? OSSConfig.normalizeEndpoint(endpoint) : null,
    );
  }

  /// 从 JSON 数据恢复检查点。
  ///
  /// 对所有必填字段与可选字段执行严格类型、非空及正整数合法性校验，
  /// 非法输入将抛出 [ArgumentError]。
  factory OSSMultipartUploadCheckpoint.fromJson(Map<String, dynamic> json) {
    String requireNonEmptyString(
      Map<dynamic, dynamic> map,
      String key, {
      String context = 'OSSMultipartUploadCheckpoint.fromJson',
    }) {
      if (!map.containsKey(key) || map[key] == null) {
        throw ArgumentError.value(map[key], key, '$context 缺少必填字段: $key');
      }
      final dynamic value = map[key];
      if (value is! String || value.trim().isEmpty) {
        throw ArgumentError.value(value, key, '$context 字段 $key 必须为非空字符串');
      }
      return value;
    }

    int requireInt(
      Map<dynamic, dynamic> map,
      String key, {
      required int minValue,
      int? maxValue,
      String context = 'OSSMultipartUploadCheckpoint.fromJson',
    }) {
      if (!map.containsKey(key) || map[key] == null) {
        throw ArgumentError.value(map[key], key, '$context 缺少必填字段: $key');
      }
      final dynamic value = map[key];
      if (value is! int) {
        throw ArgumentError.value(value, key, '$context 字段 $key 必须为整数');
      }
      if (value < minValue || (maxValue != null && value > maxValue)) {
        final String rangeDesc = maxValue != null
            ? '在 $minValue 到 $maxValue 之间'
            : '大于等于 $minValue';
        throw ArgumentError.value(value, key, '$context 字段 $key 必须$rangeDesc');
      }
      return value;
    }

    String? optionalNonEmptyString(
      Map<dynamic, dynamic> map,
      String key, {
      String context = 'OSSMultipartUploadCheckpoint.fromJson',
    }) {
      if (!map.containsKey(key) || map[key] == null) {
        return null;
      }
      final dynamic value = map[key];
      if (value is! String || value.trim().isEmpty) {
        throw ArgumentError.value(
          value,
          key,
          '$context 字段 $key 必须为非空字符串或 null',
        );
      }
      return value;
    }

    final String objectKey = requireNonEmptyString(json, 'objectKey');
    if (OSSUtils.normalizeObjectKey(objectKey).isEmpty) {
      throw ArgumentError.value(
        objectKey,
        'objectKey',
        'OSSMultipartUploadCheckpoint.fromJson 字段 objectKey 规范化后不能为空',
      );
    }
    final String uploadId = requireNonEmptyString(json, 'uploadId');
    final int fileSize = requireInt(json, 'fileSize', minValue: 1);
    final int fileLastModified = requireInt(
      json,
      'fileLastModified',
      minValue: 0,
    );
    final int partSize = requireInt(json, 'partSize', minValue: 1);
    final String? bucketName = optionalNonEmptyString(json, 'bucketName');
    final String? rawEndpoint = optionalNonEmptyString(json, 'endpoint');
    final String? normalizedEndpoint =
        rawEndpoint != null ? OSSConfig.normalizeEndpoint(rawEndpoint) : null;
    if (rawEndpoint != null &&
        (normalizedEndpoint == null || normalizedEndpoint.isEmpty)) {
      throw ArgumentError.value(
        rawEndpoint,
        'endpoint',
        'OSSMultipartUploadCheckpoint.fromJson 字段 endpoint 规范化后不能为空',
      );
    }

    final dynamic rawParts = json['uploadedParts'];
    final List<PartInfo> uploadedParts = <PartInfo>[];
    if (rawParts != null) {
      if (rawParts is! List<dynamic>) {
        throw ArgumentError.value(
          rawParts,
          'uploadedParts',
          'OSSMultipartUploadCheckpoint.fromJson 字段 uploadedParts 必须为列表',
        );
      }
      for (int index = 0; index < rawParts.length; index++) {
        final dynamic item = rawParts[index];
        if (item is! Map<dynamic, dynamic>) {
          throw ArgumentError.value(
            item,
            'uploadedParts[$index]',
            'OSSMultipartUploadCheckpoint.fromJson 字段 uploadedParts[$index] 必须为对象',
          );
        }
        final String itemContext = 'uploadedParts[$index]';
        final String rawETag = requireNonEmptyString(
          item,
          'eTag',
          context: itemContext,
        );
        final int partNumber = requireInt(
          item,
          'partNumber',
          minValue: 1,
          maxValue: 10000,
          context: itemContext,
        );
        final dynamic rawLastModified = item['lastModified'];
        if (rawLastModified != null && rawLastModified is! String) {
          throw ArgumentError.value(
            rawLastModified,
            'lastModified',
            '$itemContext 字段 lastModified 必须为字符串或 null',
          );
        }
        final dynamic rawSize = item['size'];
        int parsedSize = 0;
        if (rawSize != null) {
          if (rawSize is! int || rawSize < 0) {
            throw ArgumentError.value(
              rawSize,
              'size',
              '$itemContext 字段 size 必须为非负整数',
            );
          }
          parsedSize = rawSize;
        }
        uploadedParts.add(
          PartInfo(
            eTag: PartInfo.normalizeETag(rawETag),
            lastModified: (rawLastModified as String?) ?? '',
            partNumber: partNumber,
            size: parsedSize,
          ),
        );
      }
    }

    return OSSMultipartUploadCheckpoint(
      objectKey: objectKey,
      uploadId: uploadId,
      fileSize: fileSize,
      fileLastModified: fileLastModified,
      partSize: partSize,
      uploadedParts: uploadedParts,
      bucketName: bucketName,
      endpoint: normalizedEndpoint,
    );
  }

  /// OSS 对象键。
  final String objectKey;

  /// OSS Multipart Upload 事件 ID。
  final String uploadId;

  /// 创建检查点时的本地文件大小。
  final int fileSize;

  /// 创建检查点时的本地文件最后修改时间，UTC 毫秒时间戳。
  final int fileLastModified;

  /// 分片大小，恢复时必须与原上传保持一致。
  final int partSize;

  /// 已成功上传的分片信息。
  final List<PartInfo> uploadedParts;

  /// 可选的 OSS 存储空间名称，用于防止跨 Bucket 误复用检查点。
  final String? bucketName;

  /// 可选的 OSS 服务端点，用于防止跨 Region / Endpoint 误复用检查点。
  final String? endpoint;

  /// 基于本地文件异步创建检查点（避免在异步链路中阻塞事件循环）。
  static Future<OSSMultipartUploadCheckpoint> fromFileAsync({
    required File file,
    required String objectKey,
    required String uploadId,
    required int partSize,
    List<PartInfo> uploadedParts = const <PartInfo>[],
    String? bucketName,
    String? endpoint,
  }) async {
    // ignore: avoid_slow_async_io
    final FileStat stat = await file.stat();
    return OSSMultipartUploadCheckpoint(
      objectKey: objectKey,
      uploadId: uploadId,
      fileSize: stat.size,
      fileLastModified: stat.modified.toUtc().millisecondsSinceEpoch,
      partSize: partSize,
      uploadedParts: uploadedParts,
      bucketName: bucketName,
      endpoint:
          endpoint != null ? OSSConfig.normalizeEndpoint(endpoint) : null,
    );
  }

  bool _matchesMetadata({
    required String expectedObjectKey,
    String? expectedBucketName,
    String? expectedEndpoint,
  }) {
    if (OSSUtils.normalizeObjectKey(objectKey) !=
        OSSUtils.normalizeObjectKey(expectedObjectKey)) {
      return false;
    }
    if (bucketName != null &&
        expectedBucketName != null &&
        bucketName != expectedBucketName) {
      return false;
    }
    if (endpoint != null && expectedEndpoint != null) {
      final String checkpointEndpoint =
          OSSConfig.normalizeEndpoint(endpoint!).toLowerCase();
      final String targetEndpoint =
          OSSConfig.normalizeEndpoint(expectedEndpoint).toLowerCase();
      if (checkpointEndpoint != targetEndpoint) {
        return false;
      }
    }
    return true;
  }

  /// 检查当前本地文件是否仍匹配该检查点。
  bool matchesFile(
    File file,
    String expectedObjectKey, {
    String? expectedBucketName,
    String? expectedEndpoint,
  }) {
    if (!_matchesMetadata(
      expectedObjectKey: expectedObjectKey,
      expectedBucketName: expectedBucketName,
      expectedEndpoint: expectedEndpoint,
    )) {
      return false;
    }
    if (!file.existsSync()) {
      return false;
    }
    final FileStat stat = file.statSync();
    return stat.size == fileSize &&
        stat.modified.toUtc().millisecondsSinceEpoch == fileLastModified;
  }

  /// 异步检查当前本地文件是否仍匹配该检查点。
  Future<bool> matchesFileAsync(
    File file,
    String expectedObjectKey, {
    String? expectedBucketName,
    String? expectedEndpoint,
  }) async {
    if (!_matchesMetadata(
      expectedObjectKey: expectedObjectKey,
      expectedBucketName: expectedBucketName,
      expectedEndpoint: expectedEndpoint,
    )) {
      return false;
    }
    // ignore: avoid_slow_async_io
    if (!await file.exists()) {
      return false;
    }
    // ignore: avoid_slow_async_io
    final FileStat stat = await file.stat();
    return stat.size == fileSize &&
        stat.modified.toUtc().millisecondsSinceEpoch == fileLastModified;
  }

  /// 转换为可持久化 JSON。
  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'objectKey': objectKey,
      'uploadId': uploadId,
      'fileSize': fileSize,
      'fileLastModified': fileLastModified,
      'partSize': partSize,
      if (bucketName != null) 'bucketName': bucketName,
      if (endpoint != null) 'endpoint': endpoint,
      'uploadedParts': uploadedParts.map((PartInfo part) {
        return <String, dynamic>{
          'partNumber': part.partNumber,
          'eTag': part.eTag,
          'lastModified': part.lastModified,
          'size': part.size,
        };
      }).toList(),
    };
  }

  /// 创建包含部分修改的新检查点。
  OSSMultipartUploadCheckpoint copyWith({
    String? objectKey,
    String? uploadId,
    int? fileSize,
    int? fileLastModified,
    int? partSize,
    List<PartInfo>? uploadedParts,
    String? bucketName,
    String? endpoint,
  }) {
    return OSSMultipartUploadCheckpoint(
      objectKey: objectKey ?? this.objectKey,
      uploadId: uploadId ?? this.uploadId,
      fileSize: fileSize ?? this.fileSize,
      fileLastModified: fileLastModified ?? this.fileLastModified,
      partSize: partSize ?? this.partSize,
      uploadedParts: uploadedParts ?? this.uploadedParts,
      bucketName: bucketName ?? this.bucketName,
      endpoint: endpoint ?? this.endpoint,
    );
  }

  @override
  String toString() {
    final String bucketStr =
        bucketName != null ? ', bucketName: $bucketName' : '';
    final String endpointStr = endpoint != null ? ', endpoint: $endpoint' : '';
    return 'OSSMultipartUploadCheckpoint(objectKey: $objectKey, '
        'uploadId: $uploadId, fileSize: $fileSize, '
        'fileLastModified: $fileLastModified, partSize: $partSize'
        '$bucketStr$endpointStr, '
        'uploadedParts: ${uploadedParts.length})';
  }
}

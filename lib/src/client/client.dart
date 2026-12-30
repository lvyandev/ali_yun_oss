import 'dart:convert';
import 'dart:developer';

import 'package:dart_aliyun_oss/src/client/impl/delete_object_impl.dart';
import 'package:dart_aliyun_oss/src/config/config.dart';
import 'package:dart_aliyun_oss/src/exceptions/exceptions.dart';
import 'package:dart_aliyun_oss/src/interfaces/service.dart';
import 'package:dart_aliyun_oss/src/interfaces/sign_strategy.dart';
import 'package:dart_aliyun_oss/src/models/models.dart';
import 'package:dart_aliyun_oss/src/platform/io_shim.dart';
import 'package:dart_aliyun_oss/src/strategy/strategy.dart';
import 'package:dart_aliyun_oss/src/utils/utils.dart';
import 'package:dio/dio.dart';

import 'impl/abort_multipart_upload_impl.dart';
import 'impl/complete_multipart_upload_impl.dart';
import 'impl/get_object_impl.dart';
import 'impl/initiate_multipart_upload_impl.dart';
import 'impl/list_multipart_uploads_impl.dart';
import 'impl/list_objects_v2_impl.dart';
import 'impl/list_parts_impl.dart';
import 'impl/multipart_upload_impl.dart';
import 'impl/put_object_impl.dart';
import 'impl/signed_url_impl.dart';
import 'impl/upload_part_impl.dart';
import 'request_handler.dart';
import 'request_manager.dart';

/// 阿里云OSS客户端
///
/// 实现了 [IOSSService] 接口,提供OSS基础操作,包括：
/// - 获取对象（下载文件）
/// - 上传对象（上传文件）
/// - 分片上传相关操作 (初始化、上传分片、完成、中止、列出分片、列出上传事件)
/// - 高级分片上传（自动处理分片逻辑,支持并发）
/// - 生成签名URL（用于临时授权访问）
/// - 请求取消管理
///
/// 主要特性：
/// - 多实例支持：每个 [OSSClient] 实例拥有独立配置、请求处理器和签名策略
/// - 多签名支持：同时支持 OSS V1 和 V4 签名算法
/// - 请求管理：内置请求管理器,支持取消指定请求或所有请求
/// - 自动配置：根据提供的 [OSSConfig] 自动配置请求处理器和签名策略
/// - 模块化设计：通过 mixin 实现各个功能模块,便于维护和扩展
///
/// 使用流程：
/// 1. 创建 [OSSConfig] 配置对象
/// 2. 创建 [OSSClient] 客户端实例
/// 3. 使用客户端实例调用各种 OSS 操作方法
///
/// 示例：
/// ```dart
/// final config = OSSConfig.static(
///   accessKeyId: 'your-access-key-id',
///   accessKeySecret: 'your-access-key-secret',
///   endpoint: 'oss-cn-hangzhou.aliyuncs.com',
///   region: 'cn-hangzhou',
///   bucketName: 'your-bucket-name',
/// );
///
/// final client = OSSClient(config);
///
/// // 下载文件
/// final response = await client.getObject('example.txt');
///
/// // 上传文件
/// await client.putObject(File('local.txt'), 'remote.txt');
///
/// // 生成签名URL（默认使用V1签名）
/// final url = client.signedUrl('example.txt', expires: 3600);
///
/// // 生成V4签名URL
/// final urlV4 = client.signedUrl('example.txt', isV1Signature: false);
/// ```
class OSSClient
    with
        IOSSService,
        GetObjectImpl,
        PutObjectImpl,
        InitiateMultipartUploadImpl,
        UploadPartImpl,
        CompleteMultipartUploadImpl,
        AbortMultipartUploadImpl,
        ListPartsImpl,
        ListMultipartUploadsImpl,
        MultipartUploadImpl,
        SignedUrlImpl,
        DeleteObjectImpl,
        ListBucketResultImpl {
  //============================================================
  // 构造函数
  //============================================================

  /// 创建一个新的 OSS 客户端实例。
  ///
  /// 每个实例都拥有独立的配置、请求处理器、签名策略和请求管理器。
  /// 多 Bucket、多 Region、多租户或需要切换配置的场景应优先使用此构造函数。
  factory OSSClient(
    OSSConfig config, {
    Duration connectTimeout = const Duration(seconds: 15),
    Duration receiveTimeout = const Duration(minutes: 5),
    Duration sendTimeout = const Duration(minutes: 10),
  }) {
    return _create(
      config,
      connectTimeout: connectTimeout,
      receiveTimeout: receiveTimeout,
      sendTimeout: sendTimeout,
    );
  }

  OSSClient._({
    required this.config,
    required this.requestHandler,
    required OSSRequestManager requestManager,
    required Map<bool, IOSSSignStrategy> signStrategies,
    required bool ownsDio,
  })  : _requestManager = requestManager,
        _signStrategies = signStrategies,
        _ownsDio = ownsDio;

  //============================================================
  // 私有成员变量 & 默认实例兼容实现
  //============================================================

  /// OSS 配置信息
  final OSSConfig config;

  /// 底层 HTTP 请求处理器
  final OSSRequestHandler requestHandler;

  /// 签名策略映射
  ///
  /// 存储不同类型的签名策略实现,使用布尔值作为键：
  /// - true: [AliOssV1SignStrategy] - V1签名算法（旧版,基于 HMAC-SHA1）
  /// - false: [AliOssV4SignStrategy] - V4签名算法（新版,基于 HMAC-SHA256,默认使用）
  ///
  /// 这种设计允许客户端根据需要切换不同的签名算法,同时保持向后兼容性。
  /// 对于新应用,建议使用 V4 签名算法（false键）。
  final Map<bool, IOSSSignStrategy> _signStrategies;

  /// 请求管理器,用于取消请求
  final OSSRequestManager _requestManager;

  /// 当前客户端是否拥有底层 Dio 实例。
  ///
  /// 当调用方通过 [OSSConfig.dio] 传入自定义 Dio 时，生命周期由调用方管理。
  final bool _ownsDio;

  /// 允许自动校准的最大时钟偏移上限（±7 天），防止畸形或伪造 `Date` 响应头污染客户端时钟。
  static const Duration maxClockOffset = Duration(days: 7);

  /// HEAD 请求无响应体时判定 `403` 可能由时钟偏移导致的最小时间差阈值（5 分钟）。
  static const Duration _headClockSkewThreshold = Duration(minutes: 5);

  /// 跨客户端共享时钟偏移缓存的最大端点数，避免无界增长。
  static const int _maxClockOffsetCacheEntries = 256;

  /// 按规范化 endpoint 共享的服务器时钟偏移缓存（`serverTime - localUtcTime`）。
  ///
  /// 避免 STS 临时凭证轮换重建 [OSSClient] 时丢失已校准的时钟偏移量。
  static final Map<String, Duration> _sharedClockOffsets = <String, Duration>{};

  /// 清理跨实例共享的时钟偏移校准缓存（主要用于测试隔离或手动重置）。
  ///
  /// 当提供 [endpoint] 时仅清理对应规范化端点的缓存；否则清空全部缓存。
  static void clearClockOffsetCache([String? endpoint]) {
    if (endpoint == null) {
      _sharedClockOffsets.clear();
      return;
    }
    _sharedClockOffsets.remove(
      OSSConfig.normalizeEndpoint(endpoint).toLowerCase(),
    );
  }

  static void _saveSharedClockOffset(String endpointKey, Duration offset) {
    if (_sharedClockOffsets.containsKey(endpointKey)) {
      _sharedClockOffsets.remove(endpointKey);
    } else if (_sharedClockOffsets.length >= _maxClockOffsetCacheEntries) {
      _sharedClockOffsets.remove(_sharedClockOffsets.keys.first);
    }
    _sharedClockOffsets[endpointKey] = offset;
  }

  String get _clockOffsetCacheKey =>
      OSSConfig.normalizeEndpoint(config.endpoint).toLowerCase();

  /// 当前客户端记录的服务器时钟偏移量（`serverTime - localUtcTime`）。
  ///
  /// 当 [OSSConfig.enableClockSkewRetry] 开启时，按规范化 endpoint 在同端点
  /// [OSSClient] 实例间自动共享校准结果；关闭时固定返回 [Duration.zero]。
  Duration get clockOffset => config.enableClockSkewRetry
      ? (_sharedClockOffsets[_clockOffsetCacheKey] ?? Duration.zero)
      : Duration.zero;

  /// 经 [clockOffset] 校准后的当前 UTC 时间。
  DateTime get currentUtcTime => DateTime.now().toUtc().add(clockOffset);

  /// 获取请求管理器实例
  ///
  /// 提供对请求管理器的访问,允许在客户端外部管理请求。
  /// 这对于需要在不同组件间共享请求管理功能的场景非常有用。
  ///
  /// 返回 [OSSRequestManager] 实例,可用于取消请求或监控请求状态。
  ///
  /// 示例：
  /// ```dart
  /// // 在某个组件中获取请求管理器
  /// final requestManager = ossClient.requestManager;
  ///
  /// // 使用请求管理器取消特定请求
  /// requestManager.cancelRequest('my-upload-task');
  /// ```
  OSSRequestManager get requestManager => _requestManager;

  /// 兼容旧版 [init] / [instance] API 的默认实例。
  static OSSClient? _defaultInstance;

  /// 获取通过 [init] 最近一次创建的默认 OSSClient 实例
  ///
  /// 这是为了兼容旧版全局访问方式保留的入口。新代码应优先保存并传递
  /// 自己创建的 [OSSClient] 实例，避免多实例场景下依赖隐式全局状态。
  ///
  /// 注意：在使用此 getter 前,必须先调用 [init] 方法初始化客户端。
  /// 如果客户端尚未初始化,将抛出异常。
  ///
  /// 返回最近一次通过 [init] 创建的 [OSSClient] 实例。
  ///
  /// 示例：
  /// ```dart
  /// // 兼容旧版全局访问方式
  /// final client = OSSClient.init(config);
  ///
  /// expect(identical(OSSClient.instance, client), isTrue);
  /// ```
  static OSSClient get instance {
    final OSSClient? defaultInstance = _defaultInstance;
    if (defaultInstance == null) {
      throw StateError('OSSClient 尚未初始化。请先调用 OSSClient.init() 方法。');
    }
    return defaultInstance;
  }

  //============================================================
  // 初始化
  //============================================================

  /// 兼容旧版 API：创建 OSS 客户端并更新默认实例
  ///
  /// 新代码推荐直接使用 [OSSClient] 构造函数。此方法会创建一个新的客户端实例，
  /// 并将 [instance] 更新为本次创建的实例，用于兼容旧版全局访问方式。
  ///
  /// 初始化过程：
  /// 1. 设置客户端配置
  /// 2. 初始化请求处理器（如果未提供 Dio 实例,则创建默认实例）
  /// 3. 初始化签名策略（V1 和 V4）
  /// 4. 记录初始化日志
  ///
  /// 参数：
  /// - [config] OSS配置信息 ([OSSConfig]),包含访问凭证、存储空间信息等
  ///
  /// 返回新创建的 [OSSClient] 实例,可用于执行各种 OSS 操作
  ///
  /// 示例：
  /// ```dart
  /// final config = OSSConfig.static(
  ///   accessKeyId: 'your-access-key-id',
  ///   accessKeySecret: 'your-access-key-secret',
  ///   endpoint: 'oss-cn-hangzhou.aliyuncs.com',
  ///   region: 'cn-hangzhou',
  ///   bucketName: 'your-bucket-name',
  /// );
  ///
  /// final client = OSSClient.init(config);
  /// ```
  static OSSClient init(
    OSSConfig config, {
    Duration connectTimeout = const Duration(seconds: 15),
    Duration receiveTimeout = const Duration(minutes: 5),
    Duration sendTimeout = const Duration(minutes: 10),
  }) {
    try {
      final OSSClient client = _create(
        config,
        connectTimeout: connectTimeout,
        receiveTimeout: receiveTimeout,
        sendTimeout: sendTimeout,
      );
      _defaultInstance = client;
      return client;
    } catch (e) {
      // 记录错误并重新抛出
      log('OSSClient 初始化失败: $e', level: 1000);
      throw Exception('初始化 OSSClient 失败: $e');
    }
  }

  static OSSClient _create(
    OSSConfig config, {
    required Duration connectTimeout,
    required Duration receiveTimeout,
    required Duration sendTimeout,
  }) {
    _validateConfig(config);

    final OSSRequestManager requestManager = OSSRequestManager();
    final bool ownsDio = config.dio == null;
    final Dio dio;
    if (config.dio == null) {
      dio = Dio(
        BaseOptions(
          connectTimeout: connectTimeout,
          receiveTimeout: receiveTimeout,
          sendTimeout: sendTimeout,
        ),
      );
    } else {
      // 派生独立 Dio 实例，仅复用外部连接适配器与基础超时配置，绝不自动继承
      // externalDio.interceptors（防止宿主业务拦截器污染 OSS 签名或泄漏内部头）。
      final Dio externalDio = config.dio!;
      dio = Dio(
        BaseOptions(
          connectTimeout: externalDio.options.connectTimeout ?? connectTimeout,
          receiveTimeout: externalDio.options.receiveTimeout ?? receiveTimeout,
          sendTimeout: externalDio.options.sendTimeout ?? sendTimeout,
        ),
      )..httpClientAdapter = externalDio.httpClientAdapter;
    }

    if (config.enableLogInterceptor) {
      // 默认不打印 requestBody/responseBody，降低敏感正文泄露风险；
      // 如确需调试正文，可通过 config.interceptors 显式注入自定义 OSSLogInterceptor。
      dio.interceptors.add(const OSSLogInterceptor());
    }
    if (config.interceptors != null && config.interceptors!.isNotEmpty) {
      dio.interceptors.addAll(config.interceptors!);
    }

    final OSSClient client = OSSClient._(
      config: config,
      requestHandler: OSSRequestHandler(dio, requestManager),
      requestManager: requestManager,
      signStrategies: <bool, IOSSSignStrategy>{
        true: V1SignStrategy(config),
        false: AliOssV4SignStrategy(config),
      },
      ownsDio: ownsDio,
    );

    log(
      'OSSClient 初始化成功 - 端点: ${config.endpoint}, 存储空间: ${config.bucketName}, 区域: ${config.region}',
    );

    return client;
  }

  static void _validateConfig(OSSConfig config) {
    if (config.accessKeyId.isEmpty) {
      throw ArgumentError('accessKeyId 不能为空');
    }
    if (config.accessKeySecret.isEmpty) {
      throw ArgumentError('accessKeySecret 不能为空');
    }
    if (config.endpoint.isEmpty) {
      throw ArgumentError('endpoint 不能为空');
    }
    if (config.bucketName.isEmpty) {
      throw ArgumentError('bucketName 不能为空');
    }
    if (config.maxConcurrency < 1) {
      throw ArgumentError('maxConcurrency 必须大于等于 1');
    }
  }

  //============================================================
  // 公共接口实现 (IOSSService) 请查看各API 的 Impl 文件
  //============================================================

  //============================================================
  // 请求管理
  //============================================================

  /// 取消指定键的请求
  ///
  /// 根据提供的唯一标识取消正在进行的 OSS 请求。
  /// 这对于取消长时间运行的操作（如大文件上传或下载）非常有用。
  ///
  /// 参数：
  /// - [requestKey] 请求的唯一标识,可以是 fileKey 或其他唯一标识
  ///
  /// 示例：
  /// ```dart
  /// // 取消正在上传的文件
  /// client.cancelRequest('example.zip');
  /// ```
  void cancelRequest(String requestKey) {
    _requestManager.cancelRequest(requestKey);
  }

  /// 取消所有请求
  ///
  /// 取消当前所有正在进行的 OSS 请求。
  /// 这在需要快速释放资源或应用退出时非常有用。
  ///
  /// 示例：
  /// ```dart
  /// // 取消所有正在进行的请求
  /// client.cancelAll();
  /// ```
  void cancelAll() {
    _requestManager.cancelAll();
  }

  /// 释放当前客户端持有的请求资源。
  ///
  /// 该方法会先取消当前客户端管理的所有请求。若底层 [Dio] 由 SDK 内部创建，
  /// 会同步关闭该 Dio；若 [Dio] 来自 [OSSConfig.dio]（宿主共享），绝不会关闭
  /// 宿主的 `httpClientAdapter`（即使 [force] 为 true）。
  ///
  /// 参数：
  /// - [force] 当底层 [Dio] 由 SDK 自建时，是否强制关闭仍在进行的连接
  void dispose({bool force = false}) {
    cancelAll();
    if (_ownsDio) {
      requestHandler.close(force: force);
    }
    if (identical(_defaultInstance, this)) {
      _defaultInstance = null;
    }
  }

  //============================================================
  // 辅助方法
  //============================================================

  /// 构建阿里云OSS的URI
  ///
  /// 根据提供的参数构建完整的OSS URI。
  ///
  /// 参数：
  /// - [bucket] OSS存储空间名称，如果不提供则使用配置中的默认值
  /// - [fileKey] OSS对象键（文件路径）
  /// - [queryParameters] 可选的查询参数，支持各种类型的值，非字符串类型会自动转换为字符串
  ///
  /// 返回构建好的URI对象
  ///
  /// 示例：
  /// ```dart
  /// final uri = buildOssUri(
  ///   fileKey: 'example.txt',
  ///   queryParameters: {'uploads': '', 'partNumber': 1},
  /// );
  /// // 结果: https://my-bucket.oss-cn-hangzhou.aliyuncs.com/example.txt?uploads=&partNumber=1
  /// ```
  Uri buildOssUri({
    String? bucket,
    required String fileKey,
    Map<String, dynamic>? queryParameters,
  }) {
    final String bucketName = bucket ?? config.bucketName;

    // 将所有查询参数转换为字符串
    Map<String, String>? stringQueryParams;
    if (queryParameters != null && queryParameters.isNotEmpty) {
      stringQueryParams = <String, String>{};
      queryParameters.forEach((String key, dynamic value) {
        if (value != null) {
          // 根据不同类型进行安全转换
          if (value is String) {
            stringQueryParams![key] = value;
          } else if (value is num || value is bool) {
            // 数字和布尔值可以安全地转换为字符串
            stringQueryParams![key] = value.toString();
          } else if (value is List || value is Map) {
            // 使用 jsonEncode 处理复杂类型
            try {
              stringQueryParams![key] = jsonEncode(value);
            } catch (e) {
              log('警告: 无法将复杂类型转换为JSON字符串: $e', level: 900);
              // 回退到 toString 方法
              stringQueryParams![key] = value.toString();
            }
          } else {
            // 其他类型使用 toString，但记录警告
            stringQueryParams![key] = value.toString();
            log('警告: 将未知类型 ${value.runtimeType} 转换为字符串', level: 500);
          }
        }
      });
    }

    // 根据是否启用CNAME选择不同的域名构造方式
    final String hostName = config.cname
        ? config.endpoint // 使用自定义域名
        : '$bucketName.${config.endpoint}'; // 使用标准OSS域名格式

    final String normalizedKey = OSSUtils.normalizeObjectKey(fileKey);
    final String encodedPath = normalizedKey.isEmpty
        ? '/'
        : OSSUtils.ossUriEncode(
            '/$normalizedKey',
            encodeSlash: false,
          );
    final String encodedQuery = stringQueryParams == null
        ? ''
        : stringQueryParams.entries.map((MapEntry<String, String> entry) {
            final String encodedKey = OSSUtils.ossUriEncode(entry.key);
            if (entry.value.isEmpty) {
              return encodedKey;
            }
            return '$encodedKey=${OSSUtils.ossUriEncode(entry.value)}';
          }).join('&');

    return Uri.parse(
      'https://$hostName$encodedPath'
      '${encodedQuery.isEmpty ? '' : '?$encodedQuery'}',
    );
  }

  /// 创建带签名的请求头
  ///
  /// 根据提供的参数生成带有阿里云 OSS 认证签名的请求头。
  /// 支持 V1 和 V4 签名算法,通过 [isV1Signature] 参数切换。
  ///
  /// 签名算法对比：
  /// - V1签名（[isV1Signature]=true）：基于 HMAC-SHA1,生成的授权头格式为 `OSS {AccessKeyId}:{Signature}`
  /// - V4签名（[isV1Signature]=false）：基于 HMAC-SHA256,生成的授权头格式更复杂,包含区域信息和认证范围
  ///
  /// 内部实现过程：
  /// 1. 验证必要参数并准备标准化的头部
  /// 2. 构建请求URI
  /// 3. 根据 [isV1Signature] 参数从 [_signStrategies] 映射中获取相应的签名策略
  /// 4. 调用选定签名策略的 [signHeaders] 方法生成签名头
  ///
  /// 参数：
  /// - [bucketName] 存储空间名称,如果不提供则使用配置中的默认值
  /// - [method] HTTP 请求方法（GET、PUT、POST 等）
  /// - [fileKey] OSS 对象键（文件路径）。Bucket 级接口可传空字符串。
  /// - [queryParameters] 可选的查询参数
  /// - [contentLength] 请求体长度（如果有）
  /// - [baseHeaders] 基础请求头,将被扩展并签名
  /// - [dateTime] 用于签名的时间,如果不提供则使用当前时间
  /// - [isV1Signature] 是否使用 V1 签名算法,默认为 false（使用 V4 签名）
  /// - [params] 可选的请求参数，如果提供，将使用其中的 queryParameters
  ///
  /// 返回包含完整签名头部的 Map,可直接用于 HTTP 请求。
  ///
  /// 示例：
  /// ```dart
  /// final headers = client.createSignedHeaders(
  ///   method: 'GET',
  ///   fileKey: 'example.txt',
  ///   baseHeaders: {'Accept': 'application/octet-stream'},
  ///   isV1Signature: false, // 使用 V4 签名（默认）
  /// );
  /// ```
  Map<String, dynamic> createSignedHeaders({
    String? bucketName,
    required String method,
    required String fileKey,
    Map<String, dynamic>? queryParameters,
    int? contentLength,
    required Map<String, dynamic> baseHeaders,
    DateTime? dateTime,
    bool? isV1Signature,
    OSSRequestParams? params,
  }) {
    // Bucket 级接口（如 ListMultipartUploads）会对 Bucket 根路径签名，
    // 此时 fileKey 允许为空字符串。
    if (method.isEmpty) {
      throw ArgumentError('method 不能为空');
    }

    // 准备参数
    final String bucket = bucketName ?? params?.bucketName ?? config.bucketName;
    final String normalizedKey = OSSUtils.normalizeObjectKey(fileKey);
    final DateTime now = dateTime ?? params?.dateTime ?? currentUtcTime;
    final String date = DateFormatter.formatHttpDate(now);

    // 合并查询参数。这里必须复制调用方传入的 Map，避免在添加 params.queryParameters
    // 时污染外部复用的 OSSRequestParams 或直接传入的 queryParameters。
    Map<String, dynamic>? mergedQueryParams =
        queryParameters == null ? null : <String, dynamic>{...queryParameters};
    if (params?.queryParameters != null) {
      mergedQueryParams = mergedQueryParams ?? <String, dynamic>{};
      mergedQueryParams.addAll(params!.queryParameters!);
    }

    // 构建URI
    final Uri uri = buildOssUri(
      bucket: bucket,
      fileKey: normalizedKey,
      queryParameters: mergedQueryParams,
    );

    // 尝试从 baseHeaders 获取 Content-Type
    // 注意：大小写不敏感的头部处理
    String? headerContentType;
    for (final MapEntry<String, dynamic> entry in baseHeaders.entries) {
      if (entry.key.toLowerCase() == 'content-type') {
        headerContentType = entry.value as String?;
        break;
      }
    }

    final String contentType = headerContentType ??
        // 对于 POST application/xml,不应依赖 lookupMimeType
        'application/octet-stream'; // 提供一个默认值

    // 构建标准化的头部 Map（全部小写键）
    final Map<String, dynamic> normalizedHeaders = <String, dynamic>{};
    baseHeaders.forEach((String key, dynamic value) {
      final String lowerKey = key.toLowerCase();
      // 浏览器 Fetch/XHR 规范禁止手动设置 Host / Date / Content-Length。
      if (isWeb &&
          (lowerKey == 'content-length' ||
              lowerKey == 'host' ||
              lowerKey == 'date')) {
        return;
      }
      normalizedHeaders[lowerKey] = value;
    });

    // 确保必要的头部存在
    normalizedHeaders['content-type'] = contentType;
    if (contentLength != null && !isWeb) {
      normalizedHeaders['content-length'] = contentLength;
    }
    normalizedHeaders['x-oss-date'] = date;
    // 浏览器 Fetch 规范禁止手动设置 Date 请求头，Web 端仅保留 x-oss-date。
    if (!isWeb) {
      normalizedHeaders['date'] = date;
    }

    // 调用方可能只在 OSSRequestParams 里指定签名版本，不能被方法默认值覆盖。
    final bool effectiveIsV1Signature =
        isV1Signature ?? params?.isV1Signature ?? false;

    // 获取并验证签名策略
    final IOSSSignStrategy? signStrategy =
        _signStrategies[effectiveIsV1Signature];
    if (signStrategy == null) {
      throw StateError(
        '未找到${effectiveIsV1Signature ? 'V1' : 'V4'}签名策略,请确保客户端已正确初始化',
      );
    }

    // 调用签名策略（Web 下不传递 contentLength，避免底层策略写回 Forbidden Header）
    return signStrategy.signHeaders(
      method: method,
      uri: uri,
      bucket: bucket,
      fileKey: normalizedKey,
      headers: normalizedHeaders,
      contentType: contentType,
      contentLength: isWeb ? null : contentLength,
      dateTime: now,
    );
  }

  /// 检查异常是否由时钟偏移导致（`403 RequestTimeTooSkewed`，或 HEAD 403 且 `Date`
  /// 头与当前签名时钟偏差超过 5 分钟）；若开启时钟偏移自愈且偏移量处于 [maxClockOffset]
  /// 合理范围内，则按规范化 endpoint 写入共享校准缓存并返回 `true`。
  bool tryAdjustClockOffsetFromError(Object error) {
    if (!config.enableClockSkewRetry) {
      return false;
    }

    Response<dynamic>? response;
    String? ossErrorCode;
    if (error is OSSException) {
      response = error.response;
      ossErrorCode = error.ossErrorCode;
    } else if (error is DioException) {
      response = error.response;
      ossErrorCode = OSSException.fromDioException(error).ossErrorCode;
    } else {
      return false;
    }

    if (response == null || response.statusCode != 403) {
      return false;
    }

    final String? dateHeader =
        response.headers.value('date') ?? response.headers.value('Date');
    if (dateHeader == null || dateHeader.trim().isEmpty) {
      return false;
    }

    final DateTime? serverTime = DateFormatter.parseHttpDate(dateHeader);
    if (serverTime == null) {
      return false;
    }

    bool isSkewed = ossErrorCode == 'RequestTimeTooSkewed';
    if (!isSkewed) {
      final dynamic data = response.data;
      if (data is String) {
        isSkewed = data.contains('RequestTimeTooSkewed');
      } else if (data is List<int> && data.isNotEmpty) {
        isSkewed = utf8
            .decode(data, allowMalformed: true)
            .contains('RequestTimeTooSkewed');
      }
    }
    if (!isSkewed) {
      final String requestMethod =
          response.requestOptions.method.trim().toUpperCase();
      final bool isHeadWithoutBodyCode = requestMethod == 'HEAD' &&
          (ossErrorCode == null || ossErrorCode.isEmpty);
      if (isHeadWithoutBodyCode &&
          serverTime.difference(currentUtcTime).abs() >
              _headClockSkewThreshold) {
        isSkewed = true;
      }
    }
    if (!isSkewed) {
      return false;
    }

    final Duration candidateOffset =
        serverTime.difference(DateTime.now().toUtc());
    if (candidateOffset.abs() > maxClockOffset) {
      log(
        '忽略超出合理范围(±${maxClockOffset.inDays}天)的 OSS 时钟偏移响应头: '
        '${candidateOffset.inSeconds}s (serverDate: $dateHeader)',
        level: 900,
      );
      return false;
    }

    _saveSharedClockOffset(_clockOffsetCacheKey, candidateOffset);
    log(
      '检测到 OSS 时钟偏移，已自动校准偏移量: '
      '${candidateOffset.inSeconds}s (endpoint: $_clockOffsetCacheKey, serverDate: $dateHeader)',
      level: 800,
    );
    return true;
  }

  /// 执行支持时钟偏移自愈的单次重试包装器。
  ///
  /// 若 [explicitDateTime] 为 `null` 且启用 [OSSConfig.enableClockSkewRetry]，
  /// 在收到时钟偏移导致的 `403` 且响应含有效 `Date` 头时更新共享时钟偏移缓存
  /// 并重新调用 [requestBuilder]（以重新签发请求头）单次重试。
  Future<T> runWithClockSkewRetry<T>(
    Future<T> Function() requestBuilder, {
    DateTime? explicitDateTime,
  }) async {
    if (explicitDateTime != null || !config.enableClockSkewRetry) {
      return requestBuilder();
    }
    try {
      return await requestBuilder();
    } catch (error) {
      if (tryAdjustClockOffsetFromError(error)) {
        return requestBuilder();
      }
      rethrow;
    }
  }
}

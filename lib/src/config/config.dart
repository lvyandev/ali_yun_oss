import 'dart:math';

import 'package:dio/dio.dart';

/// 阿里云OSS配置类
///
/// 用于存储和管理阿里云OSS服务所需的配置信息,包括：
/// - 访问凭证（AccessKey ID和Secret）- 支持动态获取，天然支持STS令牌刷新
/// - 存储空间信息（Bucket和Region）
/// - 网络请求配置（Dio实例和拦截器）
/// - 性能配置（并发数等）
///
/// 认证信息获取方式：
/// - 使用getter函数动态获取认证信息，支持STS令牌自动刷新
/// - 每次签名时都会调用getter函数，确保使用最新的认证信息
/// - 支持静态值和动态值两种模式
class OSSConfig {
  /// 主构造函数（推荐使用）
  ///
  /// 使用getter函数动态获取认证信息，支持STS令牌自动刷新。
  ///
  /// 参数：
  /// - [accessKeyIdProvider] 访问密钥ID获取函数
  /// - [accessKeySecretProvider] 访问密钥Secret获取函数
  /// - [securityTokenProvider] 安全令牌获取函数（可选，用于STS）
  /// - [bucketName] OSS存储空间名称
  /// - [endpoint] OSS服务的访问域名或自定义域名
  /// - [region] OSS服务的地域
  /// - [cname] 是否启用自定义域名（CNAME），默认为false
  /// - [dio] 可选的自定义Dio实例
  /// - [enableLogInterceptor] 是否启用日志拦截器,默认为false
  /// - [interceptors] 可选的自定义拦截器列表
  /// - [maxConcurrency] 分片上传的最大并发数,默认为5
  /// - [enableClockSkewRetry] 遇到 `403 RequestTimeTooSkewed` 时是否根据响应 `Date`
  ///   头自动校准客户端时钟偏移并单次重试，默认为 true
  const OSSConfig({
    required this.accessKeyIdProvider,
    required this.accessKeySecretProvider,
    this.securityTokenProvider,
    required this.bucketName,
    required String endpoint,
    required this.region,
    this.cname = false,
    this.dio,
    this.enableLogInterceptor = false,
    this.interceptors,
    this.maxConcurrency = 5,
    this.enableClockSkewRetry = true,
  })  : _endpoint = endpoint,
        _isStatic = false,
        _staticAccessKeyId = null,
        _staticAccessKeySecret = null,
        _staticSecurityToken = null;

  /// 便捷构造函数（向后兼容静态值）
  ///
  /// 使用静态认证信息创建配置，内部会转换为getter函数形式。
  /// 这个构造函数主要用于向后兼容和简化静态配置的使用。
  ///
  /// 参数：
  /// - [accessKeyId] OSS访问密钥ID
  /// - [accessKeySecret] OSS访问密钥密码
  /// - [securityToken] STS临时安全凭证的安全令牌（可选）
  /// - [bucketName] OSS存储空间名称
  /// - [endpoint] OSS服务的访问域名或自定义域名
  /// - [region] OSS服务的地域
  /// - [cname] 是否启用自定义域名（CNAME），默认为false
  /// - [dio] 可选的自定义Dio实例
  /// - [enableLogInterceptor] 是否启用日志拦截器,默认为false
  /// - [interceptors] 可选的自定义拦截器列表
  /// - [maxConcurrency] 分片上传的最大并发数,默认为5
  /// - [enableClockSkewRetry] 遇到 `403 RequestTimeTooSkewed` 时是否自动校准时钟偏移并重试，默认为 true
  OSSConfig.static({
    required String accessKeyId,
    required String accessKeySecret,
    String? securityToken,
    required this.bucketName,
    required String endpoint,
    required this.region,
    this.cname = false,
    this.dio,
    this.enableLogInterceptor = false,
    this.interceptors,
    this.maxConcurrency = 5,
    this.enableClockSkewRetry = true,
  })  : accessKeyIdProvider = (() => accessKeyId),
        accessKeySecretProvider = (() => accessKeySecret),
        securityTokenProvider =
            securityToken != null ? (() => securityToken) : null,
        _endpoint = endpoint,
        _isStatic = true,
        _staticAccessKeyId = accessKeyId,
        _staticAccessKeySecret = accessKeySecret,
        _staticSecurityToken = securityToken;

  /// 从 JSON 数据创建 OSSConfig 实例
  ///
  /// 这在从配置文件或远程服务加载配置时非常有用。
  /// 注意：此方法创建的是静态配置，不支持动态刷新。
  ///
  /// 参数：
  /// - [json] 包含配置数据的 Map
  ///
  /// 返回一个新的 [OSSConfig] 实例
  factory OSSConfig.fromJson(Map<String, dynamic> json) {
    String requireNonEmptyString(String key) {
      if (!json.containsKey(key) || json[key] == null) {
        throw ArgumentError.value(
          json[key],
          key,
          'OSSConfig.fromJson 缺少必填字段: $key',
        );
      }
      final dynamic value = json[key];
      if (value is! String || value.trim().isEmpty) {
        throw ArgumentError.value(
          value,
          key,
          'OSSConfig.fromJson 字段 $key 必须为非空字符串',
        );
      }
      return value;
    }

    String? optionalString(String key) {
      final dynamic value = json[key];
      if (value == null) {
        return null;
      }
      if (value is! String) {
        throw ArgumentError.value(
          value,
          key,
          'OSSConfig.fromJson 字段 $key 必须为字符串或 null',
        );
      }
      return value;
    }

    bool optionalBool(String key, {required bool defaultValue}) {
      final dynamic value = json[key];
      if (value == null) {
        return defaultValue;
      }
      if (value is! bool) {
        throw ArgumentError.value(
          value,
          key,
          'OSSConfig.fromJson 字段 $key 必须为布尔值',
        );
      }
      return value;
    }

    int optionalPositiveInt(String key, {required int defaultValue}) {
      final dynamic value = json[key];
      if (value == null) {
        return defaultValue;
      }
      if (value is! int || value < 1) {
        throw ArgumentError.value(
          value,
          key,
          'OSSConfig.fromJson 字段 $key 必须为大于等于 1 的整数',
        );
      }
      return value;
    }

    final String endpoint = requireNonEmptyString('endpoint');
    if (normalizeEndpoint(endpoint).isEmpty) {
      throw ArgumentError.value(
        endpoint,
        'endpoint',
        'OSSConfig.fromJson 字段 endpoint 规范化后不能为空',
      );
    }

    return OSSConfig.static(
      accessKeyId: requireNonEmptyString('accessKeyId'),
      accessKeySecret: requireNonEmptyString('accessKeySecret'),
      bucketName: requireNonEmptyString('bucketName'),
      endpoint: endpoint,
      region: requireNonEmptyString('region'),
      securityToken: optionalString('securityToken'),
      cname: optionalBool('cname', defaultValue: false),
      enableLogInterceptor: optionalBool(
        'enableLogInterceptor',
        defaultValue: false,
      ),
      maxConcurrency: optionalPositiveInt('maxConcurrency', defaultValue: 5),
      enableClockSkewRetry: optionalBool(
        'enableClockSkewRetry',
        defaultValue: true,
      ),
    );
  }

  /// 规范化 Endpoint，剥离意外携带的 `http://`/`https://` 协议前缀与尾部 `/`
  static String normalizeEndpoint(String endpoint) {
    String normalized = endpoint.trim();
    final String lower = normalized.toLowerCase();
    if (lower.startsWith('https://')) {
      normalized = normalized.substring(8);
    } else if (lower.startsWith('http://')) {
      normalized = normalized.substring(7);
    }
    while (normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized;
  }

  /// 原始传入的 endpoint，读取 [endpoint] 时自动去除协议前缀
  final String _endpoint;

  /// 标记是否为静态配置，避免在 `==` / `hashCode` 中调用动态 STS provider
  final bool _isStatic;
  final String? _staticAccessKeyId;
  final String? _staticAccessKeySecret;
  final String? _staticSecurityToken;

  /// 访问密钥ID获取函数
  ///
  /// 每次需要访问密钥ID时都会调用此函数，支持动态获取最新值
  final String Function() accessKeyIdProvider;

  /// 访问密钥Secret获取函数
  ///
  /// 每次需要访问密钥Secret时都会调用此函数，支持动态获取最新值
  final String Function() accessKeySecretProvider;

  /// 安全令牌获取函数（可选，用于STS）
  ///
  /// 每次需要安全令牌时都会调用此函数，支持动态获取最新值
  /// 如果为null，表示不使用STS临时凭证
  final String? Function()? securityTokenProvider;

  /// 当前有效的访问密钥ID
  ///
  /// 通过调用accessKeyIdProvider获取最新值
  String get accessKeyId => accessKeyIdProvider();

  /// 当前有效的访问密钥Secret
  ///
  /// 通过调用accessKeySecretProvider获取最新值
  String get accessKeySecret => accessKeySecretProvider();

  /// 当前有效的安全令牌
  ///
  /// 通过调用securityTokenProvider获取最新值，如果provider为null则返回null
  String? get securityToken => securityTokenProvider?.call();

  /// OSS存储空间名称
  ///
  /// Bucket是OSS上的命名空间,也是计费、权限控制、日志记录等高级功能的管理实体
  final String bucketName;

  /// 自定义的Dio实例,用于网络请求
  ///
  /// 如果不提供,将使用默认配置创建新的实例
  /// 如果提供自定义实例,请确保配置了合适的超时时间和重试策略
  final Dio? dio;

  /// 是否开启默认的日志拦截器
  ///
  /// 开启后将打印请求和响应的详细日志,便于调试
  /// 建议在生产环境中关闭以提高性能
  final bool enableLogInterceptor;

  /// OSS服务的访问域名
  ///
  /// 完整的Endpoint地址,例如：
  /// - 公网：'oss-cn-hangzhou.aliyuncs.com'
  /// - VPC网络：'oss-cn-hangzhou-internal.aliyuncs.com'
  /// - 自定义域名：'img.example.com'（需要设置cname=true）
  ///
  /// 若构造时误传入 `http://` 或 `https://` 前缀，将自动去除协议前缀和尾部 `/`。
  String get endpoint => normalizeEndpoint(_endpoint);

  /// 是否启用自定义域名（CNAME）
  ///
  /// 当设置为true时，endpoint将被视为自定义域名，直接用于构建请求URL。
  /// 当设置为false时（默认），endpoint将与bucketName组合构建标准OSS域名。
  ///
  /// 使用自定义域名的前提条件：
  /// - 已在阿里云OSS控制台绑定自定义域名到指定Bucket
  /// - 已添加CNAME记录将自定义域名指向OSS域名
  ///
  /// 注意事项：
  /// - 使用自定义域名时，无法使用listBuckets等Bucket级别的操作
  /// - 自定义域名已绑定到特定Bucket，因此只能访问该Bucket的资源
  final bool cname;

  /// 自定义的请求拦截器列表
  ///
  /// 可以添加自定义的Dio拦截器来实现：
  /// - 请求/响应日志
  /// - 认证信息注入
  /// - 错误处理
  /// - 请求重试等功能
  final List<Interceptor>? interceptors;

  /// 分片上传时的最大并发数
  ///
  /// 控制分片上传时同时进行上传的最大分片数量：
  /// - 默认值：5
  /// - 最小值：1（串行上传）
  /// - 最大值：10
  ///
  /// 建议：
  /// - 移动设备：使用较小值（3-5）避免资源占用过多
  /// - 服务器：可适当提高（5-10）以提升上传速度
  /// - 弱网环境：建议降低并发数（1-3）减少上传失败概率
  final int maxConcurrency;

  /// OSS服务的地域
  ///
  /// 地域表示OSS的数据中心所在物理位置
  /// 例如：'cn-hangzhou'、'cn-beijing'等
  final String region;

  /// 遇到 OSS `403 RequestTimeTooSkewed` 时是否根据响应 `Date` 头自动校准时钟偏移并单次重试
  final bool enableClockSkewRetry;

  /// 将配置转换为 JSON 格式
  ///
  /// 出于安全考虑，默认（[includeSecrets] 为 `false`）会对敏感凭据做脱敏处理，
  /// 将 `accessKeySecret` 与非空 `securityToken` 替换为 `'***'`，防止日志或配置转储泄漏密钥。
  /// 当明确需要完整凭据用于持久化或 [OSSConfig.fromJson] 往返时，请显式传入
  /// `includeSecrets: true`。
  ///
  /// 返回一个包含配置数据的 Map
  Map<String, dynamic> toJson({bool includeSecrets = false}) {
    final String? token = securityToken;
    final Map<String, dynamic> json = <String, dynamic>{
      'accessKeyId': accessKeyId,
      'accessKeySecret': includeSecrets ? accessKeySecret : '***',
      'bucketName': bucketName,
      'endpoint': endpoint,
      'region': region,
      'cname': cname,
      'enableLogInterceptor': enableLogInterceptor,
      'maxConcurrency': maxConcurrency,
      'enableClockSkewRetry': enableClockSkewRetry,
    };

    // 只有当 securityToken 不为 null 时才添加到 JSON 中
    if (token != null) {
      json['securityToken'] = includeSecrets ? token : '***';
    }

    return json;
  }

  /// 创建一个用于测试的默认配置
  ///
  /// 这在开发和测试时非常有用,可以快速创建一个带有默认值的配置对象。
  /// 注意：这个方法仅用于测试目的,不应在生产环境中使用。
  ///
  /// 参数：
  /// - [accessKeyId] 可选的 AccessKey ID,默认为 'test_key_id'
  /// - [accessKeySecret] 可选的 AccessKey Secret,默认为 'test_key_secret'
  /// - [bucketName] 可选的存储空间名称,默认为 'test-bucket'
  /// - [endpoint] 可选的端点,默认为 'oss-cn-hangzhou.aliyuncs.com'
  /// - [region] 可选的区域,默认为 'cn-hangzhou'
  /// - [cname] 是否启用自定义域名,默认为 false
  ///
  /// 返回一个新的 [OSSConfig] 实例,包含默认值或提供的值
  static OSSConfig forTest({
    String accessKeyId = 'test_key_id',
    String accessKeySecret = 'test_key_secret',
    String bucketName = 'test-bucket',
    String endpoint = 'oss-cn-hangzhou.aliyuncs.com',
    String region = 'cn-hangzhou',
    String? securityToken,
    bool cname = false,
    bool enableClockSkewRetry = true,
  }) {
    return OSSConfig.static(
      accessKeyId: accessKeyId,
      accessKeySecret: accessKeySecret,
      bucketName: bucketName,
      endpoint: endpoint,
      region: region,
      securityToken: securityToken,
      cname: cname,
      maxConcurrency: 3,
      enableClockSkewRetry: enableClockSkewRetry,
    );
  }

  /// 创建当前配置的副本,并可选择性地覆盖某些属性
  ///
  /// 这在需要修改配置的某些部分而保持其他部分不变时非常有用。
  /// 对动态 STS 配置调用时，会完整保留原有的动态 provider 闭包而不会提前冻结凭据。
  ///
  /// 参数：
  /// - [accessKeyId] 新的静态 AccessKey ID（传入时覆盖原 ID provider）
  /// - [accessKeySecret] 新的静态 AccessKey Secret（传入时覆盖原 Secret provider）
  /// - [bucketName] 新的存储空间名称
  /// - [endpoint] 新的端点
  /// - [region] 新的区域
  /// - [securityToken] 新的静态安全令牌（传入时覆盖原 Token provider）
  /// - [accessKeyIdProvider] 新的动态 AccessKey ID 获取函数
  /// - [accessKeySecretProvider] 新的动态 AccessKey Secret 获取函数
  /// - [securityTokenProvider] 新的动态安全令牌获取函数
  /// - [cname] 是否启用自定义域名
  /// - [dio] 新的 Dio 实例
  /// - [enableLogInterceptor] 是否启用日志拦截器
  /// - [interceptors] 新的拦截器列表
  /// - [maxConcurrency] 新的最大并发数
  ///
  /// 返回一个新的 [OSSConfig] 实例,包含更新后的属性
  OSSConfig copyWith({
    String? accessKeyId,
    String? accessKeySecret,
    String? bucketName,
    String? endpoint,
    String? region,
    String? securityToken,
    String Function()? accessKeyIdProvider,
    String Function()? accessKeySecretProvider,
    String? Function()? securityTokenProvider,
    bool? cname,
    Dio? dio,
    bool? enableLogInterceptor,
    List<Interceptor>? interceptors,
    int? maxConcurrency,
    bool? enableClockSkewRetry,
  }) {
    final bool hasProviderOverride = accessKeyIdProvider != null ||
        accessKeySecretProvider != null ||
        securityTokenProvider != null;

    if (_isStatic && !hasProviderOverride) {
      return OSSConfig.static(
        accessKeyId: accessKeyId ?? _staticAccessKeyId!,
        accessKeySecret: accessKeySecret ?? _staticAccessKeySecret!,
        bucketName: bucketName ?? this.bucketName,
        endpoint: endpoint ?? _endpoint,
        region: region ?? this.region,
        securityToken: securityToken ?? _staticSecurityToken,
        cname: cname ?? this.cname,
        dio: dio ?? this.dio,
        enableLogInterceptor:
            enableLogInterceptor ?? this.enableLogInterceptor,
        interceptors: interceptors ?? this.interceptors,
        maxConcurrency: maxConcurrency ?? this.maxConcurrency,
        enableClockSkewRetry:
            enableClockSkewRetry ?? this.enableClockSkewRetry,
      );
    }

    return OSSConfig(
      accessKeyIdProvider: accessKeyIdProvider ??
          (accessKeyId != null ? () => accessKeyId : this.accessKeyIdProvider),
      accessKeySecretProvider: accessKeySecretProvider ??
          (accessKeySecret != null
              ? () => accessKeySecret
              : this.accessKeySecretProvider),
      securityTokenProvider: securityTokenProvider ??
          (securityToken != null
              ? () => securityToken
              : this.securityTokenProvider),
      bucketName: bucketName ?? this.bucketName,
      endpoint: endpoint ?? _endpoint,
      region: region ?? this.region,
      cname: cname ?? this.cname,
      dio: dio ?? this.dio,
      enableLogInterceptor: enableLogInterceptor ?? this.enableLogInterceptor,
      interceptors: interceptors ?? this.interceptors,
      maxConcurrency: maxConcurrency ?? this.maxConcurrency,
      enableClockSkewRetry: enableClockSkewRetry ?? this.enableClockSkewRetry,
    );
  }

  @override
  String toString() {
    String maskPrefix(String value) =>
        value.substring(0, min(3, value.length));

    String safeMask(String? Function() getter) {
      try {
        final String? value = getter();
        if (value == null) {
          return '';
        }
        return '${maskPrefix(value)}***';
      } catch (_) {
        return '<unavailable>';
      }
    }

    final String maskedAccessKeyId = _isStatic
        ? '${maskPrefix(_staticAccessKeyId!)}***'
        : safeMask(accessKeyIdProvider);
    final String maskedAccessKeySecret = _isStatic
        ? '${maskPrefix(_staticAccessKeySecret!)}***'
        : safeMask(accessKeySecretProvider);

    String securityTokenStr = '';
    if (_isStatic) {
      if (_staticSecurityToken != null) {
        securityTokenStr =
            'securityToken: ${maskPrefix(_staticSecurityToken!)}***, ';
      }
    } else if (securityTokenProvider != null) {
      final String maskedToken = safeMask(securityTokenProvider!);
      if (maskedToken.isNotEmpty) {
        securityTokenStr = 'securityToken: $maskedToken, ';
      }
    }

    return 'OSSConfig(accessKeyId: $maskedAccessKeyId, '
        'accessKeySecret: $maskedAccessKeySecret, '
        'bucketName: $bucketName, '
        'endpoint: $endpoint, '
        'region: $region, '
        'cname: $cname, '
        '$securityTokenStr'
        'enableLogInterceptor: $enableLogInterceptor, '
        'maxConcurrency: $maxConcurrency, '
        'enableClockSkewRetry: $enableClockSkewRetry)';
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }

    if (other is! OSSConfig) {
      return false;
    }

    if (other.bucketName != bucketName ||
        other.endpoint != endpoint ||
        other.region != region ||
        other.cname != cname ||
        other.enableLogInterceptor != enableLogInterceptor ||
        other.maxConcurrency != maxConcurrency ||
        other.enableClockSkewRetry != enableClockSkewRetry) {
      return false;
    }

    if (_isStatic && other._isStatic) {
      return other._staticAccessKeyId == _staticAccessKeyId &&
          other._staticAccessKeySecret == _staticAccessKeySecret &&
          other._staticSecurityToken == _staticSecurityToken;
    }

    // 动态 STS 配置仅比较 provider 引用，绝不触发 closure 调用、副作用或异常
    return other._isStatic == _isStatic &&
        other.accessKeyIdProvider == accessKeyIdProvider &&
        other.accessKeySecretProvider == accessKeySecretProvider &&
        other.securityTokenProvider == securityTokenProvider;
    // 注意：我们不比较 dio 和 interceptors,因为它们可能包含不可比较的对象
  }

  @override
  int get hashCode {
    if (_isStatic) {
      return Object.hash(
        _isStatic,
        _staticAccessKeyId,
        _staticAccessKeySecret,
        _staticSecurityToken,
        bucketName,
        endpoint,
        region,
        cname,
        enableLogInterceptor,
        maxConcurrency,
        enableClockSkewRetry,
      );
    }
    return Object.hash(
      _isStatic,
      accessKeyIdProvider,
      accessKeySecretProvider,
      securityTokenProvider,
      bucketName,
      endpoint,
      region,
      cname,
      enableLogInterceptor,
      maxConcurrency,
      enableClockSkewRetry,
    );
  }
}

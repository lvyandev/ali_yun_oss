import 'package:dio/dio.dart';

/// OSS 专用的日志拦截器
///
/// 该拦截器旨在提供更适合 OSS 场景的日志记录功能。
/// 主要特性包括：
/// - **优化二进制数据打印**：对于请求体或响应体中的二进制数据（`List<int>`）,仅打印其字节长度,避免控制台输出大量无意义内容。
/// - **敏感请求头自动屏蔽**：自动识别并屏蔽常见的敏感请求头（如 'Authorization'）,防止敏感信息泄露。支持自定义需要屏蔽的请求头列表。
/// - **日志截断**：对于过长的字符串日志（请求/响应体）,进行截断处理,并显示原始长度,保持日志简洁性。
/// - **灵活的日志控制**：可以通过构造函数参数控制请求、响应、头信息、体信息以及错误信息的打印开关。
/// - **自定义日志输出**：允许传入自定义的日志打印函数。
class OSSLogInterceptor extends Interceptor {
  /// 构造函数
  ///
  /// [request] 是否打印请求信息 (默认: true)
  /// [requestHeader] 是否打印请求头 (默认: true)
  /// [requestBody] 是否打印请求体 (默认: false)
  /// [responseHeader] 是否打印响应头 (默认: true)
  /// [responseBody] 是否打印响应体 (默认: false)
  /// [error] 是否打印错误信息 (默认: true)
  /// [logPrint] 日志打印函数 (默认: print)
  /// [sensitiveHeaders] 需要屏蔽的敏感请求头列表。这些请求头的值将在日志中显示为 '*** MASKED ***'。比较时会忽略大小写。(默认: ['Authorization', 'Proxy-Authorization'])
  /// [maxLogLength] 字符串日志的最大打印长度。超过此长度的字符串将被截断。(默认: 500)
  const OSSLogInterceptor({
    this.request = true,
    this.requestHeader = true,
    this.requestBody = false,
    this.responseHeader = true,
    this.responseBody = false,
    this.error = true,
    this.logPrint = print,
    this.sensitiveHeaders = const <String>[
      'Authorization',
      'Proxy-Authorization',
      'x-oss-security-token',
    ],
    this.maxLogLength = 4000,
    this.groupPrint = true,
  });

  static const Set<String> _sensitiveQueryKeys = <String>{
    'x-oss-security-token',
    'security-token',
    'signature',
    'x-oss-signature',
    'ossaccesskeyid',
    'x-oss-credential',
  };

  static final RegExp _sensitiveQueryParamPattern = RegExp(
    r'([?&])(x-oss-security-token|security-token|x-oss-signature|signature|ossaccesskeyid|x-oss-credential)=([^&\s\)\]\}>",\x27]*)',
    caseSensitive: false,
  );

  static final RegExp _sensitiveHeaderLinePattern = RegExp(
    r'''\b(authorization|proxy-authorization|x-oss-security-token)["']?\s*:\s*([^\r\n,;\}\]]+)''',
    caseSensitive: false,
  );

  /// 对错误文本/日志中可能内嵌的预签名查询参数与敏感头做脱敏处理。
  static String sanitizeText(String text) {
    if (text.isEmpty) {
      return text;
    }
    final String querySanitized = text.replaceAllMapped(
      _sensitiveQueryParamPattern,
      (Match match) => '${match.group(1)}${match.group(2)}=***MASKED***',
    );
    return querySanitized.replaceAllMapped(
      _sensitiveHeaderLinePattern,
      (Match match) => '${match.group(1)}: *** MASKED ***',
    );
  }

  /// 对带预签名或 STS 凭据参数的 URI 做脱敏处理，防止签名/令牌落入日志。
  static Uri sanitizeUri(Uri uri) {
    if (uri.queryParametersAll.isEmpty) {
      return uri;
    }
    bool changed = false;
    final Map<String, List<String>> redacted = <String, List<String>>{};
    uri.queryParametersAll.forEach((String key, List<String> values) {
      if (_sensitiveQueryKeys.contains(key.toLowerCase())) {
        changed = true;
        redacted[key] = const <String>['***MASKED***'];
      } else {
        redacted[key] = values;
      }
    });
    if (!changed) {
      return uri;
    }
    return uri.replace(
      queryParameters: redacted.map(
        (String k, List<String> v) => MapEntry<String, dynamic>(
          k,
          v.length == 1 ? v.first : v,
        ),
      ),
    );
  }

  /// 是否打印请求信息
  final bool request;

  /// 是否打印请求头
  final bool requestHeader;

  /// 是否打印请求体
  final bool requestBody;

  /// 是否打印响应体
  final bool responseBody;

  /// 是否打印响应头
  final bool responseHeader;

  /// 是否打印错误信息
  final bool error;

  /// 日志打印函数
  final void Function(Object object) logPrint;

  /// 需要屏蔽的敏感请求头列表
  final List<String> sensitiveHeaders;

  /// 字符串日志的最大打印长度
  final int maxLogLength;

  /// 是否将一次请求/响应/错误聚合为单条日志打印
  final bool groupPrint;

  /// 拦截请求
  ///
  /// 在请求发送前被调用,打印请求相关信息。
  ///
  /// [options] 请求配置信息
  /// [handler] 请求拦截处理器
  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    if (groupPrint) {
      final StringBuffer buf = StringBuffer();
      buf.writeln('*** OSS Request ***');
      buf.writeln(_kvLine('uri', sanitizeUri(options.uri)));

      if (request) {
        buf.writeln(_kvLine('method', options.method));
        buf.writeln(_kvLine('responseType', options.responseType.toString()));
      }

      if (requestHeader) {
        buf.writeln('headers:');
        options.headers.forEach((String key, dynamic v) {
          buf.writeln(_kvLine(' $key', v));
        });
      }

      if (requestBody && options.data != null) {
        buf.writeln('data:');
        buf.writeln(_formatData(options.data));
      }

      logPrint(buf.toString());
    } else {
      // 兼容旧行为：逐行打印
      logPrint('*** OSS Request ***');
      _printKV('uri', sanitizeUri(options.uri));
      if (request) {
        _printKV('method', options.method);
        _printKV('responseType', options.responseType.toString());
      }
      if (requestHeader) {
        logPrint('headers:');
        options.headers.forEach((String key, dynamic v) {
          _printKV(' $key', v);
        });
      }
      if (requestBody && options.data != null) {
        logPrint('data:');
        _printData(options.data);
      }
      logPrint('');
    }
    handler.next(options);
  }

  /// 拦截响应
  ///
  /// 在接收到响应后被调用,打印响应相关信息。
  ///
  /// [response] 响应对象
  /// [handler] 响应拦截处理器
  @override
  void onResponse(Response<dynamic> response, ResponseInterceptorHandler handler) {
    if (groupPrint) {
      final StringBuffer buf = StringBuffer();
      buf.writeln('*** OSS Response ***');
      buf.writeln(_kvLine('uri', sanitizeUri(response.requestOptions.uri)));
      if (responseHeader) {
        buf.writeln(_kvLine('statusCode', response.statusCode));
        if (response.isRedirect == true) {
          buf.writeln(_kvLine('redirect', sanitizeUri(response.realUri)));
        }
        buf.writeln('headers:');
        response.headers.forEach((String key, List<String> v) {
          buf.writeln(_kvLine(' $key', v.join('\r\n\t')));
        });
      }
      if (responseBody) {
        buf.writeln('Response Data:');
        buf.writeln(_formatData(response.data));
      }
      logPrint(buf.toString());
    } else {
      logPrint('*** OSS Response ***');
      _printResponse(response);
    }
    handler.next(response);
  }

  /// 拦截错误
  ///
  /// 在请求发生错误时被调用,打印错误信息。
  ///
  /// [err] Dio 异常对象
  /// [handler] 错误拦截处理器
  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    if (error) {
      final String sanitizedError = sanitizeText(err.toString());
      if (groupPrint) {
        final StringBuffer buf = StringBuffer();
        buf.writeln('*** OSS Error ***');
        buf.writeln(_kvLine('uri', sanitizeUri(err.requestOptions.uri)));
        buf.writeln(sanitizedError);
        final Response<dynamic>? resp = err.response;
        if (resp != null) {
          buf.writeln('--- Response Snapshot ---');
          buf.writeln(_kvLine('uri', sanitizeUri(resp.requestOptions.uri)));
          if (responseHeader) {
            buf.writeln(_kvLine('statusCode', resp.statusCode));
            if (resp.isRedirect == true) {
              buf.writeln(_kvLine('redirect', sanitizeUri(resp.realUri)));
            }
            buf.writeln('headers:');
            resp.headers.forEach((String key, List<String> v) {
              buf.writeln(_kvLine(' $key', v.join('\r\n\t')));
            });
          }
          if (responseBody) {
            buf.writeln('Response Data:');
            buf.writeln(sanitizeText(_formatData(resp.data)));
          }
        }
        logPrint(buf.toString());
      } else {
        logPrint('*** OSS Error ***:');
        logPrint('uri: ${sanitizeUri(err.requestOptions.uri)}');
        logPrint(sanitizedError);
        if (err.response != null) {
          _printResponse(err.response!, sanitizeBody: true);
        }
        logPrint('');
      }
    }
    handler.next(err);
  }

  /// 打印响应的详细信息
  ///
  /// [response] Dio 响应对象
  void _printResponse(
    Response<dynamic> response, {
    bool sanitizeBody = false,
  }) {
    _printKV('uri', sanitizeUri(response.requestOptions.uri));
    if (responseHeader) {
      _printKV('statusCode', response.statusCode);
      if (response.isRedirect == true) {
        _printKV('redirect', sanitizeUri(response.realUri));
      }

      logPrint('headers:');
      response.headers.forEach((String key, List<String> v) {
        // _printKV handles sensitive header masking
        _printKV(' $key', v.join('\r\n\t'));
      });
    }
    if (responseBody) {
      logPrint('Response Data:');
      if (sanitizeBody) {
        logPrint(sanitizeText(_formatData(response.data)));
      } else {
        _printData(response.data);
      }
    }
    logPrint('');
  }

  /// 打印键值对,处理敏感信息屏蔽
  ///
  /// [key] 键
  /// [v] 值
  void _printKV(String key, Object? v) {
    // 统一转换为小写并移除前后空格以进行不区分大小写的比较
    final String lowerCaseKey = key.trim().toLowerCase();
    final bool isSensitive = sensitiveHeaders.any(
      (String sensitiveHeader) => sensitiveHeader.toLowerCase() == lowerCaseKey,
    );

    if (isSensitive) {
      logPrint('$key: *** MASKED ***');
    } else {
      logPrint('$key: $v');
    }
  }

  /// 生成键值对行（不直接打印，便于分组输出）
  String _kvLine(String key, Object? v) {
    final String lowerCaseKey = key.trim().toLowerCase();
    final bool isSensitive = sensitiveHeaders.any(
      (String sensitiveHeader) => sensitiveHeader.toLowerCase() == lowerCaseKey,
    );
    return isSensitive ? '$key: *** MASKED ***' : '$key: $v';
  }

  /// 打印请求或响应体数据
  ///
  /// 根据数据类型进行不同的处理：
  /// - `List<int>`: 打印字节长度。
  /// - `Map`: 如果条目过多,则截断打印。
  /// - `String`: 如果超过 `maxLogLength` 则截断打印。
  /// - 其他类型: 调用 `toString()` 打印。
  ///
  /// [data] 请求或响应体数据
  void _printData(dynamic data) {
    const int maxMapEntries = 10; // Maximum map entries to print
    if (data is List<int>) {
      // 二进制数据,只打印长度信息
      logPrint('File data: ${data.length} bytes');
    } else if (data is Map) {
      // Map 数据,如果过长则截断
      if (data.length > maxMapEntries) {
        logPrint(
          'Map data: {${data.keys.take(maxMapEntries).map((dynamic key) => '$key: ${data[key]}').join(', ')}, ...} (being cut down, total: ${data.length} entries)',
        );
      } else {
        logPrint(data.toString());
      }
    } else if (data is String) {
      // 字符串数据,如果过长则截断
      if (data.length > maxLogLength) {
        logPrint(
          '${data.substring(0, maxLogLength)}... (being cut down, total: ${data.length})',
        );
      } else {
        logPrint(data);
      }
    } else {
      // 其他类型数据
      logPrint(data.toString());
  }
  }

  /// 将数据格式化为字符串（供分组输出使用）
  String _formatData(dynamic data) {
    const int maxMapEntries = 10;
    if (data is List<int>) {
      return 'File data: ${data.length} bytes';
    } else if (data is Map) {
      if (data.length > maxMapEntries) {
        return 'Map data: {${data.keys.take(maxMapEntries).map((dynamic key) => '$key: ${data[key]}').join(', ')}, ...} (being cut down, total: ${data.length} entries)';
      }
      return data.toString();
    } else if (data is String) {
      if (data.length > maxLogLength) {
        return '${data.substring(0, maxLogLength)}... (being cut down, total: ${data.length})';
      }
      return data;
    } else {
      return data.toString();
    }
  }
}

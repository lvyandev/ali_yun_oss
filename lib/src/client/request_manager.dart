import 'dart:developer';

import 'package:dio/dio.dart';

/// OSS请求管理器
///
/// 负责管理阿里云OSS请求的取消令牌（CancelToken）,提供了创建、获取、取消和清理令牌的功能。
/// 该类与 OSSRequestHandler 密切协作,实现了请求的生命周期管理和取消控制。
///
/// 主要功能：
/// - 为每个请求创建和管理唯一的取消令牌
/// - 支持根据请求键（通常是文件键）取消特定请求
/// - 支持取消所有正在进行的请求
/// - 自动管理令牌资源,避免内存泄漏
class OSSRequestManager {

  /// 默认构造函数
  ///
  /// 创建一个新的 OSS 请求管理器实例
  OSSRequestManager();

  /// 存储请求键与对应并发请求取消令牌集合的映射关系。
  ///
  /// 同一 `fileKey` 可能并发触发多个请求（如并发下载、元数据探测等），
  /// 按集合追踪可避免后发请求覆盖或先完成请求误删在途请求的取消令牌。
  final Map<String, Set<CancelToken>> _tokens = <String, Set<CancelToken>>{};

  /// 请求ID计数器,用于生成唯一的请求ID
  int _requestId = 0;

  /// 生成唯一请求ID
  ///
  /// 使用递增的计数器生成唯一的请求标识符,格式为 'request_X',其中 X 是递增的整数。
  /// 这确保了在应用生命周期内每个自动生成的请求ID都是唯一的。
  ///
  /// 返回一个新的唯一请求ID字符串
  String _generateRequestId() => 'request_${_requestId++}';

  /// 为指定键创建并注册一个新的 CancelToken。
  ///
  /// 每次调用均返回独立的新令牌并登记到该键的活跃集合中，同时清理已取消的旧令牌，
  /// 避免同键并发请求互相覆盖或继承已取消状态。
  ///
  /// 参数：
  /// - [key] 可选的请求键,可以是文件键或其他唯一标识。如果为 null,将自动生成一个唯一的请求ID
  ///
  /// 返回与指定键关联的新 [CancelToken] 实例
  CancelToken getToken([String? key]) {
    final String requestKey = key ?? _generateRequestId();
    final Set<CancelToken> tokenSet = _tokens.putIfAbsent(
      requestKey,
      () => <CancelToken>{},
    );
    tokenSet.removeWhere((CancelToken token) => token.isCancelled);
    final CancelToken fresh = CancelToken();
    tokenSet.add(fresh);
    return fresh;
  }

  /// 取消指定请求
  ///
  /// 根据提供的键取消该键下所有进行中的请求,并从管理器中移除对应令牌集合。
  /// 如果指定的键不存在或均已被取消,则不执行任何操作。
  ///
  /// 参数：
  /// - [key] 要取消的请求的唯一键,通常是文件键或请求ID
  ///
  /// 注意：该方法不会抛出异常,即使指定的键不存在
  void cancelRequest(String key) {
    final Set<CancelToken>? tokenSet = _tokens.remove(key);
    if (tokenSet == null || tokenSet.isEmpty) {
      return;
    }

    for (final CancelToken token in List<CancelToken>.from(tokenSet)) {
      if (!token.isCancelled) {
        token.cancel('Request cancelled by user');
      }
    }
  }

  /// 移除Token
  ///
  /// 从管理器中移除指定键的取消令牌,而不取消请求。
  /// 这通常在请求完成或失败后调用,以清理资源。
  ///
  /// 若提供了 [token]，仅移除该特定请求的令牌，不影响同键下其他仍在进行的并发请求；
  /// 若 [token] 为 null，则移除该键下的全部令牌映射。
  ///
  /// 参数：
  /// - [key] 要移除的取消令牌的唯一键
  /// - [token] 可选，仅移除指定的单个令牌实例
  void removeToken(String key, [CancelToken? token]) {
    if (token == null) {
      _tokens.remove(key);
      return;
    }
    final Set<CancelToken>? tokenSet = _tokens[key];
    if (tokenSet == null) {
      return;
    }
    tokenSet.remove(token);
    tokenSet.removeWhere((CancelToken existing) => existing.isCancelled);
    if (tokenSet.isEmpty) {
      _tokens.remove(key);
    }
  }

  /// 取消所有请求
  ///
  /// 取消所有当前管理的请求,并清空令牌存储。
  /// 这在需要快速取消所有进行中的请求时非常有用,例如在应用退出或用户取消所有操作时。
  ///
  /// 该方法会：
  /// 1. 遍历所有已注册的取消令牌
  /// 2. 取消所有未被取消的请求
  /// 3. 清空令牌存储,释放资源
  ///
  /// 注意：该方法不会抛出异常,即使取消过程中出现问题
  void cancelAll() {
    try {
      // 首先创建一份令牌的副本,避免在遍历过程中修改集合
      final List<CancelToken> tokensToCancel = <CancelToken>[
        for (final Set<CancelToken> tokenSet in _tokens.values) ...tokenSet,
      ];

      // 取消所有未被取消的请求
      for (final CancelToken token in tokensToCancel) {
        if (!token.isCancelled) {
          token.cancel('All requests cancelled');
        }
      }
    } catch (e) {
      // 捕获并记录取消过程中的错误,但不中断清理过程
      log('Error during cancelAll: $e', level: 1000);
    } finally {
      // 无论取消是否成功,都清空令牌存储
      _tokens.clear();
    }
  }

  /// 获取当前活跃的请求数量
  ///
  /// 返回当前管理的未取消请求的数量。
  /// 这对于监控和调试很有用,可以帮助跟踪活跃的请求数量。
  ///
  /// 返回当前活跃（未取消）的请求数量
  int getActiveRequestCount() {
    int count = 0;
    for (final Set<CancelToken> tokenSet in _tokens.values) {
      for (final CancelToken token in tokenSet) {
        if (!token.isCancelled) {
          count++;
        }
      }
    }
    return count;
  }

  /// 获取所有活跃请求的键
  ///
  /// 返回当前所有活跃（未取消）请求的键的列表。
  /// 这对于调试和日志记录很有用。
  ///
  /// 返回当前活跃请求的键的列表
  List<String> getActiveRequestKeys() {
    return _tokens.entries
        .where(
          (MapEntry<String, Set<CancelToken>> entry) =>
              entry.value.any((CancelToken token) => !token.isCancelled),
        )
        .map((MapEntry<String, Set<CancelToken>> entry) => entry.key)
        .toList();
  }

  /// 检查指定请求是否活跃
  ///
  /// 检查指定键的请求是否存在且未被取消。
  /// 这对于在发起新请求前检查相同请求是否已在进行中很有用。
  ///
  /// 参数：
  /// - [key] 要检查的请求的唯一键
  ///
  /// 返回布尔值,表示请求是否活跃
  bool isRequestActive(String key) {
    final Set<CancelToken>? tokenSet = _tokens[key];
    return tokenSet != null &&
        tokenSet.any((CancelToken token) => !token.isCancelled);
  }
}

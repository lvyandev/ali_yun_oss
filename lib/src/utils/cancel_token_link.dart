import 'package:dio/dio.dart';

/// 基于 [Expando] 的父 [CancelToken] 共享取消转发器，防止复用同一个父令牌时
/// `whenCancel.then(...)` 无限累积子令牌或响应流闭包。
class _ParentCancelRelay {
  _ParentCancelRelay(CancelToken parentToken) {
    parentToken.whenCancel.then((DioException cancelError) {
      final List<void Function(DioException)> snapshot =
          List<void Function(DioException)>.from(_listeners);
      _listeners.clear();
      for (final void Function(DioException) listener in snapshot) {
        listener(cancelError);
      }
    });
  }

  final Set<void Function(DioException)> _listeners =
      <void Function(DioException)>{};

  void add(void Function(DioException) listener) {
    _listeners.add(listener);
  }

  void remove(void Function(DioException) listener) {
    _listeners.remove(listener);
  }

  int get listenerCount => _listeners.length;
}

/// 可解绑的 [CancelToken] 监听句柄。
///
/// 每个父 [CancelToken] 仅通过 [Expando] 注册一次 `whenCancel` 回调，请求结束或
/// 流关闭时调用 [dispose] 即可立即移除监听器并释放闭包引用。
class CancelTokenLink {
  CancelTokenLink._(this._detach);

  static final Expando<_ParentCancelRelay> _relays =
      Expando<_ParentCancelRelay>('dart_aliyun_oss_cancel_relay');

  void Function()? _detach;

  /// 监听 [parentToken] 的取消事件，并在返回句柄的 [dispose] 被调用后解绑。
  ///
  /// 若 [parentToken] 已经取消，会立即同步触发 [onCancel] 并返回空句柄。
  static CancelTokenLink listen(
    CancelToken parentToken,
    void Function(DioException cancelError) onCancel,
  ) {
    if (parentToken.isCancelled) {
      onCancel(
        parentToken.cancelError ??
            DioException.requestCancelled(
              requestOptions: RequestOptions(),
              reason: 'Parent cancelled',
            ),
      );
      return CancelTokenLink._(null);
    }

    final _ParentCancelRelay relay = _relays[parentToken] ??=
        _ParentCancelRelay(parentToken);
    relay.add(onCancel);
    return CancelTokenLink._(() {
      relay.remove(onCancel);
    });
  }

  /// 创建与 [parentToken] 级联的子令牌；请求结束后必须调用返回值的 [LinkedCancelToken.dispose]。
  static LinkedCancelToken createChild(CancelToken parentToken) {
    final CancelToken childToken = CancelToken();
    if (parentToken.isCancelled) {
      childToken.cancel(parentToken.cancelError?.error ?? 'Parent cancelled');
      return LinkedCancelToken._(childToken, CancelTokenLink._(null));
    }

    // 仅弱引用持有子令牌，即使调用方遗漏 dispose 也不会被父令牌永久滞留。
    final WeakReference<CancelToken> weakChild =
        WeakReference<CancelToken>(childToken);
    final CancelTokenLink link = listen(parentToken, (DioException cancelError) {
      final CancelToken? target = weakChild.target;
      if (target != null && !target.isCancelled) {
        target.cancel(cancelError.error ?? 'Parent cancelled');
      }
    });
    return LinkedCancelToken._(childToken, link);
  }

  /// 查询指定父令牌当前仍挂载的活跃监听数量（用于内存泄漏回归验证）。
  static int activeListenerCountFor(CancelToken parentToken) {
    return _relays[parentToken]?.listenerCount ?? 0;
  }

  /// 解除与父 [CancelToken] 的关联，可重复调用。
  void dispose() {
    final void Function()? detach = _detach;
    _detach = null;
    detach?.call();
  }
}

/// 绑定到父 [CancelToken] 的子令牌及其解绑句柄。
class LinkedCancelToken {
  LinkedCancelToken._(this.token, this._link);

  /// 传递给子请求的取消令牌。
  final CancelToken token;
  final CancelTokenLink _link;

  /// 在请求结束的 `finally` 中释放监听引用。
  void dispose() {
    _link.dispose();
  }
}

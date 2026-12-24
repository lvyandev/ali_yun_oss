/// 日期格式化工具类
///
/// 提供纯 Dart 的日期格式化功能，不依赖 `dart:io` 或 `intl`，确保可在
/// Mobile / Desktop / Web / WASM 全平台运行。
/// 目前支持的格式：
/// - yyyyMMdd: 例如 "20240101"
/// - yyyyMMddTHHmmss: 例如 "20240101T123045"
/// - RFC 1123 HTTP Date: 例如 "Wed, 15 Jun 2023 12:30:45 GMT"
class DateFormatter {
  /// 私有构造函数,防止实例化
  DateFormatter._();

  static const List<String> _weekdays = <String>[
    'Mon',
    'Tue',
    'Wed',
    'Thu',
    'Fri',
    'Sat',
    'Sun',
  ];

  static const List<String> _months = <String>[
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];

  /// 将日期格式化为 "yyyyMMdd" 格式
  ///
  /// 例如: "20240101"
  ///
  /// [dateTime] 要格式化的日期时间,默认为当前时间
  /// 返回格式化后的字符串
  static String formatYYYYMMDD(DateTime? dateTime) {
    final DateTime dt = (dateTime ?? DateTime.now()).toUtc();
    return _padZero(dt.year, 4) + _padZero(dt.month, 2) + _padZero(dt.day, 2);
  }

  /// 将日期格式化为 "yyyyMMddTHHmmss" 格式
  ///
  /// 例如: "20240101T123045"
  ///
  /// [dateTime] 要格式化的日期时间,默认为当前时间
  /// 返回格式化后的字符串
  static String formatYYYYMMDDTHHMMSS(DateTime? dateTime) {
    final DateTime dt = (dateTime ?? DateTime.now()).toUtc();
    return '${formatYYYYMMDD(dt)}T${_padZero(dt.hour, 2)}${_padZero(dt.minute, 2)}${_padZero(dt.second, 2)}';
  }

  /// 将日期格式化为 RFC 1123 HTTP Date 格式（与 `dart:io` `HttpDate.format` 字节级一致）
  ///
  /// 例如: "Wed, 15 Jun 2023 12:30:45 GMT"
  ///
  /// [dateTime] 要格式化的日期时间,默认为当前时间（自动转换为 UTC）
  static String formatHttpDate(DateTime? dateTime) {
    final DateTime dt = (dateTime ?? DateTime.now()).toUtc();
    final String weekday = _weekdays[dt.weekday - 1];
    final String month = _months[dt.month - 1];
    return '$weekday, ${_padZero(dt.day, 2)} $month ${_padZero(dt.year, 4)} '
        '${_padZero(dt.hour, 2)}:${_padZero(dt.minute, 2)}:${_padZero(dt.second, 2)} GMT';
  }

  /// 辅助方法：将数字填充为指定长度的字符串
  ///
  /// [number] 要填充的数字
  /// [width] 期望的字符串长度
  /// 返回填充后的字符串
  static String _padZero(int number, int width) {
    return number.toString().padLeft(width, '0');
  }
}

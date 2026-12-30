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

  static const Map<String, int> _monthMap = <String, int>{
    'jan': 1,
    'feb': 2,
    'mar': 3,
    'apr': 4,
    'may': 5,
    'jun': 6,
    'jul': 7,
    'aug': 8,
    'sep': 9,
    'oct': 10,
    'nov': 11,
    'dec': 12,
  };

  static final RegExp _rfc1123Pattern = RegExp(
    r'^[A-Za-z]{3},\s+(\d{1,2})\s+([A-Za-z]{3})\s+(\d{4})\s+(\d{2}):(\d{2}):(\d{2})\s+(?:GMT|UTC)$',
  );

  static final RegExp _rfc850Pattern = RegExp(
    r'^[A-Za-z]+,\s+(\d{2})-([A-Za-z]{3})-(\d{2})\s+(\d{2}):(\d{2}):(\d{2})\s+(?:GMT|UTC)$',
  );

  static final RegExp _asctimePattern = RegExp(
    r'^[A-Za-z]{3}\s+([A-Za-z]{3})\s+(\d{1,2})\s+(\d{2}):(\d{2}):(\d{2})\s+(\d{4})$',
  );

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

  /// 纯 Dart 解析 HTTP Date（支持 RFC 1123 / RFC 850 / asctime 格式），不依赖 `dart:io`。
  ///
  /// 解析成功返回 UTC [DateTime]，格式非法或日期越界返回 `null`。
  static DateTime? parseHttpDate(String input) {
    final String trimmed = input.trim();
    if (trimmed.isEmpty) {
      return null;
    }

    int? year;
    int? month;
    int? day;
    int? hour;
    int? minute;
    int? second;

    final RegExpMatch? rfc1123 = _rfc1123Pattern.firstMatch(trimmed);
    if (rfc1123 != null) {
      day = int.tryParse(rfc1123.group(1)!);
      month = _monthMap[rfc1123.group(2)!.toLowerCase()];
      year = int.tryParse(rfc1123.group(3)!);
      hour = int.tryParse(rfc1123.group(4)!);
      minute = int.tryParse(rfc1123.group(5)!);
      second = int.tryParse(rfc1123.group(6)!);
    } else {
      final RegExpMatch? rfc850 = _rfc850Pattern.firstMatch(trimmed);
      if (rfc850 != null) {
        day = int.tryParse(rfc850.group(1)!);
        month = _monthMap[rfc850.group(2)!.toLowerCase()];
        final int? twoDigitYear = int.tryParse(rfc850.group(3)!);
        year = twoDigitYear == null
            ? null
            : (twoDigitYear >= 70 ? 1900 + twoDigitYear : 2000 + twoDigitYear);
        hour = int.tryParse(rfc850.group(4)!);
        minute = int.tryParse(rfc850.group(5)!);
        second = int.tryParse(rfc850.group(6)!);
      } else {
        final RegExpMatch? asctime = _asctimePattern.firstMatch(trimmed);
        if (asctime != null) {
          month = _monthMap[asctime.group(1)!.toLowerCase()];
          day = int.tryParse(asctime.group(2)!);
          hour = int.tryParse(asctime.group(3)!);
          minute = int.tryParse(asctime.group(4)!);
          second = int.tryParse(asctime.group(5)!);
          year = int.tryParse(asctime.group(6)!);
        }
      }
    }

    if (year == null ||
        month == null ||
        day == null ||
        hour == null ||
        minute == null ||
        second == null) {
      return null;
    }
    if (month < 1 ||
        month > 12 ||
        day < 1 ||
        day > 31 ||
        hour < 0 ||
        hour > 23 ||
        minute < 0 ||
        minute > 59 ||
        second < 0 ||
        second > 59) {
      return null;
    }

    final DateTime parsed = DateTime.utc(year, month, day, hour, minute, second);
    if (parsed.year != year || parsed.month != month || parsed.day != day) {
      return null;
    }
    return parsed;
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

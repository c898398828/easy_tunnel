import 'dart:convert';

String storageParseReason(Object error) {
  if (error is! FormatException) return '已知字段的类型错误';
  final field = RegExp(
    r'^(tunnels(?:\[\d+\])?(?:\.[A-Za-z]+)?|settings(?:\.[A-Za-z]+(?:\[\d+\])?)*(?:\.[A-Za-z]+(?:\[\d+\])?)?|deviceId|(?:minutes|hours|days)(?:\[\d{4}-\d{2}-\d{2}(?: \d{2}(?::\d{2})?)?\])?)(?=$|[\s.,，。])',
  ).firstMatch(error.message.toString())?.group(1);
  if (field != null) return '字段 $field 无效';
  final source = error.source;
  final offset = error.offset;
  if (source is String &&
      offset != null &&
      offset >= 0 &&
      offset <= source.length) {
    final before = source.substring(0, offset);
    final line = '\n'.allMatches(before).length + 1;
    final column = offset - before.lastIndexOf('\n');
    return 'JSON 格式错误（第 $line 行，第 $column 列）';
  }
  return '数据格式错误';
}

String safeUserError(Object error, {Iterable<String> secrets = const []}) {
  if (error is FormatException) return storageParseReason(error);
  var text = error.toString();
  for (final secret in secrets.where((value) => value.isNotEmpty)) {
    text = text.replaceAll(secret, '[已隐藏]');
    text = text.replaceAll(
      jsonEncode(secret).substring(1, jsonEncode(secret).length - 1),
      '[已隐藏]',
    );
  }
  text = text.replaceAll(
    RegExp(r'(Bearer\s+)[^\s"<>]+', caseSensitive: false),
    'Bearer [已隐藏]',
  );
  text = text.replaceAll(
    RegExp(
      r'(--(?:token|authtoken|api-token)(?:=|\s+))\S+',
      caseSensitive: false,
    ),
    '--token [已隐藏]',
  );
  return text;
}

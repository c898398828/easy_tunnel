import 'dart:convert';
import 'dart:io';

import 'package:uuid/uuid.dart';

/// 配置和统计共用读写保护。已入队的保存先完成，读取期间及失败后暂停新的保存。
class StoredJson<T> {
  Future<void> _writes = Future.value();
  Future<T?>? _reading;
  FileSystemException? _writeBlock;

  void checkRead() {
    final error = _writeBlock;
    if (error != null) throw error;
  }

  Future<T?> read(File file, T Function(Map<String, dynamic>) decode) {
    return _reading ??= _load(file, decode).whenComplete(() => _reading = null);
  }

  Future<T?> _load(File file, T Function(Map<String, dynamic>) decode) async {
    _writeBlock = FileSystemException('数据尚未成功读取，已暂停写入', file.path);
    await _writes;
    final List<int> bytes;
    try {
      bytes = await file.readAsBytes();
    } on PathNotFoundException {
      _writeBlock = null;
      return null;
    }

    try {
      final json = jsonDecode(utf8.decode(bytes));
      final data = decode(json as Map<String, dynamic>);
      _writeBlock = null;
      return data;
    } on FormatException {
      // UTF-8、JSON 语法或顶层结构错误。
    } on TypeError {
      // 已知字段的类型不匹配。
    }

    final backup = await _backup(file, bytes);
    _writeBlock = FileSystemException(
      '数据格式错误，请修复原文件后重试。原始数据已备份到 ${backup.path}',
      file.path,
    );
    // 兼容直接读取时的默认值。启动及保存必须先通过 checkRead。
    return null;
  }

  Future<void> write(Future<void> Function() save) async {
    checkRead();
    final write = _writes.then((_) => save());
    _writes = write.catchError((_) {});
    await write;
  }
}

Future<File> _backup(File file, List<int> bytes) async {
  var backup = File('${file.path}.bak');
  if (await backup.exists()) {
    final previous = await backup.readAsBytes();
    if (previous.length == bytes.length &&
        bytes.asMap().entries.every((e) => previous[e.key] == e.value)) {
      return backup;
    }
    backup = File('${file.path}.${const Uuid().v4()}.bak');
  }
  await backup.create(exclusive: true);
  await backup.writeAsBytes(bytes, flush: true);
  return backup;
}

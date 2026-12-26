import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'safe_errors.dart';

const storedJsonPresence = 'EasyTunnel stored data v1\n';

File storedJsonPresenceFile(File file) => File('${file.path}.present');

Future<bool> _hasPresence(File file) async {
  final marker = storedJsonPresenceFile(file);
  final List<int> bytes;
  try {
    bytes = await marker.readAsBytes();
  } on PathNotFoundException {
    return false;
  }
  if (!_sameBytes(bytes, utf8.encode(storedJsonPresence))) {
    throw FileSystemException('数据存在记录损坏，请修复后重试', marker.path);
  }
  return true;
}

Future<void> checkStoredJsonPresence(File file) async {
  if (await _hasPresence(file) && !await file.exists()) {
    throw FileSystemException('此前保存的数据文件已丢失，已暂停写入，请恢复原件后重试', file.path);
  }
}

Future<bool> _rememberPresence(File file) async {
  await checkStoredJsonPresence(file);
  if (await _hasPresence(file)) return false;
  final marker = storedJsonPresenceFile(file);
  await marker.parent.create(recursive: true);
  try {
    await marker.create(exclusive: true);
  } on FileSystemException {
    await checkStoredJsonPresence(file);
    if (await _hasPresence(file)) return false;
    rethrow;
  }
  try {
    await marker.writeAsString(storedJsonPresence, flush: true);
  } catch (_) {
    await marker.delete();
    rethrow;
  }
  return true;
}

/// 配置和统计共用读写保护。已入队的保存先完成，读取期间及失败后暂停新的保存。
class StoredJson<T> {
  Future<void> _writes = Future.value();
  Future<T?>? _reading;
  FileSystemException? _writeBlock;

  void checkRead() {
    final error = _writeBlock;
    if (error != null) throw error;
  }

  Future<T?> read(
    File file,
    T Function(Map<String, dynamic>) decode, {
    void Function(Map<String, dynamic>)? validate,
    bool protectMissing = false,
  }) {
    return _reading ??= _load(
      file,
      decode,
      validate,
      protectMissing,
    ).whenComplete(() => _reading = null);
  }

  Future<T?> _load(
    File file,
    T Function(Map<String, dynamic>) decode,
    void Function(Map<String, dynamic>)? validate,
    bool protectMissing,
  ) async {
    _writeBlock = FileSystemException('数据尚未成功读取，已暂停写入', file.path);
    await _writes;
    final List<int> bytes;
    try {
      if (protectMissing) await checkStoredJsonPresence(file);
      bytes = await file.readAsBytes();
    } on PathNotFoundException {
      _writeBlock = null;
      return null;
    }
    if (protectMissing) await _rememberPresence(file);

    T? preview;
    Object? parseError;
    try {
      final json = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      preview = decode(json);
      validate?.call(json);
      _writeBlock = null;
      return preview;
    } on FormatException catch (error) {
      // UTF-8、JSON 语法或顶层结构错误。
      parseError = error;
    } on TypeError catch (error) {
      // 已知字段的类型不匹配。
      parseError = error;
    }

    final backup = await backupStoredJson(file, bytes);
    _writeBlock = FileSystemException(
      '${storageParseReason(parseError)}，请修复原文件后重试。原始数据已备份到 ${backup.path}',
      file.path,
    );
    // 兼容直接读取时的默认值。启动及保存必须先通过 checkRead。
    return preview;
  }

  Future<void> write(
    Future<void> Function() save, {
    File? protectedFile,
  }) async {
    checkRead();
    final write = _writes.then((_) async {
      final created =
          protectedFile != null && await _rememberPresence(protectedFile);
      try {
        await save();
      } catch (_) {
        if (created &&
            await FileSystemEntity.type(
                  protectedFile.path,
                  followLinks: false,
                ) ==
                FileSystemEntityType.notFound) {
          await storedJsonPresenceFile(protectedFile).delete();
        }
        rethrow;
      }
    });
    _writes = write.catchError((_) {});
    await write;
  }
}

final _backupTasks = <String, Future<void>>{};

Future<File> backupStoredJson(File file, List<int> bytes) async {
  final key = p.canonicalize(file.path);
  final previous = _backupTasks[key] ?? Future<void>.value();
  final saving = previous.then((_) => _saveBackup(file, bytes));
  final completed = saving.then<void>((_) {}).catchError((_) {});
  _backupTasks[key] = completed;
  try {
    return await saving;
  } finally {
    if (identical(_backupTasks[key], completed)) _backupTasks.remove(key);
  }
}

Future<File> _saveBackup(File file, List<int> bytes) async {
  final baseBackup = File('${file.path}.bak');
  final sourceName = p.basename(file.path);
  final prefix =
      '${Platform.isWindows ? sourceName.toLowerCase() : sourceName}.';
  await for (final entry in file.parent.list()) {
    if (entry is! File) continue;
    final entryName = p.basename(entry.path);
    final name = Platform.isWindows ? entryName.toLowerCase() : entryName;
    if (!name.startsWith(prefix) || !name.endsWith('.bak')) continue;
    final List<int> previous;
    try {
      previous = await entry.readAsBytes();
    } on FileSystemException {
      continue;
    }
    if (_sameBytes(previous, bytes)) return entry;
  }
  final backup = await baseBackup.exists()
      ? File('${file.path}.${const Uuid().v4()}.bak')
      : baseBackup;
  await backup.create(exclusive: true);
  try {
    await backup.writeAsBytes(bytes, flush: true);
  } on FileSystemException {
    try {
      await backup.delete();
    } on FileSystemException {
      // 后续读取只复用字节完整的备份。
    }
    rethrow;
  }
  return backup;
}

bool _sameBytes(List<int> first, List<int> second) {
  if (first.length != second.length) return false;
  for (var index = 0; index < first.length; index++) {
    if (first[index] != second[index]) return false;
  }
  return true;
}

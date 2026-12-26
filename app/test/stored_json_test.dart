import 'dart:io';

import 'package:easy_tunnel/services/stored_json.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory directory;
  late File file;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('stored-json-');
    file = File('${directory.path}/config.json');
  });

  tearDown(() => directory.delete(recursive: true));

  test('保留有效预览时仍备份原件并阻止保存', () async {
    const original = '{"values":[1,"broken"]}';
    await file.writeAsString(original);
    final stored = StoredJson<List<int>>();
    final preview = await stored.read(
      file,
      (json) => (json['values'] as List).whereType<int>().toList(),
      validate: (_) => throw const FormatException('values[1] 必须为整数'),
    );

    expect(preview, [1]);
    expect(
      stored.checkRead,
      throwsA(
        isA<FileSystemException>()
            .having((error) => error.path, 'path', file.path)
            .having((error) => error.message, 'message', contains('values[1]')),
      ),
    );
    await expectLater(
      stored.write(() => file.writeAsString('{}')),
      throwsA(isA<FileSystemException>()),
    );
    expect(await file.readAsString(), original);
    expect(await File('${file.path}.bak').readAsString(), original);

    await file.writeAsString('{"values":[1,2]}');
    expect(
      await stored.read(file, (json) => List<int>.from(json['values'] as List)),
      [1, 2],
    );
    stored.checkRead();
    await stored.write(() => file.writeAsString('{"values":[3]}'));
    expect(await file.readAsString(), '{"values":[3]}');
  });

  test('多个读取者在旧备份冲突时只创建一份完整副本', () async {
    const original = '{broken';
    await file.writeAsString(original);
    await File('${file.path}.bak').writeAsString('earlier');
    final readers = List.generate(6, (_) => StoredJson<Map<String, dynamic>>());
    await Future.wait(
      readers.map((reader) => reader.read(file, (json) => json)),
    );

    for (final reader in readers) {
      expect(reader.checkRead, throwsA(isA<FileSystemException>()));
    }
    final backups = (await directory.list().toList()).whereType<File>().where(
      (entry) => entry.path.endsWith('.bak'),
    );
    expect(
      await Future.wait(backups.map((backup) => backup.readAsString())),
      unorderedEquals(['earlier', original]),
    );
  });

  test('残缺副本和其他文件的副本不能替代当前原件', () async {
    const original = '{broken';
    await file.writeAsString(original);
    await File('${file.path}.bak').writeAsString('earlier');
    await File('${file.path}.interrupted.bak').writeAsString('{bro');
    final otherBackup = File('${directory.path}/other.json.bak');
    await otherBackup.writeAsString(original);

    final reader = StoredJson<Map<String, dynamic>>();
    await reader.read(file, (json) => json);
    await reader.read(file, (json) => json);

    final backups = (await directory.list().toList()).whereType<File>().where(
      (entry) => p.basename(entry.path).startsWith('${p.basename(file.path)}.'),
    );
    expect(
      await Future.wait(backups.map((backup) => backup.readAsString())),
      unorderedEquals(['earlier', '{bro', original]),
    );
    expect(await otherBackup.readAsString(), original);
  });

  test('Windows 大小写路径别名复用同一份备份', () async {
    const original = '{broken';
    await file.writeAsString(original);
    await File('${file.path}.bak').writeAsString('earlier');
    await StoredJson<Map<String, dynamic>>().read(file, (json) => json);
    final alias = File(file.path.toUpperCase());
    for (var attempt = 0; attempt < 2; attempt++) {
      final reader = StoredJson<Map<String, dynamic>>();
      await reader.read(alias, (json) => json);
      expect(reader.checkRead, throwsA(isA<FileSystemException>()));
    }

    final backups = (await directory.list().toList()).whereType<File>().where(
      (entry) => entry.path.endsWith('.bak'),
    );
    expect(
      await Future.wait(backups.map((backup) => backup.readAsString())),
      unorderedEquals(['earlier', original]),
    );
  }, skip: !Platform.isWindows);
}

import 'dart:convert';
import 'dart:io';

import 'package:easy_tunnel/models/tunnel_model.dart';
import 'package:easy_tunnel/services/storage_service.dart';
import 'package:easy_tunnel/services/stored_json.dart';
import 'package:easy_tunnel/services/usage_history_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temporary;
  late File configFile;

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('v121-storage-');
    configFile = File(p.join(temporary.path, 'config.json'));
  });
  tearDown(() => temporary.delete(recursive: true));

  for (final ids in [
    <String>[''],
    [' '],
    ['same', 'same'],
  ]) {
    test('空白或重复隧道 ID 阻止有损保存 $ids', () async {
      final original = jsonEncode({
        'tunnels': [
          for (final id in ids)
            {'id': id, 'name': 'fixture', 'targetPort': 8787},
        ],
      });
      await configFile.writeAsString(original);
      final storage = StorageService(configFile);
      await storage.load();
      expect(storage.checkRead, throwsA(isA<FileSystemException>()));
      await expectLater(
        storage.save(AppConfig()),
        throwsA(isA<FileSystemException>()),
      );
      expect(await configFile.readAsString(), original);
      expect(await File('${configFile.path}.bak').readAsString(), original);
    });
  }

  for (final task in [
    {'id': '', 'resourceType': 'tunnel'},
    {'id': ' ', 'resourceType': 'tunnel'},
    {'id': 'cleanup'},
    {'id': 'cleanup', 'resourceType': 'unknown'},
  ]) {
    test('清理任务身份与资源类型异常时保留原件 $task', () async {
      final original = jsonEncode({
        'settings': {
          'pendingCloudCleanups': [task],
        },
      });
      await configFile.writeAsString(original);
      final storage = StorageService(configFile);
      await storage.load();
      expect(storage.checkRead, throwsA(isA<FileSystemException>()));
      expect(await File('${configFile.path}.bak').readAsString(), original);
    });
  }

  test('重复清理任务 ID 拒绝自动恢复并保留合法隧道预览', () async {
    final original = jsonEncode({
      'tunnels': [
        TunnelModel(id: 'valid', name: 'Preview', targetPort: 8787).toJson(),
      ],
      'settings': {
        'pendingCloudCleanups': [
          {'id': 'same', 'resourceType': 'tunnel'},
          {'id': 'same', 'resourceType': 'dns_restore'},
        ],
      },
    });
    await configFile.writeAsString(original);
    final storage = StorageService(configFile);
    final preview = await storage.load();
    expect(preview.tunnels.single.id, 'valid');
    expect(storage.checkRead, throwsA(isA<FileSystemException>()));
    expect(await File('${configFile.path}.bak').readAsString(), original);
  });

  for (final contents in [
    '{broken',
    '{}',
    '{"deviceId":42}',
    '{"deviceId":""}',
  ]) {
    test('设备文件损坏时保留原件并允许修复后重试 $contents', () async {
      final device = File(p.join(temporary.path, 'device.json'));
      await device.writeAsString(contents);
      final storage = StorageService(configFile, deviceFile: device);
      await expectLater(
        storage.loadOrCreateDeviceId(),
        throwsA(isA<FileSystemException>()),
      );
      expect(await device.readAsString(), contents);
      await device.writeAsString(
        '{"deviceId":"11111111-1111-4111-8111-111111111111"}',
      );
      expect(
        await storage.loadOrCreateDeviceId(),
        '11111111-1111-4111-8111-111111111111',
      );
    });
  }

  test('JSON 语法错误紧邻 Token 时异常只显示位置且备份保持原字节', () async {
    const secret = 'fixture-secret-should-be-hidden';
    const original = '{"settings":{"cloudflareApiToken":"$secret",broken}}';
    await configFile.writeAsString(original);
    final storage = StorageService(configFile);
    await storage.load();
    try {
      storage.checkRead();
      fail('read protection was not applied');
    } on FileSystemException catch (error) {
      expect(error.message, isNot(contains(secret)));
      expect(error.message, contains('第 1 行'));
    }
    expect(
      await File('${configFile.path}.bak').readAsBytes(),
      utf8.encode(original),
    );
  });

  test('曾保存的配置丢失时重启不会作为新安装允许覆盖', () async {
    final storage = StorageService(configFile);
    await storage.save(
      AppConfig(settings: AppSettings(ngrokToken: 'fixture-token')),
    );
    expect(
      await storedJsonPresenceFile(configFile).readAsString(),
      storedJsonPresence,
    );
    await configFile.delete();
    final reopened = StorageService(configFile);
    await expectLater(reopened.load(), throwsA(isA<FileSystemException>()));
    await expectLater(
      reopened.save(AppConfig()),
      throwsA(isA<FileSystemException>()),
    );
    expect(await configFile.exists(), isFalse);
    await configFile.writeAsString('{"settings":{"ngrokToken":"repaired"}}');
    expect((await reopened.load()).settings.ngrokToken, 'repaired');
    reopened.checkRead();
  });

  test('读取到旧版本配置后补记存在状态并保护后续丢失', () async {
    await configFile.writeAsString('{"settings":{}}');
    final storage = StorageService(configFile);
    await storage.load();
    await configFile.delete();
    await expectLater(
      StorageService(configFile).load(),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('统计文件丢失时保持内存快照并阻止写回', () async {
    final file = File(p.join(temporary.path, 'usage_history.json'));
    final history = UsageHistory()
      ..add(7, success: 5, at: DateTime(2026, 12, 26));
    await history.saveTo(file);
    await file.delete();
    final reopened = UsageHistory()..add(2, at: DateTime(2026, 12, 26));
    await expectLater(
      reopened.loadFrom(file),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      reopened.saveTo(file),
      throwsA(isA<FileSystemException>()),
    );
    expect(reopened.dayCount(DateTime(2026, 12, 26)), 2);
    expect(await file.exists(), isFalse);
  });

  test('统计重读与保存后重读不会重复吸收同一份数据', () async {
    final file = File(p.join(temporary.path, 'usage_history.json'));
    await file.writeAsString('{"days":{"2026-12-26":[7,5]}}');
    final history = UsageHistory();
    await history.loadFrom(file);
    await history.loadFrom(file);
    expect(history.dayCount(DateTime(2026, 12, 26)), 7);
    history.add(2, at: DateTime(2026, 12, 26));
    await history.saveTo(file);
    await history.loadFrom(file);
    expect(history.dayCount(DateTime(2026, 12, 26)), 9);
  });

  test('首次保存失败且文件未产生时可回收本次存在记录并重试', () async {
    final reader = StoredJson<Map<String, dynamic>>();
    await expectLater(
      reader.write(() async {
        throw const FileSystemException('injected first save failure');
      }, protectedFile: configFile),
      throwsA(isA<FileSystemException>()),
    );
    expect(await storedJsonPresenceFile(configFile).exists(), isFalse);
    await reader.write(
      () => configFile.writeAsString('{}'),
      protectedFile: configFile,
    );
    expect(await configFile.readAsString(), '{}');
    expect(await storedJsonPresenceFile(configFile).exists(), isTrue);
  });

  Future<String> executable() async {
    final directory = await Directory(p.join(temporary.path, 'installation'))
        .create();
    return p.join(directory.path, 'easy_tunnel.exe');
  }

  for (final value in ['', 'invalid', 'PORTABLE']) {
    test('已有目录标记异常时不猜测或改写两边数据 $value', () async {
      final path = await executable();
      final appData = p.join(temporary.path, 'appdata');
      final first = await StorageService.createForInstallation(
        executablePath: path,
        appDataPath: appData,
        legacyDirectoryProvider: () async =>
            Directory(p.join(temporary.path, 'empty')),
      );
      await first.save(
        AppConfig(settings: AppSettings(ngrokToken: 'portable-fixture')),
      );
      final fallback = getPreferredBaseDir(
        executablePath: path,
        appDataPath: appData,
        writeProbe: (_) => throw const FileSystemException('read-only'),
      );
      final other = File(p.join(fallback.path, 'data', 'config.json'));
      await other.parent.create(recursive: true);
      await other.writeAsString(
        '{"settings":{"ngrokToken":"fallback-fixture"}}',
      );
      final marker = File(p.join(fallback.path, 'active-data'));
      await marker.writeAsString(value);
      await expectLater(
        StorageService.createForInstallation(
          executablePath: path,
          appDataPath: appData,
          legacyDirectoryProvider: () async =>
              Directory(p.join(temporary.path, 'empty')),
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(await marker.readAsString(), value);
      expect((await first.load()).settings.ngrokToken, 'portable-fixture');
      expect(
        jsonDecode(await other.readAsString())['settings']['ngrokToken'],
        'fallback-fixture',
      );
    });
  }

  test('旧目录查询首次失败后不写完成标记，修复后仍能导入', () async {
    final path = await executable();
    final appData = p.join(temporary.path, 'appdata');
    await expectLater(
      StorageService.createForInstallation(
        executablePath: path,
        appDataPath: appData,
        legacyDirectoryProvider: () async =>
            throw const FileSystemException('injected lookup failure'),
      ),
      throwsA(isA<FileSystemException>()),
    );
    final fallback = getPreferredBaseDir(
      executablePath: path,
      appDataPath: appData,
      writeProbe: (_) => throw const FileSystemException('read-only'),
    );
    expect(await File(p.join(fallback.path, 'active-data')).exists(), isFalse);
    final legacy = File(p.join(temporary.path, 'legacy', 'config.json'));
    await legacy.parent.create();
    await legacy.writeAsString('{"settings":{"ngrokToken":"legacy-fixture"}}');
    final reopened = await StorageService.createForInstallation(
      executablePath: path,
      appDataPath: appData,
      legacyDirectoryProvider: () async => legacy.parent,
    );
    expect((await reopened.load()).settings.ngrokToken, 'legacy-fixture');
    expect(
      await legacy.readAsString(),
      '{"settings":{"ngrokToken":"legacy-fixture"}}',
    );
  });

  test('目录标记缺失时存在记录仍能阻止转移到全新的空数据集', () async {
    final path = await executable();
    final appData = p.join(temporary.path, 'appdata');
    final first = await StorageService.createForInstallation(
      executablePath: path,
      appDataPath: appData,
      legacyDirectoryProvider: () async =>
          Directory(p.join(temporary.path, 'empty')),
    );
    await first.save(
      AppConfig(settings: AppSettings(ngrokToken: 'original-fixture')),
    );
    final fallback = getPreferredBaseDir(
      executablePath: path,
      appDataPath: appData,
      writeProbe: (_) => throw const FileSystemException('read-only'),
    );
    final marker = File(p.join(fallback.path, 'active-data'));
    await marker.delete();
    await first.file.delete();
    await expectLater(
      StorageService.createForInstallation(
        executablePath: path,
        appDataPath: appData,
        writeProbe: (_) => throw const FileSystemException('read-only'),
        legacyDirectoryProvider: () async =>
            Directory(p.join(temporary.path, 'empty')),
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(await marker.exists(), isFalse);
    expect(await storedJsonPresenceFile(first.file).exists(), isTrue);
    expect(
      await File(p.join(fallback.path, 'data', 'config.json')).exists(),
      isFalse,
    );
  });
}

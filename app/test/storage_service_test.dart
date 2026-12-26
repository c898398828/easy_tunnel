import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as path;
import 'package:flutter_test/flutter_test.dart';
import 'package:easy_tunnel/models/tunnel_model.dart';
import 'package:easy_tunnel/services/storage_service.dart';

void main() {
  late Directory tmp;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('easy_tunnel_test');
  });
  tearDown(() async {
    await tmp.delete(recursive: true);
  });

  test('save 后 load 还原配置', () async {
    final file = File('${tmp.path}/config.json');
    final svc = StorageService(file);
    final cfg = AppConfig(
      tunnels: [TunnelModel(id: 'a', name: 'web', targetPort: 8080)],
      settings: AppSettings(cloudflareToken: 'CF', ngrokToken: 'NG'),
    );
    await svc.save(cfg);
    final loaded = await svc.load();
    expect(loaded.tunnels.single.id, 'a');
    expect(loaded.settings.cloudflareToken, 'CF');
    expect(loaded.settings.ngrokToken, 'NG');
    expect(loaded.settings.closeToTray, isTrue);
  });

  test('文件不存在时返回默认配置', () async {
    final svc = StorageService(File('${tmp.path}/none.json'));
    final cfg = await svc.load();
    expect(cfg.tunnels, isEmpty);
    expect(cfg.settings.detailedLogs, isTrue);
  });

  test('save 在入队时捕获配置，后续内存修改不会改变已提交快照', () async {
    final svc = StorageService(File('${tmp.path}/config.json'));
    final cfg = AppConfig(
      tunnels: [TunnelModel(id: 'a', name: 'before', targetPort: 3000)],
      settings: AppSettings(cloudflareAccountId: 'account-before'),
    );
    final saving = svc.save(cfg);
    cfg.tunnels.single.name = 'after';
    cfg.settings.cloudflareAccountId = 'account-after';
    cfg.tunnels.add(TunnelModel(id: 'b', name: 'later', targetPort: 8080));
    await saving;

    final loaded = await svc.load();
    expect(loaded.tunnels.single.name, 'before');
    expect(loaded.settings.cloudflareAccountId, 'account-before');
  });

  test('JSON 损坏时返回默认配置', () async {
    final file = File('${tmp.path}/bad.json');
    await file.writeAsString('{not json');
    final cfg = await StorageService(file).load();
    expect(cfg.tunnels, isEmpty);
  });

  test('损坏的单条隧道被跳过且 settings 保留', () async {
    final file = File('${tmp.path}/config.json');
    await file.writeAsString('''
{
  "tunnels": [
    {"id": "a", "name": "web", "targetPort": 8080},
    {"id": "bad"},
    {"name": "no-id", "targetPort": 1234}
  ],
  "settings": {"cloudflareToken": "CF", "detailedLogs": false}
}
''');
    final cfg = await StorageService(file).load();
    expect(cfg.tunnels.length, 1);
    expect(cfg.tunnels.single.id, 'a');
    expect(cfg.settings.cloudflareToken, 'CF');
    expect(cfg.settings.detailedLogs, isFalse);
  });

  test('JSON 损坏时备份为 .bak 并返回默认配置', () async {
    final file = File('${tmp.path}/bad.json');
    await file.writeAsString('{not json');
    final cfg = await StorageService(file).load();
    expect(cfg.tunnels, isEmpty);
    final bak = File('${file.path}.bak');
    expect(await bak.exists(), isTrue);
    expect(await bak.readAsString(), '{not json');
  });

  test('合法 JSON 的顶层字段类型错误时备份并拒绝覆盖', () async {
    final file = File('${tmp.path}/wrong-shape.json');
    const original = '{"tunnels":"broken","settings":[]}';
    await file.writeAsString(original);
    final service = StorageService(file);

    final config = await service.load();
    expect(config.tunnels, isEmpty);
    expect(await File('${file.path}.bak').readAsString(), original);
    await expectLater(
      service.save(AppConfig()),
      throwsA(isA<FileSystemException>()),
    );
    expect(await file.readAsString(), original);
  });

  test('配置根节点和两个字段分别校验，缺少字段时兼容旧配置', () async {
    final file = File(path.join(tmp.path, 'config.json'));
    final service = StorageService(file);
    for (final original in ['[]', '{"settings":[]}', '{"tunnels":null}']) {
      await file.writeAsString(original);
      await service.load();
      expect(service.checkRead, throwsA(isA<FileSystemException>()));
      await expectLater(
        service.save(AppConfig()),
        throwsA(isA<FileSystemException>()),
      );
      expect(await file.readAsString(), original);
    }
    expect(await File('${file.path}.bak').readAsString(), '[]');
    final backups = await tmp
        .list()
        .where((entry) => entry.path.endsWith('.bak'))
        .toList();
    expect(
      await Future.wait(backups.whereType<File>().map((f) => f.readAsString())),
      unorderedEquals(['[]', '{"settings":[]}', '{"tunnels":null}']),
    );

    await file.writeAsString('{}');
    final config = await service.load();
    service.checkRead();
    expect(config.tunnels, isEmpty);
    await service.save(config);
  });

  test('配置读取出现 I/O 错误时暂停保存，直至重读成功', () async {
    final file = File(path.join(tmp.path, 'config.json'));
    final occupied = await Directory(file.path).create();
    final service = StorageService(file);
    await expectLater(service.load(), throwsA(isA<FileSystemException>()));
    await occupied.delete();
    const original = '{"settings":{"detailedLogs":true}}';
    await file.writeAsString(original);
    await expectLater(
      service.save(AppConfig()),
      throwsA(isA<FileSystemException>()),
    );
    expect(await file.readAsString(), original);
    expect(await File('${file.path}.bak').exists(), isFalse);
    final config = await service.load();
    expect(config.settings.detailedLogs, isTrue);
    config.settings.detailedLogs = false;
    await service.save(config);
    expect((await service.load()).settings.detailedLogs, isFalse);
  });

  test('备份无法创建时仍然阻止默认配置覆盖原文件', () async {
    final file = File(path.join(tmp.path, 'config.json'));
    await file.writeAsBytes([0xff, 0xfe]);
    final occupied = await Directory('${file.path}.bak').create();
    final service = StorageService(file);
    await expectLater(service.load(), throwsA(isA<FileSystemException>()));
    await occupied.delete();
    await expectLater(
      service.save(AppConfig()),
      throwsA(isA<FileSystemException>()),
    );
    expect(await file.readAsBytes(), [0xff, 0xfe]);
    await service.load();
    expect(await File('${file.path}.bak').readAsBytes(), [0xff, 0xfe]);
  });

  test('已有备份内容不匹配时另存新备份', () async {
    final file = File(path.join(tmp.path, 'existing-backup.json'));
    const original = '{"settings":[]}';
    await file.writeAsString(original);
    await File('${file.path}.bak').writeAsString('previous backup');
    final service = StorageService(file);

    await service.load();

    expect(await File('${file.path}.bak').readAsString(), 'previous backup');
    final backups = await tmp
        .list()
        .where((entry) => entry.path.endsWith('.bak'))
        .where((entry) => entry is File)
        .cast<File>()
        .toList();
    expect(backups, hasLength(2));
    expect(
      await Future.wait(backups.map((backup) => backup.readAsString())),
      contains(original),
    );
    expect(service.checkRead, throwsA(isA<FileSystemException>()));
  });

  test('修复配置并重新读取后恢复保存', () async {
    final file = File('${tmp.path}/repair.json');
    await file.writeAsString('{"tunnels":"broken"}');
    final service = StorageService(file);
    await service.load();

    await file.writeAsString('{"tunnels":[],"settings":{}}');
    await service.load();
    await service.save(AppConfig(settings: AppSettings(detailedLogs: true)));
    expect(
      jsonDecode(await file.readAsString())['settings']['detailedLogs'],
      isTrue,
    );
  });

  const broken = <String, String>{
    '部分隧道的端口类型错误':
        '{"tunnels":[{"id":"a","name":"one","targetPort":8787},'
        '{"id":"b","name":"two","targetPort":"8080"}]}',
    '清理任务容器类型错误': '{"settings":{"pendingCloudCleanups":{"id":"pending"}}}',
    '任务列表含无法解析的条目': '{"settings":{"pendingCloudCleanups":[null]}}',
    '恢复任务内的 DNS 快照含异常条目':
        '{"settings":{"pendingCloudCleanups":[{"id":"backup",'
        '"resourceType":"dns_restore","previousDnsRecords":[42]}]}}',
    '任务端口的数值溢出':
        '{"settings":{"pendingCloudCleanups":[{"id":"job",'
        '"resourceType":"tunnel","targetPort":1e999}]}}',
  };
  for (final item in broken.entries) {
    test('嵌套配置异常时阻止有损回写，修复后恢复：${item.key}', () async {
      final file = File(path.join(tmp.path, 'config.json'));
      await file.writeAsString(item.value);
      final store = StorageService(file);
      try {
        await store.load();
      } on FileSystemException {
        // Immediate read errors and deferred checkRead failures are both safe.
      }
      expect(store.checkRead, throwsA(isA<FileSystemException>()));
      await expectLater(
        store.save(AppConfig()),
        throwsA(isA<FileSystemException>()),
      );
      expect(await file.readAsString(), item.value);
      expect(await File('${file.path}.bak').readAsString(), item.value);

      await file.writeAsString('{"tunnels":[],"settings":{}}');
      final repaired = await store.load();
      store.checkRead();
      repaired.settings.metricsPort = 21234;
      await store.save(repaired);
      expect((await store.load()).settings.metricsPort, 21234);
    });
  }

  test('旧备份冲突后反复重试相同坏文件不重复生成副本', () async {
    final file = File(path.join(tmp.path, 'config.json'));
    const current = '{"settings":[]}';
    await file.writeAsString(current);
    await File('${file.path}.bak').writeAsString('earlier');
    for (var i = 0; i < 3; i++) {
      final store = StorageService(file);
      await store.load();
      expect(store.checkRead, throwsA(isA<FileSystemException>()));
    }
    final files = (await tmp.list().toList()).whereType<File>();
    final copies = files.where((entry) => entry.path.endsWith('.bak'));
    expect(
      await Future.wait(copies.map((entry) => entry.readAsString())),
      unorderedEquals(['earlier', current]),
    );
  });

  test('字段类型错误和预览跳过的隧道条目均报告具体路径', () async {
    final file = File(path.join(tmp.path, 'config.json'));
    for (final entry in {
      '{"settings":{"ngrokToken":42}}': 'settings.ngrokToken',
      '{"tunnels":[{"id":"a","name":"valid","targetPort":8080},{"id":"b","name":"broken","targetPort":"8080"}]}':
          'tunnels[1].targetPort',
    }.entries) {
      await file.writeAsString(entry.key);
      final storage = StorageService(file);
      await storage.load();
      expect(
        storage.checkRead,
        throwsA(
          isA<FileSystemException>().having(
            (error) => error.message,
            'field path',
            contains(entry.value),
          ),
        ),
      );
      expect(await file.readAsString(), entry.key);
    }
  });

  test('旧配置按凭证自动推断 cloudflareAuthMode', () {
    final manualCfg = AppSettings.fromJson({
      'cloudflareToken': 'manual-tok',
      'cloudflareApiToken': '',
    });
    expect(manualCfg.cloudflareAuthMode, 'manual');

    final apiCfg = AppSettings.fromJson({
      'cloudflareToken': 'old-tok',
      'cloudflareApiToken': 'api-tok',
    });
    expect(apiCfg.cloudflareAuthMode, 'api');

    final explicitManual = AppSettings.fromJson({
      'cloudflareAuthMode': 'manual',
      'cloudflareApiToken': 'api-tok',
      'cloudflareToken': 'manual-tok',
    });
    expect(explicitManual.cloudflareAuthMode, 'manual');
  });

  test('loadOrCreateDeviceId 在指定设备文件上持久化稳定 UUID', () async {
    final deviceFile = File('${tmp.path}/device.json');
    final svc = StorageService(
      File('${tmp.path}/config.json'),
      deviceFile: deviceFile,
    );
    final id1 = await svc.loadOrCreateDeviceId();
    final id2 = await svc.loadOrCreateDeviceId();
    expect(id1, isNotEmpty);
    expect(id2, id1);
    expect(await deviceFile.exists(), isTrue);
  });

  Future<String> installationExecutable(String name) async {
    final directory = Directory(path.join(tmp.path, name));
    await directory.create(recursive: true);
    return path.join(directory.path, 'easy_tunnel.exe');
  }

  Future<StorageService> installationStorage(
    String executablePath, {
    bool writable = false,
  }) => StorageService.createForInstallation(
    executablePath: executablePath,
    appDataPath: path.join(tmp.path, 'appdata'),
    legacyDirectoryProvider: () async =>
        Directory(path.join(tmp.path, 'legacy')),
    deviceFile: File(path.join(tmp.path, 'machine', 'device.json')),
    writeProbe: writable
        ? null
        : (directory) => throw FileSystemException(
            'Simulated access denied',
            directory.path,
          ),
  );

  test('恢复安装目录写权限后沿用回退配置和统计，已清除的旧凭据不复活', () async {
    final legacy = StorageService(
      File(path.join(tmp.path, 'appdata', 'EasyTunnel', 'data', 'config.json')),
    );
    await legacy.save(
      AppConfig(settings: AppSettings(cloudflareApiToken: 'legacy-account')),
    );
    await legacy.usageHistoryFile.writeAsString(
      '{"days":{"2026-12-24":[1,1]}}',
    );
    final executable = await installationExecutable('permissions');
    final fallback = await installationStorage(executable);
    expect(
      (await fallback.load()).settings.cloudflareApiToken,
      'legacy-account',
    );
    await fallback.save(
      AppConfig(settings: AppSettings(cloudflareAccountId: 'new-account')),
    );
    await fallback.usageHistoryFile.writeAsString(
      '{"days":{"2026-12-24":[2,1]}}',
    );

    final elevated = await installationStorage(executable, writable: true);
    final settings = (await elevated.load()).settings;
    expect(settings.cloudflareApiToken, isEmpty);
    expect(settings.cloudflareAccountId, 'new-account');
    expect(
      await elevated.usageHistoryFile.readAsString(),
      '{"days":{"2026-12-24":[2,1]}}',
    );
    expect(elevated.file.path, fallback.file.path);
    expect((await legacy.load()).settings.cloudflareApiToken, 'legacy-account');
    expect(
      await legacy.usageHistoryFile.readAsString(),
      '{"days":{"2026-12-24":[1,1]}}',
    );
  });

  test('便携目录变为只读时携带本安装的配置和统计，此后忽略旧副本的时间戳', () async {
    final executable = await installationExecutable('portable');
    final portable = await installationStorage(executable, writable: true);
    await portable.save(AppConfig(settings: AppSettings(ngrokToken: 'old')));
    await portable.usageHistoryFile.writeAsString(
      '{"days":{"2026-12-24":[3,2]}}',
    );
    await StorageService(File(path.join(tmp.path, 'legacy', 'config.json')))
        .save(AppConfig(settings: AppSettings(ngrokToken: 'unrelated')));

    final fallback = await installationStorage(executable);
    expect(fallback.file.path, isNot(portable.file.path));
    expect((await fallback.load()).settings.ngrokToken, 'old');
    expect(
      await fallback.usageHistoryFile.readAsString(),
      '{"days":{"2026-12-24":[3,2]}}',
    );
    await fallback.save(AppConfig(settings: AppSettings(metricsPort: 21999)));
    await fallback.usageHistoryFile.writeAsString(
      '{"days":{"2026-12-24":[4,3]}}',
    );
    await portable.file.setLastModified(
      DateTime.now().add(const Duration(days: 1)),
    );

    for (final writable in [true, false, true]) {
      final reopened = await installationStorage(
        executable,
        writable: writable,
      );
      expect(reopened.file.path, fallback.file.path);
      expect((await reopened.load()).settings.metricsPort, 21999);
      expect((await reopened.load()).settings.ngrokToken, isEmpty);
      expect(
        await reopened.usageHistoryFile.readAsString(),
        '{"days":{"2026-12-24":[4,3]}}',
      );
    }
    expect((await portable.load()).settings.ngrokToken, 'old');
  });

  for (final newerPortable in [true, false]) {
    test('升级时两处已有配置按较新副本恢复并记录选择 portable=$newerPortable', () async {
      final executable = await installationExecutable('upgrade');
      final fallbackBase = getPreferredBaseDir(
        executablePath: executable,
        appDataPath: path.join(tmp.path, 'appdata'),
        writeProbe: (directory) => throw const FileSystemException('read-only'),
      );
      final portable = StorageService(
        File(path.join(path.dirname(executable), 'data', 'config.json')),
      );
      final fallback = StorageService(
        File(path.join(fallbackBase.path, 'data', 'config.json')),
      );
      final older = newerPortable ? fallback : portable;
      final newer = newerPortable ? portable : fallback;
      await older.save(AppConfig(settings: AppSettings(ngrokToken: 'stale')));
      await older.file.setLastModified(DateTime(2020));
      await newer.save(AppConfig(settings: AppSettings(metricsPort: 22222)));
      await newer.usageHistoryFile.writeAsString(
        '{"days":{"2026-12-24":[5,4]}}',
      );

      final migrated = await installationStorage(executable, writable: true);
      expect(migrated.file.path, newer.file.path);
      await older.file.setLastModified(
        DateTime.now().add(const Duration(days: 1)),
      );
      final reopened = await installationStorage(executable, writable: true);
      expect(reopened.file.path, newer.file.path);
      expect((await reopened.load()).settings.ngrokToken, isEmpty);
      expect((await reopened.load()).settings.metricsPort, 22222);
      expect(
        await reopened.usageHistoryFile.readAsString(),
        '{"days":{"2026-12-24":[5,4]}}',
      );
    });
  }

  test('成功迁移后配置丢失会阻止读取并保留旧凭据', () async {
    await StorageService(File(path.join(tmp.path, 'legacy', 'config.json')))
        .save(AppConfig(settings: AppSettings(ngrokToken: 'old-token')));
    final executable = await installationExecutable('first');
    final imported = await installationStorage(executable);
    expect((await imported.load()).settings.ngrokToken, 'old-token');
    await imported.save(AppConfig());
    await imported.file.delete();
    final reopened = await installationStorage(executable, writable: true);
    await expectLater(reopened.load(), throwsA(isA<FileSystemException>()));
    expect(await reopened.file.exists(), isFalse);
  });

  for (final badConfig in [true, false]) {
    final label = badConfig ? '配置' : '统计';
    test('便携目录只读时应保护回退目录，源文件损坏 $label', () async {
      final exe = await installationExecutable('migration');
      final source = await installationStorage(exe, writable: true);
      final appData = path.join(tmp.path, 'appdata');
      final fallbackDir = getPreferredBaseDir(
        executablePath: exe,
        appDataPath: appData,
        writeProbe: (_) => throw const FileSystemException('read-only'),
      );
      final fallback = StorageService(
        File(path.join(fallbackDir.path, 'data', 'config.json')),
      );
      await fallback.save(AppConfig(settings: AppSettings(metricsPort: 22001)));
      await fallback.usageHistoryFile.writeAsString(
        '{"days":{"2026-12-24":[123,111]}}',
      );
      final beforeConfig = await fallback.file.readAsBytes();
      final beforeHistory = await fallback.usageHistoryFile.readAsBytes();
      await source.file.writeAsString(
        badConfig ? '{"tunnels":false}' : '{"settings":{"metricsPort":22002}}',
      );
      await source.usageHistoryFile.writeAsString(
        badConfig ? '{"days":{"2026-12-24":[8,7]}}' : '{"days":[]}',
      );

      await expectLater(
        installationStorage(exe),
        throwsA(isA<FileSystemException>()),
      );
      expect(await fallback.file.readAsBytes(), beforeConfig);
      expect(await fallback.usageHistoryFile.readAsBytes(), beforeHistory);
      final marker = File(path.join(fallbackDir.path, 'active-data'));
      expect((await marker.readAsString()).trim(), 'portable');

      await source.file.writeAsString('{"settings":{"metricsPort":22003}}');
      const fixedHistory = '{"days":{"2026-12-24":[9,8]}}';
      await source.usageHistoryFile.writeAsString(fixedHistory);
      final migrated = await installationStorage(exe);
      expect((await migrated.load()).settings.metricsPort, 22003);
      expect(await migrated.usageHistoryFile.readAsString(), fixedHistory);
      expect((await marker.readAsString()).trim(), 'appdata');
    });
  }

  test('目录切换中写入失败保留原选择，修复后能重新迁移配置和统计', () async {
    final executable = await installationExecutable('portable');
    final source = await installationStorage(executable, writable: true);
    await source.save(AppConfig(settings: AppSettings(metricsPort: 20101)));
    final fallback = getPreferredBaseDir(
      executablePath: executable,
      appDataPath: path.join(tmp.path, 'appdata'),
      writeProbe: (directory) => throw const FileSystemException('read-only'),
    );
    final conflict = Directory(path.join(fallback.path, 'data', 'config.json'));
    await conflict.create(recursive: true);
    await expectLater(
      installationStorage(executable),
      throwsA(isA<FileSystemException>()),
    );
    expect(
      await conflict.parent
          .list()
          .where((item) => item.path.endsWith('.tmp'))
          .length,
      0,
    );
    final reopened = await installationStorage(executable, writable: true);
    expect(reopened.file.path, source.file.path);
    expect((await reopened.load()).settings.metricsPort, 20101);
    await reopened.save(AppConfig(settings: AppSettings(metricsPort: 20102)));
    await reopened.usageHistoryFile.writeAsString(
      '{"days":{"2026-12-24":[6,5]}}',
    );
    await conflict.delete();

    final recovered = await installationStorage(executable);
    expect(recovered.file.path, conflict.path);
    expect((await recovered.load()).settings.metricsPort, 20102);
    expect(
      await recovered.usageHistoryFile.readAsString(),
      '{"days":{"2026-12-24":[6,5]}}',
    );
  });

  test('多安装同时初始化设备时各调用均返回磁盘上的同一 ID', () async {
    final first = await installationStorage(
      await installationExecutable('first'),
    );
    final second = await installationStorage(
      await installationExecutable('second'),
    );
    final device = first.deviceIdentityFile;
    await device.parent.create(recursive: true);
    final previousTemporary = File(
      path.join(device.parent.path, 'device.json.tmp'),
    );
    await previousTemporary.writeAsString('unrelated');
    final ids = await Future.wait([
      for (var attempt = 0; attempt < 12; attempt++)
        (attempt.isEven ? first : second).loadOrCreateDeviceId(),
    ]);
    final persisted = jsonDecode(await device.readAsString())['deviceId'];
    expect(persisted, isNotEmpty);
    expect(ids, everyElement(persisted));
    expect(await previousTemporary.readAsString(), 'unrelated');
  });

  test('Windows 多个独立 isolate 首次创建设备 ID 时共享同一个文件锁', () async {
    final devicePath = path.join(tmp.path, 'shared', 'device.json');
    final ids = await Future.wait([
      for (var attempt = 0; attempt < 6; attempt++)
        Isolate.run(() => _readDeviceInIsolate(devicePath)),
    ]);
    final persisted = jsonDecode(
      await File(devicePath).readAsString(),
    )['deviceId'];
    expect(persisted, isNotEmpty);
    expect(ids, everyElement(persisted));
  }, skip: !Platform.isWindows);

  test('设备文件无法写入时不返回临时 ID，恢复写入后可重试', () async {
    final blocked = File(path.join(tmp.path, 'machine'));
    await blocked.writeAsString('occupied');
    final storage = StorageService(
      File(path.join(tmp.path, 'config.json')),
      deviceFile: File(path.join(blocked.path, 'device.json')),
    );
    await expectLater(
      storage.loadOrCreateDeviceId(),
      throwsA(isA<FileSystemException>()),
    );
    await blocked.delete();
    final id = await storage.loadOrCreateDeviceId();
    expect(id, isNotEmpty);
    expect(await storage.loadOrCreateDeviceId(), id);
  });

  test('不可写安装目录的回退配置按安装路径隔离', () async {
    final first = await installationStorage(
      await installationExecutable('first'),
    );
    await first.save(
      AppConfig(settings: AppSettings(ngrokToken: 'first-token')),
    );
    final second = await installationStorage(
      await installationExecutable('second'),
    );

    expect(second.file.path, isNot(first.file.path));
    expect((await second.load()).settings.ngrokToken, isEmpty);
    await second.save(
      AppConfig(settings: AppSettings(ngrokToken: 'second-token')),
    );
    expect((await first.load()).settings.ngrokToken, 'first-token');
  });

  test('不可写安装目录重新打开时保留自己的配置和机器设备标识', () async {
    final executablePath = await installationExecutable('first');
    final first = await installationStorage(executablePath);
    await first.save(
      AppConfig(settings: AppSettings(ngrokToken: 'first-token')),
    );
    final deviceId = await first.loadOrCreateDeviceId();
    final reopened = await installationStorage(executablePath);
    final other = await installationStorage(
      await installationExecutable('second'),
    );

    expect(reopened.file.path, first.file.path);
    expect((await reopened.load()).settings.ngrokToken, 'first-token');
    expect(await reopened.loadOrCreateDeviceId(), deviceId);
    expect(await other.loadOrCreateDeviceId(), deviceId);
  });

  test('共享旧配置仅迁移给首个安装，其他安装不得导入凭据', () async {
    final legacyFile = File(path.join(tmp.path, 'legacy', 'config.json'));
    await StorageService(legacyFile).save(
      AppConfig(settings: AppSettings(cloudflareApiToken: 'legacy-secret')),
    );
    final first = await installationStorage(
      await installationExecutable('first'),
    );
    final second = await installationStorage(
      await installationExecutable('second'),
    );

    expect((await first.load()).settings.cloudflareApiToken, 'legacy-secret');
    expect(second.file.path, isNot(first.file.path));
    expect((await second.load()).settings.cloudflareApiToken, isEmpty);
    expect(await legacyFile.exists(), isTrue);
  });

  test('规范化后的相同安装路径使用相同回退目录', () async {
    final executablePath = await installationExecutable('first');
    final equivalentPath = path.join(
      path.dirname(executablePath),
      '..',
      'first',
      'easy_tunnel.exe',
    );
    final first = await installationStorage(executablePath);
    final equivalent = await installationStorage(
      Platform.isWindows ? equivalentPath.toUpperCase() : equivalentPath,
    );

    expect(equivalent.file.path, first.file.path);
    expect(
      path.basename(first.file.parent.parent.parent.path),
      'installations',
    );
  });

  test('可写安装继续使用便携配置，不覆盖已有凭据', () async {
    final portable = Directory(path.join(tmp.path, 'portable'));
    await portable.create(recursive: true);
    final existing = File(path.join(portable.path, 'data', 'config.json'));
    await StorageService(existing)
        .save(AppConfig(settings: AppSettings(ngrokToken: 'portable-token')));
    await StorageService(File(path.join(tmp.path, 'legacy', 'config.json')))
        .save(AppConfig(settings: AppSettings(ngrokToken: 'legacy-token')));
    final storage = await installationStorage(
      path.join(portable.path, 'easy_tunnel.exe'),
      writable: true,
    );

    expect(storage.file.path, existing.path);
    expect((await storage.load()).settings.ngrokToken, 'portable-token');
  });

  test('旧共享回退配置及统计迁入新目录，原文件保持不变', () async {
    final legacyFile = File(
      path.join(tmp.path, 'appdata', 'EasyTunnel', 'data', 'config.json'),
    );
    await StorageService(legacyFile)
        .save(AppConfig(settings: AppSettings(ngrokToken: 'fallback-token')));
    final oldHistory = File(
      path.join(legacyFile.parent.path, 'usage_history.json'),
    );
    await oldHistory.writeAsString('{"days":{"2026-12-24":[7,6]}}');
    await StorageService(File(path.join(tmp.path, 'legacy', 'config.json')))
        .save(AppConfig(settings: AppSettings(ngrokToken: 'older-token')));
    final storage = await installationStorage(
      await installationExecutable('first'),
    );

    expect((await storage.load()).settings.ngrokToken, 'fallback-token');
    expect(
      await storage.usageHistoryFile.readAsString(),
      '{"days":{"2026-12-24":[7,6]}}',
    );
    expect(await oldHistory.readAsString(), '{"days":{"2026-12-24":[7,6]}}');
    expect(
      (await StorageService(legacyFile).load()).settings.ngrokToken,
      'fallback-token',
    );
  });

  test('取得旧配置归属后首次导入中断，只有同一安装可重试迁移', () async {
    await StorageService(File(path.join(tmp.path, 'legacy', 'config.json')))
        .save(AppConfig(settings: AppSettings(ngrokToken: 'legacy-token')));
    final executablePath = await installationExecutable('first');
    final fallback = getPreferredBaseDir(
      executablePath: executablePath,
      appDataPath: path.join(tmp.path, 'appdata'),
      writeProbe: (directory) => throw const FileSystemException('read-only'),
    );
    final claim = File(
      path.join(tmp.path, 'appdata', 'EasyTunnel', 'legacy-config-owner'),
    );
    await claim.parent.create(recursive: true);
    await claim.writeAsString(path.basename(fallback.path));
    final other = await installationStorage(
      await installationExecutable('second'),
    );
    final reopened = await installationStorage(executablePath);

    expect((await other.load()).settings.ngrokToken, isEmpty);
    expect((await reopened.load()).settings.ngrokToken, 'legacy-token');
  });

  test('两个安装并发迁移共享配置时仅一个取得凭据', () async {
    await StorageService(File(path.join(tmp.path, 'legacy', 'config.json')))
        .save(AppConfig(settings: AppSettings(ngrokToken: 'legacy-token')));
    final firstExecutable = await installationExecutable('first');
    final secondExecutable = await installationExecutable('second');
    final installations = await Future.wait([
      installationStorage(firstExecutable),
      installationStorage(secondExecutable),
    ]);
    final configurations = await Future.wait(
      installations.map((storage) => storage.load()),
    );

    expect(
      installations.map((storage) => storage.file.path).toSet(),
      hasLength(2),
    );
    expect(
      configurations.where(
        (config) => config.settings.ngrokToken == 'legacy-token',
      ),
      hasLength(1),
    );
  });

  test('唯一写入探针不删除已有 .write_test 文件或目录', () async {
    for (final asDirectory in [false, true]) {
      final directory = Directory(path.join(tmp.path, 'probe-$asDirectory'));
      await directory.create(recursive: true);
      final existingPath = path.join(directory.path, '.write_test');
      if (asDirectory) {
        await Directory(existingPath).create();
      } else {
        await File(existingPath).writeAsString('keep');
      }
      final preferred = getPreferredBaseDir(
        executablePath: path.join(directory.path, 'easy_tunnel.exe'),
        appDataPath: path.join(tmp.path, 'appdata'),
      );

      expect(preferred.path, directory.path);
      expect(
        await FileSystemEntity.type(existingPath),
        asDirectory
            ? FileSystemEntityType.directory
            : FileSystemEntityType.file,
      );
      expect(await directory.list().length, 1);
    }
  });

  test('迁移归属未完整写入时保守跳过，不更改共享凭据或归属', () async {
    final legacyFile = File(path.join(tmp.path, 'legacy', 'config.json'));
    await StorageService(legacyFile)
        .save(AppConfig(settings: AppSettings(ngrokToken: 'legacy-token')));
    final ownerFile = File(
      path.join(tmp.path, 'appdata', 'EasyTunnel', 'legacy-config-owner'),
    );
    await ownerFile.parent.create(recursive: true);
    final executablePath = await installationExecutable('first');
    for (final owner in ['', 'incomplete-owner']) {
      await ownerFile.writeAsString(owner);
      final storage = await installationStorage(executablePath);

      expect((await storage.load()).settings.ngrokToken, isEmpty);
      expect(await storage.file.exists(), isFalse);
      expect(await ownerFile.readAsString(), owner);
      expect(
        (await StorageService(legacyFile).load()).settings.ngrokToken,
        'legacy-token',
      );
    }
  });
}

Future<String> _readDeviceInIsolate(String devicePath) => StorageService(
  File(path.join(path.dirname(devicePath), 'config.json')),
  deviceFile: File(devicePath),
).loadOrCreateDeviceId();

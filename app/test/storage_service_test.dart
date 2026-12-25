import 'dart:io';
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
    final svc = StorageService(File('${tmp.path}/config.json'), deviceFile: deviceFile);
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
  }) =>
      StorageService.createForInstallation(
        executablePath: executablePath,
        appDataPath: path.join(tmp.path, 'appdata'),
        legacyDirectoryProvider: () async => Directory(
          path.join(tmp.path, 'legacy'),
        ),
        deviceFile: File(path.join(tmp.path, 'machine', 'device.json')),
        writeProbe: writable
            ? null
            : (directory) => throw FileSystemException(
                  'Simulated access denied',
                  directory.path,
                ),
      );

  test('不可写安装目录的回退配置按安装路径隔离', () async {
    final first = await installationStorage(
      await installationExecutable('first'),
    );
    await first.save(AppConfig(settings: AppSettings(ngrokToken: 'first-token')));
    final second = await installationStorage(
      await installationExecutable('second'),
    );

    expect(second.file.path, isNot(first.file.path));
    expect((await second.load()).settings.ngrokToken, isEmpty);
    await second.save(AppConfig(settings: AppSettings(ngrokToken: 'second-token')));
    expect((await first.load()).settings.ngrokToken, 'first-token');
  });

  test('不可写安装目录重新打开时保留自己的配置和机器设备标识', () async {
    final executablePath = await installationExecutable('first');
    final first = await installationStorage(executablePath);
    await first.save(AppConfig(settings: AppSettings(ngrokToken: 'first-token')));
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
    expect(path.basename(first.file.parent.parent.parent.path), 'installations');
  });

  test('可写安装继续使用便携配置，不覆盖已有凭据', () async {
    final portable = Directory(path.join(tmp.path, 'portable'));
    await portable.create(recursive: true);
    final existing = File(path.join(portable.path, 'data', 'config.json'));
    await StorageService(existing).save(
      AppConfig(settings: AppSettings(ngrokToken: 'portable-token')),
    );
    await StorageService(File(path.join(tmp.path, 'legacy', 'config.json'))).save(
      AppConfig(settings: AppSettings(ngrokToken: 'legacy-token')),
    );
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
    await StorageService(legacyFile).save(
      AppConfig(settings: AppSettings(ngrokToken: 'fallback-token')),
    );
    final oldHistory = File(
      path.join(legacyFile.parent.path, 'usage_history.json'),
    );
    await oldHistory.writeAsString('legacy-history');
    await StorageService(File(path.join(tmp.path, 'legacy', 'config.json'))).save(
      AppConfig(settings: AppSettings(ngrokToken: 'older-token')),
    );
    final storage = await installationStorage(
      await installationExecutable('first'),
    );

    expect((await storage.load()).settings.ngrokToken, 'fallback-token');
    expect(await storage.usageHistoryFile.readAsString(), 'legacy-history');
    expect(await oldHistory.readAsString(), 'legacy-history');
    expect((await StorageService(legacyFile).load()).settings.ngrokToken,
        'fallback-token');
  });

  test('旧配置迁移归属跨重新打开保留，只有同一安装可重试迁移', () async {
    await StorageService(File(path.join(tmp.path, 'legacy', 'config.json'))).save(
      AppConfig(settings: AppSettings(ngrokToken: 'legacy-token')),
    );
    final executablePath = await installationExecutable('first');
    final first = await installationStorage(executablePath);
    await first.file.delete();
    final other = await installationStorage(
      await installationExecutable('second'),
    );
    final reopened = await installationStorage(executablePath);

    expect((await other.load()).settings.ngrokToken, isEmpty);
    expect((await reopened.load()).settings.ngrokToken, 'legacy-token');
  });

  test('两个安装并发迁移共享配置时仅一个取得凭据', () async {
    await StorageService(File(path.join(tmp.path, 'legacy', 'config.json'))).save(
      AppConfig(settings: AppSettings(ngrokToken: 'legacy-token')),
    );
    final firstExecutable = await installationExecutable('first');
    final secondExecutable = await installationExecutable('second');
    final installations = await Future.wait([
      installationStorage(firstExecutable),
      installationStorage(secondExecutable),
    ]);
    final configurations = await Future.wait(
      installations.map((storage) => storage.load()),
    );

    expect(installations.map((storage) => storage.file.path).toSet(), hasLength(2));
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
      expect(await FileSystemEntity.type(existingPath),
          asDirectory ? FileSystemEntityType.directory : FileSystemEntityType.file);
      expect(await directory.list().length, 1);
    }
  });

  test('迁移归属未完整写入时保守跳过，不更改共享凭据或归属', () async {
    final legacyFile = File(path.join(tmp.path, 'legacy', 'config.json'));
    await StorageService(legacyFile).save(
      AppConfig(settings: AppSettings(ngrokToken: 'legacy-token')),
    );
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
      expect((await StorageService(legacyFile).load()).settings.ngrokToken,
          'legacy-token');
    }
  });
}

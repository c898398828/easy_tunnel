import 'dart:convert';
import 'dart:io';

import 'package:easy_tunnel/providers/tunnel_provider.dart';
import 'package:easy_tunnel/services/cloudflare_api_service.dart';
import 'package:easy_tunnel/services/dependency_service.dart';
import 'package:easy_tunnel/services/docker_service.dart';
import 'package:easy_tunnel/services/port_monitor_service.dart';
import 'package:easy_tunnel/services/storage_service.dart';
import 'package:flutter_test/flutter_test.dart';

class _UnusedDependencies implements DependencyService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _LocalDependencies extends DependencyService {
  _LocalDependencies(super.binDir);

  @override
  Future<void> ensureCloudflared({void Function(double)? onProgress}) async {}

  @override
  Future<void> ensureNgrok({void Function(double)? onProgress}) async {}
}

class _SyncApi implements CloudflareApiService {
  int verifications = 0;

  @override
  Future<bool> verifyToken() async {
    verifications++;
    return true;
  }

  @override
  Future<List<CloudflareZone>> listZones() async => const [
    CloudflareZone(id: 'zone', name: 'example.com', accountId: 'account'),
  ];

  @override
  Future<List<CloudflareTunnelSummary>> listTunnels(String accountId) async =>
      const [];

  @override
  void close() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final damaged in [true, false]) {
    test('启动自动同步只能提交完整配置 damaged=$damaged', () async {
      final dir = await Directory.systemTemp.createTemp('sync-config-');
      addTearDown(() => dir.delete(recursive: true));
      final storage = StorageService(File('${dir.path}/config.json'));
      final json = jsonEncode({
        'settings': {
          'cloudflareAuthMode': 'api',
          'cloudflareApiToken': 'fixture-only',
        },
        'tunnels': [
          {'id': 'a', 'name': 'one', 'targetPort': 8787},
          {'id': 'b', 'name': 'two', 'targetPort': damaged ? '8080' : 8080},
        ],
      });
      await storage.file.writeAsString(json);
      final api = _SyncApi();
      Future<ProcessResult> emptyCommand(
        String name,
        List<String> args,
      ) async => ProcessResult(0, 0, '', '');
      final provider = TunnelProvider(
        storage: storage,
        deps: _LocalDependencies(dir),
        portMonitor: PortMonitorService(runner: emptyCommand),
        docker: DockerService(runner: emptyCommand),
        cloudflareApiFactory: (_) => api,
      );
      addTearDown(() async {
        provider.dispose();
        // Wait for any final history snapshot before removing the temporary dir.
        await provider.usage.loadFrom(storage.usageHistoryFile);
      });
      FileSystemException? rejected;
      try {
        await provider.init();
      } on FileSystemException catch (error) {
        rejected = error;
      }
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (provider.isSyncingCloudflare &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(provider.isSyncingCloudflare, isFalse);
      if (damaged) {
        expect(await storage.file.readAsString(), json);
        expect(rejected?.path, storage.file.path);
        expect(api.verifications, 0);
        expect(await storage.deviceIdentityFile.exists(), isFalse);
      } else {
        expect(rejected, isNull);
        expect(api.verifications, 1);
        final loaded = await StorageService(storage.file).load();
        expect(loaded.tunnels.map((t) => t.id), ['a', 'b']);
        expect(loaded.settings.cloudflareAccountId, 'account');
      }
    });
  }

  for (final invalidConfig in [true, false]) {
    final label = invalidConfig ? '配置' : '统计';
    test('启动时$label损坏会停止初始化并阻止保存', () async {
      final dir = await Directory.systemTemp.createTemp('startup-read-');
      addTearDown(() => dir.delete(recursive: true));
      final storage = StorageService(File('${dir.path}/config.json'));
      final config = invalidConfig
          ? '{"settings":[]}'
          : '{"settings":{"detailedLogs":true}}';
      final history = invalidConfig
          ? '{"days":{"2026-12-24":[9,7]}}'
          : '{"days":[]}';
      await storage.file.writeAsString(config);
      await storage.usageHistoryFile.writeAsString(history);
      final provider = TunnelProvider(
        storage: storage,
        deps: _UnusedDependencies(),
      );
      addTearDown(provider.dispose);
      final damaged = invalidConfig ? storage.file : storage.usageHistoryFile;
      await expectLater(
        provider.init(),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.path,
            'path',
            damaged.path,
          ),
        ),
      );
      expect(await storage.deviceIdentityFile.exists(), isFalse);
      expect(
        await File('${damaged.path}.bak').readAsString(),
        invalidConfig ? config : history,
      );
      await expectLater(
        provider.flushUsageHistory(),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        provider.saveSettings(),
        throwsA(isA<FileSystemException>()),
      );
      expect(await storage.file.readAsString(), config);
      expect(await storage.usageHistoryFile.readAsString(), history);
    });
  }
}

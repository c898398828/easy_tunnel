import 'dart:io';

import 'package:easy_tunnel/providers/tunnel_provider.dart';
import 'package:easy_tunnel/services/dependency_service.dart';
import 'package:easy_tunnel/services/storage_service.dart';
import 'package:flutter_test/flutter_test.dart';

class _UnusedDependencies implements DependencyService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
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

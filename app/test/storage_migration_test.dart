import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:easy_tunnel/services/storage_service.dart';
import 'package:easy_tunnel/services/usage_history_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:crypto/crypto.dart';

void main() {
  late Directory temporary;
  late String executable;
  late String appData;
  late Directory fallback;
  late File marker;
  late StorageService portable;
  late StorageService target;
  const portableConfig = '{"settings":{"metricsPort":23001}}';
  const fallbackConfig = '{"settings":{"metricsPort":23002}}';
  const portableHistory = '{"days":{"2026-12-24":[9,7]}}';
  const fallbackHistory = '{"days":{"2026-12-24":[5,3]}}';

  Future<StorageService> reopen({bool writable = false}) =>
      StorageService.createForInstallation(
        executablePath: executable,
        appDataPath: appData,
        deviceFile: File(path.join(temporary.path, 'device.json')),
        legacyDirectoryProvider: () async =>
            Directory(path.join(temporary.path, 'legacy')),
        writeProbe: writable
            ? null
            : (_) => throw const FileSystemException('read-only'),
      );

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('migration-protection-');
    final installation = await Directory(path.join(temporary.path, 'portable'))
        .create();
    executable = path.join(installation.path, 'easy_tunnel.exe');
    appData = path.join(temporary.path, 'appdata');
    portable = await reopen(writable: true);
    await portable.file.writeAsString(portableConfig);
    await portable.usageHistoryFile.writeAsString(portableHistory);
    fallback = getPreferredBaseDir(
      executablePath: executable,
      appDataPath: appData,
      writeProbe: (_) => throw const FileSystemException('read-only'),
    );
    marker = File(path.join(fallback.path, 'active-data'));
    target = StorageService(
      File(path.join(fallback.path, 'data', 'config.json')),
    );
    await target.file.parent.create(recursive: true);
    await target.file.writeAsString(fallbackConfig);
    await target.usageHistoryFile.writeAsString(fallbackHistory);
  });

  tearDown(() => temporary.delete(recursive: true));

  Future<File> prepareInterruptedMigration({
    bool markerExisted = true,
    bool committed = false,
  }) async {
    await target.file.setLastModified(DateTime.utc(2020));
    await portable.file.setLastModified(DateTime.utc(2021));
    if (!markerExisted) await marker.delete();
    final staging = await Directory(path.join(fallback.path, 'data-migration'))
        .create(recursive: true);
    final originals = {
      'history': target.usageHistoryFile,
      'config': target.file,
      'location': marker,
    };
    final files = <String, bool>{};
    final metadata = <String, Map<String, dynamic>>{};
    final replacements = {
      'history': utf8.encode(portableHistory),
      'config': utf8.encode(portableConfig),
      'location': utf8.encode('appdata'),
    };
    for (final entry in originals.entries) {
      final exists = await entry.value.exists();
      files[entry.key] = exists;
      final bytes = exists ? await entry.value.readAsBytes() : null;
      metadata[entry.key] = {
        'length': bytes?.length ?? 0,
        'modified': exists
            ? (await entry.value.lastModified()).microsecondsSinceEpoch
            : null,
        'sha256': bytes == null ? null : sha256.convert(bytes).toString(),
        'newSha256': sha256.convert(replacements[entry.key]!).toString(),
      };
      if (exists) {
        await File(path.join(staging.path, '${entry.key}.old'))
            .writeAsBytes(bytes!, flush: true);
      }
      await File(path.join(staging.path, '${entry.key}.new'))
          .writeAsBytes(replacements[entry.key]!, flush: true);
    }
    final journal = File(path.join(staging.path, 'state.json'));
    await journal.writeAsString(
      jsonEncode({
        'version': 2,
        'id': '00000000-0000-4000-8000-000000000001',
        'phase': committed ? 'committed' : 'prepared',
        'base': 'appdata',
        'files': files,
        'metadata': metadata,
        'committed': committed,
      }),
      flush: true,
    );
    await target.usageHistoryFile.writeAsString(portableHistory);
    await target.file.writeAsString(portableConfig);
    await marker.writeAsString('appdata');
    return journal;
  }

  test('源统计不存在时切换目录会清除回退目录的旧统计', () async {
    await portable.usageHistoryFile.delete();
    final migrated = await reopen();
    expect((await migrated.load()).settings.metricsPort, 23001);
    expect(await migrated.usageHistoryFile.exists(), isFalse);
    final history = UsageHistory();
    await history.loadFrom(migrated.usageHistoryFile);
    history.checkRead();
    expect(history.dayCount(DateTime(2026, 12, 24)), 0);
    expect(await portable.file.readAsString(), portableConfig);
  });

  test('源配置读取异常发生在任何目标替换之前', () async {
    await portable.file.delete();
    await Directory(portable.file.path).create();
    await expectLater(
      reopen(),
      throwsA(
        isA<FileSystemException>().having(
          (error) => path.normalize(error.path ?? ''),
          'source path',
          path.normalize(portable.file.path),
        ),
      ),
    );
    expect(await target.file.readAsString(), fallbackConfig);
    expect(await target.usageHistoryFile.readAsString(), fallbackHistory);
    expect(await marker.readAsString(), 'portable');
  });

  for (final markerExisted in [true, false]) {
    test('中断迁移恢复原件、时间戳和目录选择 marker=$markerExisted', () async {
      final journal = await prepareInterruptedMigration(
        markerExisted: markerExisted,
      );
      final reopened = await reopen(writable: true);
      expect(path.equals(reopened.file.path, portable.file.path), isTrue);
      expect(await target.file.readAsString(), fallbackConfig);
      expect(await target.usageHistoryFile.readAsString(), fallbackHistory);
      expect((await target.file.lastModified()).toUtc(), DateTime.utc(2020));
      expect(await marker.readAsString(), 'portable');
      expect(await journal.parent.exists(), isFalse);
    });
  }

  for (final missing in [true, false]) {
    test('恢复副本缺失或截断时阻止部分恢复 missing=$missing', () async {
      final journal = await prepareInterruptedMigration();
      final configCopy = File(path.join(journal.parent.path, 'config.old'));
      if (missing) {
        await configCopy.delete();
      } else {
        await configCopy.writeAsString('truncated');
      }
      await expectLater(
        reopen(writable: true),
        throwsA(isA<FileSystemException>()),
      );
      expect(await target.file.readAsString(), portableConfig);
      expect(await target.usageHistoryFile.readAsString(), portableHistory);
      expect(await marker.readAsString(), 'appdata');
      expect(await journal.exists(), isTrue);

      await configCopy.writeAsString(fallbackConfig);
      final recovered = await reopen(writable: true);
      expect(path.equals(recovered.file.path, portable.file.path), isTrue);
      expect(await target.file.readAsString(), fallbackConfig);
      expect(await target.usageHistoryFile.readAsString(), fallbackHistory);
    });
  }

  test('提交成功后的残留记录只清理暂存目录', () async {
    final journal = await prepareInterruptedMigration(committed: true);
    for (final name in ['config.old', 'history.old', 'location.old']) {
      await File(path.join(journal.parent.path, name)).delete();
    }
    final reopened = await reopen(writable: true);
    expect(path.equals(reopened.file.path, target.file.path), isTrue);
    expect(await reopened.file.readAsString(), portableConfig);
    expect(await reopened.usageHistoryFile.readAsString(), portableHistory);
    expect(await marker.readAsString(), 'appdata');
    expect(await journal.parent.exists(), isFalse);
  });

  test('回滚状态已提交时重启可清理剩余副本', () async {
    final journal = await prepareInterruptedMigration();
    final state =
        jsonDecode(await journal.readAsString()) as Map<String, dynamic>;
    for (final entry in {
      'history': target.usageHistoryFile,
      'config': target.file,
      'location': marker,
    }.entries) {
      await entry.value.writeAsBytes(
        await File(path.join(journal.parent.path, '${entry.key}.old'))
            .readAsBytes(),
      );
      await entry.value.setLastModified(
        DateTime.fromMicrosecondsSinceEpoch(
          state['metadata'][entry.key]['modified'] as int,
        ),
      );
    }
    state['phase'] = 'rolled_back';
    await journal.writeAsString(jsonEncode(state));
    await File(path.join(journal.parent.path, 'history.old')).delete();
    final reopened = await reopen(writable: true);
    expect(path.equals(reopened.file.path, portable.file.path), isTrue);
    expect(await target.file.readAsString(), fallbackConfig);
    expect(await target.usageHistoryFile.readAsString(), fallbackHistory);
    expect(await marker.readAsString(), 'portable');
    expect(await journal.parent.exists(), isFalse);
  });

  for (final defect in ['missing location', 'unknown target', 'invalid time']) {
    test('损坏的迁移记录在恢复写入前被拒绝 $defect', () async {
      final journal = await prepareInterruptedMigration();
      final original = await journal.readAsString();
      final state = jsonDecode(original) as Map<String, dynamic>;
      switch (defect) {
        case 'missing location':
          (state['files'] as Map).remove('location');
        case 'unknown target':
          (state['files'] as Map)['unexpected'] = false;
        case 'invalid time':
          (state['metadata'] as Map)['config']['modified'] =
              9223372036854775807;
      }
      await journal.writeAsString(jsonEncode(state));
      await expectLater(
        reopen(writable: true),
        throwsA(isA<FileSystemException>()),
      );
      expect(await target.file.readAsString(), portableConfig);
      expect(await target.usageHistoryFile.readAsString(), portableHistory);
      expect(await marker.readAsString(), 'appdata');
      expect(await journal.exists(), isTrue);
      await journal.writeAsString(original);
      final recovered = await reopen(writable: true);
      expect(path.equals(recovered.file.path, portable.file.path), isTrue);
    });
  }

  test('Windows 配置替换被占用时恢复先前统计，解除占用后可重试', () async {
    final escaped = target.file.path.replaceAll("'", "''");
    final script =
        r'$held = [IO.File]::Open('
        "'$escaped', [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read); "
        r"[Console]::WriteLine('ready'); [Console]::ReadLine() | Out-Null; $held.Dispose()";
    final process = await Process.start('powershell.exe', [
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      script,
    ]);
    try {
      expect(
        await process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first
            .timeout(const Duration(seconds: 10)),
        'ready',
      );
      await expectLater(reopen(), throwsA(isA<FileSystemException>()));
      expect(await target.file.readAsString(), fallbackConfig);
      expect(await target.usageHistoryFile.readAsString(), fallbackHistory);
      expect(await marker.readAsString(), 'portable');
      expect(
        await File(path.join(fallback.path, 'data-migration', 'state.json'))
            .exists(),
        isFalse,
      );
    } finally {
      process.stdin.writeln('release');
      await process.stdin.close();
      await process.exitCode.timeout(
        const Duration(seconds: 10),
        onTimeout: () {
          process.kill();
          return -1;
        },
      );
    }
    final recovered = await reopen();
    expect(await recovered.file.readAsString(), portableConfig);
    expect(await recovered.usageHistoryFile.readAsString(), portableHistory);
    expect(await marker.readAsString(), 'appdata');
    expect(
      await Directory(path.join(fallback.path, 'data-migration')).exists(),
      isFalse,
    );
  }, skip: !Platform.isWindows);

  test('同一安装的并发初始化共用迁移后的完整数据', () async {
    final opened = await Future.wait(List.generate(4, (_) => reopen()));
    for (final storage in opened) {
      expect(path.equals(storage.file.path, target.file.path), isTrue);
      expect(await storage.file.readAsString(), portableConfig);
      expect(await storage.usageHistoryFile.readAsString(), portableHistory);
    }
    expect(await marker.readAsString(), 'appdata');
  });

  test('等长恢复原件被改写时摘要检查保留两边与日志', () async {
    final journal = await prepareInterruptedMigration();
    final original = File(path.join(journal.parent.path, 'config.old'));
    final corrupted = fallbackConfig.replaceFirst('23002', '23009');
    expect(utf8.encode(corrupted).length, utf8.encode(fallbackConfig).length);
    await original.writeAsString(corrupted);
    await expectLater(
      reopen(writable: true),
      throwsA(isA<FileSystemException>()),
    );
    expect(await target.file.readAsString(), portableConfig);
    expect(await target.usageHistoryFile.readAsString(), portableHistory);
    expect(await original.readAsString(), corrupted);
    expect(await journal.exists(), isTrue);
  });

  test('原件不存在标志与多余原件冲突时在恢复前拒绝', () async {
    final journal = await prepareInterruptedMigration();
    final state =
        jsonDecode(await journal.readAsString()) as Map<String, dynamic>;
    state['files']['config'] = false;
    state['metadata']['config']['sha256'] = null;
    state['metadata']['config']['length'] = 0;
    state['metadata']['config']['modified'] = null;
    await journal.writeAsString(jsonEncode(state));
    await expectLater(
      reopen(writable: true),
      throwsA(isA<FileSystemException>()),
    );
    expect(await target.file.readAsString(), portableConfig);
    expect(
      await File(path.join(journal.parent.path, 'config.old')).readAsString(),
      fallbackConfig,
    );
    expect(await journal.exists(), isTrue);
  });

  for (final unexpectedOld in [true, false]) {
    test('提交后残留原件或准备文件有冲突时保留证据 old=$unexpectedOld', () async {
      final journal = await prepareInterruptedMigration(committed: true);
      final state =
          jsonDecode(await journal.readAsString()) as Map<String, dynamic>;
      final evidence = File(
        path.join(
          journal.parent.path,
          unexpectedOld ? 'config.old' : 'history.new',
        ),
      );
      if (unexpectedOld) {
        state['files']['config'] = false;
        state['metadata']['config']['sha256'] = null;
        state['metadata']['config']['length'] = 0;
        state['metadata']['config']['modified'] = null;
      } else {
        state['metadata']['history']['newSha256'] = null;
        await target.usageHistoryFile.delete();
      }
      await journal.writeAsString(jsonEncode(state));
      final bytes = await evidence.readAsBytes();
      await expectLater(
        reopen(writable: true),
        throwsA(isA<FileSystemException>()),
      );
      expect(await evidence.readAsBytes(), bytes);
      expect(await journal.exists(), isTrue);
      expect(await target.file.readAsString(), portableConfig);
    });
  }

  Future<void> restoreOriginalTargets(File journal) async {
    final state =
        jsonDecode(await journal.readAsString()) as Map<String, dynamic>;
    for (final entry in {
      'history': target.usageHistoryFile,
      'config': target.file,
      'location': marker,
    }.entries) {
      await entry.value.writeAsBytes(
        await File(path.join(journal.parent.path, '${entry.key}.old'))
            .readAsBytes(),
      );
      await entry.value.setLastModified(
        DateTime.fromMicrosecondsSinceEpoch(
          state['metadata'][entry.key]['modified'] as int,
        ),
      );
    }
  }

  test('准备中的完整 next 日志在主日志缺失时可恢复旧状态', () async {
    final journal = await prepareInterruptedMigration();
    await restoreOriginalTargets(journal);
    final state =
        jsonDecode(await journal.readAsString()) as Map<String, dynamic>;
    state['phase'] = 'preparing';
    await journal.writeAsString(jsonEncode(state));
    await journal.rename(path.join(journal.parent.path, 'state.next.json'));
    final reopened = await reopen(writable: true);
    expect(path.equals(reopened.file.path, portable.file.path), isTrue);
    expect(await target.file.readAsString(), fallbackConfig);
    expect(await marker.readAsString(), 'portable');
    expect(await journal.parent.exists(), isFalse);
  });

  test('只有恢复快照而缺失两份日志时保留材料并阻止猜测', () async {
    final journal = await prepareInterruptedMigration();
    await journal.delete();
    await expectLater(
      reopen(writable: true),
      throwsA(isA<FileSystemException>()),
    );
    expect(
      await File(path.join(journal.parent.path, 'config.old')).readAsString(),
      fallbackConfig,
    );
    expect(await target.file.readAsString(), portableConfig);
  });

  for (final committed in [true, false]) {
    test('另一事务的 next 日志在恢复写入前被拒绝 committed=$committed', () async {
      final journal = await prepareInterruptedMigration(committed: committed);
      final pending =
          jsonDecode(await journal.readAsString()) as Map<String, dynamic>;
      pending['id'] = '00000000-0000-4000-8000-000000000002';
      final next = File(path.join(journal.parent.path, 'state.next.json'));
      await next.writeAsString(jsonEncode(pending));
      final original = await journal.readAsBytes();
      await expectLater(
        reopen(writable: true),
        throwsA(isA<FileSystemException>()),
      );
      expect(await journal.readAsBytes(), original);
      expect(await next.exists(), isTrue);
      expect(await target.file.readAsString(), portableConfig);
      expect(await target.usageHistoryFile.readAsString(), portableHistory);
    });
  }

  test('旧版提交日志的残留原件截断时保留全部材料', () async {
    final journal = await prepareInterruptedMigration(committed: true);
    final state =
        jsonDecode(await journal.readAsString()) as Map<String, dynamic>;
    state.remove('version');
    state.remove('id');
    state.remove('phase');
    await journal.writeAsString(jsonEncode(state));
    final original = File(path.join(journal.parent.path, 'config.old'));
    await original.writeAsString('truncated');
    await expectLater(
      reopen(writable: true),
      throwsA(isA<FileSystemException>()),
    );
    expect(await original.readAsString(), 'truncated');
    expect(await journal.exists(), isTrue);
    expect(await target.file.readAsString(), portableConfig);
  });

  for (final changedTime in [false, true]) {
    test('旧日志只在目标原件和时间均一致时自动收尾 changed=$changedTime', () async {
      final journal = await prepareInterruptedMigration();
      await restoreOriginalTargets(journal);
      final state =
          jsonDecode(await journal.readAsString()) as Map<String, dynamic>;
      state.remove('version');
      state.remove('id');
      state.remove('phase');
      await journal.writeAsString(jsonEncode(state));
      if (changedTime) {
        await target.file.setLastModified(DateTime.utc(2022));
        await expectLater(
          reopen(writable: true),
          throwsA(isA<FileSystemException>()),
        );
        expect(await journal.exists(), isTrue);
        expect((await target.file.lastModified()).toUtc(), DateTime.utc(2022));
      } else {
        final reopened = await reopen(writable: true);
        expect(path.equals(reopened.file.path, portable.file.path), isTrue);
        expect(await journal.parent.exists(), isFalse);
      }
    });
  }

  test('Windows 数据目录联接越界时保留外部数据并停止初始化', () async {
    final outside = await Directory(path.join(temporary.path, 'outside'))
        .create();
    final evidence = File(path.join(outside.path, 'config.json'));
    await evidence.writeAsString('external-user-data');
    await portable.file.delete();
    await portable.usageHistoryFile.delete();
    await portable.file.parent.delete();
    final directoryPath = portable.file.parent.path;
    final result = await Process.run('powershell.exe', [
      '-NoProfile',
      '-Command',
      'New-Item -ItemType Junction -Path \u0027${directoryPath.replaceAll("'", "''")}\u0027 -Target \u0027${outside.path.replaceAll("'", "''")}\u0027 | Out-Null',
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    try {
      await expectLater(
        reopen(writable: true),
        throwsA(isA<FileSystemException>()),
      );
      expect(await evidence.readAsString(), 'external-user-data');
      expect(await marker.readAsString(), 'portable');
    } finally {
      await Link(directoryPath).delete();
    }
  }, skip: !Platform.isWindows);

  test('Windows 独立 isolate 初始化使用同一迁移锁', () async {
    final executablePath = executable;
    final appDataPath = appData;
    final results = await Future.wait(
      List.generate(
        4,
        (_) => _readInstallationInIsolate(executablePath, appDataPath),
      ),
    );
    expect(results, everyElement(23001));
    expect(await target.file.readAsString(), portableConfig);
    expect(await target.usageHistoryFile.readAsString(), portableHistory);
  }, skip: !Platform.isWindows);
}

Future<int> _readInstallation(String executable, String appData) async {
  final storage = await StorageService.createForInstallation(
    executablePath: executable,
    appDataPath: appData,
    legacyDirectoryProvider: () async =>
        Directory(path.join(appData, 'legacy')),
    writeProbe: (_) => throw const FileSystemException('read-only'),
  );
  final config = await storage.load();
  storage.checkRead();
  return config.settings.metricsPort;
}

Future<int> _readInstallationInIsolate(String executable, String appData) =>
    Isolate.run(() => _readInstallation(executable, appData));

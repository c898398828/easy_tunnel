import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easy_tunnel/providers/tunnel_provider.dart';
import 'package:easy_tunnel/services/dependency_service.dart';
import 'package:easy_tunnel/services/docker_service.dart';
import 'package:easy_tunnel/services/port_monitor_service.dart';
import 'package:easy_tunnel/services/storage_service.dart';
import 'package:easy_tunnel/ui/settings_page.dart';
import 'package:easy_tunnel/ui/widgets/modern_switch.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

class _SettingsStorage extends StorageService {
  _SettingsStorage() : super(File('unused-settings.json'));

  @override
  Future<void> save(AppConfig config) async {}
}

class _SettingsProvider extends TunnelProvider {
  final changes = <Map<String, dynamic>>[];
  final settingsAtCommit = <Map<String, dynamic>>[];
  bool failSave = true;

  _SettingsProvider()
    : super(
        storage: _SettingsStorage(),
        deps: DependencyService(Directory.systemTemp),
        portMonitor: PortMonitorService(
          runner: (executable, arguments) async => ProcessResult(0, 0, '', ''),
        ),
        docker: DockerService(
          runner: (executable, arguments) async => ProcessResult(0, 0, '', ''),
        ),
      );

  @override
  Future<void> updateSettings(Map<String, dynamic> change) async {
    changes.add(Map.of(change));
    settingsAtCommit.add(settings.toJson());
    if (failSave) {
      throw const FileSystemException('Bearer test-secret-must-stay-hidden');
    }
    settings = AppSettings.fromJson({...settings.toJson(), ...change});
    notifyListeners();
  }
}

class _StartupRunner {
  Map<String, dynamic> state;
  final writes = <Map<String, dynamic>>[];
  int reads = 0;
  bool failRead = false;
  bool failChange = false;
  bool failRollback = false;
  bool failRecoveryRead = false;
  Completer<void>? readGate;

  _StartupRunner(this.state);

  Future<ProcessResult> call(String executable, List<String> arguments) async {
    expectSync(executable, 'powershell.exe');
    final script = arguments.last;
    final encoded = RegExp(r"FromBase64String\('([^']+)'\)").firstMatch(script);
    if (encoded == null) {
      reads++;
      if (reads == 1 && readGate != null) await readGate!.future;
      if (failRead || (reads > 1 && failRecoveryRead)) {
        return ProcessResult(0, 1, '', 'read denied');
      }
      return ProcessResult(0, 0, jsonEncode(state), '');
    }
    final change = jsonDecode(
      utf8.decode(base64Decode(encoded.group(1)!)),
    ) as Map<String, dynamic>;
    writes.add(change);
    if (writes.length == 2 && failRollback) {
      return ProcessResult(0, 1, '', 'restore denied');
    }
    state = change;
    if (writes.length == 1 && failChange) {
      return ProcessResult(0, 1, '', 'write interrupted');
    }
    return ProcessResult(0, 0, '', '');
  }
}

Future<void> _pumpSettings(
  WidgetTester tester,
  _SettingsProvider provider,
  _StartupRunner runner,
) async {
  tester.view.physicalSize = const Size(1200, 1400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  addTearDown(provider.dispose);
  await tester.pumpWidget(
    ChangeNotifierProvider<TunnelProvider>.value(
      value: provider,
      child: MaterialApp(
        home: Scaffold(body: SettingsPage(startupRunner: runner.call)),
      ),
    ),
  );
}

ModernSwitch _switch(WidgetTester tester, int index) =>
    tester.widgetList<ModernSwitch>(find.byType(ModernSwitch)).elementAt(index);

void main() {
  for (final (index, field) in [
    (0, 'autoCheckUpdates'),
    (1, 'detailedLogs'),
    (2, 'closeToTray'),
  ]) {
    testWidgets('保存失败的开关值不会进入后续提交 $field', (tester) async {
      final provider = _SettingsProvider();
      final runner = _StartupRunner({'exists': false});
      await _pumpSettings(tester, provider, runner);
      final original = provider.settings.toJson()[field] as bool;
      _switch(tester, index).onChanged(!original);
      await tester.pumpAndSettle();
      expect(provider.settings.toJson()[field], original);
      expect(provider.settingsAtCommit.single[field], original);
      expect(provider.changes.single, {field: !original});
      expect(find.textContaining('test-secret-must-stay-hidden'), findsNothing);

      provider.failSave = false;
      _switch(tester, index).onChanged(!original);
      await tester.pumpAndSettle();
      expect(provider.settings.toJson()[field], !original);
      expect(provider.settingsAtCommit.last[field], original);
      expect(runner.writes, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  final snapshots = <Map<String, dynamic>>[
    {'exists': false},
    {
      'exists': true,
      'kind': 'String',
      'value': '"C:\\old app\\old.exe" --start',
    },
    {
      'exists': true,
      'kind': 'ExpandString',
      'value': '"%LOCALAPPDATA%\\旧版本\\old.exe"',
    },
    {
      'exists': true,
      'kind': 'MultiString',
      'value': ['a', '', 'b'],
    },
    {'exists': true, 'kind': 'DWord', 'value': '-1'},
    {'exists': true, 'kind': 'QWord', 'value': '9223372036854775807'},
    {'exists': true, 'kind': 'Binary', 'value': 'AAEC/w=='},
    {'exists': true, 'kind': 'None', 'value': 'AAEC/w=='},
  ];
  for (final snapshot in snapshots) {
    testWidgets('配置保存失败后精确恢复开机启动项 ${snapshot['kind'] ?? 'absent'}', (
      tester,
    ) async {
      final provider = _SettingsProvider();
      final runner = _StartupRunner(Map.of(snapshot));
      await _pumpSettings(tester, provider, runner);
      _switch(tester, 3).onChanged(true);
      await tester.pumpAndSettle();
      expect(runner.writes, hasLength(2));
      expect(runner.writes.first, {
        'exists': true,
        'kind': 'String',
        'value': '"${Platform.resolvedExecutable}"',
      });
      expect(runner.writes.last, snapshot);
      expect(runner.state, snapshot);
      expect(provider.settings.launchAtStartup, isFalse);
      expect(provider.settingsAtCommit.single['launchAtStartup'], isFalse);
      expect(find.textContaining('test-secret-must-stay-hidden'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('启动项不可读时保持注册表与配置状态', (tester) async {
    final provider = _SettingsProvider()..failSave = false;
    final runner = _StartupRunner({'exists': false})..failRead = true;
    await _pumpSettings(tester, provider, runner);
    _switch(tester, 3).onChanged(true);
    await tester.pumpAndSettle();
    expect(runner.writes, isEmpty);
    expect(provider.changes, isEmpty);
    expect(provider.settings.launchAtStartup, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('注册表写入中断也补偿到旧值', (tester) async {
    final provider = _SettingsProvider()..failSave = false;
    final original = {'exists': true, 'kind': 'ExpandString', 'value': '%OLD%'};
    final runner = _StartupRunner(Map.of(original))..failChange = true;
    await _pumpSettings(tester, provider, runner);
    _switch(tester, 3).onChanged(true);
    await tester.pumpAndSettle();
    expect(runner.state, original);
    expect(provider.changes, isEmpty);
    expect(provider.settings.launchAtStartup, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('补偿失败时展示实际启动项状态', (tester) async {
    final provider = _SettingsProvider();
    final runner = _StartupRunner({'exists': false})..failRollback = true;
    await _pumpSettings(tester, provider, runner);
    _switch(tester, 3).onChanged(true);
    await tester.pumpAndSettle();
    expect(provider.settings.launchAtStartup, isFalse);
    expect(_switch(tester, 3).value, isTrue);
    expect(find.text('启动项存在，配置待核对'), findsOneWidget);
    expect(find.textContaining('开机启动项恢复失败'), findsWidgets);
    expect(find.textContaining('test-secret-must-stay-hidden'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('补偿失败且无法回读时提示待核对', (tester) async {
    final provider = _SettingsProvider();
    final runner = _StartupRunner({'exists': false})
      ..failRollback = true
      ..failRecoveryRead = true;
    await _pumpSettings(tester, provider, runner);
    _switch(tester, 3).onChanged(true);
    await tester.pumpAndSettle();
    expect(provider.settings.launchAtStartup, isFalse);
    expect(find.text('启动项状态待核对'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('未完成的启动项事务阻止重复提交', (tester) async {
    final provider = _SettingsProvider()..failSave = false;
    final gate = Completer<void>();
    final runner = _StartupRunner({'exists': false})..readGate = gate;
    await _pumpSettings(tester, provider, runner);
    _switch(tester, 3).onChanged(true);
    _switch(tester, 3).onChanged(true);
    await tester.pump();
    expect(runner.reads, 1);
    expect(runner.writes, isEmpty);
    gate.complete();
    await tester.pumpAndSettle();
    expect(runner.writes, hasLength(1));
    expect(provider.changes, hasLength(1));
    expect(provider.settings.launchAtStartup, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('更新渠道保存失败时保留旧渠道', (tester) async {
    final provider = _SettingsProvider();
    final runner = _StartupRunner({'exists': false});
    await _pumpSettings(tester, provider, runner);
    final original = provider.settings.updateChannel;
    await tester.tap(find.text('候选版'));
    await tester.pumpAndSettle();
    expect(provider.settings.updateChannel, original);
    expect(provider.changes.single, {'updateChannel': 'rc'});
    expect(provider.settingsAtCommit.single['updateChannel'], original);
    expect(find.textContaining('test-secret-must-stay-hidden'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

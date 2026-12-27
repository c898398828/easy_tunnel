import 'dart:io';

import 'package:easy_tunnel/models/tunnel_model.dart';
import 'package:easy_tunnel/providers/tunnel_provider.dart';
import 'package:easy_tunnel/services/cloudflare_api_service.dart';
import 'package:easy_tunnel/services/dependency_service.dart';
import 'package:easy_tunnel/services/docker_service.dart';
import 'package:easy_tunnel/services/port_monitor_service.dart';
import 'package:easy_tunnel/services/storage_service.dart';
import 'package:easy_tunnel/ui/widgets/new_tunnel_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

class _DialogStorage extends StorageService {
  _DialogStorage() : super(File('unused-dialog.json'));

  @override
  Future<void> save(AppConfig config) async {}
}

const _zoneA = CloudflareZone(
  id: 'zone-a',
  name: 'a.example.com',
  accountId: 'account-a',
);
const _zoneB = CloudflareZone(
  id: 'zone-b',
  name: 'b.example.com',
  accountId: 'account-a',
);
const _tunnelA = CloudflareTunnelSummary(
  id: 'tunnel-a',
  name: 'cloud-a',
  status: 'inactive',
);
const _tunnelB = CloudflareTunnelSummary(
  id: 'tunnel-b',
  name: 'cloud-b',
  status: 'inactive',
);

class _DialogProvider extends TunnelProvider {
  final cloudWrites = <Map<String, dynamic>>[];
  bool currentSnapshot = true;
  bool failProbe = false;
  bool dnsConflict = false;

  @override
  Future<PortStatus> inspectPort(int port) async {
    if (failProbe) throw const ProcessException('netstat', []);
    return PortStatus(port: port, inUse: false);
  }

  _DialogProvider()
    : super(
        storage: _DialogStorage(),
        deps: DependencyService(Directory.systemTemp),
        portMonitor: PortMonitorService(
          runner: (executable, arguments) async => ProcessResult(0, 0, '', ''),
        ),
        docker: DockerService(
          runner: (executable, arguments) async => ProcessResult(0, 0, '', ''),
        ),
      ) {
    settings.cloudflareAuthMode = 'api';
    settings.cloudflareAccountId = 'account-a';
    settings.cloudflareApiToken = 'test-api-token-a';
    cloudflareZones = [_zoneA, _zoneB];
    cloudflareTunnels = [_tunnelA, _tunnelB];
  }

  @override
  bool get hasCurrentCloudflareSnapshot => currentSnapshot;

  void refresh() => notifyListeners();

  @override
  Future<TunnelModel> createAutoCloudflareCustomTunnel({
    String? id,
    required String name,
    required int targetPort,
    String? dockerContainerName,
    required String zoneId,
    required String zoneName,
    String? preferredLabel,
  }) async {
    cloudWrites.add({'zoneId': zoneId, 'zoneName': zoneName, 'name': name});
    return TunnelModel(id: 'created', name: name, targetPort: targetPort);
  }

  @override
  Future<TunnelModel> createCloudflareCustomTunnel({
    String? id,
    required String name,
    required int targetPort,
    String? dockerContainerName,
    required String zoneId,
    required String hostname,
    String? existingTunnelId,
    CloudflareDnsConflictException? confirmedDns,
  }) async {
    cloudWrites.add({
      'zoneId': zoneId,
      'hostname': hostname,
      'existingTunnelId': existingTunnelId,
      'name': name,
    });
    if (dnsConflict) {
      throw CloudflareDnsConflictException(
        hostname: hostname,
        targetContent: 'new.cfargotunnel.com',
        conflictingRecords: const [],
      );
    }
    return TunnelModel(id: 'created', name: name, targetPort: targetPort);
  }
}

Future<void> _pumpDialog(
  WidgetTester tester,
  _DialogProvider provider, {
  String mode = '自动专属域名',
}) async {
  tester.view.physicalSize = const Size(1200, 1400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  addTearDown(provider.dispose);
  await tester.pumpWidget(
    ChangeNotifierProvider<TunnelProvider>.value(
      value: provider,
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => const NewTunnelDialog(),
              ),
              child: const Text('打开新建弹窗'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开新建弹窗'));
  await tester.pumpAndSettle();
  await tester.enterText(_field('例如: 业务前端开发服务'), 'web-service');
  await tester.tap(find.text(mode));
  await tester.pumpAndSettle();
}

Finder _field(String hint) => find.byWidgetPredicate(
  (widget) => widget is TextField && widget.decoration?.hintText == hint,
);

DropdownButtonFormField<String> _dropdown(WidgetTester tester, int index) =>
    tester
        .widgetList<DropdownButtonFormField<String>>(
          find.byType(DropdownButtonFormField<String>),
        )
        .elementAt(index);

Future<void> _selectZone(WidgetTester tester, String id) async {
  _dropdown(tester, 1).onChanged!(id);
  await tester.pumpAndSettle();
}

Future<void> _selectExisting(WidgetTester tester, String id) async {
  await tester.tap(find.text('绑定已有 Tunnel'));
  await tester.pumpAndSettle();
  _dropdown(tester, 2).onChanged!(id);
  await tester.pumpAndSettle();
}

Iterable<String?> _dropdownIds(WidgetTester tester, int index) {
  final button = tester.widget<DropdownButton<String>>(
    find.descendant(
      of: find.byType(DropdownButtonFormField<String>).at(index),
      matching: find.byType(DropdownButton<String>),
    ),
  );
  return button.items!.map((item) => item.value);
}

void main() {
  testWidgets('端口探测失败可重试，不能误报空闲', (tester) async {
    final provider = _DialogProvider()..failProbe = true;
    await _pumpDialog(tester, provider);
    await tester.enterText(_field('8080'), '8080');
    await tester.tap(find.text('探测端口占用'));
    await tester.pumpAndSettle();
    expect(find.textContaining('暂时无法确认端口'), findsOneWidget);
    expect(find.textContaining('端口 8080 空闲'), findsNothing);
    provider.failProbe = false;
    await tester.tap(find.text('探测端口占用'));
    await tester.pumpAndSettle();
    expect(find.textContaining('暂时无法确认端口'), findsNothing);
    expect(find.textContaining('端口 8080 空闲'), findsOneWidget);
  });
  testWidgets('新建时要求明确选择主域名', (tester) async {
    final provider = _DialogProvider();
    await _pumpDialog(tester, provider);
    expect(_dropdown(tester, 1).initialValue, isNull);
    await tester.tap(find.text('保存并加入'));
    await tester.pumpAndSettle();
    expect(provider.cloudWrites, isEmpty);
    expect(find.text('请同步 Cloudflare 当前账号并明确选择一个主域名'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('按 ID 重新定位刷新后的主域名对象', (tester) async {
    final provider = _DialogProvider();
    await _pumpDialog(tester, provider);
    await _selectZone(tester, 'zone-a');
    provider.cloudflareZones = [
      const CloudflareZone(
        id: 'zone-a',
        name: 'renamed.example.com',
        accountId: 'account-a',
      ),
      _zoneB,
    ];
    provider.refresh();
    await tester.pumpAndSettle();
    expect(_dropdown(tester, 1).initialValue, 'zone-a');
    expect(find.text('renamed.example.com'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('保存并加入'));
    await tester.pumpAndSettle();
    expect(provider.cloudWrites.single['zoneId'], 'zone-a');
    expect(provider.cloudWrites.single['zoneName'], 'renamed.example.com');
  });

  testWidgets('主域名移除后清空选择并阻止云端写入', (tester) async {
    final provider = _DialogProvider();
    await _pumpDialog(tester, provider);
    await _selectZone(tester, 'zone-a');
    provider.cloudflareZones = [_zoneB];
    provider.refresh();
    await tester.pumpAndSettle();
    expect(_dropdown(tester, 1).initialValue, isNull);
    expect(find.textContaining('已选主域名已失效'), findsOneWidget);
    await tester.tap(find.text('保存并加入'));
    await tester.pumpAndSettle();
    expect(provider.cloudWrites, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('重复主域名 ID 全部排除并要求重新选择', (tester) async {
    final provider = _DialogProvider();
    await _pumpDialog(tester, provider);
    await _selectZone(tester, 'zone-a');
    provider.cloudflareZones = [
      _zoneA,
      const CloudflareZone(
        id: 'zone-a',
        name: 'duplicate.example.com',
        accountId: 'account-a',
      ),
      _zoneB,
    ];
    provider.refresh();
    await tester.pumpAndSettle();
    final dropdown = _dropdown(tester, 1);
    expect(dropdown.initialValue, isNull);
    expect(_dropdownIds(tester, 1), ['zone-b']);
    await tester.tap(find.text('保存并加入'));
    await tester.pumpAndSettle();
    expect(provider.cloudWrites, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('关闭冲突提示不会再次提交，保留表单供用户更换域名', (tester) async {
    final provider = _DialogProvider()..dnsConflict = true;
    await _pumpDialog(tester, provider, mode: '自定义域名');
    await _selectZone(tester, 'zone-a');
    await tester.tap(find.text('保存并加入'));
    await tester.pumpAndSettle();
    expect(find.textContaining('请更换域名'), findsOneWidget);
    expect(find.textContaining('覆盖原记录'), findsNothing);
    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();
    expect(provider.cloudWrites, hasLength(1));
    expect(find.text('web-service'), findsOneWidget);
    expect(find.text('保存并加入').hitTestable(), findsOneWidget);
  });

  testWidgets('已有 Tunnel 刷新保留 ID 并使用用户的明确选择', (tester) async {
    final provider = _DialogProvider();
    await _pumpDialog(tester, provider, mode: '自定义域名');
    await _selectZone(tester, 'zone-a');
    await tester.tap(find.text('绑定已有 Tunnel'));
    await tester.pumpAndSettle();
    expect(_dropdown(tester, 2).initialValue, isNull);
    _dropdown(tester, 2).onChanged!('tunnel-a');
    await tester.pumpAndSettle();
    provider.cloudflareTunnels = [
      const CloudflareTunnelSummary(
        id: 'tunnel-a',
        name: 'renamed-tunnel',
        status: 'healthy',
      ),
      _tunnelB,
    ];
    provider.refresh();
    await tester.pumpAndSettle();
    expect(_dropdown(tester, 2).initialValue, 'tunnel-a');
    await tester.tap(find.text('保存并加入'));
    await tester.pumpAndSettle();
    expect(provider.cloudWrites.single['existingTunnelId'], 'tunnel-a');
    expect(provider.cloudWrites.single['hostname'], 't.a.example.com');
    expect(tester.takeException(), isNull);
  });

  for (final duplicate in [false, true]) {
    testWidgets('已有 Tunnel 移除或重复后清空选择 duplicate=$duplicate', (tester) async {
      final provider = _DialogProvider();
      await _pumpDialog(tester, provider, mode: '自定义域名');
      await _selectZone(tester, 'zone-a');
      await _selectExisting(tester, 'tunnel-a');
      provider.cloudflareTunnels = [
        if (duplicate) _tunnelA,
        if (duplicate) _tunnelA,
        _tunnelB,
      ];
      provider.refresh();
      await tester.pumpAndSettle();
      expect(_dropdown(tester, 2).initialValue, isNull);
      expect(_dropdownIds(tester, 2), ['tunnel-b']);
      await tester.tap(find.text('保存并加入'));
      await tester.pumpAndSettle();
      expect(provider.cloudWrites, isEmpty);
      expect(find.text('请选择一个要绑定的已有 Cloudflare Tunnel'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  for (final accountChanged in [false, true]) {
    testWidgets('账号或凭据切换重置资源与域名草稿 accountChanged=$accountChanged', (
      tester,
    ) async {
      final provider = _DialogProvider();
      await _pumpDialog(tester, provider, mode: '自定义域名');
      await _selectZone(tester, 'zone-a');
      await _selectExisting(tester, 'tunnel-a');
      await tester.enterText(_field('子域 (如 t)'), 'chosen');
      if (accountChanged) {
        provider.settings.cloudflareAccountId = 'account-b';
        provider.cloudflareZones = [
          const CloudflareZone(
            id: 'zone-a',
            name: 'new-account.example.com',
            accountId: 'account-b',
          ),
        ];
      } else {
        provider.settings.cloudflareApiToken = 'test-api-token-b';
      }
      provider.refresh();
      await tester.pumpAndSettle();
      expect(_dropdown(tester, 1).initialValue, isNull);
      expect(find.byType(DropdownButtonFormField<String>), findsNWidgets(2));
      expect(tester.widget<TextField>(_field('子域 (如 t)')).controller!.text, '');
      expect(
        tester.widget<TextField>(_field('例如: 业务前端开发服务')).controller!.text,
        'web-service',
      );
      expect(tester.widget<TextField>(_field('8080')).controller!.text, '8787');
      expect(find.textContaining('账号或凭据已变更'), findsOneWidget);
      await tester.tap(find.text('保存并加入'));
      await tester.pumpAndSettle();
      expect(provider.cloudWrites, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('当前账号列表未核对时清空已有 Tunnel 并提示同步', (tester) async {
    final provider = _DialogProvider();
    await _pumpDialog(tester, provider, mode: '自定义域名');
    await _selectZone(tester, 'zone-a');
    await _selectExisting(tester, 'tunnel-a');
    provider.currentSnapshot = false;
    provider.refresh();
    await tester.pumpAndSettle();
    expect(find.byType(DropdownButtonFormField<String>), findsNWidgets(2));
    expect(find.text('当前账号的 Tunnel 列表尚未核对，请先同步账号。'), findsOneWidget);
    await tester.tap(find.text('保存并加入'));
    await tester.pumpAndSettle();
    expect(provider.cloudWrites, isEmpty);
    expect(tester.takeException(), isNull);
  });
}

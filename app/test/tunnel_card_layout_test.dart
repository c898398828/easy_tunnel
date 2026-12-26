import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import 'package:easy_tunnel/models/tunnel_model.dart';
import 'package:easy_tunnel/providers/tunnel_provider.dart';
import 'package:easy_tunnel/services/dependency_service.dart';
import 'package:easy_tunnel/services/docker_service.dart';
import 'package:easy_tunnel/services/port_monitor_service.dart';
import 'package:easy_tunnel/services/storage_service.dart';
import 'package:easy_tunnel/ui/widgets/tunnel_card.dart';

class _FakeStorage extends StorageService {
  _FakeStorage() : super(File('unused.json'));

  @override
  Future<AppConfig> load() async => AppConfig();

  @override
  Future<void> save(AppConfig config) async {}
}

TunnelProvider _provider() => TunnelProvider(
      storage: _FakeStorage(),
      deps: DependencyService(Directory.systemTemp),
      portMonitor: _PortMonitorStub(),
      docker: _DockerStub(),
    );

class _CardProvider extends TunnelProvider {
  bool queued = false;
  bool paused = false;
  bool snapshot = false;
  bool pendingConfiguration = false;
  int? runtimePort;
  bool stopped = false;

  _CardProvider()
      : super(
          storage: _FakeStorage(),
          deps: DependencyService(Directory.systemTemp),
          portMonitor: _PortMonitorStub(),
          docker: _DockerStub(),
        );

  @override
  bool isQuickTunnelQueued(String id) => queued;

  @override
  bool get quickQueuePaused => paused;

  @override
  bool get hasCurrentCloudflareSnapshot => snapshot;

  @override
  bool hasPendingTunnelConfiguration(TunnelModel tunnel) => pendingConfiguration;

  @override
  int activeTargetPort(TunnelModel tunnel) => runtimePort ?? tunnel.targetPort;

  @override
  Future<bool> stopTunnel(String id) async {
    stopped = true;
    queued = false;
    notifyListeners();
    return true;
  }
}

class _PortMonitorStub extends PortMonitorService {
  _PortMonitorStub()
      : super(runner: (e, a) async => ProcessResult(0, 0, '', ''));
}

class _DockerStub extends DockerService {
  _DockerStub() : super(runner: (e, a) async => ProcessResult(0, 0, '', ''));
}

Future<void> _pumpCard(
  WidgetTester tester,
  TunnelModel tunnel, {
  double width = 620,
  TunnelProvider? provider,
}) async {
  final cardProvider = provider ?? _provider();
  addTearDown(cardProvider.dispose);
  await tester.pumpWidget(
    ChangeNotifierProvider<TunnelProvider>.value(
      value: cardProvider,
      child: MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(width: width, child: TunnelCard(tunnel: tunnel)),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('超长隧道名与容器名不会撑破卡片布局', (tester) async {
    tester.view.physicalSize = const Size(900, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    const longName = 'rd_after-order-sync-order-sync-1-very-long-name-for-testing';
    await _pumpCard(
      tester,
      TunnelModel(
        id: 'long',
        name: longName,
        targetPort: 18000,
        dockerContainerName: longName,
      ),
    );

    expect(tester.takeException(), isNull);

    // 名称被压缩为单行并省略显示，完整文本仍保留在 Tooltip 中。
    final nameText = tester.widget<Text>(find.text(longName).first);
    expect(nameText.maxLines, 1);
    expect(nameText.overflow, TextOverflow.ellipsis);
    expect(find.byType(Tooltip), findsWidgets);
  });

  testWidgets('窄窗口下运行中的指标区也不会溢出', (tester) async {
    tester.view.physicalSize = const Size(900, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final tunnel = TunnelModel(
      id: 'running',
      name: 'rd_after-order-sync-order-sync-1',
      targetPort: 18000,
      dockerContainerName: 'rd_after-order-sync-order-sync-1',
      status: TunnelStatus.running,
      publicUrl: 'https://example.trycloudflare.com',
    )..requestCount = 120
      ..successCount = 118
      ..avgLatencyMs = 18;

    await _pumpCard(tester, tunnel, width: 520);
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄窗口下旧版共享迁移提示与独立 Tunnel 标识行均不溢出', (tester) async {
    tester.view.physicalSize = const Size(900, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final legacy = TunnelModel(
      id: 'legacy-cf',
      name: 'legacy-custom-domain-service',
      targetPort: 3000,
      provider: 'cloudflare',
      mode: 'custom',
      customDomain: 'legacy.example.com',
      publicUrl: 'https://legacy.example.com',
    );
    await _pumpCard(tester, legacy, width: 520);
    expect(tester.takeException(), isNull);
    expect(find.textContaining('旧版共享 Tunnel'), findsOneWidget);

    final dedicated = TunnelModel(
      id: 'dedicated-cf',
      name: 'dedicated-custom-domain-service',
      targetPort: 3001,
      provider: 'cloudflare',
      mode: 'custom',
      customDomain: 'api.example.com',
      publicUrl: 'https://api.example.com',
      token: 'tok-dedicated',
      cloudflareTunnelId: 'tun-123456',
      cloudflareTunnelName: 'easy-tunnel-dev123-dedica-extra-long-tunnel-name',
      managedByApp: true,
    );
    await _pumpCard(tester, dedicated, width: 520);
    expect(tester.takeException(), isNull);
    expect(find.text('待核对'), findsOneWidget);
  });

  testWidgets('运行中的待生效配置显示并复制实际端口与公网地址', (tester) async {
    final provider = _CardProvider()
      ..runtimePort = 3000
      ..pendingConfiguration = true;
    final tunnel = TunnelModel(
      id: 'pending-config',
      name: 'pending-config',
      targetPort: 4000,
      status: TunnelStatus.running,
      publicUrl: 'https://active.example.com',
    );
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    addTearDown(() {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      );
    });
    await _pumpCard(tester, tunnel, provider: provider);
    expect(find.text('127.0.0.1:3000'), findsOneWidget);
    expect(find.text('127.0.0.1:4000'), findsNothing);
    expect(find.text('修改待生效，下次启动使用已保存的配置'), findsOneWidget);
    expect(find.text('https://active.example.com'), findsOneWidget);
    tester.widget<PopupMenuButton<String>>(find.byType(PopupMenuButton<String>))
        .onSelected!('copy_port');
    await tester.pump();
    expect(copied, '127.0.0.1:3000');
    expect(tester.takeException(), isNull);
  });

  testWidgets('已暂停的 Quick 队列保留取消入口', (tester) async {
    final provider = _CardProvider()
      ..queued = true
      ..paused = true;
    final tunnel = TunnelModel(
      id: 'queued-error',
      name: 'queued-error',
      targetPort: 8787,
      status: TunnelStatus.error,
    );
    expect(tunnel.isQueued, isFalse);
    await _pumpCard(tester, tunnel, provider: provider);
    expect(find.text('排队已暂停'), findsOneWidget);
    expect(find.text('取消排队'), findsOneWidget);
    expect(find.text('启动'), findsNothing);
    await tester.tap(find.text('取消排队'));
    await tester.pump();
    expect(provider.stopped, isTrue);
    expect(find.text('启动'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('绑定标识使用当前账号的完整同步快照', (tester) async {
    final tunnel = TunnelModel(
      id: 'account-bound',
      name: 'account-bound',
      targetPort: 8787,
      provider: 'cloudflare',
      mode: 'custom',
      token: 'test-tunnel-token',
      cloudflareTunnelId: 'tunnel-a',
      cloudflareAccountId: 'account-a',
      managedByApp: true,
    );
    final unverified = _CardProvider();
    unverified.settings.cloudflareAccountId = 'account-a';
    await _pumpCard(tester, tunnel, provider: unverified);
    expect(find.text('待核对'), findsOneWidget);
    expect(find.text('独立托管'), findsNothing);

    final verified = _CardProvider()..snapshot = true;
    verified.settings.cloudflareAccountId = 'account-a';
    await _pumpCard(tester, tunnel, provider: verified);
    expect(find.text('独立托管'), findsOneWidget);

    final other = _CardProvider()..snapshot = true;
    other.settings.cloudflareAccountId = 'account-b';
    await _pumpCard(tester, tunnel, provider: other);
    expect(find.text('属于其他账号'), findsOneWidget);
    expect(find.text('独立托管'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

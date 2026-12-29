import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:easy_tunnel/providers/tunnel_provider.dart';
import 'package:easy_tunnel/services/dependency_service.dart';
import 'package:easy_tunnel/services/docker_service.dart';
import 'package:easy_tunnel/services/port_monitor_service.dart';
import 'package:easy_tunnel/services/request_executor.dart';
import 'package:easy_tunnel/services/storage_service.dart';
import 'package:easy_tunnel/services/tunnel_engine.dart';
import 'package:easy_tunnel/services/update_service.dart';
import 'package:easy_tunnel/ui/widgets/update_dialog.dart';
import 'package:provider/provider.dart';

class _MemStorage extends StorageService {
  AppConfig stored = AppConfig();
  _MemStorage() : super(File('unused-dialog-test.json'));
  @override
  File get usageHistoryFile => File('unused-dialog-usage.json');
  @override
  Future<AppConfig> load() => Future.value(stored);
  @override
  Future<void> save(AppConfig config) => Future.value();
  @override
  Future<String> loadOrCreateDeviceId() => Future.value('dlg-device');
}

class _NoopDeps extends DependencyService {
  _NoopDeps() : super(Directory.systemTemp);
  @override
  Future<void> ensureCloudflared({void Function(double)? onProgress}) => Future.value();
  @override
  Future<void> ensureNgrok({void Function(double)? onProgress}) => Future.value();
}

class _FakeDownloadService extends UpdateService {
  bool slow = false;
  _FakeDownloadService() : super(timeout: const Duration(seconds: 5));

  @override
  Future<File> downloadUpdatePackage(
    UpdateCheckResult result, {
    void Function(int received, int total)? onProgress,
    RequestCancellation? cancellation,
    String? targetDirectory,
  }) {
    final path = '${targetDirectory ?? '.'}/EasyTunnel-Setup-v${result.latestVersion}.exe';
    if (!slow) {
      onProgress?.call(100, 100);
      return Future.value(File(path));
    }
    final c = Completer<File>();
    onProgress?.call(50, 100);
    cancellation?.listen(() {
      if (!c.isCompleted) c.completeError(const RequestCancelledException());
    });
    return c.future;
  }
}

void main() {
  testWidgets('更新弹窗支持应用内下载进度、取消与安装并重启确认', (tester) async {
    tester.view.physicalSize = const Size(900, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final provider = TunnelProvider(
      storage: _MemStorage(),
      deps: _NoopDeps(),
      portMonitor: PortMonitorService(runner: (e, a) async => ProcessResult(0, 0, '', '')),
      docker: DockerService(runner: (e, a) async => ProcessResult(0, 0, '', '')),
      engine: TunnelEngine(),
      updateService: _FakeDownloadService(),
    );
    addTearDown(provider.dispose);

    provider.updateResult = UpdateCheckResult(
      status: UpdateCheckStatus.updateAvailable,
      currentVersion: '1.3.1',
      latestVersion: '1.3.2',
      channel: 'stable',
      channelLabel: '稳定版',
      downloadUrl: 'https://tunnel.0uu0.xyz/EasyTunnel-Setup-v1.3.2.exe',
      fileName: 'EasyTunnel-Setup-v1.3.2.exe',
      fileSize: 100,
      sha256: 'a' * 64,
      sourceLabel: '测试源',
    );

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: provider,
        child: const MaterialApp(home: Scaffold(body: UpdateDialog(forceCheck: false))),
      ),
    );
    await tester.pump();

    expect(find.text('下载更新'), findsOneWidget);

    // 慢速下载时显示进度与“取消下载”
    fakeSlow(provider);
    await tester.tap(find.text('下载更新'));
    await tester.pump();
    expect(provider.isDownloadingUpdate, isTrue);
    expect(find.text('取消下载'), findsOneWidget);

    await tester.tap(find.text('取消下载'));
    await tester.pump();
    await tester.pump();
    expect(provider.isDownloadingUpdate, isFalse);
    expect(provider.updateDownloadError, isNull);

    // 快速下载完成后显示“立即安装并重启”
    setSlow(provider, false);
    await tester.tap(find.text('下载更新'));
    await tester.pump();
    await tester.pump();
    expect(provider.downloadedUpdatePath, isNotNull);
    expect(find.text('立即安装并重启'), findsOneWidget);

    // 点击后弹确认框，取消不触发安装与退出
    await tester.tap(find.text('立即安装并重启'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('安装更新并重启应用？'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, '取消').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(provider.isApplyingUpdate, isFalse);
  });
}

_FakeDownloadService? _svc;
void fakeSlow(TunnelProvider p) {
  _svc = p.updateService as _FakeDownloadService;
  _svc!.slow = true;
}
void setSlow(TunnelProvider p, bool value) => _svc!.slow = value;

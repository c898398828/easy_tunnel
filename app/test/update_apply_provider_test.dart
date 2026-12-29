import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:easy_tunnel/providers/tunnel_provider.dart';
import 'package:easy_tunnel/services/dependency_service.dart';
import 'package:easy_tunnel/services/docker_service.dart';
import 'package:easy_tunnel/services/port_monitor_service.dart';
import 'package:easy_tunnel/services/storage_service.dart';
import 'package:easy_tunnel/services/tunnel_engine.dart';
import 'package:easy_tunnel/services/update_service.dart';

class _MemStorage extends StorageService {
  AppConfig stored;
  _MemStorage() : stored = AppConfig(), super(File('unused-update-test.json'));

  @override
  File get usageHistoryFile =>
      File('${Directory.systemTemp.path}/update-prov-test-usage-$hashCode.json');

  @override
  Future<AppConfig> load() async => stored;

  @override
  Future<void> save(AppConfig config) async {
    stored = AppConfig.fromJson(config.toJson());
  }

  @override
  Future<String> loadOrCreateDeviceId() async => 'device-update-test';
}

class _Deps extends DependencyService {
  _Deps() : super(Directory.systemTemp);
}

void main() {
  late HttpServer server;
  late String baseUrl;
  late List<int> body;
  late bool hangConnection;
  Completer<void>? releaseHang;

  setUp(() async {
    body = List<int>.from('MZfake-installer-for-provider-tests'.padRight(8192, 'q').codeUnits);
    hangConnection = false;
    releaseHang = Completer<void>();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      req.response.statusCode = 200;
      req.response.add(body.sublist(0, (body.length / 2).floor()));
      if (hangConnection) {
        await req.response.flush();
        await releaseHang!.future;
        req.response.add(body.sublist((body.length / 2).floor()));
      } else {
        req.response.add(body.sublist((body.length / 2).floor()));
      }
      try { await req.response.close(); } catch (_) {}
    });
  });

  tearDown(() async {
    if (releaseHang != null && !releaseHang!.isCompleted) releaseHang!.complete();
    await server.close(force: true);
  });

  Future<TunnelProvider> makeProvider() async {
    final p = TunnelProvider(
      storage: _MemStorage(),
      deps: _Deps(),
      portMonitor: PortMonitorService(runner: (e, a) async => ProcessResult(0, 0, '', '')),
      docker: DockerService(runner: (e, a) async => ProcessResult(0, 0, '', '')),
      engine: TunnelEngine(),
      updateService: UpdateServiceForTest(baseUrl),
      cloudSnapshotRetryDelay: const Duration(seconds: 1),
    );
    await p.init();
    addTearDown(p.dispose);
    return p;
  }

  TunnelProvider setUpdateResult(TunnelProvider p, {String? sha}) {
    p.updateResult = UpdateCheckResult(
      status: UpdateCheckStatus.updateAvailable,
      currentVersion: '1.3.1',
      latestVersion: '1.3.2',
      channel: 'stable',
      channelLabel: '稳定版',
      downloadUrl: '$baseUrl/EasyTunnel-Setup-v1.3.2.exe',
      downloadPageUrl: 'https://tunnel.0uu0.xyz/index.html',
      fileName: 'EasyTunnel-Setup-v1.3.2.exe',
      fileSize: body.length,
      sha256: sha ?? crypto.sha256.convert(body).toString(),
      sourceLabel: '测试源',
    );
    return p;
  }

  test('下载更新：写入进度与已下载路径，供后续安装使用', () async {
    final p = setUpdateResult(await makeProvider());
    final path = await p.downloadUpdateInstaller();
    expect(path, isNotNull);
    expect(p.downloadedUpdatePath, path);
    expect(p.updateDownloadProgress, 1.0);
    expect(p.isDownloadingUpdate, isFalse);
    expect(p.updateDownloadError, isNull);
    expect(await File(path!).exists(), isTrue);
  });

  test('下载哈希不符：记录中文错误原因且不保留安装路径', () async {
    final p = setUpdateResult(await makeProvider(), sha: 'b' * 64);
    final path = await p.downloadUpdateInstaller();
    expect(path, isNull);
    expect(p.downloadedUpdatePath, isNull);
    expect(p.isDownloadingUpdate, isFalse);
    expect(p.updateDownloadError, isNotNull);
    expect(p.updateDownloadError, isNot(contains('Unimplemented')));
  });

  test('取消下载：状态复位且不显示错误提示', () async {
    hangConnection = true;
    final p = setUpdateResult(await makeProvider());
    final future = p.downloadUpdateInstaller();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(p.isDownloadingUpdate, isTrue);
    p.cancelUpdateDownload();
    await future;
    expect(p.isDownloadingUpdate, isFalse);
    expect(p.downloadedUpdatePath, isNull);
    expect(p.updateDownloadError, isNull);
  });

  test('安装并重启：启动前二次哈希校验失败时拒绝拉起安装器', () async {
    final p = setUpdateResult(await makeProvider());
    final tempDir = await Directory.systemTemp.createTemp('apply-bad-');
    addTearDown(() => tempDir.delete(recursive: true));
    final badFile = File('${tempDir.path}/tampered.exe');
    await badFile.writeAsBytes(List<int>.from(body)..[10] = 99);
    p.downloadedUpdatePath = badFile.path;

    var launched = false;
    var exited = false;
    await expectLater(
      p.applyDownloadedUpdateAndRestart(
        installDirectory: r'C:\FakeInstall',
        launcher: (path, args) async { launched = true; },
        onExit: () { exited = true; },
      ),
      throwsA(isA<FormatException>()),
    );
    expect(launched, isFalse);
    expect(exited, isFalse);
    expect(p.isApplyingUpdate, isFalse);
  });

  test('安装并重启：校验通过后以 --silent --restart --target 启动安装器并触发退出', () async {
    final p = setUpdateResult(await makeProvider());
    final downloaded = await p.downloadUpdateInstaller();
    expect(downloaded, isNotNull);

    String? launchedPath;
    List<String>? launchedArgs;
    var exited = false;

    await p.applyDownloadedUpdateAndRestart(
      installDirectory: r'C:\FakeInstall',
      launcher: (path, args) async { launchedPath = path; launchedArgs = args; },
      onExit: () { exited = true; },
    );

    expect(launchedPath, downloaded);
    expect(launchedArgs, containsAll(['--silent', '--restart']));
    expect(launchedArgs!.any((a) => a.contains('--target=')), isTrue);
    expect(launchedArgs!.any((a) => a.contains('C:\\FakeInstall')), isTrue);
    expect(exited, isTrue);
  });

  test('安装并重启：先清理托盘与窗口原生资源再拉起安装器并退出，避免 exit(0) 静态析构崩溃', () async {
    final p = setUpdateResult(await makeProvider());
    await p.downloadUpdateInstaller();
    final order = <String>[];

    p.beforeExitCleanup = () async {
      order.add('cleanup');
    };

    await p.applyDownloadedUpdateAndRestart(
      installDirectory: r'C:\FakeInstall',
      launcher: (path, args) async { order.add('launch'); },
      onExit: () { order.add('exit'); },
    );

    expect(order, ['cleanup', 'launch', 'exit']);
  });

  test('安装并重启：退出清理抛异常或超时时仍会启动安装器并退出', () async {
    final p1 = setUpdateResult(await makeProvider());
    await p1.downloadUpdateInstaller();
    var exited1 = false;
    var launched1 = false;
    p1.beforeExitCleanup = () async => throw StateError('tray dispose failed');
    await p1.applyDownloadedUpdateAndRestart(
      installDirectory: r'C:\FakeInstall',
      launcher: (path, args) async { launched1 = true; },
      onExit: () { exited1 = true; },
    );
    expect(launched1, isTrue);
    expect(exited1, isTrue);

    final p2 = setUpdateResult(await makeProvider());
    await p2.downloadUpdateInstaller();
    var exited2 = false;
    var launched2 = false;
    p2.beforeExitCleanupTimeout = const Duration(milliseconds: 200);
    p2.beforeExitCleanup = () => Future<void>.delayed(const Duration(seconds: 30));
    await p2.applyDownloadedUpdateAndRestart(
      installDirectory: r'C:\FakeInstall',
      launcher: (path, args) async { launched2 = true; },
      onExit: () { exited2 = true; },
    );
    expect(launched2, isTrue);
    expect(exited2, isTrue);
  });

  test('安装并重启：stopAll 卡住超时后复位 isApplyingUpdate 且不拉起安装器', () async {
    final p = setUpdateResult(_HangingStopProvider(
      storage: _MemStorage(),
      deps: _Deps(),
      portMonitor: PortMonitorService(runner: (e, a) async => ProcessResult(0, 0, '', '')),
      docker: DockerService(runner: (e, a) async => ProcessResult(0, 0, '', '')),
      engine: TunnelEngine(),
      updateService: UpdateServiceForTest(baseUrl),
    ));
    addTearDown(p.dispose);
    await p.downloadUpdateInstaller();
    p.applyStopTimeout = const Duration(milliseconds: 250);

    var launched = false;
    var exited = false;
    await expectLater(
      p.applyDownloadedUpdateAndRestart(
        installDirectory: r'C:\FakeInstall',
        launcher: (path, args) async { launched = true; },
        onExit: () { exited = true; },
      ),
      throwsA(isA<TimeoutException>()),
    );
    expect(launched, isFalse);
    expect(exited, isFalse);
    expect(p.isApplyingUpdate, isFalse);
  });
}

class _HangingStopProvider extends TunnelProvider {
  _HangingStopProvider({
    required super.storage,
    required super.deps,
    required super.portMonitor,
    required super.docker,
    required super.engine,
    required super.updateService,
  });

  @override
  Future<List<int>> stopAll() => Completer<List<int>>().future;
}

List<int> utf8Bytes(String s) => s.codeUnits;

class UpdateServiceForTest extends UpdateService {
  UpdateServiceForTest(this.base)
      : super(baseUrl: base, currentVersion: '1.3.1', timeout: const Duration(seconds: 10));
  final String base;
}

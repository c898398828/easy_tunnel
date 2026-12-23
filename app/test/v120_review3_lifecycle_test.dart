import 'dart:async';
import 'dart:io';

import 'package:easy_tunnel/models/tunnel_model.dart';
import 'package:easy_tunnel/providers/tunnel_provider.dart';
import 'package:easy_tunnel/services/dependency_service.dart';
import 'package:easy_tunnel/services/docker_service.dart';
import 'package:easy_tunnel/services/port_monitor_service.dart';
import 'package:easy_tunnel/services/storage_service.dart';
import 'package:easy_tunnel/services/tunnel_engine.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemoryStorage extends StorageService {
  AppConfig stored = AppConfig();

  _MemoryStorage(super.file);

  @override
  Future<AppConfig> load() async => AppConfig.fromJson(stored.toJson());

  @override
  Future<void> save(AppConfig config) async {
    stored = AppConfig.fromJson(config.toJson());
  }

  @override
  Future<String> loadOrCreateDeviceId() async => 'lifecycle-test-device';
}

class _FakeDependencies extends DependencyService {
  _FakeDependencies(super.binDir);

  @override
  Future<String> resolveCloudflared() async => 'fake-cloudflared';

  @override
  Future<String> resolveNgrok() async => 'fake-ngrok';

  @override
  Future<void> ensureCloudflared({void Function(double)? onProgress}) async {}

  @override
  Future<void> ensureNgrok({void Function(double)? onProgress}) async {}
}

class _FakeProcess implements Process {
  static int _nextPid = 60000;

  @override
  final int pid = ++_nextPid;

  final Completer<int> _exited = Completer<int>();

  bool get hasExited => _exited.isCompleted;

  void finish([int code = 0]) {
    if (!_exited.isCompleted) _exited.complete(code);
  }

  @override
  Future<int> get exitCode => _exited.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    finish();
    return true;
  }

  @override
  Stream<List<int>> get stdout => const Stream.empty();

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  @override
  IOSink get stdin => throw UnimplementedError();
}

class _ProcessHandle {
  final _FakeProcess process;
  final void Function(String) onLine;
  final void Function(String) onUrl;

  _ProcessHandle(this.process, this.onLine, this.onUrl);
}

class _FakeEngine extends TunnelEngine {
  final Completer<void> firstStart = Completer<void>();
  final Map<String, _ProcessHandle> handles = {};
  final List<bool> stopResults = [];
  final List<int> stopCalls = [];
  Completer<void>? startGate;
  int startCount = 0;

  @override
  Future<Process> start(
    TunnelModel tunnel, {
    required String cloudflaredPath,
    required String ngrokPath,
    required void Function(String) onLine,
    required void Function(String) onUrl,
    int? metricsPort,
  }) async {
    startCount++;
    final process = _FakeProcess();
    handles[tunnel.id] = _ProcessHandle(process, onLine, onUrl);
    if (!firstStart.isCompleted) firstStart.complete();
    await startGate?.future;
    return process;
  }

  @override
  Future<bool> stop(int pid) async {
    stopCalls.add(pid);
    final stopped = stopResults.isEmpty ? true : stopResults.removeAt(0);
    if (stopped) {
      for (final handle in handles.values) {
        if (handle.process.pid == pid) handle.process.finish();
      }
    }
    return stopped;
  }
}

class _PortMonitor extends PortMonitorService {
  _PortMonitor() : super(runner: (e, a) async => ProcessResult(0, 0, '', ''));

  @override
  Future<void> killOrphanTunnels({
    int? port,
    String? managedBinDir,
    Set<int> excludePids = const {},
  }) async {}
}

class _RacingPortMonitor extends _PortMonitor {
  final _FakeEngine engine;
  final List<int> incorrectlyKilledPids = [];
  int portScans = 0;

  _RacingPortMonitor(this.engine);

  @override
  Future<void> killOrphanTunnels({
    int? port,
    String? managedBinDir,
    Set<int> excludePids = const {},
  }) async {
    if (port == null || ++portScans != 2) return;
    await engine.firstStart.future;
    final first = engine.handles['cloudflare']!.process;
    if (!excludePids.contains(first.pid)) {
      incorrectlyKilledPids.add(first.pid);
      first.finish(1);
    }
  }
}

class _StartupPortMonitor extends _PortMonitor {
  final Completer<void> cleanupEntered = Completer<void>();
  final Completer<void> cleanupGate = Completer<void>();

  @override
  Future<void> killOrphanTunnels({
    int? port,
    String? managedBinDir,
    Set<int> excludePids = const {},
  }) async {
    if (port != null || cleanupEntered.isCompleted) return;
    cleanupEntered.complete();
    await cleanupGate.future;
  }
}

Future<void> _waitUntil(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(condition(), isTrue);
}

void main() {
  late Directory directory;
  late _MemoryStorage storage;
  late _FakeEngine engine;
  late TunnelProvider provider;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('easy-tunnel-lifecycle-');
    storage = _MemoryStorage(File('${directory.path}/config.json'));
    engine = _FakeEngine();
    provider = TunnelProvider(
      storage: storage,
      deps: _FakeDependencies(directory),
      engine: engine,
      portMonitor: _PortMonitor(),
      docker: DockerService(
        runner: (e, a) async => ProcessResult(0, 0, '', ''),
      ),
    );
  });

  tearDown(() async {
    final gate = engine.startGate;
    if (gate != null && !gate.isCompleted) gate.complete();
    engine.stopResults.clear();
    for (final handle in engine.handles.values) {
      handle.process.finish();
    }
    await provider.stopAll();
    provider.dispose();
    for (var attempt = 0; attempt < 20; attempt++) {
      try {
        await directory.delete(recursive: true);
        break;
      } on FileSystemException {
        if (attempt == 19) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }
  });

  TunnelModel ngrokTunnel(String id) => TunnelModel(
    id: id,
    name: id,
    targetPort: 8787,
    provider: 'ngrok',
    mode: 'custom',
    customDomain: '$id.ngrok.app',
    token: 'test-token',
  );

  test('单条取消后迟到且终止失败的 PID 持续受管，自然退出后回收', () async {
    engine.startGate = Completer<void>();
    engine.stopResults.add(false);
    await provider.addTunnel(ngrokTunnel('late'));

    final start = provider.startTunnel('late');
    await engine.firstStart.future;
    await provider.stopTunnel('late');
    engine.startGate!.complete();
    await start;

    final handle = engine.handles['late']!;
    final tunnel = provider.tunnelById('late')!;
    expect(tunnel.processPid, handle.process.pid);
    expect(tunnel.status, TunnelStatus.error);
    handle.onUrl('https://late.ngrok.app');
    expect(tunnel.status, TunnelStatus.error);
    await provider.startTunnel('late');
    expect(engine.startCount, 1);

    await provider.addTunnel(
      ngrokTunnel('conflicting').copyWith(customDomain: 'late.ngrok.app'),
    );
    await provider.startTunnel('conflicting');
    expect(
      provider.tunnelById('conflicting')!.lastErrorCode,
      TunnelErrorCode.ngrokLocalOccupied,
    );
    expect(engine.startCount, 1);

    handle.process.finish();
    await _waitUntil(() => tunnel.processPid == null);
    expect(tunnel.status, TunnelStatus.stopped);
    await provider.startTunnel('late');
    expect(engine.startCount, 2);
  });

  test('全部停止第二次终止成功后返回最终空 PID 清单', () async {
    await provider.addTunnel(ngrokTunnel('retry-stop'));
    await provider.startTunnel('retry-stop');
    final pid = engine.handles['retry-stop']!.process.pid;
    engine.stopResults.addAll([false, true]);

    final failed = await provider.stopAll();
    expect(engine.stopCalls.where((value) => value == pid).length, 2);
    expect(failed, isEmpty);
    expect(provider.lastStopAllFailedPids, isEmpty);
    expect(provider.tunnelById('retry-stop')!.processPid, isNull);
    expect(provider.tunnelById('retry-stop')!.status, TunnelStatus.stopped);
  });

  test('全部停止超时报告未完成启动，迟到 PID 的最终状态持续更新', () async {
    engine.startGate = Completer<void>();
    engine.stopResults.add(false);
    await provider.addTunnel(ngrokTunnel('pending'));
    final start = provider.startTunnel('pending');
    await engine.firstStart.future;

    final failed = await provider.stopAll();
    expect(failed, isEmpty);
    expect(provider.lastStopAllPendingStartIds, ['pending']);
    expect(provider.tunnelById('pending')!.lastErrorStage, 'stop');

    engine.startGate!.complete();
    await start;
    final process = engine.handles['pending']!.process;
    expect(provider.lastStopAllPendingStartIds, isEmpty);
    expect(provider.lastStopAllFailedPids, [process.pid]);
    expect(provider.tunnelById('pending')!.processPid, process.pid);

    process.finish();
    await _waitUntil(() => provider.tunnelById('pending')!.processPid == null);
    expect(provider.lastStopAllFailedPids, isEmpty);
    expect(provider.tunnelById('pending')!.status, TunnelStatus.stopped);
  });

  test('同端口双出口并发启动与单条停止保留另一条代理', () async {
    provider.dispose();
    final monitor = _RacingPortMonitor(engine);
    provider = TunnelProvider(
      storage: storage,
      deps: _FakeDependencies(directory),
      engine: engine,
      portMonitor: monitor,
      docker: DockerService(
        runner: (e, a) async => ProcessResult(0, 0, '', ''),
      ),
    );
    await provider.addTunnel(
      TunnelModel(id: 'cloudflare', name: 'cloudflare', targetPort: 8787),
    );
    await provider.addTunnel(ngrokTunnel('ngrok'));

    await Future.wait([
      provider.startTunnel('cloudflare'),
      provider.startTunnel('ngrok'),
    ]);
    expect(monitor.incorrectlyKilledPids, isEmpty);
    final cloudflare = engine.handles['cloudflare']!.process;
    final ngrok = engine.handles['ngrok']!.process;
    expect(cloudflare.hasExited, isFalse);
    expect(ngrok.hasExited, isFalse);
    expect(provider.tunnelById('cloudflare')!.processPid, cloudflare.pid);
    expect(provider.tunnelById('ngrok')!.processPid, ngrok.pid);

    expect(await provider.stopTunnel('cloudflare'), isTrue);
    expect(ngrok.hasExited, isFalse);
    expect(provider.tunnelById('ngrok')!.processPid, ngrok.pid);
  });

  test('初始化孤儿清理完成前不会启动新的代理', () async {
    provider.dispose();
    final monitor = _StartupPortMonitor();
    provider = TunnelProvider(
      storage: storage,
      deps: _FakeDependencies(directory),
      engine: engine,
      portMonitor: monitor,
      docker: DockerService(
        runner: (e, a) async => ProcessResult(0, 0, '', ''),
      ),
    );
    await provider.addTunnel(ngrokTunnel('startup'));
    final initialization = provider.init();
    await monitor.cleanupEntered.future;
    final start = provider.startTunnel('startup');
    addTearDown(() async {
      if (!monitor.cleanupGate.isCompleted) monitor.cleanupGate.complete();
      await initialization;
      await start;
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(engine.startCount, 0);

    monitor.cleanupGate.complete();
    await initialization;
    await start;
    expect(engine.startCount, 1);
  });
}

import 'dart:async';
import 'dart:io';

import 'package:easy_tunnel/models/tunnel_model.dart';
import 'package:easy_tunnel/providers/tunnel_provider.dart';
import 'package:easy_tunnel/services/dependency_service.dart';
import 'package:easy_tunnel/services/docker_service.dart';
import 'package:easy_tunnel/services/port_monitor_service.dart';
import 'package:easy_tunnel/services/storage_service.dart';
import 'package:easy_tunnel/services/request_executor.dart';
import 'package:easy_tunnel/services/tunnel_engine.dart';
import 'package:easy_tunnel/services/usage_history_service.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemoryStorage extends StorageService {
  AppConfig stored = AppConfig();
  bool deviceUnavailable = false;
  Completer<void>? saveGate;
  Completer<void>? activeSaveGate;
  final saveEntered = Completer<void>();

  _MemoryStorage(super.file);

  @override
  Future<AppConfig> load() async => AppConfig.fromJson(stored.toJson());

  @override
  Future<void> save(AppConfig config) async {
    final snapshot = AppConfig.fromJson(config.toJson());
    final gate = saveGate;
    saveGate = null;
    if (gate != null) {
      saveEntered.complete();
      activeSaveGate = gate;
      try {
        await gate.future;
      } finally {
        activeSaveGate = null;
      }
    }
    stored = snapshot;
  }

  @override
  Future<String> loadOrCreateDeviceId() async {
    if (deviceUnavailable) {
      throw const FileSystemException('device unavailable');
    }
    return 'lifecycle-test-device';
  }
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
  final List<TunnelModel> startedModels = [];
  final Completer<void> stopEntered = Completer<void>();
  Completer<void>? startGate;
  Completer<void>? stopGate;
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
    startedModels.add(tunnel.copyWith());
    final process = _FakeProcess();
    handles[tunnel.id] = _ProcessHandle(process, onLine, onUrl);
    if (!firstStart.isCompleted) firstStart.complete();
    await startGate?.future;
    return process;
  }

  @override
  Future<bool> stop(int pid) async {
    stopCalls.add(pid);
    if (!stopEntered.isCompleted) stopEntered.complete();
    await stopGate?.future;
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
  final Map<int, PortStatus> statuses = {};
  final List<int> killCalls = [];
  bool allowRelease = true;
  Completer<void>? inspectGate;
  final Completer<void> inspectEntered = Completer<void>();

  _PortMonitor() : super(runner: (e, a) async => ProcessResult(0, 0, '', ''));

  @override
  Future<PortStatus> inspect(int port) async {
    if (!inspectEntered.isCompleted) inspectEntered.complete();
    await inspectGate?.future;
    return statuses[port] ?? PortStatus(port: port, inUse: false);
  }

  @override
  Future<bool> killProcessTree(int pid) async {
    killCalls.add(pid);
    return true;
  }

  @override
  Future<bool> canReleaseProcess(
    int processId, {
    required String managedBinDir,
    Set<int> protectedPids = const {},
  }) async => allowRelease;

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

class _HeldHistory extends UsageHistory {
  final entered = Completer<void>();
  Completer<void>? saveGate;
  bool failSave = false;

  @override
  Future<void> saveTo(File file) async {
    final gate = saveGate;
    saveGate = null;
    if (gate != null) {
      entered.complete();
      await gate.future;
    }
    if (failSave) throw const FileSystemException('simulated history failure');
    await super.saveTo(file);
  }
}

class _HistoryProvider extends TunnelProvider {
  final UsageHistory history;

  _HistoryProvider(
    StorageService storage,
    Directory directory,
    TunnelEngine engine,
    PortMonitorService monitor,
    this.history,
  ) : super(
        storage: storage,
        deps: _FakeDependencies(directory),
        engine: engine,
        portMonitor: monitor,
        docker: DockerService(
          runner: (executable, arguments) async => ProcessResult(0, 0, '', ''),
        ),
      );

  @override
  UsageHistory get usage => history;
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
  late _PortMonitor monitor;
  late TunnelProvider provider;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('easy-tunnel-lifecycle-');
    storage = _MemoryStorage(File('${directory.path}/config.json'));
    engine = _FakeEngine();
    monitor = _PortMonitor();
    provider = TunnelProvider(
      storage: storage,
      deps: _FakeDependencies(directory),
      engine: engine,
      portMonitor: monitor,
      docker: DockerService(
        runner: (e, a) async => ProcessResult(0, 0, '', ''),
      ),
    );
  });

  tearDown(() async {
    final gate = engine.startGate;
    if (gate != null && !gate.isCompleted) gate.complete();
    final stopping = engine.stopGate;
    if (stopping != null && !stopping.isCompleted) stopping.complete();
    final inspecting = monitor.inspectGate;
    if (inspecting != null && !inspecting.isCompleted) inspecting.complete();
    final saving = storage.saveGate;
    if (saving != null && !saving.isCompleted) saving.complete();
    final activeSaving = storage.activeSaveGate;
    if (activeSaving != null && !activeSaving.isCompleted) {
      activeSaving.complete();
    }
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

  test('设备标识暂不可用时保留本地记录，云端清理等待持久标识恢复', () async {
    storage.deviceUnavailable = true;
    storage.stored.tunnels.add(ngrokTunnel('local'));
    await provider.init();
    expect(provider.tunnelById('local'), isNotNull);
    expect(provider.deviceId, isEmpty);
    provider.settings
      ..cloudflareAccountId = 'account'
      ..cloudflareApiToken = 'fixture';
    provider.settings.pendingCloudCleanups.add(
      const PendingCloudCleanup(
        id: 'other',
        resourceType: 'tunnel',
        accountId: 'account',
        ownerDeviceId: 'different-device',
        reason: 'fixture',
        createdAt: '2026-12-25',
      ),
    );
    await expectLater(
      provider.reconcilePendingCloudCleanups(),
      throwsA(isA<FileSystemException>()),
    );
    expect(provider.deviceId, isEmpty);
    storage.deviceUnavailable = false;
    expect(await provider.reconcilePendingCloudCleanups(), 0);
    expect(provider.deviceId, 'lifecycle-test-device');
    expect(provider.settings.pendingCloudCleanups.single.id, 'other');
  });

  group('3365271 先停止后编辑', () {
    for (final cloudSync in [true, false]) {
      test('先停止再改端口不能隐式重启，手动启动仍可恢复 cloudSync=$cloudSync', () async {
        final tunnel = ngrokTunnel('stopped-edit');
        await provider.addTunnel(tunnel);
        final gate = Completer<void>();
        engine.startGate = gate;
        final starting = provider.startTunnel(tunnel.id);
        await engine.firstStart.future;
        expect(await provider.stopTunnel(tunnel.id), isFalse);
        final updated = tunnel.copyWith(targetPort: 9090);
        final editing = cloudSync
            ? provider.updateTunnelWithCloudSync(updated)
            : provider.updateTunnel(updated);
        await _waitUntil(
          () => storage.stored.tunnels.single.targetPort == 9090,
        );
        gate.complete();
        await starting;
        await editing;
        expect(engine.startCount, 1);
        expect(tunnel.status, TunnelStatus.stopped);
        expect(tunnel.processPid, isNull);
        expect(engine.handles[tunnel.id]!.process.hasExited, isTrue);
        await provider.startTunnel(tunnel.id);
        expect(engine.startCount, 2);
        expect(engine.startedModels.last.targetPort, 9090);
        expect(tunnel.processPid, engine.handles[tunnel.id]!.process.pid);
        expect(engine.handles[tunnel.id]!.process.hasExited, isFalse);
      });
    }

    test('先停止后排队编辑也不能在原启动结束后自动上线', () async {
      final tunnel = ngrokTunnel('queued-stopped-edit');
      await provider.addTunnel(tunnel);
      final startGate = Completer<void>();
      engine.startGate = startGate;
      final starting = provider.startTunnel(tunnel.id);
      await engine.firstStart.future;
      expect(await provider.stopTunnel(tunnel.id), isFalse);
      final saveGate = Completer<void>();
      storage.saveGate = saveGate;
      final settings = provider.saveSettings();
      await storage.saveEntered.future;
      final editing = provider.updateTunnelWithCloudSync(
        tunnel.copyWith(targetPort: 9090),
      );
      saveGate.complete();
      await _waitUntil(() => storage.stored.tunnels.single.targetPort == 9090);
      startGate.complete();
      await settings;
      await starting;
      await editing;
      expect(engine.startCount, 1);
      expect(tunnel.targetPort, 9090);
      expect(tunnel.processPid, isNull);
      expect(tunnel.status, TunnelStatus.stopped);
    });
  });

  group('74f74de 审核生命周期与端口安全', () {
    test('旧进程退出但停止仍在等待时不能启动并丢失新 PID', () async {
      await provider.addTunnel(ngrokTunnel('race'));
      await provider.startTunnel('race');
      final oldProcess = engine.handles['race']!.process;
      final gate = Completer<void>();
      engine.stopGate = gate;
      final stopping = provider.stopTunnel('race');
      await engine.stopEntered.future;
      oldProcess.finish();
      await _waitUntil(() => provider.tunnelById('race')!.processPid == null);
      try {
        await provider.startTunnel('race');
        expect(engine.startCount, 1);
      } finally {
        gate.complete();
      }
      expect(await stopping, isTrue);
      await provider.startTunnel('race');
      final newProcess = engine.handles['race']!.process;
      expect(newProcess.hasExited, isFalse);
      expect(provider.tunnelById('race')!.processPid, newProcess.pid);
      expect(engine.startCount, 2);
    });

    test('并发单条停止共用同一次进程终止操作', () async {
      await provider.addTunnel(ngrokTunnel('stopping'));
      await provider.startTunnel('stopping');
      final gate = Completer<void>();
      engine.stopGate = gate;
      final first = provider.stopTunnel('stopping');
      await engine.stopEntered.future;
      final second = provider.stopTunnel('stopping');
      try {
        expect(engine.stopCalls, hasLength(1));
      } finally {
        gate.complete();
      }
      expect(await first, isTrue);
      expect(await second, isTrue);
    });

    for (final cloudSync in [true, false]) {
      test('启动等待期间编辑端口会切换到新端口 cloudSync=$cloudSync', () async {
        await provider.addTunnel(ngrokTunnel('editing'));
        final gate = Completer<void>();
        engine.startGate = gate;
        final starting = provider.startTunnel('editing');
        await engine.firstStart.future;
        final updated = provider
            .tunnelById('editing')!
            .copyWith(targetPort: 9090);
        final editing = cloudSync
            ? provider.updateTunnelWithCloudSync(updated)
            : provider.updateTunnel(updated);
        await _waitUntil(
          () => storage.stored.tunnels.single.targetPort == 9090,
        );
        gate.complete();
        await starting;
        await editing;
        expect(engine.startedModels.last.targetPort, 9090);
        expect(engine.startCount, 2);
        expect(provider.tunnelById('editing')!.targetPort, 9090);
        expect(
          provider.tunnelById('editing')!.processPid,
          engine.handles['editing']!.process.pid,
        );
        expect(engine.handles['editing']!.process.hasExited, isFalse);
      });
    }

    test('启动期间编辑端口后手动停止仍取消自动重启', () async {
      await provider.addTunnel(ngrokTunnel('cancel-edit'));
      final gate = Completer<void>();
      engine.startGate = gate;
      final starting = provider.startTunnel('cancel-edit');
      await engine.firstStart.future;
      final editing = provider.updateTunnelWithCloudSync(
        provider.tunnelById('cancel-edit')!.copyWith(targetPort: 9090),
      );
      await _waitUntil(() => storage.stored.tunnels.single.targetPort == 9090);
      await provider.stopTunnel('cancel-edit');
      gate.complete();
      await starting;
      await editing;
      expect(engine.startCount, 1);
      expect(provider.tunnelById('cancel-edit')!.processPid, isNull);
      expect(provider.tunnelById('cancel-edit')!.status, TunnelStatus.stopped);
    });

    test('端口编辑取消旧启动但终止失败时仍保留旧 PID', () async {
      await provider.addTunnel(ngrokTunnel('failed-switch'));
      final gate = Completer<void>();
      engine.startGate = gate;
      engine.stopResults.add(false);
      final starting = provider.startTunnel('failed-switch');
      await engine.firstStart.future;
      final editing = provider.updateTunnelWithCloudSync(
        provider.tunnelById('failed-switch')!.copyWith(targetPort: 9090),
      );
      await _waitUntil(() => storage.stored.tunnels.single.targetPort == 9090);
      gate.complete();
      await starting;
      await editing;
      final tunnel = provider.tunnelById('failed-switch')!;
      final process = engine.handles['failed-switch']!.process;
      expect(engine.startCount, 1);
      expect(process.hasExited, isFalse);
      expect(tunnel.processPid, process.pid);
      expect(tunnel.status, TunnelStatus.error);
      expect(tunnel.lastErrorStage, 'stop');
      await provider.startTunnel(tunnel.id);
      expect(engine.startCount, 1);
    });

    test('释放端口不能终止本客户端其他受管隧道', () async {
      await provider.addTunnel(ngrokTunnel('idle'));
      await provider.addTunnel(ngrokTunnel('active'));
      await provider.startTunnel('active');
      final process = engine.handles['active']!.process;
      final occupied = PortStatus(
        port: 8787,
        inUse: true,
        pid: process.pid,
        processName: 'ngrok.exe',
      );
      monitor.statuses[8787] = occupied;
      provider.portStatuses['idle'] = occupied;
      await provider.killOccupant('idle');
      expect(monitor.killCalls, isEmpty);
      expect(process.hasExited, isFalse);
      expect(provider.tunnelById('active')!.processPid, process.pid);
    });

    test('释放端口不能终止当前应用自身', () async {
      final occupied = PortStatus(
        port: 8787,
        inUse: true,
        pid: pid,
        processName: 'dart.exe',
      );
      monitor.statuses[8787] = occupied;
      expect(await provider.releasePort(occupied), isFalse);
      expect(monitor.killCalls, isEmpty);
    });

    test('无法确认归属的其他活客户端代理不能释放', () async {
      const occupied = PortStatus(
        port: 20241,
        inUse: true,
        pid: 70101,
        processName: 'cloudflared.exe',
      );
      monitor.statuses[20241] = occupied;
      monitor.allowRelease = false;
      expect(await provider.releasePort(occupied), isFalse);
      expect(monitor.killCalls, isEmpty);
    });

    test('确认可释放的普通服务仍按指定 PID 终止', () async {
      const occupied = PortStatus(
        port: 8787,
        inUse: true,
        pid: 70102,
        processName: 'node.exe',
      );
      monitor.statuses[8787] = occupied;
      expect(await provider.releasePort(occupied), isTrue);
      expect(monitor.killCalls, [70102]);
    });

    test('记录已换端口时不能按旧巡检结果终止原端口服务', () async {
      final tunnel = ngrokTunnel('changed-port');
      await provider.addTunnel(tunnel);
      const oldStatus = PortStatus(
        port: 8787,
        inUse: true,
        pid: 70103,
        processName: 'node.exe',
      );
      monitor.statuses[8787] = oldStatus;
      provider.portStatuses[tunnel.id] = oldStatus;
      tunnel.targetPort = 9090;
      await provider.killOccupant(tunnel.id);
      expect(monitor.killCalls, isEmpty);
      expect(provider.portStatuses[tunnel.id]!.port, 9090);
    });

    test('释放端口前重新检查 PID，旧巡检结果不能误杀', () async {
      await provider.addTunnel(ngrokTunnel('stale-port'));
      provider.portStatuses['stale-port'] = const PortStatus(
        port: 8787,
        inUse: true,
        pid: 50101,
        processName: 'ngrok.exe',
      );
      monitor.statuses[8787] = const PortStatus(
        port: 8787,
        inUse: true,
        pid: 50102,
        processName: 'ngrok.exe',
      );
      await provider.killOccupant('stale-port');
      expect(monitor.killCalls, isEmpty);
      expect(provider.portStatuses['stale-port']!.pid, 50102);
    });

    test('命令卡住不阻塞启动，刷新到期释放名额，迟来的结果不能覆盖新状态', () async {
      final slow = Completer<ProcessResult>();
      final entered = Completer<void>();
      var calls = 0;
      final service = PortMonitorService(
        timeout: const Duration(seconds: 5),
        runner: (exe, args) async {
          if (exe == 'netstat' && ++calls == 1) {
            entered.complete();
            return slow.future;
          }
          return ProcessResult(0, 0, '', '');
        },
      );
      storage.stored.tunnels.addAll([
        ngrokTunnel('slow'),
        ngrokTunnel('other').copyWith(targetPort: 8081),
      ]);
      final checked = TunnelProvider(
        storage: storage,
        deps: _FakeDependencies(directory),
        engine: engine,
        portMonitor: service,
        docker: DockerService(
          runner: (e, a) async => ProcessResult(0, 0, '', ''),
        ),
        monitorRequestLimits: const RequestLimits(
          connect: Duration(seconds: 1),
          headers: Duration(seconds: 1),
          idle: Duration(seconds: 1),
          total: Duration(milliseconds: 250),
        ),
      );
      addTearDown(checked.dispose);
      const bound = Duration(seconds: 2);
      try {
        await checked.init().timeout(bound);
        await entered.future.timeout(bound);
        final refresh = checked.inspectAllPorts();
        await _waitUntil(() => checked.portStatuses.containsKey('other'));
        expect(calls, 2);
        await refresh.timeout(bound);
        expect(checked.portStatuses.containsKey('slow'), isFalse);
        await checked.inspectAllPorts().timeout(bound);
        expect(calls, 4);
        expect(checked.portStatuses['slow']!.inUse, isFalse);
      } finally {
        slow.complete(
          ProcessResult(
            0,
            0,
            '  TCP    127.0.0.1:8787    0.0.0.0:0    LISTENING    9412\r\n',
            '',
          ),
        );
      }
      await Future<void>.delayed(Duration.zero);
      expect(checked.portStatuses['slow']!.inUse, isFalse);
    });

    test('巡检等待期间新增记录不会使遍历抛出并发修改异常', () async {
      await provider.addTunnel(ngrokTunnel('inspecting'));
      await Future<void>.delayed(Duration.zero);
      final gate = Completer<void>();
      monitor.inspectGate = gate;
      final inspection = provider.inspectAllPorts();
      await provider.addTunnel(ngrokTunnel('added'));
      gate.complete();
      await inspection;
      expect(provider.tunnels, hasLength(2));
    });

    test('巡检等待期间删除记录不会写回已删除记录的状态', () async {
      await provider.addTunnel(ngrokTunnel('removed'));
      await Future<void>.delayed(Duration.zero);
      final gate = Completer<void>();
      monitor.inspectGate = gate;
      final inspection = provider.inspectAllPorts();
      await provider.removeTunnel('removed');
      gate.complete();
      await inspection;
      expect(provider.portStatuses, isEmpty);
    });
  });

  group('74f74de 退出统计保存', () {
    test('强制保存等待写入完成且保留最近统计', () async {
      final previous = provider;
      previous.dispose();
      await previous.usage.saveTo(storage.usageHistoryFile);
      final history = _HeldHistory();
      provider = _HistoryProvider(storage, directory, engine, monitor, history);
      final time = DateTime.now();
      history.add(7, success: 5, at: time);
      final gate = Completer<void>();
      history.saveGate = gate;
      var finished = false;
      final saving = provider.flushUsageHistory().then((_) => finished = true);
      await history.entered.future;
      try {
        expect(finished, isFalse);
      } finally {
        gate.complete();
      }
      await saving;
      final loaded = UsageHistory();
      await loaded.loadFrom(storage.usageHistoryFile);
      expect(loaded.dayCount(time), 7);
      expect(loaded.day(time)!.success, 5);
    });

    test('强制保存失败向退出流程返回错误并保留内存数据', () async {
      final previous = provider;
      previous.dispose();
      await previous.usage.saveTo(storage.usageHistoryFile);
      final history = _HeldHistory();
      provider = _HistoryProvider(storage, directory, engine, monitor, history);
      final time = DateTime.now();
      history.add(7, at: time);
      history.failSave = true;
      try {
        await expectLater(
          provider.flushUsageHistory(),
          throwsA(isA<FileSystemException>()),
        );
        expect(history.dayCount(time), 7);
      } finally {
        history.failSave = false;
      }
    });
  });

  group('74f74de 监控结果隔离', () {
    test('多轮慢探测合并重入且全局并发不超过四个', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <Socket>{};
      final closed = Completer<void>();
      var requests = 0;
      var peak = 0;
      server.listen((request) async {
        final socket = await request.response.detachSocket(writeHeaders: false);
        sockets.add(socket);
        requests++;
        if (sockets.length > peak) peak = sockets.length;
        void ended() {
          sockets.remove(socket);
          if (requests == 6 && sockets.isEmpty && !closed.isCompleted) {
            closed.complete();
          }
        }

        socket.listen((_) {}, onDone: ended, onError: (Object _) => ended());
      });
      addTearDown(() async {
        for (final socket in sockets) {
          socket.destroy();
        }
        await server.close(force: true);
      });
      final bounded = TunnelProvider(
        storage: storage,
        deps: _FakeDependencies(Directory.systemTemp),
        portMonitor: monitor,
        docker: DockerService(
          runner: (e, a) async => ProcessResult(0, 0, '', ''),
        ),
        monitorRequestLimits: const RequestLimits(
          connect: Duration(seconds: 1),
          headers: Duration(milliseconds: 250),
          idle: Duration(milliseconds: 250),
          total: Duration(milliseconds: 500),
        ),
      );
      addTearDown(bounded.dispose);
      for (var index = 0; index < 6; index++) {
        final tunnel = ngrokTunnel('bounded-$index')
            .copyWith(targetPort: server.port);
        await bounded.addTunnel(tunnel);
        tunnel.status = TunnelStatus.running;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final probing = <Future<void>>[];
      for (var round = 0; round < 4; round++) {
        for (final tunnel in bounded.tunnels) {
          probing.add(bounded.probeTunnelLatency(tunnel));
        }
      }
      await Future.wait(probing);
      await closed.future.timeout(const Duration(seconds: 3));
      expect(requests, 6);
      expect(peak, lessThanOrEqualTo(4));
      expect(sockets, isEmpty);
    });

    test('非法指标保留旧计数基线，下一轮只累计正确增量', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final samples = ['2', 'NaN', '5'];
      server.listen((request) async {
        request.response.write(
          'cloudflared_tunnel_total_requests ${samples.removeAt(0)}\n',
        );
        await request.response.close();
      });
      addTearDown(() => server.close(force: true));
      final tunnel = TunnelModel(
        id: 'invalid-stats',
        name: 'Metrics',
        targetPort: 8787,
        mode: 'custom',
        customDomain: 'metrics.example.test',
        token: 'fixture-runtime',
      );
      await provider.addTunnel(tunnel);
      await provider.startTunnel(tunnel.id);
      tunnel
        ..status = TunnelStatus.running
        ..metricsUrl = 'http://127.0.0.1:${server.port}/metrics';
      await provider.pollTunnelMetrics(tunnel);
      expect(tunnel.requestCount, 2);
      await provider.pollTunnelMetrics(tunnel);
      expect(tunnel.requestCount, 2);
      expect(provider.totalRequestsToday, 2);
      await provider.pollTunnelMetrics(tunnel);
      expect(tunnel.requestCount, 5);
      expect(provider.totalRequestsToday, 5);
    });

    test('配置编辑和停止失败保留旧出口，旧回调无法覆盖新运行', () async {
      final tunnel = ngrokTunnel('pending-endpoint')
          .copyWith(mode: 'custom', customDomain: 'old.example.test');
      await provider.addTunnel(tunnel);
      await provider.startTunnel(tunnel.id);
      final old = engine.handles[tunnel.id]!;
      tunnel
        ..status = TunnelStatus.running
        ..publicUrl = 'https://old.example.test';
      await provider.updateTunnel(
        tunnel.copyWith(targetPort: 9090, customDomain: 'new.example.test'),
      );
      expect(provider.activeTargetPort(tunnel), 8787);
      expect(provider.hasPendingTunnelConfiguration(tunnel), isTrue);
      expect(tunnel.publicUrl, 'https://old.example.test');
      engine.stopResults.add(false);
      expect(await provider.stopTunnel(tunnel.id), isFalse);
      expect(provider.activeTargetPort(tunnel), 8787);
      expect(
        provider.findLocalNgrokOccupant(
          mode: 'custom',
          customDomain: 'old.example.test',
        ),
        same(tunnel),
      );
      expect(
        provider.findLocalNgrokOccupant(
          mode: 'custom',
          customDomain: 'new.example.test',
        ),
        isNull,
      );
      expect(await provider.stopTunnel(tunnel.id), isTrue);
      await provider.startTunnel(tunnel.id);
      tunnel
        ..status = TunnelStatus.running
        ..publicUrl = 'https://new.example.test';
      final currentPid = tunnel.processPid;
      old.onUrl('https://late-old.example.test');
      expect(tunnel.publicUrl, 'https://new.example.test');
      expect(tunnel.processPid, currentPid);
      expect(provider.activeTargetPort(tunnel), 9090);
      expect(provider.hasPendingTunnelConfiguration(tunnel), isFalse);
    });

    test('同一运行的 metrics 合并重入，完成后可开始下一轮', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final entered = Completer<void>();
      final release = Completer<void>();
      var requests = 0;
      server.listen((request) async {
        final requestNumber = ++requests;
        if (requestNumber == 1) {
          entered.complete();
          await release.future;
        }
        request.response.write(
          'cloudflared_tunnel_total_requests ${requestNumber == 1 ? 100 : 200}\n',
        );
        await request.response.close();
      });
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await server.close(force: true);
      });
      final tunnel = TunnelModel(
        id: 'ordered-metrics',
        name: 'Ordered',
        targetPort: 8787,
        mode: 'custom',
        customDomain: 'ordered.example.com',
        token: 'runtime-test',
      );
      await provider.addTunnel(tunnel);
      await provider.startTunnel(tunnel.id);
      tunnel
        ..status = TunnelStatus.running
        ..metricsUrl = 'http://127.0.0.1:${server.port}/metrics';
      final first = provider.pollTunnelMetrics(tunnel);
      await entered.future;
      await provider.pollTunnelMetrics(tunnel);
      expect(requests, 1);
      release.complete();
      await first;
      expect(tunnel.requestCount, 100);
      expect(provider.totalRequestsToday, 100);
      await provider.pollTunnelMetrics(tunnel);
      expect(tunnel.requestCount, 200);
      expect(provider.totalRequestsToday, 200);
    });

    test('同一运行的探测合并重入，失败后可以再次成功采样', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final entered = Completer<void>();
      final release = Completer<void>();
      var requests = 0;
      server.listen((request) async {
        if (++requests == 1) {
          entered.complete();
          await release.future;
          final socket = await request.response.detachSocket(
            writeHeaders: false,
          );
          socket.destroy();
        } else {
          request.response.write('ready');
          await request.response.close();
        }
      });
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await server.close(force: true);
      });
      final tunnel = ngrokTunnel('ordered-probe')
          .copyWith(targetPort: server.port);
      await provider.addTunnel(tunnel);
      await provider.startTunnel(tunnel.id);
      tunnel.status = TunnelStatus.running;
      final first = provider.probeTunnelLatency(tunnel);
      await entered.future;
      await provider.probeTunnelLatency(tunnel);
      expect(requests, 1);
      release.complete();
      await first;
      expect(tunnel.lastProbeOk, isFalse);
      await provider.probeTunnelLatency(tunnel);
      expect(tunnel.lastProbeOk, isTrue);
    });

    test('重启清理运行延迟且新采样不混入旧值，历史统计保留', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.write('ready');
        await request.response.close();
      });
      addTearDown(() => server.close(force: true));
      final tunnel = ngrokTunnel('fresh-stats')
          .copyWith(targetPort: server.port);
      await provider.addTunnel(tunnel);
      await provider.startTunnel(tunnel.id);
      final time = DateTime.now();
      provider.usage.add(4, at: time);
      tunnel
        ..status = TunnelStatus.running
        ..avgLatencyMs = 1000
        ..lastLatencyMs = 1000
        ..lastActiveTime = time;
      await provider.stopTunnel(tunnel.id);
      await provider.startTunnel(tunnel.id);
      expect(tunnel.avgLatencyMs, 0);
      expect(tunnel.lastLatencyMs, 0);
      expect(tunnel.lastActiveTime, isNull);
      tunnel.status = TunnelStatus.running;
      await provider.probeTunnelLatency(tunnel);
      expect(tunnel.lastLatencyMs, greaterThan(0));
      expect(tunnel.avgLatencyMs, tunnel.lastLatencyMs);
      expect(provider.usage.dayCount(time), 4);
    });

    for (final restart in [true, false]) {
      test('迟到的 metrics 不覆盖新进程或新采集地址 restart=$restart', () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final entered = Completer<void>();
        final release = Completer<void>();
        server.listen((request) async {
          entered.complete();
          await release.future;
          request.response.write('cloudflared_tunnel_total_requests 99\n');
          await request.response.close();
        });
        addTearDown(() async {
          if (!release.isCompleted) release.complete();
          await server.close(force: true);
        });
        final tunnel = TunnelModel(
          id: 'metrics',
          name: 'Metrics',
          targetPort: 8787,
          mode: 'custom',
          customDomain: 'metrics.example.com',
          token: 'runtime-test',
        );
        await provider.addTunnel(tunnel);
        await provider.startTunnel(tunnel.id);
        final originalUrl = 'http://127.0.0.1:${server.port}/metrics';
        tunnel
          ..status = TunnelStatus.running
          ..metricsUrl = originalUrl;
        final polling = provider.pollTunnelMetrics(tunnel);
        await entered.future;
        if (restart) {
          await provider.stopTunnel(tunnel.id);
          await provider.startTunnel(tunnel.id);
          tunnel
            ..status = TunnelStatus.running
            ..metricsUrl = originalUrl;
        } else {
          tunnel.metricsUrl = 'http://127.0.0.1:4321/metrics';
        }
        final expectedUrl = tunnel.metricsUrl;
        release.complete();
        await polling;
        expect(tunnel.requestCount, 0);
        expect(provider.totalRequestsToday, 0);
        expect(tunnel.metricsUrl, expectedUrl);
      });
    }

    for (final successfulResponse in [true, false]) {
      test('重启后迟到的探测不写入新运行统计 success=$successfulResponse', () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final entered = Completer<void>();
        final release = Completer<void>();
        server.listen((request) async {
          entered.complete();
          await release.future;
          if (successfulResponse) {
            request.response.write('ready');
            await request.response.close();
          } else {
            final socket = await request.response.detachSocket(
              writeHeaders: false,
            );
            socket.destroy();
          }
        });
        addTearDown(() async {
          if (!release.isCompleted) release.complete();
          await server.close(force: true);
        });
        final tunnel = ngrokTunnel('probe').copyWith(targetPort: server.port);
        await provider.addTunnel(tunnel);
        await provider.startTunnel(tunnel.id);
        tunnel.status = TunnelStatus.running;
        final probing = provider.probeTunnelLatency(tunnel);
        await entered.future;
        await provider.stopTunnel(tunnel.id);
        await provider.startTunnel(tunnel.id);
        tunnel.status = TunnelStatus.running;
        release.complete();
        await probing;
        expect(tunnel.lastProbeAt, isNull);
        expect(tunnel.lastProbeOk, isNull);
        expect(tunnel.lastLatencyMs, 0);
        expect(tunnel.avgLatencyMs, 0);
      });
    }
  });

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

  test('未监听的业务端口不能用作监控端口', () async {
    final port = await TunnelEngine.allocateFreeMetricsPort(
      preferredStart: 20241,
    );
    provider.settings.metricsPort = port;
    provider.tunnels.add(ngrokTunnel('other').copyWith(targetPort: port + 1));
    final t = TunnelModel(
      id: 'local',
      name: 'local',
      provider: 'cloudflare',
      mode: 'quick',
      targetPort: port,
    );
    await provider.addTunnel(t);
    await provider.startTunnel(t.id);
    expect(engine.startedModels.single.targetPort, port);
    final metrics = Uri.parse(t.metricsUrl!).port;
    final args = TunnelEngine.buildInvocation(
      engine.startedModels.single,
      cloudflaredPath: 'fake',
      ngrokPath: 'fake',
      metricsPort: metrics,
    ).arguments;
    expect(metrics, isNot(port));
    expect(metrics, isNot(port + 1));
    expect(args, contains('127.0.0.1:$metrics'));
    expect(args, contains('http://127.0.0.1:$port'));
  });
  for (final (providerName, mode) in [
    ('cloudflared', 'quick'),
    ('cloudflare', 'other'),
    ('ngrok', 'bad'),
  ]) {
    test('拒绝未知的服务商或模式 $providerName $mode', () async {
      final t = TunnelModel(
        id: 'unknown',
        name: 'unknown',
        targetPort: 8080,
        provider: providerName,
        mode: mode,
      );
      expect(
        () => AppConfig.fromJson({
          'tunnels': [t.toJson()],
        }, strict: true),
        throwsFormatException,
      );
      expect(
        () => TunnelEngine.buildInvocation(
          t,
          cloudflaredPath: 'fake',
          ngrokPath: 'fake',
        ),
        throwsFormatException,
      );
      provider.tunnels.add(t);
      await provider.startTunnel(t.id);
      expect(engine.startCount, 0);
      expect(t.status, TunnelStatus.error);
    });
  }

  test('路径中包含 200 时按真实状态统计 500 错误', () async {
    final t = ngrokTunnel('numeric');
    await provider.addTunnel(t);
    await provider.startTunnel(t.id);
    engine.handles[t.id]!.onLine('GET /invoice/200 status=500');
    expect(t.successCount, 0);
    expect(t.errorCount, 1);
  });
  test('四条并发隧道均能获得端口巡检和延迟探测', () async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => http.close(force: true));
    var metricsRequests = 0;
    http.listen((r) async {
      if (r.uri.path == '/metrics') {
        metricsRequests++;
        r.response.write('cloudflared_tunnel_total_requests 0\n');
      }
      await r.response.close();
    });
    for (int i = 0; i < 4; ++i) {
      provider.tunnels.add(
        TunnelModel(
            id: 'poll$i',
            name: 'poll$i',
            targetPort: http.port,
            provider: 'cloudflare',
            mode: 'quick',
          )
          ..status = TunnelStatus.running
          ..metricsUrl = 'http://127.0.0.1:${http.port}/metrics',
      );
    }
    await provider.inspectAllPorts();
    expect(provider.portStatuses.keys, hasLength(4));
    await _waitUntil(
      () =>
          metricsRequests == 4 &&
          provider.tunnels.every((t) => t.lastProbeOk != null),
    );
    expect(provider.tunnels.map((t) => t.lastProbeOk), everyElement(isTrue));
  });
  test('Docker 迟到的旧响应不会覆盖较新结果', () async {
    var calls = 0;
    final old = Completer<ProcessResult>();
    final d = TunnelProvider(
      storage: storage,
      deps: _FakeDependencies(directory),
      engine: engine,
      portMonitor: monitor,
      docker: DockerService(
        runner: (e, a) async {
          if (++calls == 1) return old.future;
          return ProcessResult(
            0,
            0,
            'two|current|127.0.0.1:9898->80/tcp|Up',
            '',
          );
        },
      ),
    );
    addTearDown(d.dispose);
    final first = d.refreshDocker();
    await d.refreshDocker();
    expect(d.dockerContainers.single.name, 'current');
    old.complete(
      ProcessResult(0, 0, 'one|obsolete|127.0.0.1:7777->80/tcp|Up', ''),
    );
    await first;
    expect(d.dockerContainers.single.name, 'current');
  });
}

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:easy_tunnel/models/tunnel_model.dart';
import 'package:easy_tunnel/providers/tunnel_provider.dart';
import 'package:easy_tunnel/services/cloudflare_api_service.dart';
import 'package:easy_tunnel/services/dependency_service.dart';
import 'package:easy_tunnel/services/docker_service.dart';
import 'package:easy_tunnel/services/port_monitor_service.dart';
import 'package:easy_tunnel/services/storage_service.dart';
import 'package:easy_tunnel/services/tunnel_engine.dart';

class _MemStorage extends StorageService {
  AppConfig stored = AppConfig();
  _MemStorage() : super(File('unused_v120.json'));

  @override
  Future<AppConfig> load() async =>
      AppConfig.fromJson(stored.toJson());

  @override
  Future<void> save(AppConfig config) async {
    stored = AppConfig.fromJson(config.toJson());
  }
}

class _PortStub extends PortMonitorService {
  _PortStub()
      : super(runner: (e, a) async => ProcessResult(0, 0, '', ''));
}

class _DockerStub extends DockerService {
  _DockerStub()
      : super(runner: (e, a) async => ProcessResult(0, 0, '', ''));
}

class _DepsStub extends DependencyService {
  _DepsStub() : super(Directory.systemTemp);

  @override
  Future<String> resolveCloudflared() async => 'cmd';

  @override
  Future<String> resolveNgrok() async => 'cmd';
}

class _RunningHandle {
  final String tunnelId;
  final void Function(String line) onLine;
  final void Function(String url) onUrl;
  final Process process;
  final Completer<void> _exitGate = Completer<void>();

  _RunningHandle({
    required this.tunnelId,
    required this.onLine,
    required this.onUrl,
    required this.process,
  });

  void completeExit() {
    if (!_exitGate.isCompleted) _exitGate.complete();
  }
}

/// 可控 Fake 进程：支持测试主动注入日志、URL 与精确退出码。
class _FakeProcess implements Process {
  static int _pidSeq = 40000;
  @override
  final int pid = ++_pidSeq;

  final Completer<int> _exitCodeCompleter = Completer<int>();
  final StreamController<List<int>> _stdoutCtrl = StreamController<List<int>>();
  final StreamController<List<int>> _stderrCtrl = StreamController<List<int>>();
  bool killed = false;

  void finish(int code) {
    if (!_stdoutCtrl.isClosed) _stdoutCtrl.close();
    if (!_stderrCtrl.isClosed) _stderrCtrl.close();
    if (!_exitCodeCompleter.isCompleted) _exitCodeCompleter.complete(code);
  }

  @override
  Future<int> get exitCode => _exitCodeCompleter.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    finish(1);
    return true;
  }

  @override
  Stream<List<int>> get stderr => _stderrCtrl.stream;

  @override
  IOSink get stdin => throw UnimplementedError();

  @override
  Stream<List<int>> get stdout => _stdoutCtrl.stream;
}

class _ScriptedEngine extends TunnelEngine {
  int startCount = 0;
  final List<String> startedIds = [];
  final Map<String, List<_RunningHandle>> handlesByTunnel = {};
  final Map<int, _FakeProcess> _byPid = {};

  Future<void> Function(_RunningHandle handle, int attempt)? onStarted;

  _RunningHandle? latestHandle(String id) {
    final list = handlesByTunnel[id];
    if (list == null || list.isEmpty) return null;
    return list.last;
  }

  @override
  Future<Process> start(
    TunnelModel tunnel, {
    required String cloudflaredPath,
    required String ngrokPath,
    required void Function(String line) onLine,
    required void Function(String url) onUrl,
    int? metricsPort,
  }) async {
    startCount += 1;
    startedIds.add(tunnel.id);
    final proc = _FakeProcess();
    _byPid[proc.pid] = proc;
    final handle = _RunningHandle(
      tunnelId: tunnel.id,
      onLine: onLine,
      onUrl: onUrl,
      process: proc,
    );
    final list = handlesByTunnel.putIfAbsent(tunnel.id, () => []);
    list.add(handle);
    if (onStarted != null) {
      unawaited(onStarted!(handle, list.length));
    }
    return proc;
  }

  @override
  Future<bool> stop(int pid) async {
    final proc = _byPid[pid];
    if (proc != null) {
      proc.finish(0);
    }
    return true;
  }
}

class _AutoCfFakeApi extends CloudflareApiService {
  int createTunnelCalls = 0;
  int upsertDnsCalls = 0;
  bool lastCreateOnly = false;
  bool lastAllowOverwrite = true;

  final Set<String> preConflictHosts = {};
  final Set<String> concurrentConflictHosts = {};
  bool failUpsertWith403 = false;
  bool failDeleteTunnelOnRollback = false;
  bool failDeleteDnsOnRollback = false;
  bool failBindRoute = false;

  final List<String> createdTunnelIds = [];
  final List<String> deletedTunnelIds = [];
  final List<String> deletedDnsRecordIds = [];
  final Map<String, String> dnsToTunnel = {};

  _AutoCfFakeApi() : super(apiToken: 'fake-token');

  @override
  Future<List<CloudflareDnsRecord>> findDnsConflicts({
    required String zoneId,
    required String hostname,
    String? expectedTunnelId,
    String? allowedRecordId,
  }) async {
    final normalized = hostname.trim().toLowerCase();
    if (preConflictHosts.contains(normalized)) {
      return [
        CloudflareDnsRecord(
          id: 'existing-dns-1',
          type: 'CNAME',
          name: normalized,
          content: 'other.cfargotunnel.com',
          proxied: true,
        ),
      ];
    }
    return [];
  }

  @override
  Future<CloudflareCreatedTunnel> createTunnel({
    required String accountId,
    required String name,
  }) async {
    createTunnelCalls += 1;
    final id = 'cf-tun-$createTunnelCalls';
    createdTunnelIds.add(id);
    return CloudflareCreatedTunnel(
      id: id,
      name: name,
      token: 'cf-tok-$createTunnelCalls',
    );
  }

  @override
  Future<void> bindTunnelRoute({
    required String accountId,
    required String tunnelId,
    required String hostname,
    required int localPort,
    bool replaceAll = false,
    String? previousHostname,
  }) async {
    if (failBindRoute) {
      throw Exception('HTTP 403 Forbidden: bindTunnelRoute denied');
    }
  }

  @override
  Future<String> upsertDnsCnameRecord({
    required String zoneId,
    required String hostname,
    required String tunnelId,
    String? existingRecordId,
    bool allowOverwrite = false,
    bool createOnly = false,
  }) async {
    upsertDnsCalls += 1;
    lastCreateOnly = createOnly;
    lastAllowOverwrite = allowOverwrite;
    final normalized = hostname.trim().toLowerCase();
    if (failUpsertWith403) {
      throw Exception('HTTP 403 Forbidden: DNS write denied');
    }
    if (concurrentConflictHosts.contains(normalized)) {
      throw CloudflareDnsConflictException(
        hostname: normalized,
        targetContent: '$tunnelId.cfargotunnel.com',
        conflictingRecords: [
          CloudflareDnsRecord(
            id: 'race-dns',
            type: 'CNAME',
            name: normalized,
            content: 'other-device.cfargotunnel.com',
            proxied: true,
          ),
        ],
      );
    }
    final dnsId = 'dns-$upsertDnsCalls';
    dnsToTunnel[dnsId] = tunnelId;
    return dnsId;
  }

  @override
  Future<bool> deleteDnsRecordIfTargetsTunnel({
    required String zoneId,
    required String recordId,
    required String expectedTunnelId,
    String? expectedHostname,
  }) async {
    if (failDeleteDnsOnRollback) {
      throw Exception('rollback dns delete timeout');
    }
    if (dnsToTunnel[recordId] == expectedTunnelId) {
      deletedDnsRecordIds.add(recordId);
      dnsToTunnel.remove(recordId);
      return true;
    }
    return false;
  }

  @override
  Future<void> deleteTunnel({
    required String accountId,
    required String tunnelId,
    bool cascade = true,
  }) async {
    if (failDeleteTunnelOnRollback) {
      throw Exception('rollback tunnel delete timeout');
    }
    deletedTunnelIds.add(tunnelId);
  }

  @override
  void close() {}
}

class _InstantRetryProvider extends TunnelProvider {
  _InstantRetryProvider({
    required super.storage,
    required super.deps,
    required super.engine,
    super.portMonitor,
    super.docker,
  });

  @override
  Duration retryDelay(int attempt) => Duration.zero;
}

Future<void> _waitUntil(bool Function() condition,
    {Duration timeout = const Duration(seconds: 5)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  group('1. TunnelEngine.waitForOutputDrain 排空尾部 stderr', () {
    test('短命进程立即退出前完整收到最后一行 stderr', () async {
      final engine = TunnelEngine();
      // 使用真实短命子进程（where.exe）收到无效查找模式时立即往 stderr 写错误信息并退出
      final startedLines = <String>[];
      final started = await engine.start(
        TunnelModel(
          id: 'drain',
          name: 'drain',
          targetPort: 8080,
          provider: 'ngrok',
        ),
        cloudflaredPath: 'where.exe',
        ngrokPath: 'where.exe',
        onLine: startedLines.add,
        onUrl: (_) {},
      );
      final exitCode = await started.exitCode;
      await engine.waitForOutputDrain(started);
      expect(started.pid, greaterThan(0));
      expect(exitCode, isNot(0));
      expect(startedLines, isNotEmpty);
    });
  });

  group('2. Cloudflare Quick Tunnel 串行申请队列', () {
    test('并发启动 3 条 Quick 隧道时仅 1 条进入申请，上线后自动唤醒下一条', () async {
      final storage = _MemStorage();
      final engine = _ScriptedEngine();
      final provider = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: engine,
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        jitterMs: (_) => 0,
      );

      for (final id in ['q1', 'q2', 'q3']) {
        await provider.addTunnel(TunnelModel(
          id: id,
          name: 'quick-$id',
          targetPort: 8080,
          provider: 'cloudflare',
          mode: 'quick',
        ));
      }

      await Future.wait([
        provider.startTunnel('q1'),
        provider.startTunnel('q2'),
        provider.startTunnel('q3'),
      ]);

      expect(engine.startCount, 1);
      expect(engine.startedIds, ['q1']);
      expect(provider.tunnelById('q1')!.isQueued, isFalse);
      expect(provider.tunnelById('q2')!.isQueued, isTrue);
      expect(provider.tunnelById('q3')!.isQueued, isTrue);
      expect(provider.quickQueuedIds, ['q2', 'q3']);

      // q1 拿到公网 URL 上线 -> 释放申请槽并自动拉起 q2
      engine.latestHandle('q1')!.onUrl('https://one-test.trycloudflare.com');
      await _waitUntil(() => engine.startCount == 2);

      expect(provider.tunnelById('q1')!.status, TunnelStatus.running);
      expect(engine.startedIds, ['q1', 'q2']);
      expect(provider.tunnelById('q2')!.isQueued, isFalse);
      expect(provider.tunnelById('q3')!.isQueued, isTrue);

      // q2 停止 -> 释放槽位并唤醒 q3
      await provider.stopTunnel('q2');
      await _waitUntil(() => engine.startCount == 3);
      expect(engine.startedIds, ['q1', 'q2', 'q3']);

      await provider.stopAll();
      provider.dispose();
    });
  });

  group('3. Cloudflare Quick 429 共享冷却、持久化与连续 3 次暂停', () {
    test('429 触发共享冷却并持久化，连击 3 次自动暂停队列，手动恢复生效', () async {
      final storage = _MemStorage();
      var fakeNow = DateTime(2026, 12, 23, 12, 0, 0);
      final recordedStreaks = <int>[];
      final recordedRetryAfter = <int?>[];
      final engine = _ScriptedEngine();

      final provider = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: engine,
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        now: () => fakeNow,
        jitterMs: (_) => 0,
        quickCooldownDuration: (streak, {int? retryAfterSeconds}) {
          recordedStreaks.add(streak);
          recordedRetryAfter.add(retryAfterSeconds);
          return const Duration(seconds: 60);
        },
      );

      await provider.addTunnel(TunnelModel(
        id: 'q1',
        name: 'quick-1',
        targetPort: 8080,
        provider: 'cloudflare',
        mode: 'quick',
      ));
      await provider.addTunnel(TunnelModel(
        id: 'q2',
        name: 'quick-2',
        targetPort: 8081,
        provider: 'cloudflare',
        mode: 'quick',
      ));

      // 第 1 次 429（带 Retry-After: 90）
      await provider.startTunnel('q1');
      final h1 = engine.latestHandle('q1')!;
      h1.onLine(
        'ERR failed to request quick Tunnel: status 429 Retry-After: 90',
      );
      (h1.process as _FakeProcess).finish(1);

      await _waitUntil(() => provider.quickRateLimitStreak == 1);
      expect(recordedStreaks, [1]);
      expect(recordedRetryAfter, [90]);
      expect(provider.isQuickCooldownActive, isTrue);
      expect(provider.quickQueuePaused, isFalse);
      expect(provider.tunnelById('q1')!.lastErrorCode, TunnelErrorCode.cfQuick429);
      expect(storage.stored.settings.quickRateLimitStreak, 1);
      expect(storage.stored.settings.quickCooldownUntilIso, isNotNull);

      // 冷却期间启动 q2 应直接进入排队，不拉起新进程
      await provider.startTunnel('q2');
      expect(engine.startCount, 1);
      expect(provider.tunnelById('q2')!.isQueued, isTrue);

      // 重启后从存储恢复冷却态
      final restored = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: _ScriptedEngine(),
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        now: () => fakeNow.add(const Duration(seconds: 10)),
        jitterMs: (_) => 0,
      );
      await restored.init();
      expect(restored.isQuickCooldownActive, isTrue);
      expect(restored.quickRateLimitStreak, 1);
      restored.dispose();

      // 手动立即重试 q1，连续第 2、3 次 429 后应自动暂停队列
      await provider.retryQuickTunnelNow('q1');
      await _waitUntil(() => engine.startCount == 2);
      final h2 = engine.latestHandle('q1')!;
      h2.onLine('ERR quick tunnel provisioning failed with status 429');
      (h2.process as _FakeProcess).finish(1);
      await _waitUntil(() => provider.quickRateLimitStreak == 2);
      expect(provider.quickQueuePaused, isFalse);

      await provider.retryQuickTunnelNow('q1');
      await _waitUntil(() => engine.startCount == 3);
      final h3 = engine.latestHandle('q1')!;
      h3.onLine('ERR quick tunnel provisioning failed with status 429');
      (h3.process as _FakeProcess).finish(1);
      await _waitUntil(() => provider.quickRateLimitStreak == 3);
      expect(provider.quickQueuePaused, isTrue);
      expect(storage.stored.settings.quickQueuePaused, isTrue);

      // 暂停态下手动恢复（清除冷却），应解除暂停并唤醒排队的 q2
      provider.resumeQuickQueue(clearActiveCooldown: true);
      expect(provider.quickQueuePaused, isFalse);
      await _waitUntil(() => engine.startCount == 4);
      expect(engine.startedIds.last, 'q2');

      await provider.stopAll();
      provider.dispose();
    });
  });

  group('4. ngrok 本机出口占用预检与释放', () {
    test('同一默认账号重复启动直接阻断并给出占用者名称，停止后可顺利启动', () async {
      final storage = _MemStorage();
      final engine = _ScriptedEngine();
      final provider = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: engine,
        portMonitor: _PortStub(),
        docker: _DockerStub(),
      );
      provider.settings.ngrokToken = 'ng-tok-same';

      await provider.addTunnel(TunnelModel(
        id: 'n1',
        name: '服务A',
        targetPort: 8787,
        provider: 'ngrok',
        mode: 'quick',
      ));
      await provider.addTunnel(TunnelModel(
        id: 'n2',
        name: '服务B',
        targetPort: 8080,
        provider: 'ngrok',
        mode: 'quick',
      ));

      await provider.startTunnel('n1');
      engine.latestHandle('n1')!.onUrl('https://abc.ngrok-free.dev');
      expect(provider.tunnelById('n1')!.status, TunnelStatus.running);

      // 启动 n2 命中本机占用预检，不得拉起第 2 个进程
      await provider.startTunnel('n2');
      final t2 = provider.tunnelById('n2')!;
      expect(engine.startCount, 1);
      expect(t2.status, TunnelStatus.error);
      expect(t2.lastErrorCode, TunnelErrorCode.ngrokLocalOccupied);
      expect(t2.occupiedByTunnelName, '服务A');

      // 停止 n1 释放预约后，n2 可正常启动
      await provider.stopTunnel('n1');
      await provider.startTunnel('n2');
      expect(engine.startCount, 2);

      await provider.stopAll();
      provider.dispose();
    });

    test('不同指定公网域名的 ngrok 隧道可并行，同域名冲突被拦截', () async {
      final storage = _MemStorage();
      final engine = _ScriptedEngine();
      final provider = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: engine,
        portMonitor: _PortStub(),
        docker: _DockerStub(),
      );
      provider.settings.ngrokToken = 'ng-tok-paid';

      await provider.addTunnel(TunnelModel(
        id: 'c1',
        name: 'API-1',
        targetPort: 8081,
        provider: 'ngrok',
        mode: 'custom',
        customDomain: 'a.ngrok.app',
      ));
      await provider.addTunnel(TunnelModel(
        id: 'c2',
        name: 'API-2',
        targetPort: 8082,
        provider: 'ngrok',
        mode: 'custom',
        customDomain: 'b.ngrok.app',
      ));
      await provider.addTunnel(TunnelModel(
        id: 'c3',
        name: 'API-Dup',
        targetPort: 8083,
        provider: 'ngrok',
        mode: 'custom',
        customDomain: 'https://A.ngrok.app/',
      ));

      await provider.startTunnel('c1');
      await provider.startTunnel('c2');
      expect(engine.startCount, 2);

      await provider.startTunnel('c3');
      expect(engine.startCount, 2);
      expect(
        provider.tunnelById('c3')!.lastErrorCode,
        TunnelErrorCode.ngrokLocalOccupied,
      );
      expect(provider.tunnelById('c3')!.occupiedByTunnelName, 'API-1');

      await provider.stopAll();
      provider.dispose();
    });
  });

  group('5. 确定性终态错误立即停止重试 vs 瞬时网络错误重试', () {
    test('ERR_NGROK_334 立即置 error 且不自动重试', () async {
      final storage = _MemStorage();
      final engine = _ScriptedEngine();
      engine.onStarted = (handle, _) async {
        handle.onLine(
          'ERR_NGROK_334: The endpoint https://abc.ngrok-free.dev is already online',
        );
        (handle.process as _FakeProcess).finish(1);
      };
      final provider = _InstantRetryProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: engine,
        portMonitor: _PortStub(),
        docker: _DockerStub(),
      );
      await provider.addTunnel(TunnelModel(
        id: 'e334',
        name: 'ng-334',
        targetPort: 8080,
        provider: 'ngrok',
      ));

      await provider.startTunnel('e334');
      await _waitUntil(
        () => provider.tunnelById('e334')!.status == TunnelStatus.error,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final t = provider.tunnelById('e334')!;
      expect(engine.startCount, 1);
      expect(t.lastErrorCode, TunnelErrorCode.ngrok334);
      expect(t.publicUrl, isNull);
      provider.dispose();
    });

    test('ERR_NGROK_108 不硬编码会话上限并立即停止重试', () async {
      final storage = _MemStorage();
      final engine = _ScriptedEngine();
      engine.onStarted = (handle, _) async {
        handle.onLine(
          'ERR_NGROK_108: simultaneous ngrok agent session limit exceeded',
        );
        (handle.process as _FakeProcess).finish(1);
      };
      final provider = _InstantRetryProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: engine,
        portMonitor: _PortStub(),
        docker: _DockerStub(),
      );
      await provider.addTunnel(TunnelModel(
        id: 'e108',
        name: 'ng-108',
        targetPort: 8080,
        provider: 'ngrok',
      ));

      await provider.startTunnel('e108');
      await _waitUntil(
        () => provider.tunnelById('e108')!.status == TunnelStatus.error,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final t = provider.tunnelById('e108')!;
      expect(engine.startCount, 1);
      expect(t.lastErrorCode, TunnelErrorCode.ngrok108);
      expect(t.lastError, isNot(contains('1 个')));
      provider.dispose();
    });

    test('AUTH_ERROR 与 PARAM_ERROR 立即停止重试，而瞬时网络错误重试 3 次', () async {
      final storage = _MemStorage();
      final engineAuth = _ScriptedEngine();
      engineAuth.onStarted = (handle, _) async {
        handle.onLine('ERROR: ERR_NGROK_401 authentication failed');
        (handle.process as _FakeProcess).finish(1);
      };
      final pAuth = _InstantRetryProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: engineAuth,
        portMonitor: _PortStub(),
        docker: _DockerStub(),
      );
      await pAuth.addTunnel(TunnelModel(
        id: 'auth',
        name: 'auth',
        targetPort: 8080,
        provider: 'ngrok',
      ));
      await pAuth.startTunnel('auth');
      await _waitUntil(
        () => pAuth.tunnelById('auth')!.status == TunnelStatus.error,
      );
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(engineAuth.startCount, 1);
      expect(pAuth.tunnelById('auth')!.lastErrorCode, TunnelErrorCode.auth);
      pAuth.dispose();

      final engineParam = _ScriptedEngine();
      engineParam.onStarted = (handle, _) async {
        handle.onLine('ERROR: ERR_NGROK_320 domain is not reserved');
        (handle.process as _FakeProcess).finish(1);
      };
      final pParam = _InstantRetryProvider(
        storage: _MemStorage(),
        deps: _DepsStub(),
        engine: engineParam,
        portMonitor: _PortStub(),
        docker: _DockerStub(),
      );
      await pParam.addTunnel(TunnelModel(
        id: 'param',
        name: 'param',
        targetPort: 8080,
        provider: 'ngrok',
        mode: 'custom',
        customDomain: 'bad.example.com',
      ));
      await pParam.startTunnel('param');
      await _waitUntil(
        () => pParam.tunnelById('param')!.status == TunnelStatus.error,
      );
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(engineParam.startCount, 1);
      expect(pParam.tunnelById('param')!.lastErrorCode, TunnelErrorCode.param);
      pParam.dispose();

      final engineNet = _ScriptedEngine();
      engineNet.onStarted = (handle, _) async {
        handle.onLine('ERR failed to connect to edge: i/o timeout');
        (handle.process as _FakeProcess).finish(1);
      };
      final pNet = _InstantRetryProvider(
        storage: _MemStorage(),
        deps: _DepsStub(),
        engine: engineNet,
        portMonitor: _PortStub(),
        docker: _DockerStub(),
      );
      await pNet.addTunnel(TunnelModel(
        id: 'net',
        name: 'net',
        targetPort: 8080,
        provider: 'ngrok',
      ));
      await pNet.startTunnel('net');
      await _waitUntil(
        () => pNet.tunnelById('net')!.status == TunnelStatus.error,
      );
      expect(engineNet.startCount, 4); // 首启 + 3 次重试
      expect(pNet.tunnelById('net')!.lastErrorCode, TunnelErrorCode.network);
      pNet.dispose();
    });
  });

  group('6. Cloudflare 自动专属子域名生成、冲突换名与失败回滚', () {
    TunnelProvider buildCfProvider(
      _MemStorage storage,
      _AutoCfFakeApi api, {
      required List<String> labels,
      TunnelEngine? engine,
    }) {
      var idx = 0;
      final p = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: engine ?? _ScriptedEngine(),
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        cloudflareApiFactory: (_) => api,
        autoSubdomainLabelGenerator: () => labels[idx++],
      );
      p.settings
        ..cloudflareAuthMode = 'api'
        ..cloudflareApiToken = 'api-tok'
        ..cloudflareAccountId = 'acc-1';
      p.cloudflareZones = const [
        CloudflareZone(id: 'z-1', name: 'example.com', accountId: 'acc-1'),
      ];
      return p;
    }

    test('仅在 DNS 冲突时换候选名，严格 createOnly 且不覆盖已有记录', () async {
      final storage = _MemStorage();
      final api = _AutoCfFakeApi()
        ..preConflictHosts.add('et-aaaaaaaaaa.example.com')
        ..concurrentConflictHosts.add('et-bbbbbbbbbb.example.com');
      final p = buildCfProvider(
        storage,
        api,
        labels: ['et-aaaaaaaaaa', 'et-bbbbbbbbbb', 'et-cccccccccc'],
      );

      final created = await p.createAutoCloudflareCustomTunnel(
        name: 'Docker 服务',
        targetPort: 8787,
        zoneId: 'z-1',
        zoneName: 'example.com',
      );

      expect(created.customDomain, 'et-cccccccccc.example.com');
      expect(created.autoGeneratedDomain, isTrue);
      expect(created.managedByApp, isTrue);
      expect(created.bindingMode, 'dedicated');
      expect(api.lastCreateOnly, isTrue);
      expect(api.lastAllowOverwrite, isFalse);
      // 候选 1 预检直接跳过；候选 2 并发冲突后回滚了 cf-tun-1；候选 3 成功
      expect(api.createdTunnelIds, ['cf-tun-1', 'cf-tun-2']);
      expect(api.deletedTunnelIds, ['cf-tun-1']);
      expect(api.deletedDnsRecordIds, isEmpty);
      p.dispose();
    });

    test('非冲突错误（如 403）立刻停止不换名重试，并回滚新建 Tunnel；回滚失败记录 PendingCloudCleanup',
        () async {
      final storage = _MemStorage();
      final api = _AutoCfFakeApi()
        ..failUpsertWith403 = true
        ..failDeleteTunnelOnRollback = true;
      final p = buildCfProvider(
        storage,
        api,
        labels: ['et-1111111111', 'et-2222222222', 'et-3333333333'],
      );

      await expectLater(
        p.createAutoCloudflareCustomTunnel(
          name: 'Denied',
          targetPort: 8787,
          zoneId: 'z-1',
          zoneName: 'example.com',
        ),
        throwsA(isA<Exception>()),
      );

      // 绝不盲目重试第 2 个候选名
      expect(api.createTunnelCalls, 1);
      expect(p.tunnels, isEmpty);
      // 回滚删除 Tunnel 失败时应持久化待清理项
      expect(p.settings.pendingCloudCleanups.length, 1);
      expect(p.settings.pendingCloudCleanups.first.resourceType, 'tunnel');
      expect(p.settings.pendingCloudCleanups.first.tunnelId, 'cf-tun-1');
      expect(storage.stored.settings.pendingCloudCleanups.length, 1);
      p.dispose();
    });
  });

  group('7. 一键从临时/报错隧道升级为 Cloudflare 自动专属子域名', () {
    test('原位替换记录、保留端口与名称、更新日志选中项并自动启动', () async {
      final storage = _MemStorage();
      final api = _AutoCfFakeApi();
      final engine = _ScriptedEngine();
      final provider = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: engine,
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        cloudflareApiFactory: (_) => api,
        autoSubdomainLabelGenerator: () => 'et-upgraded01',
      );
      provider.settings
        ..cloudflareAuthMode = 'api'
        ..cloudflareApiToken = 'api-tok'
        ..cloudflareAccountId = 'acc-1';
      provider.cloudflareZones = const [
        CloudflareZone(id: 'z-1', name: 'example.com', accountId: 'acc-1'),
      ];

      await provider.addTunnel(TunnelModel(
        id: 'keep-0',
        name: '其他隧道',
        targetPort: 3000,
      ));
      await provider.addTunnel(TunnelModel(
        id: 'old-quick',
        name: '我的 Docker',
        targetPort: 8787,
        dockerContainerName: 'my-app',
        provider: 'cloudflare',
        mode: 'quick',
      ));
      provider.selectedLogTunnelId = 'old-quick';

      final upgraded = await provider.upgradeTunnelToAutoCloudflareCustom(
        'old-quick',
        zoneId: 'z-1',
        zoneName: 'example.com',
        autoStart: true,
      );

      expect(provider.tunnels.length, 2);
      expect(provider.tunnels[1].id, upgraded.id);
      expect(provider.tunnels[1].name, '我的 Docker');
      expect(provider.tunnels[1].targetPort, 8787);
      expect(provider.tunnels[1].dockerContainerName, 'my-app');
      expect(provider.tunnels[1].customDomain, 'et-upgraded01.example.com');
      expect(provider.tunnels[1].autoGeneratedDomain, isTrue);
      expect(provider.selectedLogTunnelId, upgraded.id);

      await _waitUntil(() => engine.startedIds.contains(upgraded.id));
      expect(engine.startedIds, contains(upgraded.id));

      await provider.stopAll();
      provider.dispose();
    });
  });
}

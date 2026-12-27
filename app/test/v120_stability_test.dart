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
import 'package:easy_tunnel/services/parsers.dart'
    show isCloudflareQuickRateLimit;
import 'package:easy_tunnel/services/usage_history_service.dart';

class _MemStorage extends StorageService {
  AppConfig stored = AppConfig();
  bool failNextSave = false;
  int saveCalls = 0;
  _MemStorage() : super(File('unused_v120.json'));

  @override
  Future<AppConfig> load() async => AppConfig.fromJson(stored.toJson());

  @override
  File get usageHistoryFile => File(
    '${Directory.systemTemp.path}/easy-tunnel-stability-$pid-${identityHashCode(this)}-usage_history.json',
  );

  @override
  Future<String> loadOrCreateDeviceId() async => 'test-device-v120';

  @override
  Future<void> save(AppConfig config) async {
    saveCalls += 1;
    if (failNextSave &&
        !config.settings.pendingCloudCleanups.any(
          (item) => item.expectedTunnelName != null,
        )) {
      failNextSave = false;
      throw const FileSystemException('simulated disk write failure');
    }
    stored = AppConfig.fromJson(config.toJson());
  }
}

class _PortStub extends PortMonitorService {
  _PortStub() : super(runner: (e, a) async => ProcessResult(0, 0, '', ''));
}

class _DockerStub extends DockerService {
  _DockerStub() : super(runner: (e, a) async => ProcessResult(0, 0, '', ''));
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
  final Map<String, Map<String, dynamic>> configurations = {};
  int createTunnelCalls = 0;
  int upsertDnsCalls = 0;
  bool lastCreateOnly = false;
  bool lastAllowOverwrite = true;

  final Set<String> preConflictHosts = {};
  final Set<String> concurrentConflictHosts = {};
  bool failUpsertWith403 = false;
  bool failUpsertAfterServerWrite = false;
  bool failListDnsOnVerify = false;
  bool failDeleteTunnelOnRollback = false;
  bool failDeleteDnsOnRollback = false;
  void Function(String id, String tunnelId, String host)?
  beforeRollbackDnsDelete;
  bool failBindRoute = false;

  final List<String> createdTunnelIds = [];
  final Map<String, String> createdTunnelNames = {};
  final List<String> deletedTunnelIds = [];
  final List<String> deletedDnsRecordIds = [];
  final Map<String, String> dnsToTunnel = {};
  final Map<String, List<CloudflareDnsRecord>> remoteDnsByHost = {};

  _AutoCfFakeApi() : super(apiToken: 'fake-token');

  @override
  Future<bool> verifyToken() async => true;

  @override
  Future<List<CloudflareZone>> listZones() async => const [
    CloudflareZone(id: 'z-1', name: 'example.com', accountId: 'acc-1'),
  ];

  @override
  Future<List<CloudflareTunnelSummary>> listTunnels(String accountId) async => [
    for (final id in createdTunnelIds)
      if (!deletedTunnelIds.contains(id))
        CloudflareTunnelSummary(
          id: id,
          name: createdTunnelNames[id] ?? id,
          status: 'inactive',
        ),
  ];

  @override
  Future<List<CloudflareDnsRecord>> listDnsRecords({
    required String zoneId,
    required String hostname,
  }) async {
    if (failListDnsOnVerify) {
      throw Exception('simulated network failure during DNS verification');
    }
    final normalized = hostname.trim().toLowerCase();
    return List.of(remoteDnsByHost[normalized] ?? const []);
  }

  @override
  Future<void> deleteDnsRecord({
    required String zoneId,
    required String recordId,
  }) async {
    if (failDeleteDnsOnRollback) {
      throw Exception('rollback dns delete timeout');
    }
    deletedDnsRecordIds.add(recordId);
    dnsToTunnel.remove(recordId);
    for (final list in remoteDnsByHost.values) {
      list.removeWhere((r) => r.id == recordId);
    }
  }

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
    createdTunnelNames[id] = name;
    configurations[id] = {
      'ingress': [
        {'service': 'http_status:404'},
      ],
    };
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
    int? expectedLocalPort,
    bool replaceAll = false,
    String? previousHostname,
    bool rejectExistingHostname = false,
    void Function(Map<String, dynamic> previous, Map<String, dynamic> written)?
    onBeforeWrite,
  }) async {
    if (failBindRoute) {
      throw Exception('HTTP 403 Forbidden: bindTunnelRoute denied');
    }
    await super.bindTunnelRoute(
      accountId: accountId,
      tunnelId: tunnelId,
      hostname: hostname,
      localPort: localPort,
      expectedLocalPort: expectedLocalPort,
      replaceAll: replaceAll,
      previousHostname: previousHostname,
      rejectExistingHostname: rejectExistingHostname,
      onBeforeWrite: onBeforeWrite,
    );
  }

  @override
  Future<Map<String, dynamic>?> getTunnelConfiguration({
    required String accountId,
    required String tunnelId,
  }) async => configurations[tunnelId];

  @override
  Future<void> setTunnelConfiguration({
    required String accountId,
    required String tunnelId,
    required Map<String, dynamic> configuration,
  }) async {
    configurations[tunnelId] = configuration;
  }

  @override
  Future<String> upsertDnsCnameRecord({
    required String zoneId,
    required String hostname,
    required String tunnelId,
    String? existingRecordId,
    bool allowOverwrite = false,
    List<CloudflareDnsRecord>? expectedRecords,
    bool createOnly = false,
  }) async {
    upsertDnsCalls += 1;
    lastCreateOnly = createOnly;
    lastAllowOverwrite = allowOverwrite;
    final normalized = hostname.trim().toLowerCase();
    if (failUpsertWith403) {
      throw const CloudflareApiException(
        statusCode: 403,
        message: 'Forbidden: DNS write denied',
      );
    }
    if (failUpsertAfterServerWrite) {
      final dnsId = 'dns-lost-$upsertDnsCalls';
      dnsToTunnel[dnsId] = tunnelId;
      remoteDnsByHost
          .putIfAbsent(normalized, () => [])
          .add(
            CloudflareDnsRecord(
              id: dnsId,
              type: 'CNAME',
              name: normalized,
              content: '$tunnelId.cfargotunnel.com',
              proxied: true,
            ),
          );
      throw const SocketException(
        'connection reset while reading DNS response',
      );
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
    remoteDnsByHost
        .putIfAbsent(normalized, () => [])
        .add(
          CloudflareDnsRecord(
            id: dnsId,
            type: 'CNAME',
            name: normalized,
            content: '$tunnelId.cfargotunnel.com',
            proxied: true,
          ),
        );
    return dnsId;
  }

  @override
  Future<bool> deleteDnsRecordIfTargetsTunnel({
    required String zoneId,
    required String recordId,
    required String expectedTunnelId,
    String? expectedHostname,
  }) async {
    beforeRollbackDnsDelete?.call(
      recordId,
      expectedTunnelId,
      expectedHostname!,
    );
    if (failDeleteDnsOnRollback) {
      throw Exception('rollback dns delete timeout');
    }
    if (dnsToTunnel[recordId] == expectedTunnelId) {
      deletedDnsRecordIds.add(recordId);
      dnsToTunnel.remove(recordId);
      for (final list in remoteDnsByHost.values) {
        list.removeWhere((r) => r.id == recordId);
      }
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
    configurations.remove(tunnelId);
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

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

// 发布前回归用例复用本文件中的模拟进程和 Cloudflare API。
// 不访问公网，不使用真实账号，不在工作目录写入使用历史。
class _ReviewHistory extends UsageHistory {
  @override
  Future<void> saveTo(File file) async {}
}

class _ReviewEngine extends _ScriptedEngine {
  bool refuseStop = false;

  @override
  Future<bool> stop(int pid) async {
    if (refuseStop) return false;
    return super.stop(pid);
  }
}

class _ReviewProvider extends TunnelProvider {
  final _history = _ReviewHistory();
  final scheduledAttempts = <int>[];

  _ReviewProvider(
    _ReviewEngine fake,
    _AutoCfFakeApi api, {
    Duration cooldown = const Duration(minutes: 1),
  }) : super(
         storage: _MemStorage(),
         deps: _DepsStub(),
         engine: fake,
         portMonitor: _PortStub(),
         docker: _DockerStub(),
         cloudflareApiFactory: (_) => api,
         jitterMs: (_) => 0,
         quickCooldownDuration: (streak, {int? retryAfterSeconds}) =>
             retryAfterSeconds == null
             ? cooldown
             : Duration(seconds: retryAfterSeconds),
       ) {
    deviceId = 'test-device';
    settings
      ..cloudflareApiToken = 'fake-token'
      ..cloudflareAccountId = 'acc-1';
    cloudflareZones = const [
      CloudflareZone(id: 'z-1', name: 'example.com', accountId: 'acc-1'),
    ];
  }

  @override
  UsageHistory get usage => _history;

  @override
  Future<void> probeTunnelLatency(TunnelModel t) async {}

  @override
  Future<void> pollTunnelMetrics(TunnelModel t) async {}

  @override
  Duration retryDelay(int attempt) {
    scheduledAttempts.add(attempt);
    return Duration.zero;
  }
}

class _ReviewApi extends _AutoCfFakeApi {
  final creationAccounts = <String>[];

  @override
  Future<CloudflareCreatedTunnel> createTunnel({
    required String accountId,
    required String name,
  }) async {
    creationAccounts.add(accountId);
    return super.createTunnel(accountId: accountId, name: name);
  }
}

void main() {
  group('v120-review', () {
    late _ReviewEngine engine;
    late _ReviewApi api;
    late _ReviewProvider p;

    void setupProvider({Duration cooldown = const Duration(minutes: 1)}) {
      engine = _ReviewEngine();
      api = _ReviewApi();
      p = _ReviewProvider(engine, api, cooldown: cooldown);
      addTearDown(() async {
        engine.refuseStop = false;
        p.dispose();
        for (final proc in engine._byPid.values) {
          if (!proc._exitCodeCompleter.isCompleted) proc.finish(0);
        }
        api.close();
      });
    }

    Future<void> start(String id, {String provider = 'cloudflare'}) async {
      await p.addTunnel(
        TunnelModel(
          id: id,
          name: id,
          targetPort: 8787,
          provider: provider,
          mode: 'quick',
        ),
      );
      await p.startTunnel(id);
    }

    void fail(String id, String line) {
      final current = engine.latestHandle(id)!;
      current.onLine(line);
      (current.process as _FakeProcess).finish(1);
    }

    const rateLimit = 'quick tunnel provisioning failed with status 429';

    test('单条 Quick 遇到 429，冷却到期无人点击也会重试一次', () async {
      setupProvider(cooldown: const Duration(milliseconds: 60));
      await start('q');
      fail('q', rateLimit);
      await _waitUntil(
        () => engine.startCount >= 2,
        timeout: const Duration(seconds: 2),
      );
      expect(engine.startedIds, ['q', 'q']);
    });

    test('卡片与队列上的操作均不能提前取消 Retry-After', () async {
      setupProvider();
      await start('q');
      fail('q', '$rateLimit Retry-After: 90');
      await _waitUntil(() => p.quickRateLimitStreak == 1);
      final deadline = p.quickCooldownUntil;
      expect(deadline, isNotNull);
      await p.retryQuickTunnelNow('q');
      p.resumeQuickQueue(clearActiveCooldown: true);
      expect(p.quickCooldownUntil, deadline);
      expect(engine.startCount, 1);
    });

    test('重试遇到另一条正在申请的 Quick，出队后保留累计重试次数', () async {
      setupProvider();
      await start('a');
      await start('b');
      fail('a', 'ERR failed to connect to edge: i/o timeout');
      await _waitUntil(
        () => p.quickQueuedIds.contains('a') && engine.startedIds.contains('b'),
      );
      expect(p.quickQueuedIds, contains('a'));
      await p.stopTunnel('b');
      await _waitUntil(() => engine.startCount >= 3);
      expect(engine.startedIds, ['a', 'b', 'a']);
      fail('a', 'ERR failed to connect to edge: i/o timeout');
      await _waitUntil(() => p.scheduledAttempts.length >= 2);
      expect(p.scheduledAttempts, [1, 2]);
    });

    test('只有 Quick URL 且没有注册连接时不能报告已连接', () async {
      setupProvider();
      await start('q');
      final handle = engine.latestHandle('q')!;
      handle.onLine('|  https://quick-demo.trycloudflare.com  |');
      handle.onUrl('https://quick-demo.trycloudflare.com');
      expect(p.tunnelById('q')!.status, isNot(TunnelStatus.running));
      handle.onLine('INF Registered tunnel connection connIndex=0');
      expect(p.tunnelById('q')!.status, TunnelStatus.running);
    });

    test('停止失败时不能将仍在运行的进程替换为专属隧道', () async {
      setupProvider();
      await start('old', provider: 'ngrok');
      final pid = p.tunnelById('old')!.processPid;
      expect(pid, isNotNull);
      engine.refuseStop = true;
      try {
        await p.upgradeTunnelToAutoCloudflareCustom(
          'old',
          zoneId: 'z-1',
          zoneName: 'example.com',
          autoStart: false,
        );
      } catch (_) {
        // 允许通过异常中止操作，以下断言检验最终状态。
      }
      expect(api.createTunnelCalls, 0);
      expect(p.tunnelById('old')?.processPid, pid);
      expect(p.tunnels.length, 1);
    });

    test('切换全局 ngrok 账号不会把旧进程重新归到新账号', () async {
      setupProvider();
      p.settings.ngrokToken = 'demo-account-a';
      await start('a', provider: 'ngrok');
      engine.latestHandle('a')!.onUrl('https://demo-a.ngrok-free.dev');
      p.settings.ngrokToken = 'demo-account-b';
      expect(p.findLocalNgrokOccupant(mode: 'quick'), isNull);
      expect(
        p.findLocalNgrokOccupant(mode: 'quick', token: 'demo-account-a')?.id,
        'a',
      );
    });

    test('选中其他账号的 Zone 时拒绝写入或用所属账号创建 Tunnel', () async {
      setupProvider();
      p.cloudflareZones = const [
        CloudflareZone(id: 'z-1', name: 'example.com', accountId: 'acc-1'),
        CloudflareZone(id: 'z-2', name: 'example.org', accountId: 'acc-2'),
      ];
      try {
        await p.createAutoCloudflareCustomTunnel(
          name: 'multi-account',
          targetPort: 8787,
          zoneId: 'z-2',
          zoneName: 'example.org',
        );
      } catch (_) {
        // 只支持当前账号时，必须在任何创建请求之前拒绝。
      }
      expect(api.creationAccounts, isNot(contains('acc-1')));
      if (api.creationAccounts.isEmpty) {
        expect(api.upsertDnsCalls, 0);
        expect(p.tunnels, isEmpty);
      } else {
        expect(api.creationAccounts, ['acc-2']);
      }
    });

    test('域名包含数字 429 时不能仅凭域名认定遭到限流', () {
      expect(
        isCloudflareQuickRateLimit('|  https://demo-429.trycloudflare.com  |'),
        isFalse,
      );
    });
  });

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
        await provider.addTunnel(
          TunnelModel(
            id: id,
            name: 'quick-$id',
            targetPort: 8080,
            provider: 'cloudflare',
            mode: 'quick',
          ),
        );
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

      // q1 拿到公网 URL -> 释放申请槽并自动拉起 q2，但未收到连接注册前保持 starting
      engine.latestHandle('q1')!.onUrl('https://one-test.trycloudflare.com');
      await _waitUntil(() => engine.startCount == 2);

      expect(
        provider.tunnelById('q1')!.publicUrl,
        'https://one-test.trycloudflare.com',
      );
      expect(provider.tunnelById('q1')!.status, TunnelStatus.starting);
      expect(engine.startedIds, ['q1', 'q2']);
      expect(provider.tunnelById('q2')!.isQueued, isFalse);
      expect(provider.tunnelById('q3')!.isQueued, isTrue);

      // q1 收到连接注册日志后才进入 running
      engine
          .latestHandle('q1')!
          .onLine('INF Registered tunnel connection connIndex=0 connection=q1');
      expect(provider.tunnelById('q1')!.status, TunnelStatus.running);

      // q2 停止 -> 释放槽位并唤醒 q3
      await provider.stopTunnel('q2');
      await _waitUntil(() => engine.startCount == 3);
      expect(engine.startedIds, ['q1', 'q2', 'q3']);

      await provider.stopAll();
      provider.dispose();
    });
  });

  group('3. Cloudflare Quick 429 共享冷却、持久化与连续 3 次暂停', () {
    test('429 触发共享冷却并持久化，自然到期连击 3 次自动暂停队列，恢复遵守冷却且支持手动取消', () async {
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
          return const Duration(milliseconds: 60);
        },
      );

      await provider.addTunnel(
        TunnelModel(
          id: 'q1',
          name: 'quick-1',
          targetPort: 8080,
          provider: 'cloudflare',
          mode: 'quick',
        ),
      );
      await provider.addTunnel(
        TunnelModel(
          id: 'q2',
          name: 'quick-2',
          targetPort: 8081,
          provider: 'cloudflare',
          mode: 'quick',
        ),
      );
      await provider.addTunnel(
        TunnelModel(
          id: 'q3',
          name: 'quick-3',
          targetPort: 8082,
          provider: 'cloudflare',
          mode: 'quick',
        ),
      );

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
      expect(
        provider.tunnelById('q1')!.lastErrorCode,
        TunnelErrorCode.cfQuick429,
      );
      expect(storage.stored.settings.quickRateLimitStreak, 1);
      expect(storage.stored.settings.quickCooldownUntilIso, isNotNull);

      // 冷却期间启动 q2、q3 应进入排队，不拉起新进程；手动停止 q3 后应从队列移除
      await provider.startTunnel('q2');
      await provider.startTunnel('q3');
      expect(engine.startCount, 1);
      expect(provider.tunnelById('q2')!.isQueued, isTrue);
      expect(provider.tunnelById('q3')!.isQueued, isTrue);
      await provider.stopTunnel('q3');
      expect(provider.tunnelById('q3')!.isQueued, isFalse);
      expect(provider.quickQueuedIds, isNot(contains('q3')));

      // 重启后从存储恢复冷却态
      final restored = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: _ScriptedEngine(),
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        now: () => fakeNow.add(const Duration(milliseconds: 10)),
        jitterMs: (_) => 0,
      );
      await restored.init();
      expect(restored.isQuickCooldownActive, isTrue);
      expect(restored.quickRateLimitStreak, 1);
      restored.dispose();

      // 冷却期内点击 retryQuickTunnelNow 仅优先排队，绝不绕过冷却
      await provider.retryQuickTunnelNow('q1');
      expect(engine.startCount, 1);
      expect(provider.quickQueuedIds.first, 'q1');

      // 推进时钟并等待第 1 次冷却自然到期 -> q1 优先重试，触发第 2 次 429
      fakeNow = fakeNow.add(const Duration(milliseconds: 80));
      await _waitUntil(() => engine.startCount == 2);
      expect(engine.startedIds.last, 'q1');
      final h2 = engine.latestHandle('q1')!;
      h2.onLine('ERR quick tunnel provisioning failed with status 429');
      (h2.process as _FakeProcess).finish(1);
      await _waitUntil(() => provider.quickRateLimitStreak == 2);
      expect(provider.quickQueuePaused, isFalse);

      // 推进时钟并等待第 2 次冷却自然到期 -> q2 出队申请，触发第 3 次 429 -> 自动暂停队列
      fakeNow = fakeNow.add(const Duration(milliseconds: 80));
      await _waitUntil(() => engine.startCount == 3);
      expect(engine.startedIds.last, 'q2');
      final h3 = engine.latestHandle('q2')!;
      h3.onLine('ERR quick tunnel provisioning failed with status 429');
      (h3.process as _FakeProcess).finish(1);
      await _waitUntil(() => provider.quickRateLimitStreak == 3);
      expect(provider.quickQueuePaused, isTrue);
      expect(storage.stored.settings.quickQueuePaused, isTrue);

      // 暂停态下手动恢复仅解除暂停，遵守当前冷却期
      provider.resumeQuickQueue();
      expect(provider.quickQueuePaused, isFalse);
      expect(engine.startCount, 3);

      // 冷却自然到期后才唤醒队列，且已取消的 q3 不会被启动
      fakeNow = fakeNow.add(const Duration(milliseconds: 80));
      await _waitUntil(() => engine.startCount == 4);
      expect(engine.startedIds, isNot(contains('q3')));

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

      await provider.addTunnel(
        TunnelModel(
          id: 'n1',
          name: '服务A',
          targetPort: 8787,
          provider: 'ngrok',
          mode: 'quick',
        ),
      );
      await provider.addTunnel(
        TunnelModel(
          id: 'n2',
          name: '服务B',
          targetPort: 8080,
          provider: 'ngrok',
          mode: 'quick',
        ),
      );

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

      await provider.addTunnel(
        TunnelModel(
          id: 'c1',
          name: 'API-1',
          targetPort: 8081,
          provider: 'ngrok',
          mode: 'custom',
          customDomain: 'a.ngrok.app',
        ),
      );
      await provider.addTunnel(
        TunnelModel(
          id: 'c2',
          name: 'API-2',
          targetPort: 8082,
          provider: 'ngrok',
          mode: 'custom',
          customDomain: 'b.ngrok.app',
        ),
      );
      await provider.addTunnel(
        TunnelModel(
          id: 'c3',
          name: 'API-Dup',
          targetPort: 8083,
          provider: 'ngrok',
          mode: 'custom',
          customDomain: 'https://A.ngrok.app/',
        ),
      );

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
      await provider.addTunnel(
        TunnelModel(
          id: 'e334',
          name: 'ng-334',
          targetPort: 8080,
          provider: 'ngrok',
        ),
      );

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
      await provider.addTunnel(
        TunnelModel(
          id: 'e108',
          name: 'ng-108',
          targetPort: 8080,
          provider: 'ngrok',
        ),
      );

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
      await pAuth.addTunnel(
        TunnelModel(
          id: 'auth',
          name: 'auth',
          targetPort: 8080,
          provider: 'ngrok',
        ),
      );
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
      await pParam.addTunnel(
        TunnelModel(
          id: 'param',
          name: 'param',
          targetPort: 8080,
          provider: 'ngrok',
          mode: 'custom',
          customDomain: 'bad.example.com',
        ),
      );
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
      await pNet.addTunnel(
        TunnelModel(
          id: 'net',
          name: 'net',
          targetPort: 8080,
          provider: 'ngrok',
        ),
      );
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

    test('创建回滚中记录 ID 被更换，保留 Tunnel 和新解析，重试不删新记录', () async {
      final storage = _MemStorage()..failNextSave = true;
      final api = _AutoCfFakeApi();
      final provider = buildCfProvider(storage, api, labels: ['et-reviewrace']);
      addTearDown(provider.dispose);
      api.beforeRollbackDnsDelete = (id, tunnelId, host) {
        final old = api.remoteDnsByHost[host]!.single;
        api.remoteDnsByHost[host] = [
          CloudflareDnsRecord.fromJson({...old.toJson(), 'id': 'changed-id'}),
        ];
        api.dnsToTunnel.remove(id);
        api.dnsToTunnel['changed-id'] = tunnelId;
      };
      await expectLater(
        provider.createAutoCloudflareCustomTunnel(
          name: 'test',
          targetPort: 8787,
          zoneId: 'z-1',
          zoneName: 'example.com',
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        storage
            .stored
            .settings
            .pendingCloudCleanups
            .single
            .requiresManualReview,
        isTrue,
      );
      expect(await provider.reconcilePendingCloudCleanups(), 0);
      expect(api.deletedTunnelIds, isEmpty);
      expect(api.deletedDnsRecordIds, isEmpty);
      expect(api.remoteDnsByHost.values.single.single.id, 'changed-id');
    });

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

    test(
      '非冲突错误（如 403）立刻停止不换名重试，并回滚新建 Tunnel；回滚失败记录 PendingCloudCleanup',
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
      },
    );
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

      await provider.addTunnel(
        TunnelModel(id: 'keep-0', name: '其他隧道', targetPort: 3000),
      );
      await provider.addTunnel(
        TunnelModel(
          id: 'old-quick',
          name: '我的 Docker',
          targetPort: 8787,
          dockerContainerName: 'my-app',
          provider: 'cloudflare',
          mode: 'quick',
        ),
      );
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

  group('8. 审阅补充高风险并发与异常恢复场景', () {
    test('A 依赖解析超时释放槽位后 B 遇 429，A 后续解析完成不会并发启动也不清掉 B 的冷却', () async {
      final storage = _MemStorage();
      final engine = _ScriptedEngine();
      final firstResolveGate = Completer<String>();
      var resolveCalls = 0;

      final deps = _ControlledDeps(
        onResolveCloudflared: () {
          resolveCalls += 1;
          if (resolveCalls == 1) return firstResolveGate.future;
          return Future.value('cmd');
        },
      );

      final provider = TunnelProvider(
        storage: storage,
        deps: deps,
        engine: engine,
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        jitterMs: (_) => 0,
        quickProvisioningTimeout: const Duration(milliseconds: 60),
        quickCooldownDuration: (streak, {int? retryAfterSeconds}) =>
            const Duration(minutes: 2),
      );

      await provider.addTunnel(
        TunnelModel(
          id: 'a',
          name: 'quick-a',
          targetPort: 8080,
          provider: 'cloudflare',
          mode: 'quick',
        ),
      );
      await provider.addTunnel(
        TunnelModel(
          id: 'b',
          name: 'quick-b',
          targetPort: 8081,
          provider: 'cloudflare',
          mode: 'quick',
        ),
      );

      final startAFuture = provider.startTunnel('a');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await provider.startTunnel('b');
      expect(engine.startCount, 0);

      // 等待 A 申请超时释放槽位，B 获准启动并遭遇 429 建立冷却
      await _waitUntil(() => engine.startCount == 1);
      expect(engine.startedIds, ['b']);
      final hb = engine.latestHandle('b')!;
      hb.onLine('ERR quick tunnel provisioning failed with status 429');
      (hb.process as _FakeProcess).finish(1);
      await _waitUntil(() => provider.isQuickCooldownActive);
      expect(provider.quickRateLimitStreak, 1);

      // 放行 A 的旧依赖解析，确认 A 不会拉起进程也不会清除 B 的冷却
      firstResolveGate.complete('cmd');
      await startAFuture;
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(engine.startedIds, ['b']);
      expect(provider.isQuickCooldownActive, isTrue);
      expect(provider.quickRateLimitStreak, 1);

      await provider.stopAll();
      provider.dispose();
    });

    test('DNS 写入服务端成功但客户端断线时按归属核对清理，不影响其他设备记录，失败时可后续对账', () async {
      final storage = _MemStorage();
      final api = _AutoCfFakeApi()..failUpsertAfterServerWrite = true;
      // 模拟同域名下另一设备的无关记录（绝不可被误删）
      api.remoteDnsByHost['et-lostdns001.example.com'] = [
        const CloudflareDnsRecord(
          id: 'other-device-dns',
          type: 'CNAME',
          name: 'et-lostdns001.example.com',
          content: 'other-tunnel.cfargotunnel.com',
          proxied: true,
        ),
      ];

      final provider = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: _ScriptedEngine(),
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        cloudflareApiFactory: (_) => api,
        autoSubdomainLabelGenerator: () => 'et-lostdns001',
      );
      provider.deviceId = 'dev-a';
      provider.settings
        ..cloudflareAuthMode = 'api'
        ..cloudflareApiToken = 'api-tok'
        ..cloudflareAccountId = 'acc-1';
      provider.cloudflareZones = const [
        CloudflareZone(id: 'z-1', name: 'example.com', accountId: 'acc-1'),
      ];

      // 场景 1：客户端断线，但回滚阶段能够连上核对接口 -> 精准清理本次新建 CNAME，保留他设备记录
      await expectLater(
        provider.createAutoCloudflareCustomTunnel(
          name: 'LostResp1',
          targetPort: 8787,
          zoneId: 'z-1',
          zoneName: 'example.com',
        ),
        throwsA(isA<SocketException>()),
      );
      expect(api.deletedDnsRecordIds, ['dns-lost-1']);
      expect(api.deletedTunnelIds, ['cf-tun-1']);
      expect(
        api.remoteDnsByHost['et-lostdns001.example.com']!
            .map((r) => r.id)
            .toList(),
        ['other-device-dns'],
      );
      expect(provider.settings.pendingCloudCleanups, isEmpty);

      // 场景 2：连核对接口也断开 -> 落盘 needs_verification，后续恢复网络后由 reconcilePendingCloudCleanups 清理
      api.failListDnsOnVerify = true;
      await expectLater(
        provider.createAutoCloudflareCustomTunnel(
          name: 'LostResp2',
          targetPort: 8787,
          zoneId: 'z-1',
          zoneName: 'example.com',
        ),
        throwsA(isA<SocketException>()),
      );
      expect(provider.settings.pendingCloudCleanups.length, 2);
      final pending = provider.settings.pendingCloudCleanups.singleWhere(
        (item) => item.resourceType == 'dns',
      );
      expect(pending.resourceType, 'dns');
      expect(pending.status, 'needs_verification');
      expect(pending.tunnelId, 'cf-tun-2');

      // 恢复网络并执行对账清理
      api.failListDnsOnVerify = false;
      final cleaned = await provider.reconcilePendingCloudCleanups();
      expect(cleaned, 2);
      expect(provider.settings.pendingCloudCleanups, isEmpty);
      expect(api.deletedDnsRecordIds, contains('dns-lost-2'));
      // 其他设备的记录仍然安然无恙
      expect(
        api.remoteDnsByHost['et-lostdns001.example.com']!
            .map((r) => r.id)
            .toList(),
        ['other-device-dns'],
      );

      provider.dispose();
    });

    test('一键升级本地写盘失败时恢复旧配置、回滚新建云端资源且不自动启动', () async {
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
        autoSubdomainLabelGenerator: () => 'et-upgradefail',
      );
      provider.deviceId = 'dev-a';
      provider.settings
        ..cloudflareAuthMode = 'api'
        ..cloudflareApiToken = 'api-tok'
        ..cloudflareAccountId = 'acc-1';
      provider.cloudflareZones = const [
        CloudflareZone(id: 'z-1', name: 'example.com', accountId: 'acc-1'),
      ];

      await provider.addTunnel(
        TunnelModel(
          id: 'orig-quick',
          name: '原始临时隧道',
          targetPort: 8787,
          provider: 'cloudflare',
          mode: 'quick',
        ),
      );

      storage.failNextSave = true;
      await expectLater(
        provider.upgradeTunnelToAutoCloudflareCustom(
          'orig-quick',
          zoneId: 'z-1',
          zoneName: 'example.com',
          autoStart: true,
        ),
        throwsA(isA<FileSystemException>()),
      );

      // 原记录完整恢复、未增加重复条目、未自动启动、且云端 Tunnel 与 DNS 均已回滚
      expect(provider.tunnels.length, 1);
      expect(provider.tunnels.first.id, 'orig-quick');
      expect(provider.tunnels.first.mode, 'quick');
      expect(engine.startCount, 0);
      expect(api.deletedTunnelIds, ['cf-tun-1']);
      expect(api.deletedDnsRecordIds, ['dns-1']);

      provider.dispose();
    });
  });
}

class _ControlledDeps extends DependencyService {
  final Future<String> Function() onResolveCloudflared;

  _ControlledDeps({required this.onResolveCloudflared})
    : super(Directory.systemTemp);

  @override
  Future<String> resolveCloudflared() => onResolveCloudflared();

  @override
  Future<String> resolveNgrok() async => 'cmd';
}

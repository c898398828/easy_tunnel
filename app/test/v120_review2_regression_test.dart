import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:easy_tunnel/models/tunnel_model.dart';
import 'package:easy_tunnel/providers/tunnel_provider.dart';
import 'package:easy_tunnel/services/cloudflare_api_service.dart';
import 'package:easy_tunnel/services/dependency_service.dart';
import 'package:easy_tunnel/services/docker_service.dart';
import 'package:easy_tunnel/services/port_monitor_service.dart';
import 'package:easy_tunnel/services/storage_service.dart';
import 'package:easy_tunnel/services/tunnel_engine.dart';
import 'package:easy_tunnel/services/usage_history_service.dart';
import 'package:easy_tunnel/ui/widgets/engine_config_dialog.dart';
import 'package:easy_tunnel/ui/widgets/edit_tunnel_dialog.dart';

class _MemStorage extends StorageService {
  AppConfig stored = AppConfig();
  bool failNextSave = false;
  int? failSaveCall;
  int saveCalls = 0;

  _MemStorage() : super(File('unused_review2.json'));

  @override
  Future<AppConfig> load() async => AppConfig.fromJson(stored.toJson());

  @override
  File get usageHistoryFile => File(
    '${Directory.systemTemp.path}/easy-tunnel-review2-$pid-${identityHashCode(this)}-usage_history.json',
  );

  @override
  Future<String> loadOrCreateDeviceId() async => 'device-local';

  @override
  Future<void> save(AppConfig config) async {
    saveCalls += 1;
    if ((failNextSave || saveCalls == failSaveCall) &&
        !config.settings.pendingCloudCleanups.any(
          (item) => item.expectedTunnelName != null,
        )) {
      failNextSave = false;
      throw const FileSystemException('simulated save failure');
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

class _FakeProc implements Process {
  static int _seq = 50000;
  @override
  final int pid = ++_seq;

  final Completer<int> _exitCompleter = Completer<int>();
  final StreamController<List<int>> _stdoutCtrl = StreamController<List<int>>();
  final StreamController<List<int>> _stderrCtrl = StreamController<List<int>>();

  void finish(int code) {
    if (!_stdoutCtrl.isClosed) _stdoutCtrl.close();
    if (!_stderrCtrl.isClosed) _stderrCtrl.close();
    if (!_exitCompleter.isCompleted) _exitCompleter.complete(code);
  }

  @override
  Future<int> get exitCode => _exitCompleter.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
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

class _StartedProc {
  final String tunnelId;
  final _FakeProc proc;
  final void Function(String line) onLine;
  final void Function(String url) onUrl;

  _StartedProc({
    required this.tunnelId,
    required this.proc,
    required this.onLine,
    required this.onUrl,
  });
}

class _FakeEngine extends TunnelEngine {
  bool refuseStop = false;
  final List<String> startedIds = [];
  final Map<String, List<_StartedProc>> byTunnel = {};
  final Map<int, _FakeProc> _byPid = {};

  _StartedProc? latest(String id) {
    final list = byTunnel[id];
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
    startedIds.add(tunnel.id);
    final proc = _FakeProc();
    _byPid[proc.pid] = proc;
    final rec = _StartedProc(
      tunnelId: tunnel.id,
      proc: proc,
      onLine: onLine,
      onUrl: onUrl,
    );
    byTunnel.putIfAbsent(tunnel.id, () => []).add(rec);
    return proc;
  }

  @override
  Future<bool> stop(int pid) async {
    if (refuseStop) return false;
    _byPid[pid]?.finish(0);
    return true;
  }
}

class _Review2CfApi extends CloudflareApiService {
  Completer<void>? createTunnelGate;
  Future<void> Function(String tunnelId)? onDeleteTunnelHook;

  bool failListTunnels = false;
  bool failRestoreDns = false;
  bool restoreDnsReturnValue = true;

  int _tunSeq = 0;
  int _dnsSeq = 0;

  final List<String> deletedTunnelIds = [];
  final List<String> deletedDnsIds = [];
  final List<String> restoredHosts = [];
  final Map<String, List<CloudflareDnsRecord>> dnsByHost = {};
  final Map<String, String> dnsToTunnel = {};
  List<CloudflareZone> zones = const [
    CloudflareZone(id: 'z-1', name: 'example.com', accountId: 'acc-1'),
  ];
  List<CloudflareTunnelSummary> tunnels = const [];
  final Map<String, Map<String, dynamic>> configurations = {};

  _Review2CfApi() : super(apiToken: 'fake-token');

  @override
  Future<bool> verifyToken() async => true;

  @override
  Future<List<CloudflareZone>> listZones() async => zones;

  @override
  Future<List<CloudflareTunnelSummary>> listTunnels(String accountId) async {
    if (failListTunnels) {
      throw const CloudflareApiException(
        statusCode: 500,
        message: 'simulated listTunnels failure',
      );
    }
    return List.of(tunnels);
  }

  @override
  Future<CloudflareCreatedTunnel> createTunnel({
    required String accountId,
    required String name,
  }) async {
    if (createTunnelGate != null) {
      await createTunnelGate!.future;
    }
    _tunSeq += 1;
    final id = 'cf-tun-$_tunSeq';
    tunnels = [
      ...tunnels,
      CloudflareTunnelSummary(id: id, name: name, status: 'inactive'),
    ];
    configurations[id] = {
      'ingress': [
        {'service': 'http_status:404'},
      ],
    };
    return CloudflareCreatedTunnel(
      id: id,
      name: name,
      token: 'cf-tok-$_tunSeq',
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
  Future<List<CloudflareDnsRecord>> listDnsRecords({
    required String zoneId,
    required String hostname,
  }) async {
    return List.of(dnsByHost[hostname.trim().toLowerCase()] ?? const []);
  }

  @override
  Future<List<CloudflareDnsRecord>> findDnsConflicts({
    required String zoneId,
    required String hostname,
    String? expectedTunnelId,
    String? allowedRecordId,
  }) async => const [];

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
    _dnsSeq += 1;
    final id = 'dns-new-$_dnsSeq';
    final host = hostname.trim().toLowerCase();
    dnsToTunnel[id] = tunnelId;
    dnsByHost[host] = [
      CloudflareDnsRecord(
        id: id,
        type: 'CNAME',
        name: host,
        content: '$tunnelId.cfargotunnel.com',
        proxied: true,
      ),
    ];
    return id;
  }

  @override
  Future<bool> restoreOverwrittenDnsRecords({
    required String zoneId,
    required String hostname,
    required String expectedTunnelId,
    String? writtenRecordId,
    required List<CloudflareDnsRecord> previousRecords,
  }) async {
    restoredHosts.add(hostname.trim().toLowerCase());
    if (failRestoreDns) {
      throw const SocketException('simulated restore DNS failure');
    }
    if (!restoreDnsReturnValue) {
      return false;
    }
    dnsByHost[hostname.trim().toLowerCase()] = List.of(previousRecords);
    return true;
  }

  @override
  Future<bool> deleteDnsRecordIfTargetsTunnel({
    required String zoneId,
    required String recordId,
    required String expectedTunnelId,
    String? expectedHostname,
  }) async {
    if (dnsToTunnel[recordId] == expectedTunnelId) {
      deletedDnsIds.add(recordId);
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
    if (onDeleteTunnelHook != null) {
      await onDeleteTunnelHook!(tunnelId);
    }
    deletedTunnelIds.add(tunnelId);
    tunnels = tunnels.where((remote) => remote.id != tunnelId).toList();
    configurations.remove(tunnelId);
  }

  @override
  void close() {}
}

class _SyncApi extends _Review2CfApi {
  Completer<void>? verificationGate;
  Completer<void>? zonesGate;
  final Completer<void> tunnelsListed = Completer<void>();
  bool valid = true;
  int verificationCalls = 0;

  _SyncApi(String accountId) {
    zones = [
      CloudflareZone(
        id: 'zone-$accountId',
        name: '$accountId.example.com',
        accountId: accountId,
      ),
    ];
    tunnels = [
      CloudflareTunnelSummary(
        id: 'tunnel-$accountId',
        name: accountId,
        status: 'healthy',
      ),
    ];
  }

  @override
  Future<bool> verifyToken() async {
    verificationCalls++;
    await verificationGate?.future;
    return valid;
  }

  @override
  Future<List<CloudflareZone>> listZones() async {
    await zonesGate?.future;
    return zones;
  }

  @override
  Future<List<CloudflareTunnelSummary>> listTunnels(String accountId) async {
    if (!tunnelsListed.isCompleted) tunnelsListed.complete();
    return super.listTunnels(accountId);
  }
}

class _SyncStorage extends _MemStorage {
  Completer<void>? firstSaveGate;
  final Completer<void> firstSaveEntered = Completer<void>();
  bool failFirstSave = false;
  int attempts = 0;

  @override
  Future<void> save(AppConfig config) async {
    final snapshot = AppConfig.fromJson(config.toJson());
    if (attempts++ == 0 && firstSaveGate != null) {
      firstSaveEntered.complete();
      await firstSaveGate!.future;
      if (failFirstSave) {
        throw const FileSystemException('simulated first save failure');
      }
    }
    await super.save(snapshot);
  }
}

TunnelProvider _syncProvider(_MemStorage storage, Map<String, _SyncApi> apis) {
  final provider = TunnelProvider(
    storage: storage,
    deps: _DepsStub(),
    engine: _FakeEngine(),
    portMonitor: _PortStub(),
    docker: _DockerStub(),
    cloudflareApiFactory: (token) => apis[token]!,
  );
  provider.settings
    ..cloudflareAuthMode = 'api'
    ..cloudflareToken = 'old-runtime-token'
    ..cloudflareApiToken = 'old-sync-token'
    ..cloudflareAccountId = 'acc-old';
  provider.cloudflareZones = const [
    CloudflareZone(
      id: 'zone-old',
      name: 'old.example.com',
      accountId: 'acc-old',
    ),
  ];
  provider.cloudflareTunnels = const [
    CloudflareTunnelSummary(id: 'tunnel-old', name: 'old', status: 'healthy'),
  ];
  provider.hasSyncedCloudflareTunnels = true;
  storage.stored = AppConfig.fromJson(
    AppConfig(settings: provider.settings).toJson(),
  );
  return provider;
}

class _FalseSyncProvider extends TunnelProvider {
  _FalseSyncProvider()
    : super(
        storage: _MemStorage(),
        deps: _DepsStub(),
        engine: _FakeEngine(),
        portMonitor: _PortStub(),
        docker: _DockerStub(),
      );

  @override
  Future<bool> syncCloudflareAccount({String? token}) async => false;
}

Future<void> _pumpEngineDialog(
  WidgetTester tester,
  TunnelProvider provider,
) async {
  tester.view.physicalSize = const Size(900, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<TunnelProvider>.value(
      value: provider,
      child: const MaterialApp(
        home: Scaffold(body: EngineConfigDialog(engine: EngineType.cloudflare)),
      ),
    ),
  );
}

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

// 12d8833. 用闸门指定异步顺序，不依赖云端凭据或真实代理进程。
class _Review4Api extends _Review2CfApi {
  final entered = Completer<void>();

  @override
  Future<CloudflareCreatedTunnel> createTunnel({
    required String accountId,
    required String name,
  }) async {
    if (!entered.isCompleted) entered.complete();
    return super.createTunnel(accountId: accountId, name: name);
  }
}

class _Review4History extends UsageHistory {
  @override
  Future<void> saveTo(File file) async {}
}

class _Review4Provider extends TunnelProvider {
  _Review4Provider(_MemStorage store, _Review4Api api, _FakeEngine fake)
    : super(
        storage: store,
        deps: _DepsStub(),
        engine: fake,
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        cloudflareApiFactory: (_) => api,
        autoSubdomainLabelGenerator: () => 'et-repro',
      ) {
    deviceId = 'device-local';
    settings
      ..cloudflareAuthMode = 'api'
      ..cloudflareToken = 'legacy-runtime'
      ..cloudflareApiToken = 'test-token'
      ..cloudflareAccountId = 'acc-1';
    cloudflareZones = api.zones;
  }

  // 隔离 dispose 的历史记录写入。
  final _history = _Review4History();
  @override
  UsageHistory get usage => _history;
}

// 模拟 StorageService.save 的入队快照与串行写入。首个写入等待后失败。
class _Review4Disk extends _MemStorage {
  final entered = Completer<void>();
  final release = Completer<void>();
  Future<void> idle = Future.value();

  @override
  Future<void> save(AppConfig config) {
    final snapshot = AppConfig.fromJson(config.toJson());
    final write = idle.then<void>((_) async {
      if (!entered.isCompleted) {
        entered.complete();
        await release.future;
        throw const FileSystemException('temporary write failure');
      }
      stored = snapshot;
    });
    idle = write.catchError((_) {});
    return write;
  }
}

class _Review4HeldSave extends _MemStorage {
  Completer<void>? nextSaveGate;
  final nextSaveEntered = Completer<void>();

  @override
  Future<void> save(AppConfig config) async {
    final gate = nextSaveGate;
    nextSaveGate = null;
    if (gate != null &&
        !config.settings.pendingCloudCleanups.any(
          (item) => item.expectedTunnelName != null,
        )) {
      nextSaveEntered.complete();
      await gate.future;
    } else if (gate != null) {
      nextSaveGate = gate;
    }
    await super.save(config);
  }
}

class _Review5Storage extends _MemStorage {
  Completer<void>? saveGate;
  final saveEntered = Completer<void>();
  bool failHeldSave = false;

  @override
  Future<void> save(AppConfig config) async {
    final snapshot = AppConfig.fromJson(config.toJson());
    final gate = saveGate;
    saveGate = null;
    if (gate != null &&
        !config.settings.pendingCloudCleanups.any(
          (item) => item.expectedTunnelName != null,
        )) {
      saveEntered.complete();
      await gate.future;
      if (failHeldSave) {
        throw const FileSystemException('simulated commit failure');
      }
    } else if (gate != null) {
      saveGate = gate;
    }
    await super.save(snapshot);
  }
}

class _Review5Engine extends _FakeEngine {
  bool failStart = false;

  @override
  Future<Process> start(
    TunnelModel tunnel, {
    required String cloudflaredPath,
    required String ngrokPath,
    required void Function(String line) onLine,
    required void Function(String url) onUrl,
    int? metricsPort,
  }) async {
    if (failStart) throw StateError('simulated launch failure');
    return super.start(
      tunnel,
      cloudflaredPath: cloudflaredPath,
      ngrokPath: ngrokPath,
      onLine: onLine,
      onUrl: onUrl,
      metricsPort: metricsPort,
    );
  }
}

Future<void> _pumpEditDialog(
  WidgetTester tester,
  TunnelProvider provider,
  TunnelModel tunnel,
) async {
  tester.view.physicalSize = const Size(900, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ChangeNotifierProvider<TunnelProvider>.value(
      value: provider,
      child: MaterialApp(
        home: Scaffold(body: EditTunnelDialog(tunnel: tunnel)),
      ),
    ),
  );
}

void main() {
  group('bfaf4c3 稳定性收尾', () {
    late _Review4Api api;
    late _Review5Engine engine;

    setUp(() {
      api = _Review4Api();
      engine = _Review5Engine();
    });

    TunnelProvider createProvider(_MemStorage storage) {
      final provider = _Review4Provider(storage, api, engine);
      addTearDown(() async {
        engine.refuseStop = false;
        for (final process in engine._byPid.values) {
          process.finish(0);
        }
        await provider.stopAll();
        provider.dispose();
      });
      return provider;
    }

    TunnelModel legacyTunnel() => TunnelModel(
      id: 'legacy',
      name: 'Legacy',
      targetPort: 3000,
      mode: 'custom',
      customDomain: 'legacy.example.com',
    );

    TunnelModel boundTunnel() => TunnelModel(
      id: 'bound',
      name: 'Bound',
      targetPort: 3000,
      mode: 'custom',
      customDomain: 'bound.example.com',
      token: 'runtime-token',
      cloudflareTunnelId: 'bound-tunnel',
      cloudflareTunnelName: 'managed-bound',
      cloudflareAccountId: 'acc-1',
      zoneId: 'z-1',
      dnsRecordId: 'bound-dns',
      managedByApp: true,
      bindingMode: 'dedicated',
      ownerDeviceId: 'device-local',
    );

    for (final cloudSync in [true, false]) {
      test('迁移期间排队的改名保留新绑定和落盘归属 cloudSync=$cloudSync', () async {
        final storage = _MemStorage();
        final provider = createProvider(storage);
        final tunnel = legacyTunnel();
        await provider.addTunnel(tunnel);
        api.createTunnelGate = Completer<void>();
        final migration = provider.migrateLegacyCloudflareTunnel(tunnel.id);
        await api.entered.future;
        final edited = tunnel.copyWith(name: 'Renamed');
        final edit = cloudSync
            ? provider.updateTunnelWithCloudSync(edited)
            : provider.updateTunnel(edited);
        api.createTunnelGate!.complete();
        await migration;
        await edit;

        for (final current in [
          provider.tunnels.single,
          storage.stored.tunnels.single,
        ]) {
          expect(current.name, 'Renamed');
          expect(current.cloudflareTunnelId, 'cf-tun-1');
          expect(
            current.cloudflareTunnelName,
            startsWith(provider.buildManagedTunnelName(tunnel.id)),
          );
          expect(current.token, isNotNull);
          expect(current.token, isNotEmpty);
          expect(current.dnsRecordId, 'dns-new-1');
          expect(current.zoneId, 'z-1');
          expect(current.cloudflareAccountId, 'acc-1');
          expect(current.ownerDeviceId, 'device-local');
          expect(current.managedByApp, isTrue);
          expect(current.bindingMode, 'dedicated');
        }
      });
    }

    test('迁移期间排队的端口编辑使用新绑定同步远端', () async {
      final storage = _MemStorage();
      final provider = createProvider(storage);
      final tunnel = legacyTunnel();
      await provider.addTunnel(tunnel);
      api.createTunnelGate = Completer<void>();
      final migration = provider.migrateLegacyCloudflareTunnel(tunnel.id);
      await api.entered.future;
      final edit = provider.updateTunnelWithCloudSync(
        tunnel.copyWith(name: 'Renamed', targetPort: 8080),
      );
      api.createTunnelGate!.complete();
      await migration;
      await edit;

      expect(tunnel.cloudflareTunnelId, 'cf-tun-1');
      expect(tunnel.targetPort, 8080);
      expect(storage.stored.tunnels.single.targetPort, 8080);
      final ingress = api.configurations['cf-tun-1']!['ingress'] as List;
      expect(ingress.first['service'], 'http://localhost:8080');
      expect(ingress.first['hostname'], 'legacy.example.com');
    });

    test('排队编辑仅合并各自修改的字段', () async {
      final storage = _Review5Storage();
      final provider = createProvider(storage);
      final tunnel = TunnelModel(
        id: 'quick',
        name: 'Original',
        targetPort: 3000,
      );
      await provider.addTunnel(tunnel);
      final original = tunnel.copyWith();
      final gate = Completer<void>();
      storage.saveGate = gate;
      final rename = provider.updateTunnel(original.copyWith(name: 'Renamed'));
      final portEdit = provider.updateTunnel(
        original.copyWith(targetPort: 8080),
      );
      await storage.saveEntered.future;
      gate.complete();
      await rename;
      await portEdit;

      expect(tunnel.name, 'Renamed');
      expect(tunnel.targetPort, 8080);
      expect(storage.stored.tunnels.single.name, 'Renamed');
    });

    test('同一字段并发编辑拒绝覆盖已提交的新值', () async {
      final storage = _Review5Storage();
      final provider = createProvider(storage);
      final tunnel = TunnelModel(id: 'quick', name: 'Quick', targetPort: 3000);
      await provider.addTunnel(tunnel);
      final original = tunnel.copyWith();
      final gate = Completer<void>();
      storage.saveGate = gate;
      final first = provider.updateTunnel(original.copyWith(targetPort: 4000));
      final second = expectLater(
        provider.updateTunnel(original.copyWith(targetPort: 5000)),
        throwsStateError,
      );
      await storage.saveEntered.future;
      gate.complete();
      await first;
      await second;

      expect(tunnel.targetPort, 4000);
      expect(storage.stored.tunnels.single.targetPort, 4000);
    });

    test('入队后修改调用方副本不能改变已提交的编辑', () async {
      final provider = createProvider(_MemStorage());
      final tunnel = TunnelModel(
        id: 'quick',
        name: 'Original',
        targetPort: 3000,
      );
      await provider.addTunnel(tunnel);
      final submitted = tunnel.copyWith(name: 'Submitted');
      final edit = provider.updateTunnel(submitted);
      submitted.name = 'Changed after submission';
      await edit;

      expect(tunnel.name, 'Submitted');
    });

    for (final cloudSync in [true, false]) {
      test('手动凭据模式拒绝修改已绑定路由 cloudSync=$cloudSync', () async {
        final storage = _MemStorage();
        final provider = createProvider(storage);
        final tunnel = boundTunnel();
        await provider.addTunnel(tunnel);
        provider.settings.cloudflareAuthMode = 'manual';
        final edited = tunnel.copyWith(
          targetPort: 8080,
          customDomain: 'new.example.com',
        );
        await expectLater(
          cloudSync
              ? provider.updateTunnelWithCloudSync(edited)
              : provider.updateTunnel(edited),
          throwsStateError,
        );

        expect(tunnel.targetPort, 3000);
        expect(tunnel.customDomain, 'bound.example.com');
        expect(storage.stored.tunnels.single.targetPort, 3000);
        expect(api.configurations, isEmpty);
      });
    }

    for (final bindingMode in ['manual', 'legacy']) {
      for (final cloudSync in [true, false]) {
        test('无记录级绑定的 $bindingMode 路由拒绝本地编辑 cloudSync=$cloudSync', () async {
          final storage = _MemStorage();
          final provider = createProvider(storage);
          final tunnel = legacyTunnel().copyWith(
            token: bindingMode == 'manual' ? 'standalone-token' : null,
            bindingMode: bindingMode,
          );
          await provider.addTunnel(tunnel);
          provider.settings.cloudflareAuthMode = 'manual';
          expect(provider.canEditCloudflareRoute(tunnel), isFalse);
          final edited = tunnel.copyWith(
            targetPort: 8080,
            customDomain: 'new.example.com',
          );
          await expectLater(
            cloudSync
                ? provider.updateTunnelWithCloudSync(edited)
                : provider.updateTunnel(edited),
            throwsStateError,
          );
          expect(tunnel.targetPort, 3000);
          expect(tunnel.customDomain, 'legacy.example.com');
          expect(storage.stored.tunnels.single.targetPort, 3000);
          expect(api.configurations, isEmpty);
        });
      }
    }

    test('API 模式也不能编辑仅手动 Token 记录的远端路由', () async {
      final provider = createProvider(_MemStorage());
      final tunnel = legacyTunnel().copyWith(
        token: 'standalone-token',
        bindingMode: 'manual',
      );
      await provider.addTunnel(tunnel);
      expect(provider.canManageCloudflareApi, isTrue);
      expect(provider.canEditCloudflareRoute(tunnel), isFalse);
      await expectLater(
        provider.updateTunnelWithCloudSync(tunnel.copyWith(targetPort: 8080)),
        throwsStateError,
      );
      expect(tunnel.targetPort, 3000);
    });

    test('手动 Token 记录仍可修改名称和 Token', () async {
      final storage = _MemStorage();
      final provider = createProvider(storage);
      final tunnel = legacyTunnel().copyWith(
        token: 'standalone-token',
        bindingMode: 'manual',
      );
      await provider.addTunnel(tunnel);
      provider.settings.cloudflareAuthMode = 'manual';
      await provider.updateTunnelWithCloudSync(
        tunnel.copyWith(name: 'Renamed', token: 'replacement-runtime-token'),
      );
      expect(tunnel.name, 'Renamed');
      expect(tunnel.token, 'replacement-runtime-token');
      expect(storage.stored.tunnels.single.token, 'replacement-runtime-token');
      expect(tunnel.targetPort, 3000);
    });

    test('手动凭据模式仍可修改显示名称并保留绑定', () async {
      final provider = createProvider(_MemStorage());
      final tunnel = boundTunnel();
      await provider.addTunnel(tunnel);
      provider.settings.cloudflareAuthMode = 'manual';
      await provider.updateTunnelWithCloudSync(
        tunnel.copyWith(name: 'Renamed'),
      );

      expect(tunnel.name, 'Renamed');
      expect(tunnel.cloudflareTunnelId, 'bound-tunnel');
      expect(tunnel.targetPort, 3000);
    });

    test('API 凭据不完整时拒绝仅修改本地绑定端口', () async {
      final provider = createProvider(_MemStorage());
      final tunnel = boundTunnel();
      await provider.addTunnel(tunnel);
      provider.settings.cloudflareApiToken = '';
      await expectLater(
        provider.updateTunnelWithCloudSync(tunnel.copyWith(targetPort: 8080)),
        throwsStateError,
      );
      expect(tunnel.targetPort, 3000);
    });

    test('切换到其他账号后拒绝修改已绑定路由', () async {
      final storage = _MemStorage();
      final provider = createProvider(storage);
      final tunnel = boundTunnel();
      await provider.addTunnel(tunnel);
      provider.settings.cloudflareAccountId = 'another-account';
      expect(provider.canEditCloudflareRoute(tunnel), isFalse);
      await expectLater(
        provider.updateTunnelWithCloudSync(tunnel.copyWith(targetPort: 8080)),
        throwsStateError,
      );
      expect(tunnel.targetPort, 3000);
      expect(storage.stored.tunnels.single.targetPort, 3000);
      expect(api.configurations, isEmpty);
    });

    test('清空已绑定域名不能绕过云端路由同步', () async {
      final storage = _MemStorage();
      final provider = createProvider(storage);
      final tunnel = boundTunnel();
      await provider.addTunnel(tunnel);
      await expectLater(
        provider.updateTunnelWithCloudSync(
          tunnel.copyWith(targetPort: 8080, clearCustomDomain: true),
        ),
        throwsStateError,
      );
      expect(tunnel.targetPort, 3000);
      expect(tunnel.customDomain, 'bound.example.com');
      expect(storage.stored.tunnels.single.targetPort, 3000);
      expect(api.configurations, isEmpty);
    });

    test('在线切换专属路由同步地址与端口，延迟到达的旧地址不会覆盖新地址', () async {
      final storage = _MemStorage();
      final provider = createProvider(storage);
      final tunnel = boundTunnel().copyWith(managedByApp: false);
      api.configurations['bound-tunnel'] = {
        'ingress': [
          {'hostname': 'bound.example.com', 'service': 'http://localhost:3000'},
          {'service': 'http_status:404'},
        ],
      };
      await provider.addTunnel(tunnel);
      await provider.startTunnel(tunnel.id);
      final process = engine.latest(tunnel.id)!;
      process.onUrl('https://bound.example.com');
      expect(tunnel.status, TunnelStatus.running);
      expect(provider.activeTargetPort(tunnel), 3000);
      // 让恢复快照先写入，下一次提交新端口时模拟磁盘故障。
      storage.failSaveCall = storage.saveCalls + 2;
      await expectLater(
        provider.updateTunnelWithCloudSync(tunnel.copyWith(targetPort: 9000)),
        throwsA(isA<FileSystemException>()),
      );
      expect(provider.activeTargetPort(tunnel), 3000);
      expect(tunnel.publicUrl, 'https://bound.example.com');
      expect(storage.stored.tunnels.single.targetPort, 3000);
      expect(provider.settings.pendingCloudCleanups, isEmpty);
      await provider.updateTunnelWithCloudSync(
        tunnel.copyWith(customDomain: 'next.example.com', targetPort: 9090),
      );
      expect(tunnel.publicUrl, 'https://next.example.com');
      expect(provider.activeTargetPort(tunnel), 9090);
      expect(provider.hasPendingTunnelConfiguration(tunnel), isFalse);
      await provider.inspectAllPorts();
      expect(provider.portStatuses[tunnel.id]?.port, 9090);
      process.onUrl('https://bound.example.com');
      expect(tunnel.publicUrl, 'https://next.example.com');
      expect(tunnel.processPid, process.proc.pid);
      expect(engine.startedIds, [tunnel.id]);
    });

    test('迁移旧进程停止失败报告部分提交并保留新资源', () async {
      final storage = _MemStorage();
      final provider = createProvider(storage);
      final tunnel = legacyTunnel();
      await provider.addTunnel(tunnel);
      await provider.startTunnel(tunnel.id);
      tunnel.status = TunnelStatus.running;
      final oldPid = tunnel.processPid;
      engine.refuseStop = true;
      await expectLater(
        provider.migrateLegacyCloudflareTunnel(tunnel.id),
        throwsA(predicate<Object>((error) => error.toString().contains('已保存'))),
      );

      expect(tunnel.cloudflareTunnelId, 'cf-tun-1');
      expect(storage.stored.tunnels.single.cloudflareTunnelId, 'cf-tun-1');
      expect(tunnel.processPid, oldPid);
      expect(tunnel.status, TunnelStatus.error);
      expect(engine.startedIds, ['legacy']);
      expect(api.deletedTunnelIds, isEmpty);
      expect(
        api.dnsByHost['legacy.example.com']!.single.content,
        'cf-tun-1.cfargotunnel.com',
      );
    });

    test('迁移新代理启动失败保留已提交配置并报告切换失败', () async {
      final storage = _MemStorage();
      final provider = createProvider(storage);
      final tunnel = legacyTunnel();
      await provider.addTunnel(tunnel);
      await provider.startTunnel(tunnel.id);
      tunnel.status = TunnelStatus.running;
      engine.failStart = true;
      await expectLater(
        provider.migrateLegacyCloudflareTunnel(tunnel.id),
        throwsA(predicate<Object>((error) => error.toString().contains('已保存'))),
      );

      expect(tunnel.cloudflareTunnelId, 'cf-tun-1');
      expect(storage.stored.tunnels.single.cloudflareTunnelId, 'cf-tun-1');
      expect(tunnel.status, TunnelStatus.error);
      expect(api.deletedTunnelIds, isEmpty);
    });

    for (final failSave in [false, true]) {
      test('迁移落盘期间禁止启动且结束后释放锁 failSave=$failSave', () async {
        final storage = _Review5Storage();
        final provider = createProvider(storage);
        final tunnel = legacyTunnel();
        await provider.addTunnel(tunnel);
        final gate = Completer<void>();
        storage
          ..saveGate = gate
          ..failHeldSave = failSave;
        final migration = provider.migrateLegacyCloudflareTunnel(tunnel.id);
        final failure = failSave
            ? expectLater(migration, throwsA(isA<FileSystemException>()))
            : null;
        await storage.saveEntered.future;
        try {
          await provider.startTunnel(tunnel.id);
          expect(engine.startedIds, isEmpty);
          expect(tunnel.status, TunnelStatus.stopped);
        } finally {
          gate.complete();
        }
        if (failSave) {
          await failure;
          expect(tunnel.cloudflareTunnelId, isNull);
          expect(storage.stored.tunnels.single.cloudflareTunnelId, isNull);
        } else {
          await migration;
          expect(tunnel.cloudflareTunnelId, 'cf-tun-1');
          expect(storage.stored.tunnels.single.cloudflareTunnelId, 'cf-tun-1');
        }
        await provider.startTunnel(tunnel.id);
        expect(engine.startedIds, [tunnel.id]);
      });
    }

    for (final failSave in [false, true]) {
      test('升级落盘期间新旧 ID 均禁止启动且结束后释放锁 failSave=$failSave', () async {
        final storage = _Review5Storage();
        final provider = createProvider(storage);
        await provider.addTunnel(
          TunnelModel(id: 'quick', name: 'Quick', targetPort: 3000),
        );
        final gate = Completer<void>();
        storage
          ..saveGate = gate
          ..failHeldSave = failSave;
        final upgrade = provider.upgradeTunnelToAutoCloudflareCustom(
          'quick',
          zoneId: 'z-1',
          zoneName: 'example.com',
          autoStart: false,
        );
        final failure = failSave
            ? expectLater(upgrade, throwsA(isA<FileSystemException>()))
            : null;
        await storage.saveEntered.future;
        final replacementId = provider.tunnels.single.id;
        try {
          await provider.startTunnel('quick');
          await provider.startTunnel(replacementId);
          expect(engine.startedIds, isEmpty);
          expect(provider.tunnels.single.status, TunnelStatus.stopped);
        } finally {
          gate.complete();
        }
        if (failSave) {
          await failure;
          expect(provider.tunnels.single.id, 'quick');
          expect(storage.stored.tunnels.single.id, 'quick');
          await provider.startTunnel(replacementId);
          expect(engine.startedIds, isEmpty);
          await provider.startTunnel('quick');
          expect(engine.startedIds, ['quick']);
        } else {
          final result = await upgrade;
          await provider.startTunnel(result.id);
          expect(engine.startedIds, [replacementId]);
        }
      });
    }

    testWidgets('手动凭据模式禁用已绑定端口和域名输入但允许改名', (tester) async {
      final provider = createProvider(_MemStorage());
      final tunnel = boundTunnel();
      await provider.addTunnel(tunnel);
      provider.settings.cloudflareAuthMode = 'manual';
      await _pumpEditDialog(tester, provider, tunnel);
      final fields = tester
          .widgetList<TextField>(find.byType(TextField))
          .toList();

      expect(fields[0].enabled, isNot(false));
      expect(fields[1].enabled, isFalse);
      expect(fields[2].enabled, isFalse);
    });

    testWidgets('手动 Token 记录禁用路由输入并说明控制台配置方式', (tester) async {
      final provider = createProvider(_MemStorage());
      final tunnel = legacyTunnel().copyWith(
        token: 'standalone-token',
        bindingMode: 'manual',
      );
      await provider.addTunnel(tunnel);
      await _pumpEditDialog(tester, provider, tunnel);
      final fields = tester
          .widgetList<TextField>(find.byType(TextField))
          .toList();
      expect(fields[1].enabled, isFalse);
      expect(fields[2].enabled, isFalse);
      expect(fields[3].enabled, isNot(false));
      expect(find.textContaining('请在 Cloudflare 控制台配置路由'), findsOneWidget);
    });

    testWidgets('编辑弹窗只提交用户改动并保留打开后更新的端口', (tester) async {
      final provider = createProvider(_MemStorage());
      final tunnel = TunnelModel(
        id: 'quick',
        name: 'Original',
        targetPort: 3000,
      );
      await provider.addTunnel(tunnel);
      await _pumpEditDialog(tester, provider, tunnel);
      await tester.enterText(find.byType(TextField).first, 'Renamed');
      await provider.updateTunnel(tunnel.copyWith(targetPort: 8080));
      await tester.pump();
      await tester.tap(find.text('保存修改'));
      await tester.pump();

      expect(tunnel.name, 'Renamed');
      expect(tunnel.targetPort, 8080);
    });
  });

  group('12d8833 用户停止与配置提交', () {
    late _Review4Api api;
    late _FakeEngine engine;

    setUp(() {
      api = _Review4Api();
      engine = _FakeEngine();
    });

    test('在队列中等待的升级超过全部停止的等待期限后仍不得自动上线', () async {
      final p = _Review4Provider(_MemStorage(), api, engine);
      addTearDown(p.dispose);
      await p.addTunnel(TunnelModel(id: 'q', name: 'Quick', targetPort: 8787));

      // A 占用配置队列，B 的升级已提交，尚未进入实际升级函数。
      api.createTunnelGate = Completer<void>();
      final first = p.createCloudflareCustomTunnel(
        name: 'A',
        targetPort: 3000,
        zoneId: 'z-1',
        hostname: 'a.example.com',
      );
      await api.entered.future.timeout(const Duration(seconds: 3));
      final second = p.upgradeTunnelToAutoCloudflareCustom(
        'q',
        zoneId: 'z-1',
        zoneName: 'example.com',
      );
      try {
        await p.stopAll().timeout(const Duration(seconds: 10));
        expect(p.pendingMutationCount, greaterThan(0));
      } finally {
        api.createTunnelGate!.complete();
      }
      await first;
      final result = await second;
      // 不依赖真实 metrics 端口分配速度，启动意图一旦生效，状态就会改变。
      expect(result.status, TunnelStatus.stopped);
      expect(engine.startedIds, isEmpty);
    });

    test('迁移开始后用户主动停止该条记录，完成迁移不能重启', () async {
      final p = _Review4Provider(_MemStorage(), api, engine);
      addTearDown(p.dispose);
      final t = TunnelModel(
        id: 'old',
        name: 'Legacy',
        mode: 'custom',
        customDomain: 'legacy.example.com',
        targetPort: 3000,
      );
      await p.addTunnel(t);
      await p.startTunnel(t.id);
      expect(t.processPid, isNotNull);
      // 预置已上线状态，不触发对本地服务的健康检查。
      t.status = TunnelStatus.running;
      api.createTunnelGate = Completer<void>();
      final migration = p.migrateLegacyCloudflareTunnel(t.id, zoneId: 'z-1');
      await api.entered.future.timeout(const Duration(seconds: 3));
      try {
        expect(await p.stopTunnel(t.id), isTrue);
        expect(t.status, TunnelStatus.stopped);
      } finally {
        api.createTunnelGate!.complete();
      }
      await migration;
      expect(t.status, TunnelStatus.stopped);
      expect(engine.startedIds, ['old']);
    });

    test('Quick 冷却写入不能持久化正在回滚的记录', () async {
      final disk = _Review4Disk();
      final p = _Review4Provider(disk, api, engine);
      addTearDown(p.dispose);
      final adding = expectLater(
        p.addTunnel(TunnelModel(id: 'bad', name: 'Bad', targetPort: 8080)),
        throwsA(isA<FileSystemException>()),
      );
      await disk.entered.future.timeout(const Duration(seconds: 3));
      p.resumeQuickQueue();
      disk.release.complete();
      await adding;
      await _waitUntil(() => p.pendingMutationCount == 0);
      await disk.idle;
      expect(p.tunnels, isEmpty);
      expect(disk.stored.tunnels, isEmpty);
    });

    test('升级云端创建期间单条停止后保留新配置且不自动上线', () async {
      final p = _Review4Provider(_MemStorage(), api, engine);
      addTearDown(p.dispose);
      await p.addTunnel(TunnelModel(id: 'q', name: 'Quick', targetPort: 8787));
      api.createTunnelGate = Completer<void>();
      final upgrading = p.upgradeTunnelToAutoCloudflareCustom(
        'q',
        zoneId: 'z-1',
        zoneName: 'example.com',
      );
      await api.entered.future.timeout(const Duration(seconds: 3));
      expect(await p.stopTunnel('q'), isTrue);
      api.createTunnelGate!.complete();
      final result = await upgrading;
      await _waitUntil(() => p.pendingMutationCount == 0);

      expect(result.status, TunnelStatus.stopped);
      expect(result.cloudflareTunnelId, isNotNull);
      expect(engine.startedIds, isEmpty);
    });

    test('升级新记录保存期间用户停止新 ID 后不得覆盖停止意图', () async {
      final storage = _Review4HeldSave();
      final p = _Review4Provider(storage, api, engine);
      addTearDown(p.dispose);
      await p.addTunnel(TunnelModel(id: 'q', name: 'Quick', targetPort: 8787));
      final gate = Completer<void>();
      storage.nextSaveGate = gate;
      final upgrading = p.upgradeTunnelToAutoCloudflareCustom(
        'q',
        zoneId: 'z-1',
        zoneName: 'example.com',
      );
      await storage.nextSaveEntered.future.timeout(const Duration(seconds: 3));
      final replacement = p.tunnels.single;
      expect(replacement.id, isNot('q'));
      expect(await p.stopTunnel(replacement.id), isTrue);
      gate.complete();
      final result = await upgrading;

      expect(result.status, TunnelStatus.stopped);
      expect(engine.startedIds, isEmpty);
    });
  });

  group('P0-1: stopAll 取消并发升级自动启动并汇总停止失败 PID', () {
    test('升级进行中触发 stopAll，升级完成后不会自动启动新隧道', () async {
      final storage = _MemStorage();
      final engine = _FakeEngine();
      final api = _Review2CfApi()..createTunnelGate = Completer<void>();

      final provider = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: engine,
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        cloudflareApiFactory: (_) => api,
        autoSubdomainLabelGenerator: () => 'et-stoprace',
      );
      provider.deviceId = 'device-local';
      provider.settings
        ..cloudflareAuthMode = 'api'
        ..cloudflareApiToken = 'api-tok'
        ..cloudflareAccountId = 'acc-1';
      provider.cloudflareZones = api.zones;

      await provider.addTunnel(
        TunnelModel(
          id: 'quick-1',
          name: '待升级服务',
          targetPort: 8787,
          provider: 'cloudflare',
          mode: 'quick',
        ),
      );

      final upgradeFuture = provider.upgradeTunnelToAutoCloudflareCustom(
        'quick-1',
        zoneId: 'z-1',
        zoneName: 'example.com',
        autoStart: true,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final stopAllFuture = provider.stopAll();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      api.createTunnelGate!.complete();

      final upgraded = await upgradeFuture;
      final failedPids = await stopAllFuture;

      expect(failedPids, isEmpty);
      expect(upgraded.customDomain, 'et-stoprace.example.com');
      // 绝不因 autoStart 重新启动
      expect(engine.startedIds, isEmpty);
      expect(provider.tunnelById(upgraded.id)?.status, TunnelStatus.stopped);

      provider.dispose();
    });

    test('stopAll 返回未能终止的残留 PID 列表并记录 lastStopAllFailedPids', () async {
      final storage = _MemStorage();
      final engine = _FakeEngine();

      final provider = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: engine,
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        jitterMs: (_) => 0,
      );

      await provider.addTunnel(
        TunnelModel(
          id: 'cf-1',
          name: '运行中服务',
          targetPort: 8080,
          provider: 'cloudflare',
          mode: 'custom',
          token: 'tok-1',
          customDomain: 'a.example.com',
        ),
      );

      await provider.startTunnel('cf-1');
      await _waitUntil(() => engine.latest('cf-1') != null);
      final proc = engine.latest('cf-1')!.proc;
      engine.latest('cf-1')!.onLine('Registered tunnel connection connIndex=0');
      await _waitUntil(
        () => provider.tunnelById('cf-1')?.status == TunnelStatus.running,
      );

      engine.refuseStop = true;
      final failed = await provider.stopAll();

      expect(failed, [proc.pid]);
      expect(provider.lastStopAllFailedPids, [proc.pid]);
      expect(provider.tunnelById('cf-1')?.status, TunnelStatus.error);
      expect(provider.tunnelById('cf-1')?.processPid, proc.pid);

      // 允许清理收尾
      engine.refuseStop = false;
      proc.finish(0);
      await _waitUntil(() => provider.tunnelById('cf-1')?.processPid == null);
      provider.dispose();
    });
  });

  group('P0-2: reconcilePendingCloudCleanups 归属隔离、保护与增量删除', () {
    test('跳过跨账号、跨设备、活跃绑定与 dns_restore 阻塞项，且保留并发新增项', () async {
      final storage = _MemStorage();
      final api = _Review2CfApi();

      final provider = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: _FakeEngine(),
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        cloudflareApiFactory: (_) => api,
      );
      provider.deviceId = 'device-local';
      provider.settings
        ..cloudflareAuthMode = 'api'
        ..cloudflareApiToken = 'api-tok'
        ..cloudflareAccountId = 'acc-1';
      provider.cloudflareZones = api.zones;

      // 活跃本地隧道绑定 tun-active
      await provider.addTunnel(
        TunnelModel(
          id: 'local-active',
          name: '活跃隧道',
          targetPort: 3000,
          provider: 'cloudflare',
          mode: 'custom',
          cloudflareTunnelId: 'tun-active',
          dnsRecordId: 'dns-active',
        ),
      );

      provider.settings.pendingCloudCleanups.addAll([
        const PendingCloudCleanup(
          id: 'c-other-acc',
          resourceType: 'tunnel',
          accountId: 'acc-2',
          tunnelId: 'tun-other-acc',
          ownerDeviceId: 'device-local',
          reason: 'other account',
          createdAt: '2026-01-01T00:00:00Z',
        ),
        const PendingCloudCleanup(
          id: 'c-other-dev',
          resourceType: 'tunnel',
          accountId: 'acc-1',
          tunnelId: 'tun-other-dev',
          ownerDeviceId: 'device-remote',
          reason: 'other device',
          createdAt: '2026-01-01T00:00:00Z',
        ),
        const PendingCloudCleanup(
          id: 'c-active',
          resourceType: 'tunnel',
          accountId: 'acc-1',
          tunnelId: 'tun-active',
          ownerDeviceId: 'device-local',
          reason: 'rebound locally',
          createdAt: '2026-01-01T00:00:00Z',
        ),
        const PendingCloudCleanup(
          id: 'c-dns-restore',
          resourceType: 'dns_restore',
          status: 'needs_manual_review',
          accountId: 'acc-1',
          tunnelId: 'tun-protected',
          zoneId: 'z-1',
          hostname: 'prod.example.com',
          ownerDeviceId: 'device-local',
          reason: 'dns restore failed',
          createdAt: '2026-01-01T00:00:00Z',
        ),
        const PendingCloudCleanup(
          id: 'c-blocked-tun',
          resourceType: 'tunnel',
          accountId: 'acc-1',
          tunnelId: 'tun-protected',
          ownerDeviceId: 'device-local',
          reason: 'blocked by dns_restore',
          createdAt: '2026-01-01T00:00:00Z',
        ),
        const PendingCloudCleanup(
          id: 'c-valid',
          resourceType: 'tunnel',
          accountId: 'acc-1',
          tunnelId: 'tun-orphan-ok',
          ownerDeviceId: 'device-local',
          reason: 'valid orphan',
          createdAt: '2026-01-01T00:00:00Z',
        ),
      ]);

      // 模拟清理有效项期间并发写入一条新的待清理记录
      api.tunnels = [
        ...api.tunnels,
        const CloudflareTunnelSummary(
          id: 'tun-orphan-ok',
          name: 'Orphan',
          status: 'inactive',
        ),
      ];
      api.configurations['tun-orphan-ok'] = {
        'ingress': [
          {'service': 'http_status:404'},
        ],
      };
      api.onDeleteTunnelHook = (tunnelId) async {
        if (tunnelId == 'tun-orphan-ok') {
          provider.settings.pendingCloudCleanups.add(
            const PendingCloudCleanup(
              id: 'c-concurrent-new',
              resourceType: 'tunnel',
              accountId: 'acc-1',
              tunnelId: 'tun-concurrent',
              ownerDeviceId: 'device-local',
              reason: 'added concurrently',
              createdAt: '2026-01-01T00:01:00Z',
            ),
          );
        }
      };

      final cleaned = await provider.reconcilePendingCloudCleanups();
      expect(cleaned, 1);
      expect(api.deletedTunnelIds, ['tun-orphan-ok']);

      final remainingIds = provider.settings.pendingCloudCleanups
          .map((e) => e.id)
          .toSet();
      expect(
        remainingIds,
        containsAll([
          'c-other-acc',
          'c-other-dev',
          'c-active',
          'c-dns-restore',
          'c-blocked-tun',
          'c-concurrent-new',
        ]),
      );
      expect(remainingIds, isNot(contains('c-valid')));

      provider.dispose();
    });
  });

  group('DNS 冲突保护和新建失败的回滚', () {
    test('旧版确认不能授权覆盖，冲突必须先于本地持久化和远端创建中止', () async {
      final storage = _MemStorage();
      final api = _Review2CfApi();
      api.dnsByHost['prod.example.com'] = const [
        CloudflareDnsRecord(
          id: 'orig-a',
          type: 'A',
          name: 'prod.example.com',
          content: '198.51.100.8',
          proxied: false,
        ),
      ];

      final provider = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: _FakeEngine(),
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        cloudflareApiFactory: (_) => api,
      );
      provider.deviceId = 'device-local';
      provider.settings
        ..cloudflareAuthMode = 'api'
        ..cloudflareApiToken = 'api-tok'
        ..cloudflareAccountId = 'acc-1';
      provider.cloudflareZones = api.zones;

      storage.failNextSave = true;
      await expectLater(
        provider.createCloudflareCustomTunnel(
          name: 'Prod',
          targetPort: 8080,
          zoneId: 'z-1',
          hostname: 'prod.example.com',
          confirmedDns: CloudflareDnsConflictException(
            accountId: 'acc-1',
            zoneId: 'z-1',
            hostname: 'prod.example.com',
            targetContent: '<新独立 Tunnel>.cfargotunnel.com',
            conflictingRecords: api.dnsByHost['prod.example.com']!,
          ),
        ),
        throwsA(isA<CloudflareDnsConflictException>()),
      );

      expect(api.restoredHosts, isEmpty);
      expect(storage.failNextSave, isTrue);
      expect(api.dnsByHost['prod.example.com']?.single.content, '198.51.100.8');
      expect(api.deletedTunnelIds, isEmpty);
      expect(provider.settings.pendingCloudCleanups, isEmpty);

      provider.dispose();
    });

    test('新建 DNS 后本地落盘失败且 DNS 清理失败：保留新建 Tunnel 避免域名黑洞并写入人工核对项', () async {
      final storage = _MemStorage();
      final api = _Review2CfApi()..failRestoreDns = true;

      final provider = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: _FakeEngine(),
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        cloudflareApiFactory: (_) => api,
      );
      provider.deviceId = 'device-local';
      provider.settings
        ..cloudflareAuthMode = 'api'
        ..cloudflareApiToken = 'api-tok'
        ..cloudflareAccountId = 'acc-1';
      provider.cloudflareZones = api.zones;

      storage.failNextSave = true;
      await expectLater(
        provider.createCloudflareCustomTunnel(
          name: 'Prod',
          targetPort: 8080,
          zoneId: 'z-1',
          hostname: 'prod.example.com',
        ),
        throwsA(isA<FileSystemException>()),
      );

      // DNS 未恢复，绝不可删除新建 Tunnel
      expect(api.deletedTunnelIds, isEmpty);
      expect(provider.settings.pendingCloudCleanups.length, 2);
      final record = provider.settings.pendingCloudCleanups.singleWhere(
        (item) => item.resourceType == 'dns_restore',
      );
      expect(record.resourceType, 'dns_restore');
      expect(record.status, 'needs_manual_review');
      expect(record.tunnelId, 'cf-tun-1');

      provider.dispose();
    });

    test('updateTunnelWithCloudSync 在本地保存失败时不提前删除旧托管 DNS', () async {
      final storage = _MemStorage();
      final api = _Review2CfApi();
      api.dnsToTunnel['dns-old'] = 'tun-1';

      final provider = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: _FakeEngine(),
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        cloudflareApiFactory: (_) => api,
      );
      provider.deviceId = 'device-local';
      provider.settings
        ..cloudflareAuthMode = 'api'
        ..cloudflareApiToken = 'api-tok'
        ..cloudflareAccountId = 'acc-1';
      provider.cloudflareZones = api.zones;

      final existing = TunnelModel(
        id: 't-edit',
        name: 'Web',
        targetPort: 8080,
        provider: 'cloudflare',
        mode: 'custom',
        customDomain: 'old.example.com',
        token: 'tok-1',
        cloudflareTunnelId: 'tun-1',
        zoneId: 'z-1',
        dnsRecordId: 'dns-old',
        managedByApp: true,
        bindingMode: 'managed_dedicated',
      );
      await provider.addTunnel(existing);

      final updated = TunnelModel.fromJson(existing.toJson())
        ..customDomain = 'new.example.com';

      api.configurations['tun-1'] = {
        'ingress': [
          {'hostname': 'old.example.com', 'service': 'http://localhost:8080'},
          {'service': 'http_status:404'},
        ],
      };

      storage.failNextSave = true;
      await expectLater(
        provider.updateTunnelWithCloudSync(updated),
        throwsA(isA<FileSystemException>()),
      );

      // 旧托管 DNS 未被误删，且本地记录已回滚
      expect(api.deletedDnsIds, isNot(contains('dns-old')));
      expect(provider.tunnelById('t-edit')?.customDomain, 'old.example.com');
      expect(provider.tunnelById('t-edit')?.dnsRecordId, 'dns-old');

      provider.dispose();
    });
  });

  group('P1: Quick 超时/注册保护、账号同步原子性、配置原地更新', () {
    test('Quick 申请超时且终止失败时保留 PID，进程后续自然退出能回收且不自动重试', () async {
      final storage = _MemStorage();
      final engine = _FakeEngine()..refuseStop = true;

      final provider = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: engine,
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        jitterMs: (_) => 0,
        quickProvisioningTimeout: const Duration(milliseconds: 60),
      );

      await provider.addTunnel(
        TunnelModel(
          id: 'q-timeout',
          name: 'Quick 超时',
          targetPort: 8000,
          provider: 'cloudflare',
          mode: 'quick',
        ),
      );

      await provider.startTunnel('q-timeout');
      await _waitUntil(() => engine.latest('q-timeout') != null);
      final proc = engine.latest('q-timeout')!.proc;

      await _waitUntil(
        () => provider.tunnelById('q-timeout')?.status == TunnelStatus.error,
      );
      expect(provider.tunnelById('q-timeout')?.processPid, proc.pid);

      // 稍后进程自然退出 -> PID 被回收且不触发重启
      proc.finish(1);
      await _waitUntil(
        () => provider.tunnelById('q-timeout')?.processPid == null,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(engine.startedIds, ['q-timeout']);
      expect(provider.tunnelById('q-timeout')?.status, TunnelStatus.error);

      provider.dispose();
    });

    test('Quick 获取 URL 后长时间未收到 Registered tunnel connection 超时置错不卡死', () async {
      final storage = _MemStorage();
      final engine = _FakeEngine();

      final provider = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: engine,
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        jitterMs: (_) => 0,
        quickProvisioningTimeout: const Duration(seconds: 5),
        quickRegistrationTimeout: const Duration(milliseconds: 80),
      );

      await provider.addTunnel(
        TunnelModel(
          id: 'q-reg',
          name: 'Quick 注册超时',
          targetPort: 8000,
          provider: 'cloudflare',
          mode: 'quick',
        ),
      );

      await provider.startTunnel('q-reg');
      await _waitUntil(() => engine.latest('q-reg') != null);
      engine
          .latest('q-reg')!
          .onUrl('https://pending-reg-123.trycloudflare.com');

      await _waitUntil(
        () =>
            provider.tunnelById('q-reg')?.status == TunnelStatus.error &&
            provider.tunnelById('q-reg')?.processPid == null,
      );
      expect(provider.tunnelById('q-reg')?.lastErrorStage, 'registration');
      expect(provider.tunnelById('q-reg')?.lastError, contains('连接注册超时'));
      expect(provider.tunnelById('q-reg')?.processPid, isNull);

      await provider.stopAll();
      provider.dispose();
    });

    test('syncCloudflareAccount 中途失败或落盘失败时完整回滚旧账号状态', () async {
      final storage = _MemStorage();
      final api = _Review2CfApi()
        ..zones = const [
          CloudflareZone(id: 'z-new', name: 'new.com', accountId: 'acc-new'),
        ]
        ..failListTunnels = true;

      final provider = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: _FakeEngine(),
        portMonitor: _PortStub(),
        docker: _DockerStub(),
        cloudflareApiFactory: (_) => api,
      );
      provider.settings
        ..cloudflareAuthMode = 'api'
        ..cloudflareApiToken = 'old-tok'
        ..cloudflareAccountId = 'acc-old';
      provider.cloudflareZones = const [
        CloudflareZone(id: 'z-old', name: 'old.com', accountId: 'acc-old'),
      ];
      provider.hasSyncedCloudflareTunnels = true;

      await expectLater(
        provider.syncCloudflareAccount(token: 'new-tok'),
        throwsA(isA<CloudflareApiException>()),
      );

      expect(provider.settings.cloudflareApiToken, 'old-tok');
      expect(provider.settings.cloudflareAccountId, 'acc-old');
      expect(provider.cloudflareZones.single.id, 'z-old');
      expect(provider.hasSyncedCloudflareTunnels, isTrue);

      // 放通 API 但模拟本地落盘失败 -> 同样原子回滚
      api.failListTunnels = false;
      storage.failNextSave = true;
      await expectLater(
        provider.syncCloudflareAccount(token: 'new-tok'),
        throwsA(isA<FileSystemException>()),
      );

      expect(provider.settings.cloudflareApiToken, 'old-tok');
      expect(provider.settings.cloudflareAccountId, 'acc-old');
      expect(provider.cloudflareZones.single.id, 'z-old');

      provider.dispose();
    });

    test('updateTunnel 原地更新配置字段并保留运行态，落盘失败自动回滚', () async {
      final storage = _MemStorage();
      final provider = TunnelProvider(
        storage: storage,
        deps: _DepsStub(),
        engine: _FakeEngine(),
        portMonitor: _PortStub(),
        docker: _DockerStub(),
      );

      final model =
          TunnelModel(
              id: 't-live',
              name: '旧名称',
              targetPort: 3000,
              provider: 'cloudflare',
              mode: 'quick',
            )
            ..status = TunnelStatus.running
            ..processPid = 9999
            ..publicUrl = 'https://live.trycloudflare.com'
            ..logs.add('running log');
      await provider.addTunnel(model);

      // 传入一个不带运行态的编辑副本
      final edited = TunnelModel(
        id: 't-live',
        name: '新名称',
        targetPort: 4000,
        provider: 'cloudflare',
        mode: 'quick',
      );
      await provider.updateTunnel(edited);

      final current = provider.tunnelById('t-live')!;
      expect(identical(current, model), isTrue);
      expect(current.name, '新名称');
      expect(current.targetPort, 4000);
      expect(current.status, TunnelStatus.running);
      expect(current.processPid, 9999);
      expect(current.publicUrl, 'https://live.trycloudflare.com');
      expect(current.logs, contains('running log'));

      // 落盘失败时配置回滚且运行态不受损
      storage.failNextSave = true;
      final edited2 = TunnelModel(
        id: 't-live',
        name: '应回滚',
        targetPort: 5000,
        provider: 'cloudflare',
        mode: 'quick',
      );
      await expectLater(
        provider.updateTunnel(edited2),
        throwsA(isA<FileSystemException>()),
      );
      expect(current.name, '新名称');
      expect(current.targetPort, 4000);
      expect(current.status, TunnelStatus.running);

      provider.dispose();
    });
  });

  group('第三轮账号同步', () {
    test('较早请求迟到时保留最新账号和缓存并返回 false', () async {
      final first = _SyncApi('acc-first')..zonesGate = Completer<void>();
      final second = _SyncApi('acc-second');
      final provider = _syncProvider(_MemStorage(), {
        'first-sync-token': first,
        'second-sync-token': second,
      });
      addTearDown(provider.dispose);

      final oldRequest = provider.syncCloudflareAccount(
        token: 'first-sync-token',
      );
      expect(
        await provider.syncCloudflareAccount(token: 'second-sync-token'),
        isTrue,
      );
      first.zonesGate!.complete();
      expect(await oldRequest, isFalse);
      expect(provider.settings.cloudflareApiToken, 'second-sync-token');
      expect(provider.settings.cloudflareAccountId, 'acc-second');
      expect(provider.cloudflareZones.single.id, 'zone-acc-second');
      expect(provider.cloudflareTunnels.single.id, 'tunnel-acc-second');
      expect(provider.isSyncingCloudflare, isFalse);
    });

    test('旧请求写盘失败不能回滚后续请求的账号数据', () async {
      final storage = _SyncStorage()
        ..firstSaveGate = Completer<void>()
        ..failFirstSave = true;
      final second = _SyncApi('acc-second');
      final provider = _syncProvider(storage, {
        'first-sync-token': _SyncApi('acc-first'),
        'second-sync-token': second,
      });
      addTearDown(provider.dispose);

      final oldRequest = provider
          .syncCloudflareAccount(token: 'first-sync-token')
          .catchError((_) => false);
      await storage.firstSaveEntered.future;
      final latestRequest = provider.syncCloudflareAccount(
        token: 'second-sync-token',
      );
      await second.tunnelsListed.future;
      await Future<void>.delayed(Duration.zero);
      storage.firstSaveGate!.complete();

      expect(await oldRequest, isFalse);
      expect(await latestRequest, isTrue);
      expect(provider.settings.cloudflareApiToken, 'second-sync-token');
      expect(provider.settings.cloudflareAccountId, 'acc-second');
      expect(provider.cloudflareZones.single.id, 'zone-acc-second');
      expect(storage.stored.settings.cloudflareApiToken, 'second-sync-token');
    });

    test('旧请求失败不会结束最新请求的同步状态', () async {
      final first = _SyncApi('acc-first')
        ..verificationGate = Completer<void>()
        ..valid = false;
      final second = _SyncApi('acc-second')..zonesGate = Completer<void>();
      final provider = _syncProvider(_MemStorage(), {
        'first-sync-token': first,
        'second-sync-token': second,
      });
      addTearDown(provider.dispose);

      final oldRequest = provider
          .syncCloudflareAccount(token: 'first-sync-token')
          .catchError((_) => false);
      final latestRequest = provider.syncCloudflareAccount(
        token: 'second-sync-token',
      );
      first.verificationGate!.complete();
      expect(await oldRequest, isFalse);
      expect(provider.isSyncingCloudflare, isTrue);

      second.zonesGate!.complete();
      expect(await latestRequest, isTrue);
      expect(provider.isSyncingCloudflare, isFalse);
      expect(provider.settings.cloudflareAccountId, 'acc-second');
    });

    test('API 凭据验证和写盘失败均完整保留旧凭据与账号缓存', () async {
      final storage = _MemStorage();
      final api = _SyncApi('acc-new')..valid = false;
      final provider = _syncProvider(storage, {'new-sync-token': api});
      addTearDown(provider.dispose);

      Future<bool> save() => provider.saveCloudflareCredentials(
        authMode: 'api',
        runtimeToken: 'new-runtime-token',
        apiToken: 'new-sync-token',
      );
      await expectLater(save(), throwsA(isA<Exception>()));
      expect(storage.saveCalls, 0);
      api.valid = true;
      storage.failNextSave = true;
      await expectLater(save(), throwsA(isA<FileSystemException>()));

      expect(provider.settings.cloudflareApiToken, 'old-sync-token');
      expect(provider.settings.cloudflareToken, 'old-runtime-token');
      expect(provider.settings.cloudflareAccountId, 'acc-old');
      expect(provider.cloudflareZones.single.id, 'zone-old');
      expect(provider.cloudflareTunnels.single.id, 'tunnel-old');
      expect(provider.hasSyncedCloudflareTunnels, isTrue);
      expect(provider.isSyncingCloudflare, isFalse);
      expect(storage.stored.settings.cloudflareApiToken, 'old-sync-token');
    });

    test('手动凭据保存使在途同步失效并清除旧账号缓存', () async {
      final storage = _MemStorage();
      final api = _SyncApi('acc-new')..zonesGate = Completer<void>();
      final provider = _syncProvider(storage, {'new-sync-token': api});
      addTearDown(provider.dispose);
      final oldRequest = provider.syncCloudflareAccount(
        token: 'new-sync-token',
      );

      expect(
        await provider.saveCloudflareCredentials(
          authMode: 'manual',
          runtimeToken: 'manual-runtime-token',
          apiToken: 'staged-api-token',
        ),
        isTrue,
      );
      api.zonesGate!.complete();
      expect(await oldRequest, isFalse);
      expect(provider.settings.cloudflareAuthMode, 'manual');
      expect(provider.settings.cloudflareToken, 'manual-runtime-token');
      expect(provider.settings.cloudflareApiToken, 'staged-api-token');
      expect(provider.settings.cloudflareAccountId, isEmpty);
      expect(provider.cloudflareZones, isEmpty);
      expect(provider.cloudflareTunnels, isEmpty);
      expect(provider.hasSyncedCloudflareTunnels, isFalse);
      expect(provider.isSyncingCloudflare, isFalse);
      expect(storage.stored.settings.cloudflareAccountId, isEmpty);
    });

    test('手动凭据写盘失败回滚自身字段并保持旧同步失效', () async {
      final storage = _MemStorage()..failNextSave = true;
      final api = _SyncApi('acc-new')..zonesGate = Completer<void>();
      final provider = _syncProvider(storage, {'new-sync-token': api});
      addTearDown(provider.dispose);
      final oldRequest = provider.syncCloudflareAccount(
        token: 'new-sync-token',
      );

      await expectLater(
        provider.saveCloudflareCredentials(
          authMode: 'manual',
          runtimeToken: 'manual-runtime-token',
          apiToken: '',
        ),
        throwsA(isA<FileSystemException>()),
      );
      api.zonesGate!.complete();
      expect(await oldRequest, isFalse);
      expect(provider.settings.cloudflareAuthMode, 'api');
      expect(provider.settings.cloudflareApiToken, 'old-sync-token');
      expect(provider.settings.cloudflareToken, 'old-runtime-token');
      expect(provider.settings.cloudflareAccountId, 'acc-old');
      expect(provider.cloudflareZones.single.id, 'zone-old');
      expect(provider.cloudflareTunnels.single.id, 'tunnel-old');
    });

    test('清空 API Token 直接保存空账号并清除旧缓存', () async {
      final storage = _MemStorage();
      final provider = _syncProvider(storage, {});
      addTearDown(provider.dispose);
      expect(
        await provider.saveCloudflareCredentials(
          authMode: 'api',
          runtimeToken: '',
          apiToken: '',
        ),
        isTrue,
      );
      expect(storage.saveCalls, 1);
      expect(provider.settings.cloudflareApiToken, isEmpty);
      expect(provider.settings.cloudflareAccountId, isEmpty);
      expect(provider.cloudflareZones, isEmpty);
      expect(provider.cloudflareTunnels, isEmpty);
      expect(provider.hasSyncedCloudflareTunnels, isFalse);
    });

    test('API 凭据与运行 Token 一次提交，同 Token 保存复用有效缓存', () async {
      final storage = _MemStorage();
      final api = _SyncApi('acc-new');
      final provider = _syncProvider(storage, {'new-sync-token': api});
      addTearDown(provider.dispose);
      expect(
        await provider.saveCloudflareCredentials(
          authMode: 'api',
          runtimeToken: 'new-runtime-token',
          apiToken: 'new-sync-token',
        ),
        isTrue,
      );
      expect(storage.saveCalls, 1);
      expect(storage.stored.settings.cloudflareApiToken, 'new-sync-token');
      expect(storage.stored.settings.cloudflareToken, 'new-runtime-token');
      expect(storage.stored.settings.cloudflareAccountId, 'acc-new');
      expect(provider.cloudflareZones.single.id, 'zone-acc-new');
      expect(provider.cloudflareTunnels.single.id, 'tunnel-acc-new');

      expect(
        await provider.saveCloudflareCredentials(
          authMode: 'api',
          runtimeToken: 'edited-runtime-token',
          apiToken: 'new-sync-token',
        ),
        isTrue,
      );
      expect(api.verificationCalls, 1);
      expect(storage.saveCalls, 2);
      expect(provider.settings.cloudflareAccountId, 'acc-new');
      expect(provider.settings.cloudflareToken, 'edited-runtime-token');
    });

    test('同 Token 保存排队后前次提交失败时重新验证账号，避免混用缓存', () async {
      final storage = _SyncStorage()
        ..firstSaveGate = Completer<void>()
        ..failFirstSave = true;
      final api = _SyncApi('acc-new');
      final provider = _syncProvider(storage, {'new-sync-token': api});
      addTearDown(provider.dispose);
      final oldRequest = provider
          .syncCloudflareAccount(token: 'new-sync-token')
          .catchError((_) => false);
      await storage.firstSaveEntered.future;
      final save = provider.saveCloudflareCredentials(
        authMode: 'api',
        runtimeToken: 'new-runtime-token',
        apiToken: 'new-sync-token',
      );
      storage.firstSaveGate!.complete();
      expect(await oldRequest, isFalse);
      expect(await save, isTrue);
      expect(api.verificationCalls, 2);
      expect(provider.settings.cloudflareApiToken, 'new-sync-token');
      expect(provider.settings.cloudflareAccountId, 'acc-new');
      expect(provider.cloudflareZones.single.id, 'zone-acc-new');
      expect(storage.stored.settings.cloudflareAccountId, 'acc-new');
      expect(storage.stored.settings.cloudflareToken, 'new-runtime-token');
    });

    test('旧配置同 Token 但账号尚未同步时先验证并修正账号', () async {
      final storage = _MemStorage();
      final api = _SyncApi('acc-new');
      final provider = _syncProvider(storage, {'new-sync-token': api});
      addTearDown(provider.dispose);
      provider.settings.cloudflareApiToken = 'new-sync-token';
      provider.hasSyncedCloudflareTunnels = false;

      expect(
        await provider.saveCloudflareCredentials(
          authMode: 'api',
          runtimeToken: 'new-runtime-token',
          apiToken: 'new-sync-token',
        ),
        isTrue,
      );
      expect(api.verificationCalls, 1);
      expect(storage.saveCalls, 1);
      expect(provider.settings.cloudflareAccountId, 'acc-new');
      expect(provider.cloudflareZones.single.id, 'zone-acc-new');
      expect(provider.cloudflareTunnels.single.id, 'tunnel-acc-new');
      expect(storage.stored.settings.cloudflareAccountId, 'acc-new');
    });

    testWidgets('配置弹窗验证 API 后保存失败显示 Snackbar 并保留旧配置', (tester) async {
      final storage = _MemStorage()..failNextSave = true;
      final api = _SyncApi('acc-new');
      final provider = _syncProvider(storage, {'new-sync-token': api});
      addTearDown(provider.dispose);
      await _pumpEngineDialog(tester, provider);
      await tester.enterText(find.byType(TextField).first, 'new-sync-token');
      await tester.tap(find.text('保存配置'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(api.verificationCalls, 1);
      expect(provider.settings.cloudflareApiToken, 'old-sync-token');
      expect(provider.settings.cloudflareAccountId, 'acc-old');
      expect(find.textContaining('凭据保存失败'), findsOneWidget);
      expect(find.textContaining('凭据已保存'), findsNothing);
      expect(find.byType(EngineConfigDialog), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('配置弹窗同步返回 false 时不显示成功提示', (tester) async {
      final provider = _FalseSyncProvider();
      addTearDown(provider.dispose);
      await _pumpEngineDialog(tester, provider);
      await tester.enterText(find.byType(TextField).first, 'unused-sync-token');
      await tester.tap(find.text('同步账号与域名'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.textContaining('账号同步成功'), findsNothing);
      expect(find.text('同步账号与域名'), findsOneWidget);
      expect(find.byType(EngineConfigDialog), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}

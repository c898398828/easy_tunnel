import 'dart:convert';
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
  AppConfig stored;
  _MemStorage({AppConfig? initial})
    : stored = initial ?? AppConfig(),
      super(File('unused-test-config.json'));

  @override
  File get usageHistoryFile => File(
    '${Directory.systemTemp.path}/cf-blank-test-usage-$hashCode.json',
  );

  @override
  Future<AppConfig> load() async => stored;

  @override
  Future<void> save(AppConfig config) async {
    stored = AppConfig.fromJson(config.toJson());
  }

  @override
  Future<String> loadOrCreateDeviceId() async => 'device-local-0001';
}

class _NoopDeps extends DependencyService {
  _NoopDeps() : super(Directory.systemTemp);

  @override
  Future<void> ensureCloudflared({void Function(double)? onProgress}) async {}

  @override
  Future<void> ensureNgrok({void Function(double)? onProgress}) async {}
}

/// 模拟 Cloudflare v4 REST 服务端状态；被测代码使用真实的 CloudflareApiService 走 HTTP 请求。
class _FakeCfServer {
  HttpServer? _server;
  String baseUrl = '';

  final Map<String, Map<String, dynamic>> tunnels = {};
  final Map<String, Map<String, dynamic>?> configs = {};
  final Map<String, Map<String, dynamic>> dnsRecords = {};
  final Set<String> writtenConfigTunnels = {};
  final List<String> requests = [];

  /// 新建 Tunnel 尚未 PUT 配置时，GET /configurations 的返回形态。
  String initialConfigMode = 'catchAll404';
  Map<String, dynamic>? customInitialConfig;

  /// 取 Token 时强制返回 500（用于测试 createTunnel 内部的回滚分支）。
  bool failTokenFetch = false;

  /// 前 N 次 GET /zones 返回 500，模拟启动时同步主域名列表暂时失败。
  int failZonesGetCount = 0;

  int _seq = 0;
  int putConfigCalls = 0;

  static const initialModes = <String>[
    'http404', // GET /configurations 返回 404（配置在服务端尚不存在）
    'nullResult', // 200 result: null
    'nullConfig', // 200 result: {config: null}
    'emptyObject', // 200 result: {config: {}}
    'nullIngress', // 200 result: {config: {ingress: null}}
    'catchAll404WithWarp', // 200 result: {config: {ingress: [404], warp-routing: ...}}
  ];

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${_server!.port}';
    _server!.listen((req) async {
      final raw = await utf8.decoder.bind(req).join();
      Map<String, dynamic>? body;
      if (raw.isNotEmpty) body = jsonDecode(raw) as Map<String, dynamic>;
      requests.add('${req.method} ${req.uri.path}');
      await _handle(req, body);
    });
  }

  Future<void> close() async {
    await _server?.close(force: true);
  }

  Future<void> _json(
    HttpRequest req,
    Map<String, dynamic> payload, {
    int statusCode = 200,
  }) async {
    req.response.statusCode = statusCode;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(payload));
    await req.response.close();
  }

  Future<void> _ok(
    HttpRequest req,
    Object? result, {
    bool includeResultInfo = false,
  }) async {
    await _json(req, {
      'success': true,
      'errors': const [],
      'messages': const [],
      'result': result,
      if (includeResultInfo)
        'result_info': {
          'page': 1,
          'per_page': 50,
          'total_pages': 1,
          'total_count': (result as List).length,
        },
    });
  }

  Map<String, dynamic>? _initialConfig() {
    switch (initialConfigMode) {
      case 'http404':
      case 'nullResult':
      case 'nullConfig':
        return null;
      case 'emptyObject':
        return <String, dynamic>{};
      case 'nullIngress':
        return <String, dynamic>{'ingress': null};
      case 'catchAll404WithWarp':
        return <String, dynamic>{
          'ingress': [
            {'service': 'http_status:404'},
          ],
          'warp-routing': {'enabled': false},
        };
      case 'custom':
        return customInitialConfig == null
            ? null
            : Map<String, dynamic>.from(customInitialConfig!);
      default:
        return <String, dynamic>{
          'ingress': [
            {'service': 'http_status:404'},
          ],
        };
    }
  }

  Future<void> _handle(HttpRequest req, Map<String, dynamic>? body) async {
    final method = req.method;
    final path = req.uri.path;
    final segments = path.split('/').where((s) => s.isNotEmpty).toList();

    if (path == '/zones' && method == 'GET') {
      if (failZonesGetCount > 0) {
        failZonesGetCount--;
        await _json(req, {
          'success': false,
          'errors': [
            {'code': 500, 'message': 'simulated temporary zones outage'},
          ],
        }, statusCode: 500);
        return;
      }
      await _ok(req, [
        {
          'id': 'z1',
          'name': '00uuu00.cv',
          'account': {'id': 'acc1'},
        },
      ], includeResultInfo: true);
      return;
    }
    if (path == '/user/tokens/verify' && method == 'GET') {
      await _ok(req, {'status': 'active'});
      return;
    }

    if (segments.length == 3 &&
        segments[0] == 'accounts' &&
        segments[2] == 'cfd_tunnel') {
      if (method == 'GET') {
        await _ok(req, tunnels.values.toList(), includeResultInfo: true);
        return;
      }
      if (method == 'POST') {
        _seq++;
        final id = 'cf-tun-$_seq';
        final name = body?['name'] as String? ?? id;
        tunnels[id] = {'id': id, 'name': name, 'status': 'inactive'};
        configs[id] = _initialConfig();
        await _ok(req, {
          'id': id,
          'name': name,
          if (!failTokenFetch) 'token': 'run-token-$id',
        });
        return;
      }
    }

    if (segments.length >= 4 &&
        segments[0] == 'accounts' &&
        segments[2] == 'cfd_tunnel') {
      final tunnelId = segments[3];
      if (segments.length == 4 && method == 'DELETE') {
        tunnels.remove(tunnelId);
        configs.remove(tunnelId);
        await _ok(req, {'id': tunnelId});
        return;
      }
      if (segments.length == 5 && segments[4] == 'token' && method == 'GET') {
        if (failTokenFetch) {
          await _json(req, {
            'success': false,
            'errors': const [],
          }, statusCode: 500);
          return;
        }
        await _ok(req, 'run-token-$tunnelId');
        return;
      }
      if (segments.length == 5 && segments[4] == 'configurations') {
        if (method == 'GET') {
          if (!writtenConfigTunnels.contains(tunnelId)) {
            if (initialConfigMode == 'http404' &&
                configs[tunnelId] == null) {
              await _json(req, {
                'success': false,
                'errors': const [
                  {'code': 7003, 'message': 'No route for the URI'},
                ],
                'result': null,
              }, statusCode: 404);
              return;
            }
            if (initialConfigMode == 'nullResult' &&
                configs[tunnelId] == null) {
              await _ok(req, null);
              return;
            }
          }
          await _ok(req, {
            'tunnel_id': tunnelId,
            'version': 1,
            'config': configs[tunnelId],
            'source': 'cloudflare',
          });
          return;
        }
        if (method == 'PUT') {
          putConfigCalls++;
          configs[tunnelId] = Map<String, dynamic>.from(
            (body?['config'] as Map?) ?? const <String, dynamic>{},
          );
          writtenConfigTunnels.add(tunnelId);
          await _ok(req, {'config': configs[tunnelId]});
          return;
        }
      }
    }

    if (path == '/zones/z1/dns_records') {
      if (method == 'GET') {
        final name = req.uri.queryParameters['name']?.trim().toLowerCase();
        final list = dnsRecords.values
            .where(
              (r) =>
                  name == null ||
                  (r['name'] as String).toLowerCase() == name,
            )
            .toList();
        await _ok(req, list, includeResultInfo: true);
        return;
      }
      if (method == 'POST') {
        _seq++;
        final id = 'dns-$_seq';
        final record = {
          'id': id,
          'type': body?['type'] ?? 'CNAME',
          'name': body?['name'] ?? '',
          'content': body?['content'] ?? '',
          'proxied': body?['proxied'] ?? true,
          'ttl': body?['ttl'] ?? 1,
        };
        dnsRecords[id] = record;
        await _ok(req, record);
        return;
      }
    }
    if (segments.length == 4 &&
        segments[0] == 'zones' &&
        segments[2] == 'dns_records') {
      final dnsId = segments[3];
      if (method == 'DELETE') {
        dnsRecords.remove(dnsId);
        await _ok(req, {'id': dnsId});
        return;
      }
      if (method == 'GET') {
        final record = dnsRecords[dnsId];
        if (record == null) {
          await _json(req, {
            'success': false,
            'result': null,
          }, statusCode: 404);
        } else {
          await _ok(req, record);
        }
        return;
      }
    }

    await _json(req, {
      'success': false,
      'errors': [
        {'code': 7003, 'message': 'Unhandled: $method $path'},
      ],
    }, statusCode: 404);
  }
}

TunnelProvider _buildProvider(
  _FakeCfServer server,
  _MemStorage storage, {
  Duration cloudSnapshotRetryDelay = const Duration(seconds: 10),
}) {
  return TunnelProvider(
    cloudSnapshotRetryDelay: cloudSnapshotRetryDelay,
    storage: storage,
    deps: _NoopDeps(),
    portMonitor: PortMonitorService(
      runner: (exe, args) async => ProcessResult(0, 0, '', ''),
    ),
    docker: DockerService(
      runner: (exe, args) async => ProcessResult(0, 0, '', ''),
    ),
    engine: TunnelEngine(),
    cloudflareApiFactory: (token) =>
        CloudflareApiService(apiToken: token, baseUrl: server.baseUrl),
  );
}

Future<TunnelProvider> _readyProvider(
  _FakeCfServer server,
  _MemStorage storage, {
  Duration cloudSnapshotRetryDelay = const Duration(seconds: 10),
}) async {
  final provider = _buildProvider(
    server,
    storage,
    cloudSnapshotRetryDelay: cloudSnapshotRetryDelay,
  );
  await provider.init();
  provider.cloudflareZones = const [
    CloudflareZone(id: 'z1', name: '00uuu00.cv', accountId: 'acc1'),
  ];
  await Future<void>.delayed(const Duration(milliseconds: 30));
  provider.cloudflareZones = const [
    CloudflareZone(id: 'z1', name: '00uuu00.cv', accountId: 'acc1'),
  ];
  return provider;
}

AppConfig _apiConfig({List<PendingCloudCleanup>? cleanups}) {
  return AppConfig(
    settings: AppSettings(
      cloudflareAuthMode: 'api',
      cloudflareApiToken: 'api-tok',
      cloudflareAccountId: 'acc1',
      pendingCloudCleanups: cleanups,
    ),
  );
}

void main() {
  group('CloudflareApiService 取 Token 失败后的空白配置清理', () {
    late _FakeCfServer server;
    setUp(() async {
      server = _FakeCfServer();
      await server.start();
    });
    tearDown(() => server.close());

    test('新建 Tunnel 配置接口返回 404（配置不存在）时，取 Token 失败仍自动删除新 Tunnel', () async {
      server.initialConfigMode = 'http404';
      server.failTokenFetch = true;
      final api = CloudflareApiService(
        apiToken: 'api-tok',
        baseUrl: server.baseUrl,
      );
      addTearDown(api.close);

      await expectLater(
        api.createTunnel(accountId: 'acc1', name: 'orphan-cleanup'),
        throwsA(isA<CloudflareApiException>()),
      );

      expect(server.tunnels, isEmpty);
      expect(
        server.requests,
        contains('DELETE /accounts/acc1/cfd_tunnel/cf-tun-1'),
      );
    });

    test('新建 Tunnel 返回 config 为 {}（无 ingress 字段）时，取 Token 失败仍自动删除新 Tunnel', () async {
      server.initialConfigMode = 'emptyObject';
      server.failTokenFetch = true;
      final api = CloudflareApiService(
        apiToken: 'api-tok',
        baseUrl: server.baseUrl,
      );
      addTearDown(api.close);

      await expectLater(
        api.createTunnel(accountId: 'acc1', name: 'orphan-cleanup'),
        throwsA(isA<CloudflareApiException>()),
      );

      expect(server.tunnels, isEmpty);
      expect(
        server.requests,
        contains('DELETE /accounts/acc1/cfd_tunnel/cf-tun-1'),
      );
    });

    test('新建 Tunnel 含其他域名路由时，取 Token 失败绝不盲删，保留孤儿资源供核对', () async {
      server.initialConfigMode = 'custom';
      server.customInitialConfig = <String, dynamic>{
        'ingress': [
          {
            'hostname': 'other.00uuu00.cv',
            'service': 'http://localhost:9999',
          },
          {'service': 'http_status:404'},
        ],
      };
      server.failTokenFetch = true;
      final api = CloudflareApiService(
        apiToken: 'api-tok',
        baseUrl: server.baseUrl,
      );
      addTearDown(api.close);

      await expectLater(
        api.createTunnel(accountId: 'acc1', name: 'protected-orphan'),
        throwsA(isA<CloudflareOrphanTunnelException>()),
      );

      expect(server.tunnels, hasLength(1));
      expect(
        server.requests,
        isNot(contains('DELETE /accounts/acc1/cfd_tunnel/cf-tun-1')),
      );
    });
  });

  group('新建 Cloudflare 隧道兼容云端空白/未初始化配置返回', () {
    late _FakeCfServer server;
    setUp(() async {
      server = _FakeCfServer();
      await server.start();
    });
    tearDown(() => server.close());

    for (final mode in _FakeCfServer.initialModes) {
      test('自定义域名自动创建独立 Tunnel：初始配置形态 $mode 可完成 Ingress 与 DNS 绑定', () async {
        server.initialConfigMode = mode;
        final provider = await _readyProvider(server, _MemStorage(initial: _apiConfig()));
        addTearDown(provider.dispose);

        final created = await provider.createCloudflareCustomTunnel(
          id: 'rec-$mode',
          name: 'sssd',
          targetPort: 8787,
          zoneId: 'z1',
          hostname: 'tu.00uuu00.cv',
        );

        expect(created.customDomain, 'tu.00uuu00.cv');
        expect(created.targetPort, 8787);
        expect(created.cloudflareTunnelId, isNotEmpty);
        expect(created.token, isNotEmpty);

        final cfg = server.configs[created.cloudflareTunnelId]!;
        final ingress = (cfg['ingress'] as List)
            .cast<Map<String, dynamic>>();
        expect(
          ingress.firstWhere((r) => r['hostname'] == 'tu.00uuu00.cv')['service'],
          'http://localhost:8787',
        );
        expect(ingress.last['service'], 'http_status:404');

        final dns = server.dnsRecords.values.singleWhere(
          (r) => r['name'] == 'tu.00uuu00.cv',
        );
        expect(
          dns['content'],
          '${created.cloudflareTunnelId}.cfargotunnel.com',
        );

        expect(provider.tunnels.map((t) => t.id), contains('rec-$mode'));
        expect(provider.settings.pendingCloudCleanups, isEmpty);
        expect(server.tunnels, hasLength(1));
      });
    }

    test('自动专属域名在 GET 配置返回 404 时也能完成创建', () async {
      server.initialConfigMode = 'http404';
      final provider = await _readyProvider(server, _MemStorage(initial: _apiConfig()));
      addTearDown(provider.dispose);

      final created = await provider.createAutoCloudflareCustomTunnel(
        id: 'rec-auto',
        name: 'auto-web',
        targetPort: 3000,
        zoneId: 'z1',
        zoneName: '00uuu00.cv',
        preferredLabel: 'myapp',
      );

      expect(created.customDomain, 'myapp.00uuu00.cv');
      expect(provider.settings.pendingCloudCleanups, isEmpty);
      expect(server.tunnels, hasLength(1));
    });

    test('新建 Tunnel 若返回了其他域名路由，拒绝覆盖写入且保留远端 Tunnel 不盲删', () async {
      server.initialConfigMode = 'custom';
      server.customInitialConfig = <String, dynamic>{
        'ingress': [
          {
            'hostname': 'other-existing.00uuu00.cv',
            'service': 'http://localhost:9999',
          },
          {'service': 'http_status:404'},
        ],
      };
      final provider = await _readyProvider(server, _MemStorage(initial: _apiConfig()));
      addTearDown(provider.dispose);

      await expectLater(
        provider.createCloudflareCustomTunnel(
          id: 'rec-guard',
          name: 'guard',
          targetPort: 8787,
          zoneId: 'z1',
          hostname: 'tu.00uuu00.cv',
        ),
        throwsA(isA<StateError>()),
      );

      expect(server.putConfigCalls, 0);
      expect(server.tunnels, hasLength(1));
      expect(provider.tunnels, isEmpty);
      expect(provider.settings.pendingCloudCleanups, isNotEmpty);
    });
  });

  group('历史清理待办恢复（兼容线上已残留的失败记录）', () {
    late _FakeCfServer server;
    setUp(() async {
      server = _FakeCfServer();
      await server.start();
    });
    tearDown(() => server.close());

    void seedRemote(
      String tunnelId,
      String name,
      Map<String, dynamic>? cfg,
    ) {
      server.tunnels[tunnelId] = {
        'id': tunnelId,
        'name': name,
        'status': 'inactive',
      };
      server.configs[tunnelId] = cfg;
    }

    PendingCloudCleanup cleanupItem({
      required String id,
      required String tunnelId,
      required String hostname,
      String status = 'cleanup_failed',
      String reason =
          '创建绑定失败，DNS 已恢复: Bad state: 新建 Tunnel 的空白配置尚未确认，已保留资源供核对',
      String ownerDeviceId = 'device-local-0001',
    }) {
      return PendingCloudCleanup(
        id: id,
        resourceType: 'tunnel',
        status: status,
        accountId: 'acc1',
        tunnelId: tunnelId,
        recordId: 'rec-$id',
        expectedTunnelName: 'expected-$tunnelId',
        zoneId: 'z1',
        hostname: hostname,
        targetPort: 8787,
        ownerDeviceId: ownerDeviceId,
        reason: reason,
        createdAt: '2026-12-28T08:00:00.000Z',
      );
    }

    test('cleanup_failed 待办在远端配置为 null（无配置记录）时可一键重试清理并删除孤儿 Tunnel', () async {
      seedRemote('tun-orphan-1', 'expected-tun-orphan-1', null);
      server.initialConfigMode = 'http404';

      final storage = _MemStorage(
        initial: _apiConfig(
          cleanups: [
            cleanupItem(
              id: 'c1',
              tunnelId: 'tun-orphan-1',
              hostname: 'tu.00uuu00.cv',
            ),
          ],
        ),
      );
      final provider = await _readyProvider(server, storage);
      addTearDown(provider.dispose);

      final cleaned = await provider.reconcilePendingCloudCleanups();

      expect(cleaned, 1);
      expect(server.tunnels, isEmpty);
      expect(provider.settings.pendingCloudCleanups, isEmpty);
    });

    test('cleanup_failed 待办在远端 config 为 {}（无 ingress 字段）时可清理', () async {
      seedRemote('tun-orphan-2', 'expected-tun-orphan-2', <String, dynamic>{});
      server.initialConfigMode = 'emptyObject';

      final storage = _MemStorage(
        initial: _apiConfig(
          cleanups: [
            cleanupItem(
              id: 'c2',
              tunnelId: 'tun-orphan-2',
              hostname: 's.00uuu00.cv',
            ),
          ],
        ),
      );
      final provider = await _readyProvider(server, storage);
      addTearDown(provider.dispose);

      final cleaned = await provider.reconcilePendingCloudCleanups();

      expect(cleaned, 1);
      expect(server.tunnels, isEmpty);
      expect(provider.settings.pendingCloudCleanups, isEmpty);
    });

    test('被误判转为 needs_manual_review（配置未确认原因）的同设备隧道待办可恢复清理', () async {
      seedRemote('tun-m1', 'expected-tun-m1', null);
      seedRemote('tun-m2', 'expected-tun-m2', <String, dynamic>{});

      final storage = _MemStorage(
        initial: _apiConfig(
          cleanups: [
            cleanupItem(
              id: 'm1',
              tunnelId: 'tun-m1',
              hostname: 'a.00uuu00.cv',
              status: 'needs_manual_review',
              reason: '远端 Tunnel 存在，但配置尚未确认',
            ),
            cleanupItem(
              id: 'm2',
              tunnelId: 'tun-m2',
              hostname: 'b.00uuu00.cv',
              status: 'needs_manual_review',
              reason: '远端 Ingress 配置尚未确认',
            ),
          ],
        ),
      );
      final provider = await _readyProvider(server, storage);
      addTearDown(provider.dispose);

      final items = provider.settings.pendingCloudCleanups;
      expect(provider.canAutoCleanPendingCleanup(items[0]), isTrue);
      expect(provider.canAutoCleanPendingCleanup(items[1]), isTrue);

      final cleaned = await provider.reconcilePendingCloudCleanups();

      expect(cleaned, 2);
      expect(server.tunnels, isEmpty);
      expect(provider.settings.pendingCloudCleanups, isEmpty);
    });

    test('配置未确认原因的人工核对待办仍遵守设备归属、真实路由与 dns_restore 保护，绝不误删', () async {
      seedRemote('tun-other-dev', 'expected-tun-other-dev', null);
      seedRemote('tun-now-has-route', 'expected-tun-now-has-route', {
        'ingress': [
          {
            'hostname': 'other-domain.00uuu00.cv',
            'service': 'http://localhost:9999',
          },
          {'service': 'http_status:404'},
        ],
      });
      seedRemote('tun-orphan-dns', 'name-dns', null);

      final dnsRestoreItem = const PendingCloudCleanup(
        id: 'real-dns-restore',
        resourceType: 'dns_restore',
        status: 'needs_manual_review',
        accountId: 'acc1',
        tunnelId: 'tun-orphan-dns',
        zoneId: 'z1',
        hostname: 'c.00uuu00.cv',
        ownerDeviceId: 'device-local-0001',
        reason: '远端 Tunnel 存在，但配置尚未确认',
        createdAt: '2026-12-28T08:00:00.000Z',
      );

      final storage = _MemStorage(
        initial: _apiConfig(
          cleanups: [
            cleanupItem(
              id: 'other-dev',
              tunnelId: 'tun-other-dev',
              hostname: 'a.00uuu00.cv',
              ownerDeviceId: 'another-device-id',
              status: 'needs_manual_review',
              reason: '远端 Tunnel 存在，但配置尚未确认',
            ),
            cleanupItem(
              id: 'now-has-route',
              tunnelId: 'tun-now-has-route',
              hostname: 'b.00uuu00.cv',
              status: 'needs_manual_review',
              reason: '远端 Ingress 配置尚未确认',
            ),
            dnsRestoreItem,
          ],
        ),
      );
      final provider = await _readyProvider(server, storage);
      addTearDown(provider.dispose);

      final items = provider.settings.pendingCloudCleanups;
      expect(
        provider.canAutoCleanPendingCleanup(
          items.firstWhere((e) => e.id == 'other-dev'),
        ),
        isFalse,
      );
      expect(provider.canAutoCleanPendingCleanup(dnsRestoreItem), isFalse);

      final cleaned = await provider.reconcilePendingCloudCleanups();

      expect(cleaned, 0);
      expect(server.tunnels, hasLength(3));
      expect(provider.settings.pendingCloudCleanups, hasLength(3));
      expect(
        provider.settings.pendingCloudCleanups
            .firstWhere((e) => e.id == 'now-has-route')
            .reason,
        isNot('远端 Ingress 配置尚未确认'),
      );
    });
  });

  group('删除独立托管隧道兼容云端空配置返回', () {
    late _FakeCfServer server;
    setUp(() async {
      server = _FakeCfServer();
      await server.start();
    });
    tearDown(() => server.close());

    TunnelModel managedTunnel() => TunnelModel(
      id: 'rec-del',
      name: 'ops-center-api-1',
      targetPort: 8787,
      provider: 'cloudflare',
      mode: 'custom',
      customDomain: 'api.00uuu00.cv',
      token: 'run-token',
      cloudflareTunnelId: 'tun-to-remove',
      cloudflareTunnelName: 'easy-tunnel-devloc-abc123',
      cloudflareAccountId: 'acc1',
      zoneId: 'z1',
      dnsRecordId: 'dns-del-1',
      managedByApp: true,
      bindingMode: 'dedicated',
      ownerDeviceId: 'device-local-0001',
    );

    void seedWithDns(Map<String, dynamic>? cfg) {
      server.tunnels['tun-to-remove'] = {
        'id': 'tun-to-remove',
        'name': 'easy-tunnel-devloc-abc123',
        'status': 'inactive',
      };
      server.configs['tun-to-remove'] = cfg;
      server.dnsRecords['dns-del-1'] = {
        'id': 'dns-del-1',
        'type': 'CNAME',
        'name': 'api.00uuu00.cv',
        'content': 'tun-to-remove.cfargotunnel.com',
        'proxied': true,
        'ttl': 1,
      };
    }

    for (final mode in ['http404', 'nullResult', 'emptyObject', 'nullIngress']) {
      test('删除并清理云端资源：远端配置形态 $mode 时不应误报路由未确认，能正常删除 Tunnel 与 CNAME', () async {
        server.initialConfigMode = mode;
        seedWithDns(mode == 'emptyObject'
            ? <String, dynamic>{}
            : mode == 'nullIngress'
            ? <String, dynamic>{'ingress': null}
            : null);
        final storage = _MemStorage(
          initial: AppConfig(
            tunnels: [managedTunnel()],
            settings: _apiConfig().settings,
          ),
        );
        final provider = await _readyProvider(server, storage);
        addTearDown(provider.dispose);

        await provider.removeTunnel('rec-del', deleteCloudResources: true);

        expect(provider.tunnels, isEmpty);
        expect(provider.pendingOperations, isEmpty);
        expect(server.tunnels, isEmpty);
        expect(server.dnsRecords, isEmpty);
      });
    }

    test('删除并清理云端资源：远端仍有其他域名路由时仍拒绝删除并保留原卡片', () async {
      server.initialConfigMode = 'catchAll404';
      seedWithDns({
        'ingress': [
          {'hostname': 'other.00uuu00.cv', 'service': 'http://localhost:9999'},
          {'service': 'http_status:404'},
        ],
      });
      final storage = _MemStorage(
        initial: AppConfig(
          tunnels: [managedTunnel()],
          settings: _apiConfig().settings,
        ),
      );
      final provider = await _readyProvider(server, storage);
      addTearDown(provider.dispose);

      await expectLater(
        provider.removeTunnel('rec-del', deleteCloudResources: true),
        throwsA(isA<StateError>()),
      );

      expect(provider.tunnels, hasLength(1));
      expect(provider.pendingOperations, isEmpty);
      expect(server.tunnels, hasLength(1));
    });
  });

  group('账号快照未同步时自动重试恢复', () {
    late _FakeCfServer server;
    setUp(() async {
      server = _FakeCfServer();
      await server.start();
    });
    tearDown(() => server.close());

    test('启动时 syncCloudflareAccount 因主域名接口暂时失败，稍后自动重试成功并消除快照未同步状态', () async {
      server.failZonesGetCount = 2; // 第一次 verifyToken 的 /zones 与随后的 listZones 都失败
      final provider = await _readyProvider(
        server,
        _MemStorage(initial: _apiConfig()),
        cloudSnapshotRetryDelay: const Duration(milliseconds: 40),
      );
      addTearDown(provider.dispose);

      expect(provider.hasCurrentCloudflareSnapshot, isFalse);

      // 等待有限自动重试生效（40ms 延迟 + 本地 HTTP 往返）
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (!provider.hasCurrentCloudflareSnapshot &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      expect(provider.hasCurrentCloudflareSnapshot, isTrue);
      expect(provider.cloudflareZones, isNotEmpty);
    });
  });
}

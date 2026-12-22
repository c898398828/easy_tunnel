import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:easy_tunnel/services/cloudflare_api_service.dart';

class _RecordedRequest {
  final String method;
  final Uri uri;
  final Map<String, dynamic>? body;

  _RecordedRequest(this.method, this.uri, this.body);
}

void main() {
  late HttpServer server;
  late String baseUrl;
  late List<_RecordedRequest> recorded;
  late Future<void> Function(
    HttpRequest request,
    Map<String, dynamic>? body,
  ) handler;

  Future<void> writeJson(
    HttpRequest req,
    Map<String, dynamic> payload, {
    int statusCode = 200,
  }) async {
    req.response.statusCode = statusCode;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(payload));
    await req.response.close();
  }

  setUp(() async {
    recorded = [];
    handler = (req, body) async {
      await writeJson(req, {'success': false, 'errors': []}, statusCode: 404);
    };
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final raw = await utf8.decoder.bind(req).join();
      Map<String, dynamic>? body;
      if (raw.isNotEmpty) {
        body = jsonDecode(raw) as Map<String, dynamic>;
      }
      recorded.add(_RecordedRequest(req.method, req.uri, body));
      await handler(req, body);
    });
  });

  tearDown(() async {
    await server.close(force: true);
  });

  test('createTunnel 返回新 Tunnel 并在缺省 token 时回退请求 /token', () async {
    handler = (req, body) async {
      if (req.method == 'POST' && req.uri.path == '/accounts/acc1/cfd_tunnel') {
        expect(body?['name'], 'easy-tunnel-dev1-rec1');
        expect(body?['config_src'], 'cloudflare');
        expect((body?['tunnel_secret'] as String).isNotEmpty, isTrue);
        await writeJson(req, {
          'success': true,
          'result': {'id': 'tun-123', 'name': 'easy-tunnel-dev1-rec1'},
        });
        return;
      }
      if (req.method == 'GET' &&
          req.uri.path == '/accounts/acc1/cfd_tunnel/tun-123/token') {
        await writeJson(req, {'success': true, 'result': 'tok-abc'});
        return;
      }
      await writeJson(req, {'success': false}, statusCode: 404);
    };

    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    final created = await api.createTunnel(
      accountId: 'acc1',
      name: 'easy-tunnel-dev1-rec1',
    );
    expect(created.id, 'tun-123');
    expect(created.name, 'easy-tunnel-dev1-rec1');
    expect(created.token, 'tok-abc');
  });

  test('deleteTunnel 携带 cascade=true 且忽略 404', () async {
    handler = (req, body) async {
      if (req.method == 'DELETE' &&
          req.uri.path == '/accounts/acc1/cfd_tunnel/tun-gone') {
        expect(req.uri.queryParameters['cascade'], 'true');
        await writeJson(req, {'success': false}, statusCode: 404);
        return;
      }
      await writeJson(req, {'success': true, 'result': {}});
    };

    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    await api.deleteTunnel(accountId: 'acc1', tunnelId: 'tun-gone');
    expect(recorded.single.method, 'DELETE');
  });

  test('bindTunnelRoute 在 replaceAll=true 时写入单条路由 + 404 兜底', () async {
    Map<String, dynamic>? putPayload;
    handler = (req, body) async {
      if (req.method == 'PUT' &&
          req.uri.path == '/accounts/acc1/cfd_tunnel/tun-1/configurations') {
        putPayload = body;
        await writeJson(req, {'success': true, 'result': {}});
        return;
      }
      await writeJson(req, {'success': false}, statusCode: 500);
    };

    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    await api.bindTunnelRoute(
      accountId: 'acc1',
      tunnelId: 'tun-1',
      hostname: 'App.Example.com',
      localPort: 3000,
      replaceAll: true,
    );

    expect(recorded.length, 1);
    final ingress = (putPayload!['config'] as Map)['ingress'] as List;
    expect(ingress.length, 2);
    expect(ingress[0]['hostname'], 'app.example.com');
    expect(ingress[0]['service'], 'http://localhost:3000');
    expect(ingress[1]['service'], 'http_status:404');
  });

  test('bindTunnelRoute 在 replaceAll=false 读取配置 500 时直接抛错不发 PUT', () async {
    handler = (req, body) async {
      if (req.method == 'GET') {
        await writeJson(req, {'success': false}, statusCode: 500);
        return;
      }
      await writeJson(req, {'success': true, 'result': {}});
    };

    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    await expectLater(
      () => api.bindTunnelRoute(
        accountId: 'acc1',
        tunnelId: 'tun-shared',
        hostname: 'new.example.com',
        localPort: 8080,
        replaceAll: false,
      ),
      throwsA(isA<CloudflareApiException>()),
    );
    expect(recorded.where((r) => r.method == 'PUT'), isEmpty);
  });

  test('bindTunnelRoute 在 replaceAll=false 保留其他路由并替换旧域名', () async {
    Map<String, dynamic>? putPayload;
    handler = (req, body) async {
      if (req.method == 'GET') {
        await writeJson(req, {
          'success': true,
          'result': {
            'config': {
              'ingress': [
                {'hostname': 'keep.example.com', 'service': 'http://127.0.0.1:5000'},
                {'hostname': 'old.example.com', 'service': 'http://127.0.0.1:3000'},
                {'service': 'http_status:404'},
              ],
            },
          },
        });
        return;
      }
      if (req.method == 'PUT') {
        putPayload = body;
        await writeJson(req, {'success': true, 'result': {}});
        return;
      }
    };

    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    await api.bindTunnelRoute(
      accountId: 'acc1',
      tunnelId: 'tun-shared',
      hostname: 'new.example.com',
      previousHostname: 'old.example.com',
      localPort: 3001,
      replaceAll: false,
    );

    final ingress = (putPayload!['config'] as Map)['ingress'] as List;
    expect(ingress.length, 3);
    expect(ingress[0]['hostname'], 'keep.example.com');
    expect(ingress[1]['hostname'], 'new.example.com');
    expect(ingress[1]['service'], 'http://localhost:3001');
    expect(ingress[2]['service'], 'http_status:404');
  });

  test('upsertDnsCnameRecord 在 allowOverwrite=false 时遇到冲突记录抛出异常', () async {
    handler = (req, body) async {
      if (req.method == 'GET' && req.uri.path == '/zones/z1/dns_records') {
        await writeJson(req, {
          'success': true,
          'result': [
            {
              'id': 'rec-other',
              'type': 'CNAME',
              'name': 'api.example.com',
              'content': 'other-tun.cfargotunnel.com',
              'proxied': true,
            },
          ],
        });
        return;
      }
      await writeJson(req, {'success': true, 'result': {'id': 'should-not-write'}});
    };

    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    await expectLater(
      () => api.upsertDnsCnameRecord(
        zoneId: 'z1',
        hostname: 'api.example.com',
        tunnelId: 'tun-mine',
        allowOverwrite: false,
      ),
      throwsA(
        isA<CloudflareDnsConflictException>()
            .having((e) => e.hostname, 'hostname', 'api.example.com')
            .having((e) => e.conflictingRecords.length, 'count', 1),
      ),
    );
    expect(recorded.where((r) => r.method != 'GET'), isEmpty);
  });

  test('upsertDnsCnameRecord 在 allowOverwrite=true 时删除冲突 A 记录并创建 CNAME', () async {
    var deletedA = false;
    var createdCname = false;
    handler = (req, body) async {
      if (req.method == 'GET' && req.uri.path == '/zones/z1/dns_records') {
        await writeJson(req, {
          'success': true,
          'result': [
            {
              'id': 'rec-a',
              'type': 'A',
              'name': 'api.example.com',
              'content': '1.2.3.4',
              'proxied': false,
            },
          ],
        });
        return;
      }
      if (req.method == 'DELETE' &&
          req.uri.path == '/zones/z1/dns_records/rec-a') {
        deletedA = true;
        await writeJson(req, {'success': true, 'result': {'id': 'rec-a'}});
        return;
      }
      if (req.method == 'POST' && req.uri.path == '/zones/z1/dns_records') {
        createdCname = true;
        expect(body?['type'], 'CNAME');
        expect(body?['content'], 'tun-mine.cfargotunnel.com');
        await writeJson(req, {
          'success': true,
          'result': {'id': 'rec-new-cname'},
        });
        return;
      }
    };

    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    final id = await api.upsertDnsCnameRecord(
      zoneId: 'z1',
      hostname: 'api.example.com',
      tunnelId: 'tun-mine',
      allowOverwrite: true,
    );
    expect(deletedA, isTrue);
    expect(createdCname, isTrue);
    expect(id, 'rec-new-cname');
  });

  test('deleteDnsRecord 忽略 404', () async {
    handler = (req, body) async {
      await writeJson(req, {'success': false}, statusCode: 404);
    };
    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    await api.deleteDnsRecord(zoneId: 'z1', recordId: 'missing');
    expect(recorded.single.method, 'DELETE');
  });
}

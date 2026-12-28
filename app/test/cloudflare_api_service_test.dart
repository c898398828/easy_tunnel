import 'dart:async';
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
  late Future<void> Function(HttpRequest request, Map<String, dynamic>? body)
  handler;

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

  Future<void> dropResponse(HttpRequest request) async {
    final socket = await request.response.detachSocket(writeHeaders: false);
    socket.destroy();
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

  for (final previous in [
    <String, dynamic>{},
    <String, dynamic>{'ingress': <Map<String, dynamic>>[]},
  ]) {
    test('空配置的路由恢复同时移除本次新增兜底 previous=$previous', () async {
      final written = <String, dynamic>{
        'ingress': [
          {'hostname': 'app.example.test', 'service': 'http://localhost:9090'},
          {'service': 'http_status:404'},
        ],
      };
      Map<String, dynamic>? restored;
      handler = (request, body) async {
        if (request.method == 'PUT') {
          restored = body!['config'] as Map<String, dynamic>;
        }
        await writeJson(request, {
          'success': true,
          'result': {'config': written},
        });
      };
      final api = CloudflareApiService(
        apiToken: 'fixture-api',
        baseUrl: baseUrl,
      );
      addTearDown(api.close);
      expect(
        await api.restoreTunnelRouteChange(
          accountId: 'account',
          tunnelId: 'remote',
          hostnames: {'app.example.test'},
          previousConfiguration: previous,
          writtenConfiguration: written,
        ),
        isTrue,
      );
      expect(restored, previous);
    });
  }

  for (final changedCatchAll in [false, true]) {
    test('新增兜底被外部规则引用或改写时保留恢复依据 changed=$changedCatchAll', () async {
      final written = <String, dynamic>{
        'ingress': [
          {'hostname': 'app.example.test', 'service': 'http://localhost:9090'},
          {'service': 'http_status:404'},
        ],
      };
      final current = {
        'ingress': [
          {'hostname': 'app.example.test', 'service': 'http://localhost:9090'},
          if (!changedCatchAll)
            {
              'hostname': 'other.example.test',
              'service': 'http://localhost:8080',
            },
          {'service': changedCatchAll ? 'http_status:403' : 'http_status:404'},
        ],
      };
      handler = (request, body) => writeJson(request, {
        'success': true,
        'result': {'config': current},
      });
      final api = CloudflareApiService(
        apiToken: 'fixture-api',
        baseUrl: baseUrl,
      );
      addTearDown(api.close);
      expect(
        await api.restoreTunnelRouteChange(
          accountId: 'account',
          tunnelId: 'remote',
          hostnames: {'app.example.test'},
          previousConfiguration: {'ingress': <Map<String, dynamic>>[]},
          writtenConfiguration: written,
        ),
        isFalse,
      );
      expect(recorded.where((request) => request.method == 'PUT'), isEmpty);
    });
  }

  test('路由写入等待异步恢复依据保存完成', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    handler = (req, body) => writeJson(req, {
      'success': true,
      'result': {
        'config': {
          'ingress': [
            {'service': 'http_status:404'},
          ],
        },
      },
    });
    final api = CloudflareApiService(apiToken: 'fixture-api', baseUrl: baseUrl);
    addTearDown(api.close);
    api.beforeTunnelRouteWrite = (previous, written) async {
      expect(
        (previous['ingress'] as List).single['service'],
        'http_status:404',
      );
      expect(
        (written['ingress'] as List).first['hostname'],
        'app.example.test',
      );
      entered.complete();
      await release.future;
    };
    final operation = api.bindTunnelRoute(
      accountId: 'account',
      tunnelId: 'remote',
      hostname: 'app.example.test',
      localPort: 8787,
    );
    await entered.future;
    expect(recorded.where((request) => request.method == 'PUT'), isEmpty);
    release.complete();
    await operation;
    expect(recorded.where((request) => request.method == 'PUT'), hasLength(1));
  });

  test('路由恢复依据保存失败时不写远端且不报告已开始写入', () async {
    handler = (req, body) => writeJson(req, {
      'success': true,
      'result': {
        'config': {'ingress': <Map<String, dynamic>>[]},
      },
    });
    final api = CloudflareApiService(apiToken: 'fixture-api', baseUrl: baseUrl);
    addTearDown(api.close);
    api.beforeTunnelRouteWrite = (previous, written) async {
      throw const FileSystemException('fixture disk failure');
    };
    var reportedWrite = false;
    await expectLater(
      api.bindTunnelRoute(
        accountId: 'account',
        tunnelId: 'remote',
        hostname: 'app.example.test',
        localPort: 8787,
        onBeforeWrite: (_, _) => reportedWrite = true,
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(recorded.where((request) => request.method != 'GET'), isEmpty);
    expect(reportedWrite, isFalse);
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
                {
                  'hostname': 'keep.example.com',
                  'service': 'http://127.0.0.1:5000',
                },
                {
                  'hostname': 'old.example.com',
                  'service': 'http://127.0.0.1:3000',
                },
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
      await writeJson(req, {
        'success': true,
        'result': {'id': 'should-not-write'},
      });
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

  for (final type in ['A', 'AAAA', 'CNAME', 'NS']) {
    test('即使提供旧版确认、相同 ID 和快照也不覆盖已有 $type', () async {
      final record = {
        'id': 'original',
        'type': type,
        'name': 'app.example.test',
        'content': switch (type) {
          'A' => '192.0.2.1',
          'AAAA' => '2001:db8::1',
          _ => 'other.example.test',
        },
        'proxied': false,
      };
      handler = (req, body) async {
        await writeJson(req, {
          'success': true,
          'result': [record],
        });
      };
      final api = CloudflareApiService(apiToken: 'fixture', baseUrl: baseUrl);
      addTearDown(api.close);
      await expectLater(
        api.upsertDnsCnameRecord(
          zoneId: 'zone',
          hostname: 'app.example.test',
          tunnelId: 'new-tun',
          existingRecordId: 'original',
          allowOverwrite: true,
          expectedRecords: [CloudflareDnsRecord.fromJson(record)],
        ),
        throwsA(isA<CloudflareDnsConflictException>()),
      );
      expect(recorded.map((r) => r.method), ['GET']);
    });
  }

  test('deleteDnsRecord 忽略 404', () async {
    handler = (req, body) async {
      await writeJson(req, {'success': false}, statusCode: 404);
    };
    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    await api.deleteDnsRecord(zoneId: 'z1', recordId: 'missing');
    expect(recorded.single.method, 'DELETE');
  });

  test('listZones 与 listTunnels 自动翻页拉取全部结果', () async {
    handler = (req, body) async {
      final page = int.tryParse(req.uri.queryParameters['page'] ?? '1') ?? 1;
      if (req.uri.path == '/zones') {
        await writeJson(req, {
          'success': true,
          'result': [
            {
              'id': 'z-$page',
              'name': 'domain$page.com',
              'account': {'id': 'acc1'},
            },
          ],
          'result_info': {'page': page, 'total_pages': 2},
        });
        return;
      }
      if (req.uri.path == '/accounts/acc1/cfd_tunnel') {
        await writeJson(req, {
          'success': true,
          'result': [
            {'id': 'tun-$page', 'name': 'tunnel-$page', 'status': 'healthy'},
          ],
          'result_info': {'page': page, 'total_pages': 2},
        });
        return;
      }
      await writeJson(req, {'success': false}, statusCode: 404);
    };

    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    final zones = await api.listZones();
    final tunnels = await api.listTunnels('acc1');

    expect(zones.map((z) => z.id), ['z-1', 'z-2']);
    expect(tunnels.map((t) => t.id), ['tun-1', 'tun-2']);
  });

  test('createTunnel 获取 Token 失败时自动回滚删除新建 Tunnel', () async {
    handler = (req, body) async {
      if (req.method == 'POST' && req.uri.path == '/accounts/acc1/cfd_tunnel') {
        await writeJson(req, {
          'success': true,
          'result': {'id': 'tun-orphan', 'name': 'easy-tunnel-x'},
        });
        return;
      }
      if (req.method == 'GET' &&
          req.uri.path == '/accounts/acc1/cfd_tunnel/tun-orphan/token') {
        await writeJson(req, {'success': false, 'errors': []}, statusCode: 500);
        return;
      }
      if (req.method == 'GET' &&
          req.uri.path ==
              '/accounts/acc1/cfd_tunnel/tun-orphan/configurations') {
        await writeJson(req, {
          'success': true,
          'result': {
            'config': {'ingress': []},
          },
        });
        return;
      }
      if (req.method == 'DELETE' &&
          req.uri.path == '/accounts/acc1/cfd_tunnel/tun-orphan') {
        await writeJson(req, {'success': true, 'result': {}});
        return;
      }
      await writeJson(req, {'success': false}, statusCode: 404);
    };

    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    await expectLater(
      () => api.createTunnel(accountId: 'acc1', name: 'easy-tunnel-x'),
      throwsA(isA<CloudflareApiException>()),
    );
    expect(
      recorded.any(
        (r) =>
            r.method == 'DELETE' &&
            r.uri.path == '/accounts/acc1/cfd_tunnel/tun-orphan' &&
            r.uri.queryParameters['cascade'] == 'true',
      ),
      isTrue,
    );
  });

  group('创建响应丢失与完整列表核对', () {
    const tunnelName = 'easy-tunnel-device-record-operation-1';

    test('真实 POST 创建后断流，按唯一名称核对并获取 Token', () async {
      var resourceCreated = false;
      handler = (request, body) async {
        if (request.method == 'POST') {
          expect(body!['name'], tunnelName);
          resourceCreated = true;
          await dropResponse(request);
        } else if (request.uri.path == '/accounts/acc1/cfd_tunnel') {
          expect(resourceCreated, isTrue);
          await writeJson(request, {
            'success': true,
            'result': [
              {'id': 'created-tunnel', 'name': tunnelName},
            ],
            'result_info': {'total_pages': 1, 'total_count': 1},
          });
        } else if (request.uri.path.endsWith('/created-tunnel/token')) {
          await writeJson(request, {
            'success': true,
            'result': 'created-token',
          });
        } else {
          await writeJson(request, {'success': false}, statusCode: 404);
        }
      };
      final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
      addTearDown(api.close);
      final created = await api.createTunnel(
        accountId: 'acc1',
        name: tunnelName,
      );
      expect(created.id, 'created-tunnel');
      expect(created.name, tunnelName);
      expect(created.token, 'created-token');
      expect(
        recorded.where((request) => request.method == 'POST'),
        hasLength(1),
      );
      expect(
        recorded.where(
          (request) => request.method == 'PUT' || request.method == 'DELETE',
        ),
        isEmpty,
      );
    });

    test('响应丢失后读取全部页面再判断唯一名称', () async {
      handler = (request, body) async {
        if (request.method == 'POST') {
          await dropResponse(request);
        } else if (request.uri.path == '/accounts/acc1/cfd_tunnel') {
          final page = int.parse(request.uri.queryParameters['page']!);
          await writeJson(request, {
            'success': true,
            'result': [
              page == 1
                  ? {'id': 'unrelated-tunnel', 'name': 'unrelated'}
                  : {'id': 'created-tunnel', 'name': tunnelName},
            ],
            'result_info': {'total_pages': 2, 'total_count': 2},
          });
        } else if (request.uri.path.endsWith('/created-tunnel/token')) {
          await writeJson(request, {
            'success': true,
            'result': 'created-token',
          });
        } else {
          await writeJson(request, {'success': false}, statusCode: 404);
        }
      };
      final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
      addTearDown(api.close);
      final created = await api.createTunnel(
        accountId: 'acc1',
        name: tunnelName,
      );
      expect(created.id, 'created-tunnel');
      expect(
        recorded.where((request) => request.method == 'POST'),
        hasLength(1),
      );
      expect(
        recorded.where(
          (request) =>
              request.method == 'GET' &&
              request.uri.path == '/accounts/acc1/cfd_tunnel',
        ),
        hasLength(2),
      );
      expect(recorded.where((request) => request.method == 'DELETE'), isEmpty);
    });

    for (final matches in [0, 2]) {
      test('响应丢失后名称匹配数为 $matches 时保留未确认状态', () async {
        handler = (request, body) async {
          if (request.method == 'POST') {
            await dropResponse(request);
          } else {
            await writeJson(request, {
              'success': true,
              'result': [
                for (var index = 0; index < matches; index++)
                  {'id': 'matching-$index', 'name': tunnelName},
              ],
              'result_info': {'total_pages': 1, 'total_count': matches},
            });
          }
        };
        final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
        addTearDown(api.close);
        await expectLater(
          api.createTunnel(accountId: 'acc1', name: tunnelName),
          throwsA(
            isA<CloudflareCreateUnconfirmedException>()
                .having((error) => error.accountId, 'accountId', 'acc1')
                .having((error) => error.tunnelName, 'tunnelName', tunnelName),
          ),
        );
        expect(
          recorded.where((request) => request.method == 'POST'),
          hasLength(1),
        );
        expect(
          recorded.where((request) => request.uri.path.endsWith('/token')),
          isEmpty,
        );
        expect(
          recorded.where((request) => request.method == 'DELETE'),
          isEmpty,
        );
      });
    }

    test('响应丢失后列表无权限时不重放或删除', () async {
      handler = (request, body) async {
        if (request.method == 'POST') {
          await dropResponse(request);
        } else {
          await writeJson(request, {'success': false}, statusCode: 403);
        }
      };
      final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
      addTearDown(api.close);
      await expectLater(
        api.createTunnel(accountId: 'acc1', name: tunnelName),
        throwsA(isA<CloudflareCreateUnconfirmedException>()),
      );
      expect(recorded.map((request) => request.method), ['POST', 'GET']);
    });

    test('唯一匹配的 Token 仍不可读时保留未确认状态', () async {
      handler = (request, body) async {
        if (request.method == 'POST') {
          await dropResponse(request);
        } else if (request.uri.path.endsWith('/token')) {
          await writeJson(request, {'success': false}, statusCode: 403);
        } else {
          await writeJson(request, {
            'success': true,
            'result': [
              {'id': 'created-tunnel', 'name': tunnelName},
            ],
          });
        }
      };
      final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
      addTearDown(api.close);
      await expectLater(
        api.createTunnel(accountId: 'acc1', name: tunnelName),
        throwsA(isA<CloudflareCreateUnconfirmedException>()),
      );
      expect(
        recorded.where((request) => request.method == 'POST'),
        hasLength(1),
      );
      expect(recorded.where((request) => request.method == 'DELETE'), isEmpty);
    });

    test('5xx 创建结果通过只读核对恢复', () async {
      handler = (request, body) async {
        if (request.method == 'POST') {
          await writeJson(request, {'success': false}, statusCode: 502);
        } else if (request.uri.path.endsWith('/token')) {
          await writeJson(request, {
            'success': true,
            'result': 'created-token',
          });
        } else {
          await writeJson(request, {
            'success': true,
            'result': [
              {'id': 'created-tunnel', 'name': tunnelName},
            ],
          });
        }
      };
      final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
      addTearDown(api.close);
      final created = await api.createTunnel(
        accountId: 'acc1',
        name: tunnelName,
      );
      expect(created.id, 'created-tunnel');
      expect(
        recorded.where((request) => request.method == 'POST'),
        hasLength(1),
      );
    });

    for (final result in [
      null,
      {'id': ' '},
      {'id': 'wrong-id', 'name': 'wrong-operation'},
    ]) {
      test('创建响应身份无效时按本次名称核对 $result', () async {
        handler = (request, body) async {
          if (request.method == 'POST') {
            await writeJson(request, {'success': true, 'result': result});
          } else if (request.uri.path.endsWith('/token')) {
            await writeJson(request, {
              'success': true,
              'result': 'created-token',
            });
          } else {
            await writeJson(request, {
              'success': true,
              'result': [
                {'id': 'created-tunnel', 'name': tunnelName},
              ],
            });
          }
        };
        final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
        addTearDown(api.close);
        final created = await api.createTunnel(
          accountId: 'acc1',
          name: tunnelName,
        );
        expect(created.id, 'created-tunnel');
        expect(
          recorded.where((request) => request.method == 'POST'),
          hasLength(1),
        );
        expect(
          recorded.where((request) => request.method == 'DELETE'),
          isEmpty,
        );
      });
    }

    for (final status in [400, 401, 403, 404, 409, 422, 429]) {
      test('明确创建拒绝保留原 HTTP $status 异常', () async {
        handler = (request, body) async {
          await writeJson(request, {'success': false}, statusCode: status);
        };
        final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
        addTearDown(api.close);
        await expectLater(
          api.createTunnel(accountId: 'acc1', name: tunnelName),
          throwsA(
            isA<CloudflareApiException>().having(
              (error) => error.statusCode,
              'statusCode',
              status,
            ),
          ),
        );
        expect(recorded.map((request) => request.method), ['POST']);
      });
    }

    test('过期作用域丢弃创建响应并停止新的请求', () async {
      var current = true;
      handler = (request, body) async {
        current = false;
        await writeJson(request, {
          'success': true,
          'result': {
            'id': 'created-tunnel',
            'name': tunnelName,
            'token': 'created-token',
          },
        });
      };
      final api = CloudflareApiService(
        apiToken: 'api-key',
        baseUrl: baseUrl,
        isCurrent: () => current,
      );
      addTearDown(api.close);
      await expectLater(
        api.createTunnel(accountId: 'acc1', name: tunnelName),
        throwsA(isA<CloudflareCreateUnconfirmedException>()),
      );
      expect(recorded.map((request) => request.method), ['POST']);
    });

    test('未确认异常的显示信息保留固定安全原因', () {
      final error = CloudflareCreateUnconfirmedException(
        accountId: 'acc1',
        tunnelName: tunnelName,
        cause: StateError('sensitive-token'),
      );
      expect(error.toString(), isNot(contains('sensitive-token')));
      expect(error.tunnelName, tunnelName);
    });
  });

  group('完整分页结构保护', () {
    for (final result in [null, {}, 'invalid']) {
      test('列表 result 必须为数组 $result', () async {
        handler = (request, body) async {
          await writeJson(request, {'success': true, 'result': result});
        };
        final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
        addTearDown(api.close);
        await expectLater(
          api.listTunnels('acc1'),
          throwsA(isA<FormatException>()),
        );
        await expectLater(api.listZones(), throwsA(isA<FormatException>()));
      });
    }

    for (final pages in [null, -1, 0.5, '1', 51, 1e20]) {
      test('拒绝无效或超上限 total_pages $pages', () async {
        handler = (request, body) async {
          await writeJson(request, {
            'success': true,
            'result': [],
            'result_info': {'total_pages': pages},
          });
        };
        final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
        addTearDown(api.close);
        await expectLater(
          api.listTunnels('acc1'),
          throwsA(isA<FormatException>()),
        );
        expect(recorded, hasLength(1));
      });
    }

    test('空列表允许缺少分页字段或明确零页', () async {
      handler = (request, body) async {
        await writeJson(request, {
          'success': true,
          'result': [],
          if (request.uri.path == '/zones')
            'result_info': {'total_pages': 0, 'total_count': 0},
        });
      };
      final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
      addTearDown(api.close);
      expect(await api.listZones(), isEmpty);
      expect(await api.listTunnels('acc1'), isEmpty);
    });

    test('非空列表不接受零页或计数不一致', () async {
      handler = (request, body) async {
        await writeJson(request, {
          'success': true,
          'result': [
            {'id': 'tunnel-a', 'name': 'a'},
          ],
          'result_info': {'total_pages': 0, 'total_count': 1},
        });
      };
      final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
      addTearDown(api.close);
      await expectLater(
        api.listTunnels('acc1'),
        throwsA(isA<FormatException>()),
      );
      handler = (request, body) async {
        await writeJson(request, {
          'success': true,
          'result': [],
          'result_info': {'total_pages': 1, 'total_count': 1},
        });
      };
      await expectLater(
        api.listTunnels('acc1'),
        throwsA(isA<FormatException>()),
      );
    });

    test('分页超出五十页时保留不完整列表错误', () async {
      handler = (request, body) async {
        final page = int.parse(request.uri.queryParameters['page']!);
        await writeJson(request, {
          'success': true,
          'result': [
            for (var index = 0; index < 50; index++)
              {'id': 'tunnel-$page-$index', 'name': 'name-$page-$index'},
          ],
        });
      };
      final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
      addTearDown(api.close);
      await expectLater(
        api.listTunnels('acc1'),
        throwsA(isA<FormatException>()),
      );
      expect(recorded, hasLength(50));
    });
  });

  group('取 Token 失败的清理确认', () {
    for (final config in [null, {}]) {
      test('配置为空（$config）视为可确认的空白配置并自动回滚删除', () async {
        handler = (request, body) async {
          if (request.method == 'POST') {
            await writeJson(request, {
              'success': true,
              'result': {'id': 'new-tunnel', 'name': 'new'},
            });
          } else if (request.uri.path.endsWith('/token')) {
            await writeJson(request, {'success': false}, statusCode: 500);
          } else if (request.method == 'DELETE') {
            await writeJson(request, {'success': true, 'result': {}});
          } else {
            await writeJson(request, {
              'success': true,
              'result': {'config': config},
            });
          }
        };
        final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
        addTearDown(api.close);
        await expectLater(
          api.createTunnel(accountId: 'acc1', name: 'new'),
          throwsA(isA<CloudflareApiException>()),
        );
        expect(
          recorded.where((request) => request.method == 'DELETE'),
          hasLength(1),
        );
      });
    }

    for (final config in [
      {'ingress': {}},
      {
        'ingress': [
          {'path': '/private', 'service': 'http_status:404'},
        ],
      },
    ]) {
      test('未确认的配置或路径规则保留新资源 $config', () async {
        handler = (request, body) async {
          if (request.method == 'POST') {
            await writeJson(request, {
              'success': true,
              'result': {'id': 'new-tunnel', 'name': 'new'},
            });
          } else if (request.uri.path.endsWith('/token')) {
            await writeJson(request, {'success': false}, statusCode: 500);
          } else if (request.method == 'DELETE') {
            await writeJson(request, {'success': true, 'result': {}});
          } else {
            await writeJson(request, {
              'success': true,
              'result': {'config': config},
            });
          }
        };
        final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
        addTearDown(api.close);
        await expectLater(
          api.createTunnel(accountId: 'acc1', name: 'new'),
          throwsA(isA<CloudflareOrphanTunnelException>()),
        );
        expect(
          recorded.where((request) => request.method == 'DELETE'),
          isEmpty,
        );
      });
    }
  });

  test(
    'bindTunnelRoute 在 replaceAll=false 保留 originRequest 与自定义 catch-all',
    () async {
      Map<String, dynamic>? putPayload;
      handler = (req, body) async {
        if (req.method == 'GET') {
          await writeJson(req, {
            'success': true,
            'result': {
              'config': {
                'ingress': [
                  {
                    'hostname': 'app.example.com',
                    'service': 'http://localhost:3000',
                    'originRequest': {'noTLSVerify': true},
                  },
                  {'service': 'http_status:503'},
                ],
              },
            },
          });
          return;
        }
        if (req.method == 'PUT') {
          putPayload = body;
          await writeJson(req, {'success': true, 'result': {}});
        }
      };

      final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
      await api.bindTunnelRoute(
        accountId: 'acc1',
        tunnelId: 'tun-1',
        hostname: 'app.example.com',
        localPort: 4000,
        replaceAll: false,
      );

      final ingress = (putPayload!['config'] as Map)['ingress'] as List;
      expect(ingress.length, 2);
      expect(ingress[0]['service'], 'http://localhost:4000');
      expect((ingress[0]['originRequest'] as Map)['noTLSVerify'], isTrue);
      expect(ingress[1]['service'], 'http_status:503');
    },
  );

  for (final status in [400, 409]) {
    test('最后一次读取后出现并发记录，POST 返回 $status 时只读回冲突详情', () async {
      var concurrentWrite = false;
      handler = (req, body) async {
        if (req.method == 'POST') {
          concurrentWrite = true;
          await writeJson(req, {
            'success': false,
            'errors': [
              if (status == 400) {'code': 81053, 'message': 'private detail'},
            ],
          }, statusCode: status);
          return;
        }
        await writeJson(req, {
          'success': true,
          'result': [
            if (concurrentWrite)
              {
                'id': 'external',
                'type': 'CNAME',
                'name': 'app.example.test',
                'content': 'other.example.test',
                'proxied': true,
              },
          ],
        });
      };
      final api = CloudflareApiService(apiToken: 'fixture', baseUrl: baseUrl);
      addTearDown(api.close);
      await expectLater(
        api.writeTunnelDns(
          zoneId: 'zone',
          hostname: 'app.example.test',
          tunnelId: 'remote',
          allowOverwrite: false,
          expectedRecords: const [],
        ),
        throwsA(
          isA<CloudflareDnsConflictException>().having(
            (e) => e.conflictingRecords.single.id,
            'remote record',
            'external',
          ),
        ),
      );
      expect(recorded.map((r) => r.method), ['GET', 'POST', 'GET']);
    });
  }

  test('同一隧道只读复用已代理 CNAME，不改动未代理记录或自动分配的同名记录', () async {
    var proxied = true;
    handler = (req, body) async {
      await writeJson(req, {
        'success': true,
        'result': [
          {
            'id': 'original',
            'type': 'CNAME',
            'name': 'web.example.com',
            'content': 'my-tun.cfargotunnel.com',
            'proxied': proxied,
            'comment': 'keep',
          },
        ],
      });
    };
    final api = CloudflareApiService(apiToken: 'fixture', baseUrl: baseUrl);
    addTearDown(api.close);
    Future<String> write({bool createOnly = false}) => api.writeTunnelDns(
      zoneId: 'z1',
      hostname: 'web.example.com',
      tunnelId: 'my-tun',
      allowOverwrite: false,
      createOnly: createOnly,
    );
    expect(await write(), 'original');
    await expectLater(
      write(createOnly: true),
      throwsA(isA<CloudflareDnsConflictException>()),
    );
    proxied = false;
    await expectLater(write(), throwsA(isA<CloudflareDnsConflictException>()));
    expect(recorded.map((r) => r.method), ['GET', 'GET', 'GET']);
  });

  for (final changed in [true, false]) {
    test('按域名清理前逐条重新读取 DNS，列表返回后目标已变化=$changed', () async {
      const record = {
        'id': 'dns-shared',
        'type': 'CNAME',
        'name': 'web.example.com',
        'content': 'my-tun.cfargotunnel.com',
        'proxied': true,
      };
      handler = (req, body) async {
        final listing = req.uri.path == '/zones/z1/dns_records';
        await writeJson(req, {
          'success': true,
          'result': listing
              ? [record]
              : {...record, if (changed) 'content': 'other.cfargotunnel.com'},
        });
      };
      final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
      addTearDown(api.close);
      final count = await api.deleteDnsRecordsIfTargetsTunnelByHost(
        zoneId: 'z1',
        hostname: 'web.example.com',
        expectedTunnelId: 'my-tun',
      );
      expect(count, changed ? 0 : 1);
      expect(recorded.map((request) => request.method), [
        'GET',
        'GET',
        if (!changed) 'DELETE',
      ]);
      expect(recorded[1].uri.path, '/zones/z1/dns_records/dns-shared');
    });
  }

  test('deleteDnsRecordIfTargetsTunnel 仅在记录仍归属当前 Tunnel 时删除', () async {
    var recordContent = 'other-device-tun.cfargotunnel.com';
    var deleteCalls = 0;
    handler = (req, body) async {
      if (req.method == 'GET' &&
          req.uri.path == '/zones/z1/dns_records/dns-shared') {
        await writeJson(req, {
          'success': true,
          'result': {
            'id': 'dns-shared',
            'type': 'CNAME',
            'name': 'web.example.com',
            'content': recordContent,
            'proxied': true,
          },
        });
        return;
      }
      if (req.method == 'DELETE' &&
          req.uri.path == '/zones/z1/dns_records/dns-shared') {
        deleteCalls += 1;
        await writeJson(req, {
          'success': true,
          'result': {'id': 'dns-shared'},
        });
        return;
      }
      await writeJson(req, {'success': false}, statusCode: 404);
    };

    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);

    // 已被其他设备覆盖指向另一个 Tunnel：安全跳过
    final skipped = await api.deleteDnsRecordIfTargetsTunnel(
      zoneId: 'z1',
      recordId: 'dns-shared',
      expectedTunnelId: 'my-tun',
      expectedHostname: 'web.example.com',
    );
    expect(skipped, isFalse);
    expect(deleteCalls, 0);

    // 确认仍指向当前 Tunnel：允许删除
    recordContent = 'my-tun.cfargotunnel.com';
    final deleted = await api.deleteDnsRecordIfTargetsTunnel(
      zoneId: 'z1',
      recordId: 'dns-shared',
      expectedTunnelId: 'my-tun',
      expectedHostname: 'web.example.com',
    );
    expect(deleted, isTrue);
    expect(deleteCalls, 1);
  });

  test('旧版待恢复任务遇到现有 CNAME 时只核对，不能写回旧快照', () async {
    var currentContent = 'new-tun.cfargotunnel.com';
    Map<String, dynamic>? putBody;
    handler = (req, body) async {
      if (req.method == 'GET' && req.uri.path == '/zones/z1/dns_records') {
        await writeJson(req, {
          'success': true,
          'result': [
            {
              'id': 'rec-cname',
              'type': 'CNAME',
              'name': 'app.example.com',
              'content': currentContent,
              'proxied': true,
              'ttl': 1,
              ...?putBody,
            },
          ],
        });
        return;
      }
      if (req.method == 'GET' &&
          req.uri.path == '/zones/z1/dns_records/rec-cname') {
        await writeJson(req, {
          'success': true,
          'result': {
            'id': 'rec-cname',
            'type': 'CNAME',
            'name': 'app.example.com',
            'content': currentContent,
            'proxied': true,
          },
        });
        return;
      }
      if (req.method == 'PUT' &&
          req.uri.path == '/zones/z1/dns_records/rec-cname') {
        putBody = body;
        await writeJson(req, {
          'success': true,
          'result': {'id': 'rec-cname'},
        });
        return;
      }
      await writeJson(req, {'success': false}, statusCode: 404);
    };

    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    const prev = [
      CloudflareDnsRecord(
        id: 'rec-cname',
        type: 'CNAME',
        name: 'app.example.com',
        content: 'old-origin.example.net',
        proxied: false,
        ttl: 120,
        attributes: {
          'comment': 'keep original',
          'tags': ['owner:original'],
        },
      ),
    ];

    final ok = await api.restoreOverwrittenDnsRecords(
      zoneId: 'z1',
      hostname: 'app.example.com',
      expectedTunnelId: 'new-tun',
      writtenRecordId: 'rec-cname',
      previousRecords: prev,
    );
    expect(ok, isFalse);
    expect(putBody, isNull);
    expect(recorded.map((r) => r.method), ['GET']);

    // 已被外部修改为其他目标：不再覆盖并返回 false
    putBody = null;
    currentContent = 'third-party.example.org';
    final skipped = await api.restoreOverwrittenDnsRecords(
      zoneId: 'z1',
      hostname: 'app.example.com',
      expectedTunnelId: 'new-tun',
      writtenRecordId: 'rec-cname',
      previousRecords: prev,
    );
    expect(skipped, isFalse);
    expect(putBody, isNull);
  });

  test('旧版待恢复任务不能删除当前 CNAME 并替换为原 A 记录', () async {
    var deletedCname = false;
    Map<String, dynamic>? createdA;
    handler = (req, body) async {
      if (req.method == 'GET' && req.uri.path == '/zones/z1/dns_records') {
        await writeJson(req, {
          'success': true,
          'result': deletedCname
              ? [
                  if (createdA != null) {'id': 'rec-a-restored', ...?createdA},
                ]
              : [
                  {
                    'id': 'rec-new-cname',
                    'type': 'CNAME',
                    'name': 'api.example.com',
                    'content': 'new-tun.cfargotunnel.com',
                    'proxied': true,
                    'ttl': 1,
                  },
                ],
        });
        return;
      }
      if (req.method == 'GET' &&
          req.uri.path == '/zones/z1/dns_records/rec-new-cname') {
        await writeJson(req, {
          'success': true,
          'result': {
            'id': 'rec-new-cname',
            'type': 'CNAME',
            'name': 'api.example.com',
            'content': 'new-tun.cfargotunnel.com',
            'proxied': true,
          },
        });
        return;
      }
      if (req.method == 'DELETE' &&
          req.uri.path == '/zones/z1/dns_records/rec-new-cname') {
        deletedCname = true;
        await writeJson(req, {
          'success': true,
          'result': {'id': 'rec-new-cname'},
        });
        return;
      }
      if (req.method == 'POST' && req.uri.path == '/zones/z1/dns_records') {
        createdA = body;
        await writeJson(req, {
          'success': true,
          'result': {'id': 'rec-a-restored'},
        });
        return;
      }
      await writeJson(req, {'success': false}, statusCode: 404);
    };

    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    final ok = await api.restoreOverwrittenDnsRecords(
      zoneId: 'z1',
      hostname: 'api.example.com',
      expectedTunnelId: 'new-tun',
      writtenRecordId: 'rec-new-cname',
      previousRecords: const [
        CloudflareDnsRecord(
          id: 'rec-a-old',
          type: 'A',
          name: 'api.example.com',
          content: '203.0.113.10',
          proxied: false,
        ),
      ],
    );
    expect(ok, isFalse);
    expect(deletedCname, isFalse);
    expect(createdA, isNull);
    expect(recorded.map((r) => r.method), ['GET']);
  });

  group('12d8833 Ingress 规则保留', () {
    const prod = 'prod.example.com';
    const prodRoute = {'hostname': prod, 'service': 'http://localhost:3000'};
    const wildcard = {
      'hostname': '*.example.com',
      'service': 'http://localhost:9000',
    };
    const fallback = {'service': 'http_status:404'};
    late CloudflareApiService api;
    late Map<String, dynamic> config;

    setUp(() {
      api = CloudflareApiService(apiToken: 'test', baseUrl: baseUrl);
      addTearDown(api.close);
      handler = (req, body) async {
        if (req.method == 'PUT') {
          config = body!['config'] as Map<String, dynamic>;
        }
        await writeJson(req, {
          'success': true,
          'result': {'config': config},
        });
      };
    });

    test('新增精确域名位于匹配通配符前并保留其他规则与配置', () async {
      const unrelatedBefore = {
        'hostname': 'before.example.net',
        'service': 'http://localhost:5000',
      };
      const unrelatedAfter = {
        'hostname': 'after.example.net',
        'service': 'http://localhost:6000',
      };
      config = {
        'originRequest': {'connectTimeout': 15},
        'ingress': [unrelatedBefore, wildcard, unrelatedAfter, fallback],
      };

      await api.bindTunnelRoute(
        accountId: 'acc1',
        tunnelId: 't1',
        hostname: 'Prod.Example.com',
        localPort: 8080,
        rejectExistingHostname: true,
      );

      expect(config['ingress'], [
        unrelatedBefore,
        {'hostname': prod, 'service': 'http://localhost:8080'},
        wildcard,
        unrelatedAfter,
        fallback,
      ]);
      expect(config['originRequest'], {'connectTimeout': 15});
    });

    test('改域名时移到目标通配符前并保留旧域名路径规则', () async {
      const oldPath = {
        'hostname': 'old.example.net',
        'path': '^/api/',
        'service': 'http://localhost:7000',
      };
      const oldDefault = {
        'hostname': 'old.example.net',
        'service': 'http://localhost:3000',
        'originRequest': {'noTLSVerify': true},
      };
      config = {
        'ingress': [wildcard, oldPath, oldDefault, fallback],
      };

      await api.bindTunnelRoute(
        accountId: 'acc1',
        tunnelId: 't1',
        hostname: prod,
        previousHostname: 'old.example.net',
        localPort: 8080,
        expectedLocalPort: 3000,
      );

      expect(config['ingress'], [
        {...oldDefault, 'hostname': prod, 'service': 'http://localhost:8080'},
        wildcard,
        oldPath,
        fallback,
      ]);
    });

    test('新增更具体通配符位于覆盖它的宽通配符前', () async {
      const unrelated = {
        'hostname': '*.example.net',
        'service': 'http://localhost:7000',
      };
      config = {
        'ingress': [unrelated, wildcard, fallback],
      };

      await api.bindTunnelRoute(
        accountId: 'acc1',
        tunnelId: 't1',
        hostname: '*.svc.example.com',
        localPort: 8080,
      );

      expect(config['ingress'], [
        unrelated,
        {'hostname': '*.svc.example.com', 'service': 'http://localhost:8080'},
        wildcard,
        fallback,
      ]);
    });

    test('调整默认路由时保留通配符前的同域名路径优先级', () async {
      const pathRoute = {
        'hostname': prod,
        'path': '^/api/',
        'service': 'http://localhost:7000',
      };
      config = {
        'ingress': [pathRoute, wildcard, prodRoute, fallback],
      };

      await api.bindTunnelRoute(
        accountId: 'acc1',
        tunnelId: 't1',
        hostname: prod,
        localPort: 8080,
        expectedLocalPort: 3000,
      );

      expect(config['ingress'], [
        pathRoute,
        {'hostname': prod, 'service': 'http://localhost:8080'},
        wildcard,
        fallback,
      ]);
    });

    test('越过同域名路径才能解除通配符遮蔽时拒绝写入', () async {
      const pathRoute = {
        'hostname': prod,
        'path': '^/api/',
        'service': 'http://localhost:7000',
      };
      final original = [wildcard, pathRoute, prodRoute, fallback];
      config = {'ingress': original};

      await expectLater(
        api.bindTunnelRoute(
          accountId: 'acc1',
          tunnelId: 't1',
          hostname: prod,
          localPort: 8080,
          expectedLocalPort: 3000,
        ),
        throwsA(
          isA<Exception>().having(
            (error) => error.toString(),
            'message',
            contains('路径规则'),
          ),
        ),
      );

      expect(recorded.where((request) => request.method == 'PUT'), isEmpty);
      expect(config['ingress'], original);
    });

    for (final pathHostname in ['*.example.com', null]) {
      test('新增精确域名保留纯路径规则 hostname=$pathHostname', () async {
        final pathRoute = {
          'hostname': ?pathHostname,
          'path': '^/api/',
          'service': 'http://localhost:7000',
        };
        config = {
          'ingress': [pathRoute, fallback],
        };

        await api.bindTunnelRoute(
          accountId: 'acc1',
          tunnelId: 't1',
          hostname: prod,
          localPort: 8080,
        );

        expect(config['ingress'], [
          pathRoute,
          {'hostname': prod, 'service': 'http://localhost:8080'},
          fallback,
        ]);
      });
    }

    test('新增精确域名保留通配符前的路径规则优先级', () async {
      const wildcardPath = {
        'hostname': '*.example.com',
        'path': '^/admin/',
        'service': 'http://localhost:7000',
        'originRequest': {
          'access': {'required': true},
        },
      };
      final original = [wildcardPath, wildcard, fallback];
      config = {'ingress': original};

      await api.bindTunnelRoute(
        accountId: 'acc1',
        tunnelId: 't1',
        hostname: prod,
        localPort: 8080,
        rejectExistingHostname: true,
      );

      expect(config['ingress'], [
        wildcardPath,
        {'hostname': prod, 'service': 'http://localhost:8080'},
        wildcard,
        fallback,
      ]);
    });

    test('解除遮蔽需要跨越通配符路径权限规则时拒绝写入', () async {
      const wildcardPath = {
        'hostname': '*.example.com',
        'path': '^/admin/',
        'service': 'http://localhost:7000',
        'originRequest': {
          'access': {'required': true},
        },
      };
      final original = [wildcard, wildcardPath, fallback];
      config = {'ingress': original};

      await expectLater(
        api.bindTunnelRoute(
          accountId: 'acc1',
          tunnelId: 't1',
          hostname: prod,
          localPort: 8080,
        ),
        throwsException,
      );

      expect(config['ingress'], original);
      expect(recorded.where((request) => request.method == 'PUT'), isEmpty);
    });

    test('新增更具体通配符不越过其子域名路径规则', () async {
      for (final hostname in [
        'prod.svc.example.com',
        '*.deep.svc.example.com',
      ]) {
        final pathRoute = {
          'hostname': hostname,
          'path': '^/api/',
          'service': 'http://localhost:7000',
        };
        final original = [wildcard, pathRoute, fallback];
        config = {'ingress': original};

        await expectLater(
          api.bindTunnelRoute(
            accountId: 'acc1',
            tunnelId: 't1',
            hostname: '*.svc.example.com',
            localPort: 8080,
          ),
          throwsException,
        );

        expect(config['ingress'], original);
      }
      expect(recorded.where((request) => request.method == 'PUT'), isEmpty);
    });

    test('通配符不匹配根域名或无关后缀时不改变其优先级', () async {
      for (final hostname in [
        'example.com',
        'notexample.com',
        'prod.example.net',
      ]) {
        config = {
          'ingress': [wildcard, fallback],
        };

        await api.bindTunnelRoute(
          accountId: 'acc1',
          tunnelId: 't1',
          hostname: hostname,
          localPort: 8080,
        );

        expect(config['ingress'], [
          wildcard,
          {'hostname': hostname, 'service': 'http://localhost:8080'},
          fallback,
        ]);
      }
    });

    test('星号兜底保留为最后规则且精确域名先于它', () async {
      const starFallback = {'hostname': '*', 'service': 'http_status:503'};
      config = {
        'ingress': [starFallback],
      };

      await api.bindTunnelRoute(
        accountId: 'acc1',
        tunnelId: 't1',
        hostname: prod,
        localPort: 8080,
      );

      expect(config['ingress'], [
        {'hostname': prod, 'service': 'http://localhost:8080'},
        starFallback,
      ]);
    });

    test('移动到通配符前的改域名路由可回滚并保留并发新增规则', () async {
      const oldDefault = {
        'hostname': 'old.example.net',
        'service': 'http://localhost:3000',
      };
      const unrelated = {
        'hostname': 'keep.example.net',
        'service': 'http://localhost:5000',
      };
      const concurrent = {
        'hostname': 'concurrent.example.net',
        'service': 'http://localhost:6000',
      };
      config = {
        'ingress': [wildcard, unrelated, oldDefault, fallback],
      };
      late Map<String, dynamic> previous;
      late Map<String, dynamic> written;

      await api.bindTunnelRoute(
        accountId: 'acc1',
        tunnelId: 't1',
        hostname: prod,
        previousHostname: 'old.example.net',
        localPort: 8080,
        expectedLocalPort: 3000,
        onBeforeWrite: (before, after) {
          previous = before;
          written = after;
        },
      );
      expect((config['ingress'] as List).first['hostname'], prod);
      final currentIngress = config['ingress'] as List;
      currentIngress.insert(0, concurrent);

      expect(
        await api.restoreTunnelRouteChange(
          accountId: 'acc1',
          tunnelId: 't1',
          hostnames: {'old.example.net', prod},
          previousConfiguration: previous,
          writtenConfiguration: written,
        ),
        isTrue,
      );
      expect(config['ingress'], [
        concurrent,
        wildcard,
        unrelated,
        oldDefault,
        fallback,
      ]);
    });

    test('改端口不得合并同名域名的路径规则，无法确定归属时可拒绝写入', () async {
      const pathRoute = {
        'hostname': prod,
        'path': '^/api/',
        'service': 'http://localhost:7000',
      };
      config = {
        'ingress': [pathRoute, prodRoute, fallback],
      };
      try {
        await api.bindTunnelRoute(
          accountId: 'acc1',
          tunnelId: 't1',
          hostname: prod,
          localPort: 8080,
        );
      } on Exception {
        expect(recorded.where((r) => r.method == 'PUT'), isEmpty);
        expect(config['ingress'], [pathRoute, prodRoute, fallback]);
        return;
      }
      expect(config['ingress'], [
        pathRoute,
        {'hostname': prod, 'service': 'http://localhost:8080'},
        fallback,
      ]);
    });

    test('保存失败恢复旧规则时仍须保持精确域名先于通配符', () async {
      config = {
        'ingress': [prodRoute, wildcard, fallback],
      };
      late Map<String, dynamic> before;
      late Map<String, dynamic> written;
      await api.bindTunnelRoute(
        accountId: 'acc1',
        tunnelId: 't1',
        hostname: prod,
        localPort: 8080,
        onBeforeWrite: (old, next) {
          before = old;
          written = next;
        },
      );
      final ok = await api.restoreTunnelRouteChange(
        accountId: 'acc1',
        tunnelId: 't1',
        hostnames: {prod},
        previousConfiguration: before,
        writtenConfiguration: written,
      );
      expect(ok, isTrue);
      expect(config['ingress'], [prodRoute, wildcard, fallback]);
    });

    test('多个默认规则或仅有路径规则时拒绝不明确的端口修改', () async {
      const pathRoute = {
        'hostname': prod,
        'path': '^/api/',
        'service': 'http://localhost:7000',
      };
      for (final ingress in [
        [
          prodRoute,
          {'hostname': prod, 'service': 'http://localhost:4000'},
          fallback,
        ],
        [pathRoute, fallback],
      ]) {
        config = {'ingress': ingress};
        await expectLater(
          api.bindTunnelRoute(
            accountId: 'acc1',
            tunnelId: 't1',
            hostname: prod,
            localPort: 8080,
          ),
          throwsException,
        );
        expect(config['ingress'], ingress);
      }
      expect(recorded.where((request) => request.method == 'PUT'), isEmpty);
    });

    test('默认服务已被其他设备修改时按旧端口校验并拒绝写入', () async {
      config = {
        'ingress': [prodRoute, wildcard, fallback],
      };
      await expectLater(
        api.bindTunnelRoute(
          accountId: 'acc1',
          tunnelId: 't1',
          hostname: prod,
          localPort: 8080,
          expectedLocalPort: 4000,
        ),
        throwsException,
      );
      expect(recorded.where((request) => request.method == 'PUT'), isEmpty);
      expect(config['ingress'], [prodRoute, wildcard, fallback]);
    });

    test('改域名只原位修改默认规则并保留原域名的路径规则', () async {
      const pathRoute = {
        'hostname': prod,
        'path': '^/api/',
        'service': 'http://localhost:7000',
      };
      const defaultRoute = {
        ...prodRoute,
        'originRequest': {'noTLSVerify': true},
      };
      config = {
        'ingress': [pathRoute, defaultRoute, wildcard, fallback],
      };
      await api.bindTunnelRoute(
        accountId: 'acc1',
        tunnelId: 't1',
        hostname: 'new.example.com',
        previousHostname: prod,
        localPort: 8080,
        expectedLocalPort: 3000,
      );
      expect(config['ingress'], [
        pathRoute,
        {
          ...defaultRoute,
          'hostname': 'new.example.com',
          'service': 'http://localhost:8080',
        },
        wildcard,
        fallback,
      ]);
    });

    test('目标新域名已有路径规则时拒绝覆盖', () async {
      const existingTarget = {
        'hostname': 'new.example.com',
        'path': '^/api/',
        'service': 'http://localhost:7000',
      };
      config = {
        'ingress': [prodRoute, existingTarget, fallback],
      };
      await expectLater(
        api.bindTunnelRoute(
          accountId: 'acc1',
          tunnelId: 't1',
          hostname: 'new.example.com',
          previousHostname: prod,
          localPort: 8080,
          expectedLocalPort: 3000,
        ),
        throwsException,
      );
      expect(recorded.where((request) => request.method == 'PUT'), isEmpty);
      expect(config['ingress'], [prodRoute, existingTarget, fallback]);
    });

    test('回滚旧版本移动的规则时恢复原顺序并保留并发新增域名', () async {
      const modifiedRoute = {
        'hostname': prod,
        'service': 'http://localhost:8080',
      };
      const concurrentRoute = {
        'hostname': 'other.example.net',
        'service': 'http://localhost:5000',
      };
      final previous = {
        'ingress': [prodRoute, wildcard, fallback],
      };
      final written = {
        'ingress': [wildcard, modifiedRoute, fallback],
      };
      config = {
        'ingress': [wildcard, modifiedRoute, concurrentRoute, fallback],
      };

      expect(
        await api.restoreTunnelRouteChange(
          accountId: 'acc1',
          tunnelId: 't1',
          hostnames: {prod},
          previousConfiguration: previous,
          writtenConfiguration: written,
        ),
        isTrue,
      );
      expect(config['ingress'], [
        prodRoute,
        wildcard,
        concurrentRoute,
        fallback,
      ]);
    });

    test('规则内容已恢复但顺序改变时仍恢复精确域名原优先级', () async {
      const modifiedRoute = {
        'hostname': prod,
        'service': 'http://localhost:8080',
      };
      final previous = {
        'ingress': [prodRoute, wildcard, fallback],
      };
      final written = {
        'ingress': [wildcard, modifiedRoute, fallback],
      };
      config = {
        'ingress': [wildcard, prodRoute, fallback],
      };
      expect(
        await api.restoreTunnelRouteChange(
          accountId: 'acc1',
          tunnelId: 't1',
          hostnames: {prod},
          previousConfiguration: previous,
          writtenConfiguration: written,
        ),
        isTrue,
      );
      expect(config['ingress'], [prodRoute, wildcard, fallback]);
    });

    test('回滚默认规则时保留原路径规则与并发插入规则之间的次序', () async {
      const pathRoute = {
        'hostname': prod,
        'path': '^/api/',
        'service': 'http://localhost:7000',
      };
      const modifiedRoute = {
        'hostname': prod,
        'service': 'http://localhost:8080',
      };
      const concurrentRoute = {
        'hostname': 'other.example.net',
        'service': 'http://localhost:5000',
      };
      final previous = {
        'ingress': [pathRoute, prodRoute, wildcard, fallback],
      };
      final written = {
        'ingress': [pathRoute, modifiedRoute, wildcard, fallback],
      };
      config = {
        'ingress': [
          pathRoute,
          concurrentRoute,
          modifiedRoute,
          wildcard,
          fallback,
        ],
      };
      expect(
        await api.restoreTunnelRouteChange(
          accountId: 'acc1',
          tunnelId: 't1',
          hostnames: {prod},
          previousConfiguration: previous,
          writtenConfiguration: written,
        ),
        isTrue,
      );
      expect(config['ingress'], [
        pathRoute,
        concurrentRoute,
        prodRoute,
        wildcard,
        fallback,
      ]);
    });

    test('未修改的相邻规则被删除时回滚无法确认原顺序且不发 PUT', () async {
      const modifiedRoute = {
        'hostname': prod,
        'service': 'http://localhost:8080',
      };
      final previous = {
        'ingress': [prodRoute, wildcard, fallback],
      };
      final written = {
        'ingress': [modifiedRoute, wildcard, fallback],
      };
      config = {
        'ingress': [modifiedRoute, fallback],
      };
      expect(
        await api.restoreTunnelRouteChange(
          accountId: 'acc1',
          tunnelId: 't1',
          hostnames: {prod},
          previousConfiguration: previous,
          writtenConfiguration: written,
        ),
        isFalse,
      );
      expect(recorded.where((request) => request.method == 'PUT'), isEmpty);
      expect(config['ingress'], [modifiedRoute, fallback]);
    });

    test('回滚保留精确域名与并发新增通配符的当前优先级', () async {
      const modifiedRoute = {
        'hostname': prod,
        'service': 'http://localhost:8080',
      };
      const newWildcard = {
        'hostname': '*.example.com',
        'path': '^/api/',
        'service': 'http://localhost:7000',
      };
      final previous = {
        'ingress': [prodRoute, wildcard, fallback],
      };
      final written = {
        'ingress': [modifiedRoute, wildcard, fallback],
      };
      config = {
        'ingress': [modifiedRoute, newWildcard, wildcard, fallback],
      };

      expect(
        await api.restoreTunnelRouteChange(
          accountId: 'acc1',
          tunnelId: 't1',
          hostnames: {prod},
          previousConfiguration: previous,
          writtenConfiguration: written,
        ),
        isTrue,
      );
      expect(config['ingress'], [prodRoute, newWildcard, wildcard, fallback]);
    });

    test('恢复旧顺序需越过并发新增通配符时返回 false 且不发 PUT', () async {
      const modifiedRoute = {
        'hostname': prod,
        'service': 'http://localhost:8080',
      };
      const newWildcard = {
        'hostname': '*.example.com',
        'path': '^/api/',
        'service': 'http://localhost:7000',
      };
      final previous = {
        'ingress': [prodRoute, wildcard, fallback],
      };
      final written = {
        'ingress': [wildcard, modifiedRoute, fallback],
      };
      config = {
        'ingress': [wildcard, newWildcard, modifiedRoute, fallback],
      };

      expect(
        await api.restoreTunnelRouteChange(
          accountId: 'acc1',
          tunnelId: 't1',
          hostnames: {prod},
          previousConfiguration: previous,
          writtenConfiguration: written,
        ),
        isFalse,
      );
      expect(recorded.where((request) => request.method == 'PUT'), isEmpty);
      expect(config['ingress'], [
        wildcard,
        newWildcard,
        modifiedRoute,
        fallback,
      ]);
    });
  });

  test('复用已有同名 Ingress 在写入前拒绝覆盖', () async {
    handler = (req, body) async {
      await writeJson(req, {
        'success': true,
        'result': {
          'config': {
            'ingress': [
              {
                'hostname': 'prod.example.com',
                'service': 'http://localhost:3000',
              },
              {'service': 'http_status:404'},
            ],
          },
        },
      });
    };
    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    addTearDown(api.close);

    await expectLater(
      api.bindTunnelRoute(
        accountId: 'acc1',
        tunnelId: 'tun-1',
        hostname: 'prod.example.com',
        localPort: 8080,
        rejectExistingHostname: true,
      ),
      throwsException,
    );

    expect(recorded.every((request) => request.method == 'GET'), isTrue);
  });

  test('Ingress 回滚保留并发添加的其他域名并恢复完整原规则', () async {
    Map<String, dynamic> configuration = {
      'originRequest': {'connectTimeout': 10},
      'ingress': [
        {
          'hostname': 'prod.example.com',
          'service': 'http://localhost:3000',
          'originRequest': {'httpHostHeader': 'original.example.com'},
        },
        {'service': 'http_status:404'},
      ],
    };
    handler = (req, body) async {
      if (req.method == 'GET') {
        await writeJson(req, {
          'success': true,
          'result': {'config': configuration},
        });
      } else {
        configuration = body!['config'] as Map<String, dynamic>;
        await writeJson(req, {'success': true, 'result': {}});
      }
    };
    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    addTearDown(api.close);
    late Map<String, dynamic> previous;
    late Map<String, dynamic> written;
    await api.bindTunnelRoute(
      accountId: 'acc1',
      tunnelId: 'tun-1',
      hostname: 'prod.example.com',
      localPort: 8080,
      onBeforeWrite: (before, after) {
        previous = before;
        written = after;
      },
    );
    (configuration['ingress'] as List).insert(1, {
      'hostname': 'other.example.com',
      'service': 'http://localhost:9000',
    });

    final restored = await api.restoreTunnelRouteChange(
      accountId: 'acc1',
      tunnelId: 'tun-1',
      hostnames: {'prod.example.com'},
      previousConfiguration: previous,
      writtenConfiguration: written,
    );

    expect(restored, isTrue);
    final rules = (configuration['ingress'] as List).whereType<Map>();
    final prod = rules.singleWhere(
      (rule) => rule['hostname'] == 'prod.example.com',
    );
    expect(prod['service'], 'http://localhost:3000');
    expect(prod['originRequest'], {'httpHostHeader': 'original.example.com'});
    expect(
      rules.any((rule) => rule['hostname'] == 'other.example.com'),
      isTrue,
    );
    expect(configuration['originRequest'], {'connectTimeout': 10});
  });

  test('Ingress 被其他设备修改后回滚保留其当前规则', () async {
    Map<String, dynamic> configuration = {
      'ingress': [
        {'hostname': 'prod.example.com', 'service': 'http://localhost:3000'},
        {'service': 'http_status:404'},
      ],
    };
    handler = (req, body) async {
      if (req.method == 'GET') {
        await writeJson(req, {
          'success': true,
          'result': {'config': configuration},
        });
      } else {
        configuration = body!['config'] as Map<String, dynamic>;
        await writeJson(req, {'success': true, 'result': {}});
      }
    };
    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    addTearDown(api.close);
    late Map<String, dynamic> previous;
    late Map<String, dynamic> written;
    await api.bindTunnelRoute(
      accountId: 'acc1',
      tunnelId: 'tun-1',
      hostname: 'prod.example.com',
      localPort: 8080,
      onBeforeWrite: (before, after) {
        previous = before;
        written = after;
      },
    );
    (configuration['ingress'] as List).first['service'] =
        'http://localhost:9000';
    final writesBefore = recorded
        .where((request) => request.method == 'PUT')
        .length;

    final restored = await api.restoreTunnelRouteChange(
      accountId: 'acc1',
      tunnelId: 'tun-1',
      hostnames: {'prod.example.com'},
      previousConfiguration: previous,
      writtenConfiguration: written,
    );

    expect(restored, isFalse);
    expect(
      (configuration['ingress'] as List).first['service'],
      'http://localhost:9000',
    );
    expect(
      recorded.where((request) => request.method == 'PUT').length,
      writesBefore,
    );
  });

  test('创建后获取 Token 失败时保留已被其他设备配置的 Tunnel', () async {
    handler = (req, body) async {
      if (req.method == 'POST') {
        await writeJson(req, {
          'success': true,
          'result': {'id': 'new-tunnel', 'name': 'new'},
        });
      } else if (req.uri.path.endsWith('/token')) {
        await writeJson(req, {'success': false}, statusCode: 500);
      } else {
        await writeJson(req, {
          'success': true,
          'result': {
            'config': {
              'ingress': [
                {
                  'hostname': 'external.example.com',
                  'service': 'http://localhost:9000',
                },
                {'service': 'http_status:404'},
              ],
            },
          },
        });
      }
    };
    final api = CloudflareApiService(apiToken: 'api-key', baseUrl: baseUrl);
    addTearDown(api.close);

    await expectLater(
      api.createTunnel(accountId: 'acc1', name: 'new'),
      throwsA(isA<CloudflareOrphanTunnelException>()),
    );

    expect(recorded.where((request) => request.method == 'DELETE'), isEmpty);
  });

  for (final change in ['替换 ID', '原 ID 改目标', '增加记录', '更改代理', '记录消失']) {
    test('确认 DNS 后$change，预检和写入均拒绝覆盖', () async {
      final api = CloudflareApiService(apiToken: 'fake', baseUrl: baseUrl);
      addTearDown(api.close);
      const host = 'app.example.test';
      const original = {
        'id': 'prior-record',
        'name': host,
        'type': 'A',
        'content': '192.0.2.1',
        'proxied': true,
      };
      var records = [original];
      handler = (req, body) async {
        await writeJson(req, {'success': true, 'result': records});
      };
      Future<List<CloudflareDnsRecord>> prepare([
        CloudflareDnsConflictException? confirmed,
      ]) => api.prepareTunnelDns(
        accountId: 'acc',
        zoneId: 'zone',
        hostname: host,
        expectedTunnelId: 'remote',
        confirmed: confirmed,
      );
      late CloudflareDnsConflictException confirmation;
      try {
        await prepare();
        fail('需要显式确认原记录');
      } on CloudflareDnsConflictException catch (conflict) {
        confirmation = conflict;
      }
      await expectLater(
        prepare(confirmation),
        throwsA(isA<CloudflareDnsConflictException>()),
      );
      final approved = confirmation.conflictingRecords;
      expect(confirmation.accountId, 'acc');
      expect(confirmation.zoneId, 'zone');
      records = switch (change) {
        '替换 ID' => [
          {...original, 'id': 'new-record'},
        ],
        '原 ID 改目标' => [
          {...original, 'content': '192.0.2.2'},
        ],
        '增加记录' => [
          original,
          {...original, 'id': 'another', 'content': '192.0.2.2'},
        ],
        '更改代理' => [
          {...original, 'proxied': false},
        ],
        _ => [],
      };
      final changed = throwsA(isA<CloudflareDnsChangedException>());
      await expectLater(prepare(confirmation), changed);
      await expectLater(
        api.writeTunnelDns(
          zoneId: 'zone',
          hostname: host,
          tunnelId: 'remote',
          allowOverwrite: true,
          expectedRecords: approved,
        ),
        changed,
      );
      expect(recorded.where((r) => r.method != 'GET'), isEmpty);
    });
  }

  test('确认 CNAME 后换成同名新解析，不能 PUT 到新记录', () async {
    final api = CloudflareApiService(apiToken: 'fake', baseUrl: baseUrl);
    addTearDown(api.close);
    var changed = false;
    handler = (req, body) async {
      final record = {
        'id': changed ? 'new-record' : 'prior-record',
        'name': 'app.example.test',
        'type': 'CNAME',
        'content': changed ? 'another.example.net' : 'previous.example.net',
        'proxied': true,
      };
      await writeJson(req, {
        'success': true,
        'result': req.uri.path.endsWith('dns_records') ? [record] : record,
      });
    };
    final prompt = await api.findDnsConflicts(
      zoneId: 'zone',
      hostname: 'app.example.test',
      expectedTunnelId: 'remote',
    );
    expect(prompt.single.id, 'prior-record');
    changed = true;
    for (final snapshot in [prompt, null]) {
      await expectLater(
        api.writeTunnelDns(
          zoneId: 'zone',
          hostname: 'app.example.test',
          tunnelId: 'remote',
          allowOverwrite: true,
          expectedRecords: snapshot,
        ),
        throwsA(isA<CloudflareDnsChangedException>()),
      );
    }
    expect(recorded.where((r) => r.method != 'GET'), isEmpty);
  });
}

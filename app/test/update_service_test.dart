import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easy_tunnel/services/dependency_service.dart';
import 'package:easy_tunnel/services/docker_service.dart';
import 'package:easy_tunnel/services/port_monitor_service.dart';
import 'package:easy_tunnel/services/storage_service.dart';
import 'package:easy_tunnel/services/update_service.dart';
import 'package:easy_tunnel/providers/tunnel_provider.dart';
import 'package:flutter_test/flutter_test.dart';

class _Reply {
  final int status;
  final List<int> body;
  final String contentType;

  const _Reply(
    this.status,
    this.body, {
    this.contentType = 'application/json; charset=utf-8',
  });
}

const _validSha256 =
    'aabbccdd11223344aabbccdd11223344aabbccdd11223344aabbccdd11223344';
const _otherSha256 =
    'ffeeddcc55667788ffeeddcc55667788ffeeddcc55667788ffeeddcc55667788';

Map<String, dynamic> _manifest({
  String version = '1.3.0',
  String channel = 'stable',
}) => {
  'schemaVersion': 1,
  'version': version,
  'tag': 'v$version',
  'channel': channel,
  'downloads': <String, dynamic>{
    'windows-x64': <String, dynamic>{
      'fileName': 'EasyTunnel-Setup-v$version.exe',
      'url':
          'https://example.test/releases/v$version/EasyTunnel-Setup-v$version.exe',
      'size': 2048,
      'sha256': _validSha256,
    },
  },
};

Map<String, dynamic> _githubRelease(String version, {bool draft = false}) => {
  'tag_name': 'v$version',
  'draft': draft,
  'prerelease': version.contains('-'),
  'html_url':
      'https://github.com/c898398828/easy_tunnel/releases/tag/v$version',
  'assets': [
    {
      'name': 'EasyTunnel-Setup-v$version.exe',
      'browser_download_url':
          'https://github.com/c898398828/easy_tunnel/releases/download/v$version/EasyTunnel-Setup-v$version.exe',
      'size': 4096,
      'state': 'uploaded',
      'digest': 'sha256:$_validSha256',
    },
  ],
};

class _RedirectingClient implements HttpClient {
  final HttpClient client = HttpClient();
  final int port;
  final List<Uri> originalRequests;

  _RedirectingClient(this.port, this.originalRequests);

  @override
  set connectionTimeout(Duration? value) => client.connectionTimeout = value;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri uri) {
    originalRequests.add(uri);
    return client.openUrl(
      method,
      uri.replace(scheme: 'http', host: '127.0.0.1', port: port),
    );
  }

  @override
  void close({bool force = false}) => client.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<(HttpServer, Future<void>, Future<void>, void Function())>
_streamingServer(List<String> requests, {bool drip = false}) async {
  final entered = Completer<void>();
  final disconnected = Completer<void>();
  Socket? socket;
  Timer? writer;
  void finish() {
    writer?.cancel();
    if (!disconnected.isCompleted) disconnected.complete();
  }

  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    requests.add(request.uri.path);
    socket = await request.response.detachSocket(writeHeaders: false);
    socket!.listen((_) {}, onDone: finish, onError: (Object _) => finish());
    socket!.write(
      'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n'
      'Content-Type: application/json\r\n\r\n1\r\n{\r\n',
    );
    await socket!.flush();
    if (!entered.isCompleted) entered.complete();
    if (drip) {
      writer = Timer.periodic(const Duration(milliseconds: 10), (_) {
        try {
          socket!.write('1\r\n \r\n');
          unawaited(
            socket!.flush().then<void>((_) {}, onError: (Object _) => finish()),
          );
        } catch (_) {
          finish();
        }
      });
    }
  });
  void close() {
    writer?.cancel();
    socket?.destroy();
  }

  return (server, entered.future, disconnected.future, close);
}

class _FakeStorage extends StorageService {
  _FakeStorage() : super(File('unused.json'));

  @override
  Future<AppConfig> load() async => AppConfig();

  @override
  File get usageHistoryFile => File(
    '${Directory.systemTemp.path}/easy-tunnel-update-$pid-${identityHashCode(this)}-usage_history.json',
  );

  @override
  Future<void> save(AppConfig config) async {}
}

class _PortMonitorStub extends PortMonitorService {
  _PortMonitorStub()
    : super(runner: (e, a) async => ProcessResult(0, 0, '', ''));
}

class _DockerStub extends DockerService {
  _DockerStub() : super(runner: (e, a) async => ProcessResult(0, 0, '', ''));
}

Future<HttpServer> _startServer(
  List<String> requests,
  Map<String, _Reply> replies,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    requests.add(request.uri.path);
    final reply = replies[request.uri.path];
    final response = request.response;
    if (reply == null) {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }
    response.statusCode = reply.status;
    response.headers.set(HttpHeaders.contentTypeHeader, reply.contentType);
    response.contentLength = reply.body.length;
    response.add(reply.body);
    await response.close();
  });
  return server;
}

List<int> _jsonBytes(Object value) => utf8.encode(jsonEncode(value));

void main() {
  final servers = <HttpServer>[];

  Future<HttpServer> startServer(
    List<String> requests,
    Map<String, _Reply> replies,
  ) async {
    final server = await _startServer(requests, replies);
    servers.add(server);
    return server;
  }

  tearDown(() async {
    for (final server in servers) {
      await server.close(force: true);
    }
    servers.clear();
  });

  test('官网下载页跟随更新频道', () {
    final service = UpdateService(baseUrl: 'https://example.test');
    expect(
      service.pageUrlForChannel('stable'),
      'https://example.test/index.html',
    );
    for (final channel in ['rc', 'beta']) {
      expect(
        service.pageUrlForChannel(channel),
        'https://example.test/channels/$channel/index.html',
      );
    }
  });

  test('根清单仍是历史候选版时不能将它当作正式版', () async {
    final server = await startServer([], {
      '/latest.json': _Reply(
        200,
        _jsonBytes({'channel': 'rc', 'version': '1.2.0'}),
      ),
    });
    final service = UpdateService(
      currentVersion: '1.1.1',
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: '',
    );
    final result = await service.checkForUpdate();
    expect(result.isFailed, isTrue);
    expect(result.downloadUrl, isNull);
  });

  test('历史 1.2.0 候选清单仅兼容已确认的安装包摘要', () async {
    final paths = <String>[];
    final manifest = _manifest(version: '1.2.0', channel: 'rc');
    final download = (manifest['downloads'] as Map)['windows-x64'] as Map;
    download['size'] = 14034432;
    download['sha256'] =
        '795587cbaf35bbf43637804ac3b2d69031d8735293338fed5f694f19d17b8676';
    final replies = {
      '/channels/rc/latest.json': _Reply(200, _jsonBytes(manifest)),
    };
    final server = await startServer(paths, replies);
    final service = UpdateService(
      currentVersion: '1.1.1',
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: '',
    );
    addTearDown(service.close);
    final result = await service.checkForUpdate(channel: 'rc');
    expect(result.hasUpdate, isTrue);
    expect(result.channel, 'rc');
    expect(result.fileSize, 14034432);
    download['sha256'] = _validSha256;
    replies['/channels/rc/latest.json'] = _Reply(200, _jsonBytes(manifest));
    expect((await service.checkForUpdate(channel: 'rc')).isFailed, isTrue);
  });

  test('Beta 清单缺失时不会将 GitHub 的 latest 当成测试版', () async {
    final paths = <String>[];
    final server = await startServer(paths, {
      '/channels/beta/latest.json': const _Reply(404, []),
      '/latest': _Reply(200, _jsonBytes({'tag_name': 'v3.0.0'})),
    });
    final base = 'http://127.0.0.1:${server.port}';
    final service = UpdateService(baseUrl: base, githubApiUrl: '$base/latest');
    final result = await service.checkForUpdate(channel: 'beta');
    expect(result.isFailed, isTrue);
    expect(result.channel, 'beta');
    expect(result.downloadUrl, isNull);
    expect(paths, ['/channels/beta/latest.json', '/latest']);
  });

  test('切换频道后旧更新请求完成不会覆盖新频道结果', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    servers.add(server);
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    server.listen((request) async {
      final stable = request.uri.path == '/latest.json';
      if (stable) {
        entered.complete();
        await release.future;
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode(
          _manifest(
            version: stable ? '3.0.0' : '3.0.0-rc.1',
            channel: stable ? 'stable' : 'rc',
          ),
        ),
      );
      await request.response.close();
    });
    final service = UpdateService(
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: '',
    );
    final provider = TunnelProvider(
      storage: _FakeStorage(),
      deps: DependencyService(Directory.systemTemp),
      portMonitor: _PortMonitorStub(),
      docker: _DockerStub(),
      updateService: service,
    );
    addTearDown(provider.dispose);
    final first = provider.checkForUpdates();
    await entered.future.timeout(const Duration(seconds: 3));
    await provider.setUpdateChannel('rc');
    expect(provider.updateResult, isNull);
    expect(provider.isCheckingUpdate, isFalse);
    final second = await provider.checkForUpdates();
    expect(second.channel, 'rc');
    expect(identical(provider.updateResult, second), isTrue);
    release.complete();
    await first;
    expect(identical(provider.updateResult, second), isTrue);
    expect(provider.isCheckingUpdate, isFalse);
  });

  test('版本号比较支持语义化与预发布标签', () {
    expect(UpdateService.compareVersions('1.3.0', '1.2.0'), greaterThan(0));
    expect(UpdateService.compareVersions('1.2.0', '1.2.0'), 0);
    expect(UpdateService.compareVersions('v1.2.0+build4', '1.2.0'), 0);
    expect(
      UpdateService.compareVersions('1.2.1-rc.1', '1.2.0'),
      greaterThan(0),
    );
    expect(
      UpdateService.compareVersions('1.2.1-rc.2', '1.2.1-rc.1'),
      greaterThan(0),
    );
    expect(
      UpdateService.compareVersions('1.2.1', '1.2.1-rc.1'),
      greaterThan(0),
    );
    expect(UpdateService.compareVersions('1.2.1-rc.1', '1.2.1'), lessThan(0));
    expect(UpdateService.isNewerVersion('1.2.0', '1.2.0'), isFalse);
    expect(UpdateService.isNewerVersion('v1.3.0', '1.2.0'), isTrue);
  });

  test('R2 latest.json 返回更新版本时识别为可更新', () async {
    final requests = <String>[];
    final server = await startServer(requests, {
      '/latest.json': _Reply(
        200,
        _jsonBytes({
          'schemaVersion': 1,
          'channel': 'stable',
          'version': '1.3.0',
          'tag': 'v1.3.0',
          'publishedAt': '2026-12-26T08:00:00Z',
          'releaseNotesUrl': 'https://example.test/changelog/1.3.0.md',
          'downloads': {
            'windows-x64': {
              'fileName': 'EasyTunnel-Setup-v1.3.0.exe',
              'url': 'https://example.test/releases/v1.3.0/EasyTunnel-Setup-v1.3.0.exe',
              'size': 14000000,
              'sha256': _validSha256,
            },
          },
          'mirrors': [
            'https://github.com/c898398828/easy_tunnel/releases/download/v1.3.0/EasyTunnel-Setup-v1.3.0.exe',
          ],
        }),
      ),
    });
    final service = UpdateService(
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: '',
    );

    final result = await service.checkForUpdate();

    expect(requests, ['/latest.json']);
    expect(result.status, UpdateCheckStatus.updateAvailable);
    expect(result.hasUpdate, isTrue);
    expect(result.latestVersion, '1.3.0');
    expect(result.fileName, 'EasyTunnel-Setup-v1.3.0.exe');
    expect(result.sha256, _validSha256);
    expect(result.sourceLabel, 'Cloudflare R2 主源');
    expect(result.primaryMirror, contains('github.com'));
  });

  test('R2 版本与当前一致时返回已是最新', () async {
    final requests = <String>[];
    final server = await startServer(requests, {
      '/channels/rc/latest.json': _Reply(
        200,
        _jsonBytes({
          'schemaVersion': 1,
          'channel': 'rc',
          'version': '1.2.1-rc.1',
          'downloads': {
            'windows-x64': {
              'fileName': 'EasyTunnel-Setup-v1.2.1-rc.1.exe',
              'url': 'https://example.test/releases/v1.2.1-rc.1/EasyTunnel-Setup-v1.2.1-rc.1.exe',
              'size': 2048,
              'sha256': _otherSha256,
            },
          },
        }),
      ),
    });
    final service = UpdateService(
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: '',
    );

    final result = await service.checkForUpdate(channel: 'rc');

    expect(requests, ['/channels/rc/latest.json']);
    expect(result.status, UpdateCheckStatus.upToDate);
    expect(result.isUpToDate, isTrue);
    expect(result.channel, 'rc');
    expect(result.channelLabel, '候选版');
    expect(result.downloadPageUrl, service.pageUrlForChannel('rc'));
  });

  test('R2 不可达时自动回退 GitHub Releases', () async {
    final requests = <String>[];
    final server = await startServer(requests, {
      '/latest.json': const _Reply(404, []),
      '/github/latest': _Reply(
        200,
        _jsonBytes({
          'tag_name': 'v1.4.0',
          'published_at': '2026-12-27T02:00:00Z',
          'html_url':
              'https://github.com/c898398828/easy_tunnel/releases/tag/v1.4.0',
          'body': '## 更新\n- 新增版本检查\n',
          'assets': [
            {
              'name': 'EasyTunnel-Setup-v1.4.0.exe',
              'browser_download_url': 'https://github.com/c898398828/easy_tunnel/releases/download/v1.4.0/EasyTunnel-Setup-v1.4.0.exe',
              'size': 15000000,
            },
          ],
        }),
      ),
    });
    final service = UpdateService(
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: 'http://127.0.0.1:${server.port}/github/latest',
    );

    final result = await service.checkForUpdate();

    expect(requests, ['/latest.json', '/github/latest']);
    expect(result.status, UpdateCheckStatus.updateAvailable);
    expect(result.latestVersion, '1.4.0');
    expect(result.sourceLabel, 'GitHub Releases 备用源');
    expect(result.downloadUrl, contains('EasyTunnel-Setup-v1.4.0.exe'));
    expect(result.releaseNotesText, contains('新增版本检查'));
  });

  test('主源与备用源均失败时返回失败状态', () async {
    final requests = <String>[];
    final server = await startServer(requests, {
      '/latest.json': const _Reply(500, []),
      '/github/latest': const _Reply(503, []),
    });
    final service = UpdateService(
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: 'http://127.0.0.1:${server.port}/github/latest',
    );

    final result = await service.checkForUpdate();

    expect(requests, ['/latest.json', '/github/latest']);
    expect(result.status, UpdateCheckStatus.failed);
    expect(result.isFailed, isTrue);
    expect(result.errorMessage, isNotNull);
  });

  test('fetchReleaseNotes 可拉取 Markdown 文本', () async {
    final requests = <String>[];
    final server = await startServer(requests, {
      '/changelog/1.3.0.md': _Reply(
        200,
        utf8.encode('# v1.3.0\n\n- 新增自动更新检查\n'),
        contentType: 'text/markdown; charset=utf-8',
      ),
    });
    final service = UpdateService(
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: '',
    );

    final text = await service.fetchReleaseNotes(
      'http://127.0.0.1:${server.port}/changelog/1.3.0.md',
    );

    expect(requests, ['/changelog/1.3.0.md']);
    expect(text, contains('新增自动更新检查'));
  });

  test('TunnelProvider 检查更新会更新状态与最近检查时间', () async {
    final requests = <String>[];
    final server = await startServer(requests, {
      '/latest.json': _Reply(
        200,
        _jsonBytes({
          'schemaVersion': 1,
          'channel': 'stable',
          'version': '1.3.0',
          'downloads': {
            'windows-x64': {
              'fileName': 'EasyTunnel-Setup-v1.3.0.exe',
              'url': 'https://example.test/releases/v1.3.0/EasyTunnel-Setup-v1.3.0.exe',
              'size': 2048,
              'sha256': _validSha256,
            },
          },
        }),
      ),
    });
    final fixedNow = DateTime(2026, 12, 26, 16, 0, 0);
    final provider = TunnelProvider(
      storage: _FakeStorage(),
      deps: DependencyService(Directory.systemTemp),
      portMonitor: _PortMonitorStub(),
      docker: _DockerStub(),
      updateService: UpdateService(
        baseUrl: 'http://127.0.0.1:${server.port}',
        githubApiUrl: '',
      ),
      now: () => fixedNow,
    );
    addTearDown(provider.dispose);

    final result = await provider.checkForUpdates(manual: true);

    expect(result.hasUpdate, isTrue);
    expect(provider.hasUpdateAvailable, isTrue);
    expect(provider.isCheckingUpdate, isFalse);
    expect(provider.lastUpdateCheckAt, fixedNow);
  });

  test('版本号比较保留超过本机整数范围的数值', () {
    expect(
      UpdateService.compareVersions(
        '9223372036854775808.0.0',
        '9223372036854775807.0.0',
      ),
      greaterThan(0),
    );
    expect(
      UpdateService.compareVersions('1.3.0-rc.0', '1.3.0-beta.99'),
      greaterThan(0),
    );
  });

  test('未知频道被拒绝且不访问稳定清单', () async {
    final requests = <String>[];
    final server = await startServer(requests, {});
    final service = UpdateService(
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: '',
    );
    addTearDown(service.close);
    expect(
      () => UpdateService.normalizeChannel('nightly'),
      throwsA(isA<FormatException>()),
    );
    final result = await service.checkForUpdate(channel: 'nightly');
    expect(result.isFailed, isTrue);
    expect(result.channel, 'nightly');
    expect(requests, isEmpty);
  });

  for (final entry in [
    ('stable', '1.3.0', 'rc'),
    ('stable', '1.3.0', 'nightly'),
    ('rc', '1.3.0', 'rc'),
    ('rc', '1.3.0-beta.1', 'rc'),
  ]) {
    test('请求、声明与版本频道必须一致 $entry', () async {
      final (requested, version, declared) = entry;
      final requests = <String>[];
      final path = requested == 'stable'
          ? '/latest.json'
          : '/channels/$requested/latest.json';
      final server = await startServer(requests, {
        path: _Reply(
          200,
          _jsonBytes(_manifest(version: version, channel: declared)),
        ),
      });
      final service = UpdateService(
        baseUrl: 'http://127.0.0.1:${server.port}',
        githubApiUrl: '',
      );
      addTearDown(service.close);
      final result = await service.checkForUpdate(channel: requested);
      expect(result.isFailed, isTrue);
      expect(requests, [path]);
    });
  }

  test('清单拒绝无效文件大小、摘要、名称和下载地址', () async {
    final requests = <String>[];
    final replies = <String, _Reply>{};
    final server = await startServer(requests, replies);
    final service = UpdateService(
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: '',
    );
    addTearDown(service.close);
    for (final (field, value) in <(String, dynamic)>[
      ('size', null),
      ('size', 0),
      ('size', -1),
      ('size', 1.5),
      ('size', '2048'),
      ('size', 1e30),
      ('sha256', null),
      ('sha256', 'abc123'),
      ('sha256', List.filled(64, 'g').join()),
      ('sha256', '$_validSha256\n'),
      ('fileName', 'other.exe'),
      ('fileName', 'EasyTunnel-Setup-v9.0.0.exe'),
      ('fileName', null),
      ('url', null),
      ('url', 'javascript:alert(1)'),
      ('url', 'ftp://example.test/file.exe'),
      ('url', 'https:///file.exe'),
      ('url', 'invalid'),
      ('url', 'https://example.test:70000/file'),
    ]) {
      final manifest = _manifest();
      ((manifest['downloads'] as Map)['windows-x64'] as Map)[field] = value;
      replies['/latest.json'] = _Reply(200, _jsonBytes(manifest));
      final result = await service.checkForUpdate();
      expect(result.isFailed, isTrue, reason: '$field=$value');
      expect(result.hasUpdate, isFalse);
    }
    expect(requests.every((path) => path == '/latest.json'), isTrue);
  });

  test('清单版本与标签必须符合发布格式', () async {
    final requests = <String>[];
    final replies = <String, _Reply>{};
    final server = await startServer(requests, replies);
    final service = UpdateService(
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: '',
    );
    addTearDown(service.close);
    for (final version in [
      'invalid',
      '1.3',
      '01.3.0',
      '1.03.0',
      '1.3.00',
      '1.3.0-rc.01',
      '1.3.0-alpha.1',
      '1.3.0+5',
      'v1.3.0',
      '1.3.0\n',
    ]) {
      replies['/latest.json'] = _Reply(
        200,
        _jsonBytes(_manifest(version: version)),
      );
      expect(
        (await service.checkForUpdate()).isFailed,
        isTrue,
        reason: version,
      );
    }
    final wrongTag = _manifest()..['tag'] = 'v9.0.0';
    replies['/latest.json'] = _Reply(200, _jsonBytes(wrongTag));
    expect((await service.checkForUpdate()).isFailed, isTrue);
  });

  test('有效大写摘要与整数数值保持兼容', () async {
    final requests = <String>[];
    final manifest = _manifest();
    final download = (manifest['downloads'] as Map)['windows-x64'] as Map;
    download['sha256'] = _validSha256.toUpperCase();
    download['size'] = 2048.0;
    final server = await startServer(requests, {
      '/latest.json': _Reply(200, _jsonBytes(manifest)),
    });
    final service = UpdateService(
      baseUrl: 'http://127.0.0.1:${server.port}/',
      githubApiUrl: '',
    );
    addTearDown(service.close);
    final result = await service.checkForUpdate();
    expect(result.hasUpdate, isTrue);
    expect(result.sha256, _validSha256);
    expect(result.fileSize, 2048);
    expect(requests, ['/latest.json']);
  });

  test('候选下载页使用当前基础地址下的频道目录', () async {
    final requests = <String>[];
    final server = await startServer(requests, {
      '/channels/rc/latest.json': _Reply(
        200,
        _jsonBytes(_manifest(version: '1.3.0-rc.0', channel: 'rc')),
      ),
    });
    final base = 'http://127.0.0.1:${server.port}';
    final service = UpdateService(baseUrl: base, githubApiUrl: '');
    addTearDown(service.close);
    final result = await service.checkForUpdate(channel: 'rc');
    expect(result.hasUpdate, isTrue);
    expect(result.downloadPageUrl, '$base/channels/rc/index.html');
  });

  test('GitHub列表选择同频道最新完整安装包并排除草稿', () async {
    final requests = <String>[];
    final unavailable = _githubRelease('1.9.0-rc.1');
    (unavailable['assets'] as List).single['name'] = 'other.exe';
    final server = await startServer(requests, {
      '/channels/rc/latest.json': const _Reply(404, []),
      '/github/releases': _Reply(
        200,
        _jsonBytes([
          _githubRelease('9.0.0'),
          _githubRelease('2.0.0-beta.1'),
          _githubRelease('1.3.0-rc.1'),
          _githubRelease('1.5.0-rc.1', draft: true),
          unavailable,
          _githubRelease('1.3.0-rc.3'),
          _githubRelease('1.3.0-rc.2'),
        ]),
      ),
    });
    final service = UpdateService(
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: 'http://127.0.0.1:${server.port}/github/releases',
    );
    addTearDown(service.close);
    final result = await service.checkForUpdate(channel: 'rc');
    expect(result.latestVersion, '1.3.0-rc.3');
    expect(result.fileName, 'EasyTunnel-Setup-v1.3.0-rc.3.exe');
    expect(result.sha256, _validSha256);
    expect(
      requests,
      ['/channels/rc/latest.json', '/latest.json', '/github/releases'],
    );
  });

  for (final channel in ['stable', 'rc', 'beta']) {
    test('GitHub默认请求与发布频道一致 $channel', () async {
      final requests = <String>[];
      final original = <Uri>[];
      final version = channel == 'stable' ? '1.3.0' : '1.3.0-$channel.1';
      final r2Path = channel == 'stable'
          ? '/latest.json'
          : '/channels/$channel/latest.json';
      final githubPath =
          '/repos/c898398828/easy_tunnel/releases${channel == 'stable' ? '/latest' : ''}';
      final server = await startServer(requests, {
        r2Path: const _Reply(404, []),
        githubPath: _Reply(
          200,
          _jsonBytes(
            channel == 'stable'
                ? _githubRelease(version)
                : [_githubRelease('9.0.0'), _githubRelease(version)],
          ),
        ),
      });
      final service = UpdateService(
        baseUrl: 'http://127.0.0.1:${server.port}',
        httpClientFactory: () => _RedirectingClient(server.port, original),
      );
      addTearDown(service.close);
      final result = await service.checkForUpdate(channel: channel);
      expect(result.latestVersion, version);
      expect(result.channel, channel);
      expect(original.last.host, 'api.github.com');
      expect(original.last.path, githubPath);
      if (channel != 'stable') {
        expect(original.last.queryParameters['page'], '1');
      }
    });
  }

  test('自定义GitHub单对象仍可返回候选版本', () async {
    final requests = <String>[];
    final server = await startServer(requests, {
      '/channels/rc/latest.json': const _Reply(500, []),
      '/github/latest': _Reply(200, _jsonBytes(_githubRelease('1.3.0-rc.1'))),
    });
    final service = UpdateService(
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: 'http://127.0.0.1:${server.port}/github/latest',
    );
    addTearDown(service.close);
    final result = await service.checkForUpdate(channel: 'rc');
    expect(result.hasUpdate, isTrue);
    expect(result.latestVersion, '1.3.0-rc.1');
  });

  test('GitHub拒绝其他频道和缺少精确安装包的单对象', () async {
    final requests = <String>[];
    final replies = <String, _Reply>{
      '/channels/rc/latest.json': const _Reply(404, []),
    };
    final server = await startServer(requests, replies);
    final service = UpdateService(
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: 'http://127.0.0.1:${server.port}/github/latest',
    );
    addTearDown(service.close);
    for (final release in [
      _githubRelease('9.0.0'),
      _githubRelease('1.3.0-rc.1', draft: true),
      _githubRelease('1.3.0-rc.1')
        ..['assets'] = [
          {
            'name': 'other.exe',
            'size': 1,
            'browser_download_url': 'https://example.test/other.exe',
          },
        ],
    ]) {
      replies['/github/latest'] = _Reply(200, _jsonBytes(release));
      expect((await service.checkForUpdate(channel: 'rc')).isFailed, isTrue);
    }
  });

  test('慢速持续流仍受GET总时限约束并关闭连接', () async {
    final requests = <String>[];
    final (server, entered, disconnected, cleanup) = await _streamingServer(
      requests,
      drip: true,
    );
    servers.add(server);
    addTearDown(cleanup);
    final service = UpdateService(
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: '',
      timeout: const Duration(milliseconds: 200),
    );
    addTearDown(service.close);
    final watch = Stopwatch()..start();
    final checking = service.checkForUpdate();
    await entered.timeout(const Duration(seconds: 3));
    final result = await checking;
    await disconnected.timeout(const Duration(seconds: 3));
    expect(result.isFailed, isTrue);
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    expect(requests, ['/latest.json']);
  });

  test('窗口关闭取消更新请求且停止备用请求', () async {
    final requests = <String>[];
    final (server, entered, disconnected, cleanup) = await _streamingServer(
      requests,
    );
    servers.add(server);
    addTearDown(cleanup);
    final service = UpdateService(
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: 'http://127.0.0.1:${server.port}/github/latest',
    );
    final checking = service.checkForUpdate();
    await entered.timeout(const Duration(seconds: 3));
    service.close();
    final result = await checking;
    await disconnected.timeout(const Duration(seconds: 3));
    expect(result.isFailed, isTrue);
    expect(result.errorMessage, '应用已退出');
    expect((await service.checkForUpdate()).isFailed, isTrue);
    expect(requests, ['/latest.json']);
  });

  test('更新清单语法错误不会把原始内容显示为错误原因', () async {
    final requests = <String>[];
    final server = await startServer(requests, {
      '/latest.json': _Reply(
        200,
        utf8.encode('{"token":"private-api-token",broken'),
      ),
    });
    final service = UpdateService(
      baseUrl: 'http://127.0.0.1:${server.port}',
      githubApiUrl: '',
    );
    addTearDown(service.close);
    final result = await service.checkForUpdate();
    expect(result.isFailed, isTrue);
    expect(result.errorMessage, isNot(contains('private-api-token')));
  });

  test('AppSettings 正确序列化并兼容旧配置默认值', () {
    final defaults = AppSettings.fromJson({'detailedLogs': true});
    expect(defaults.autoCheckUpdates, isTrue);
    expect(defaults.updateChannel, 'stable');

    final custom = AppSettings.fromJson({
      'autoCheckUpdates': false,
      'updateChannel': 'rc',
    });
    expect(custom.autoCheckUpdates, isFalse);
    expect(custom.updateChannel, 'rc');
    expect(custom.toJson()['autoCheckUpdates'], isFalse);
    expect(custom.toJson()['updateChannel'], 'rc');

    final invalid = AppSettings.fromJson({'updateChannel': 'nightly'});
    expect(invalid.updateChannel, 'stable');
  });

  for (final channel in ['rc', 'beta']) {
    test('拒绝 GitHub 预发布标志不一致的 $channel 版本', () async {
      final server = await startServer([], {
        '/channels/$channel/latest.json': const _Reply(500, []),
        '/github/latest': _Reply(
          200,
          _jsonBytes([
            {..._githubRelease('1.3.0-$channel.1'), 'prerelease': false},
          ]),
        ),
      });
      final service = UpdateService(
        baseUrl: 'http://127.0.0.1:${server.port}',
        githubApiUrl: 'http://127.0.0.1:${server.port}/github/latest',
      );
      addTearDown(service.close);
      final result = await service.checkForUpdate(channel: channel);
      expect(result.hasUpdate, isFalse);
      expect(result.errorMessage, isNotNull);
    });
  }
}

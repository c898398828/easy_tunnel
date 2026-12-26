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

class _FakeStorage extends StorageService {
  _FakeStorage() : super(File('unused.json'));

  @override
  Future<AppConfig> load() async => AppConfig();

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

List<int> _jsonBytes(Object value) =>
    utf8.encode(jsonEncode(value));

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
    expect(service.pageUrlForChannel('stable'), 'https://example.test/index.html');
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
    expect(paths, ['/channels/beta/latest.json']);
  });

  test('版本号比较支持语义化与预发布标签', () {
    expect(UpdateService.compareVersions('1.3.0', '1.2.0'), greaterThan(0));
    expect(UpdateService.compareVersions('1.2.0', '1.2.0'), 0);
    expect(UpdateService.compareVersions('v1.2.0+build4', '1.2.0'), 0);
    expect(UpdateService.compareVersions('1.2.1-rc.1', '1.2.0'), greaterThan(0));
    expect(
      UpdateService.compareVersions('1.2.1-rc.2', '1.2.1-rc.1'),
      greaterThan(0),
    );
    expect(UpdateService.compareVersions('1.2.1', '1.2.1-rc.1'), greaterThan(0));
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
              'sha256': 'abc123',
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
    expect(result.sha256, 'abc123');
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
          'version': '1.2.0',
          'downloads': {
            'windows-x64': {
              'fileName': 'EasyTunnel-Setup-v1.2.0.exe',
              'url': 'https://example.test/releases/v1.2.0/EasyTunnel-Setup-v1.2.0.exe',
              'size': 2048,
              'sha256': 'def456',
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
          'html_url': 'https://github.com/c898398828/easy_tunnel/releases/tag/v1.4.0',
          'body': '## 更新\n- 新增版本检查\n',
          'assets': [
            {
              'name': 'EasyTunnel-Setup-v1.4.0.exe',
              'browser_download_url':
                  'https://github.com/c898398828/easy_tunnel/releases/download/v1.4.0/EasyTunnel-Setup-v1.4.0.exe',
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
              'sha256': 'abc123',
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
}

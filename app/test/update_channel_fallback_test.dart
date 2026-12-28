import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:easy_tunnel/services/safe_errors.dart';
import 'package:easy_tunnel/services/update_service.dart';

const _legacySha =
    '795587cbaf35bbf43637804ac3b2d69031d8735293338fed5f694f19d17b8676';
const _otherSha =
    'ffeeddcc55667788ffeeddcc55667788ffeeddcc55667788ffeeddcc55667788';

class _Reply {
  final int status;
  final List<int> body;
  const _Reply(this.status, this.body);
}

List<int> _json(Object value) => utf8.encode(jsonEncode(value));

Map<String, dynamic> _legacyManifest({String sha = _legacySha}) => {
  'schemaVersion': 1,
  'channel': 'rc',
  'version': '1.2.0',
  'tag': 'v1.2.0',
  'publishedAt': '2026-12-25T04:10:12Z',
  'releaseNotesUrl': 'https://tunnel.0uu0.xyz/changelog/1.2.0.md',
  'downloads': {
    'windows-x64': {
      'fileName': 'EasyTunnel-Setup-v1.2.0.exe',
      'url': 'https://tunnel.0uu0.xyz/releases/v1.2.0/EasyTunnel-Setup-v1.2.0.exe',
      'size': 14034432,
      'sha256': sha,
    },
  },
  'mirrors': [
    'https://github.com/c898398828/easy_tunnel/releases/download/v1.2.0/EasyTunnel-Setup-v1.2.0.exe',
  ],
};

Map<String, dynamic> _legacyGitHubRelease({String sha = _legacySha}) => {
  'tag_name': 'v1.2.0',
  'draft': false,
  'prerelease': true,
  'html_url': 'https://github.com/c898398828/easy_tunnel/releases/tag/v1.2.0',
  'published_at': '2026-12-25T04:02:54Z',
  'body': 'legacy rc',
  'assets': [
    {
      'name': 'EasyTunnel-Setup-v1.2.0.exe',
      'browser_download_url':
          'https://github.com/c898398828/easy_tunnel/releases/download/v1.2.0/EasyTunnel-Setup-v1.2.0.exe',
      'size': 14034432,
      'state': 'uploaded',
      'digest': 'sha256:$sha',
    },
  ],
};

Map<String, dynamic> _stableGitHubRelease(String version) => {
  'tag_name': 'v$version',
  'draft': false,
  'prerelease': false,
  'html_url': 'https://github.com/c898398828/easy_tunnel/releases/tag/v$version',
  'published_at': '2026-12-25T04:02:54Z',
  'assets': [
    {
      'name': 'EasyTunnel-Setup-v$version.exe',
      'browser_download_url':
          'https://github.com/c898398828/easy_tunnel/releases/download/v$version/EasyTunnel-Setup-v$version.exe',
      'size': 4096,
      'state': 'uploaded',
      'digest': 'sha256:$_otherSha',
    },
  ],
};

void main() {
  group('safeUserError 的 FormatException 文案', () {
    test('业务校验说明原样透出并脱敏，不退化成笼统的数据格式错误', () {
      expect(
        safeUserError(const FormatException('版本清单频道与请求不一致')),
        '版本清单频道与请求不一致',
      );
      final redacted = safeUserError(
        const FormatException('令牌 secret-token-123 无效'),
        secrets: ['secret-token-123'],
      );
      expect(redacted, contains('[已隐藏]'));
      expect(redacted, isNot(contains('secret-token-123')));
    });

    test('JSON 语法错误仍显示行列号而不包含原文', () {
      String? message;
      try {
        jsonDecode('{"token":"secret-xyz",broken');
      } catch (e) {
        message = safeUserError(e);
      }
      expect(message, contains('JSON 格式错误'));
      expect(message, isNot(contains('secret-xyz')));
    });
  });

  group('R2 与 GitHub 历史候选版及未发布频道兼容', () {
    late HttpServer server;
    late String base;
    late List<String> requests;
    late Map<String, _Reply> replies;

    setUp(() async {
      requests = [];
      replies = {};
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      base = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        requests.add(req.uri.path);
        final r = replies[req.uri.path] ?? const _Reply(404, []);
        req.response.statusCode = r.status;
        req.response.headers.contentType = ContentType.json;
        req.response.contentLength = r.body.length;
        req.response.add(r.body);
        await req.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('rc 频道子路径清单 404 时回退根 latest.json 识别历史候选版 1.2.0 并指向主下载页', () async {
      replies = {
        '/latest.json': _Reply(200, _json(_legacyManifest())),
      };
      final service = UpdateService(
        currentVersion: '1.2.1-rc.1',
        baseUrl: base,
        githubApiUrl: '',
      );
      addTearDown(service.close);

      final result = await service.checkForUpdate(channel: 'rc');

      expect(requests, ['/channels/rc/latest.json', '/latest.json']);
      expect(result.isUpToDate, isTrue);
      expect(result.latestVersion, '1.2.0');
      expect(result.channel, 'rc');
      expect(result.downloadUrl, isNotNull);
      expect(result.downloadPageUrl, '$base/index.html');
    });

    test('rc 回退根清单若摘要不是已知历史摘要则拒绝使用', () async {
      replies = {
        '/latest.json': _Reply(200, _json(_legacyManifest(sha: _otherSha))),
      };
      final service = UpdateService(
        currentVersion: '1.2.1-rc.1',
        baseUrl: base,
        githubApiUrl: '',
      );
      addTearDown(service.close);

      final result = await service.checkForUpdate(channel: 'rc');

      expect(result.isFailed, isTrue);
      expect(result.downloadUrl, isNull);
    });

    test('stable 检查遇到 R2 是候选清单且 GitHub latest 404 时给出可读原因与主下载页', () async {
      replies = {
        '/latest.json': _Reply(200, _json(_legacyManifest())),
        '/releases': _Reply(200, _json([_legacyGitHubRelease()])),
      };
      final service = UpdateService(
        currentVersion: '1.2.1-rc.1',
        baseUrl: base,
        githubApiUrl: '$base/releases/latest',
      );
      addTearDown(service.close);

      final result = await service.checkForUpdate(channel: 'stable');

      expect(result.isFailed, isTrue);
      expect(result.errorMessage, isNot(contains('HttpException')));
      expect(result.errorMessage, isNot(contains('数据格式错误')));
      expect(result.errorMessage, isNot(contains('GitHub GitHub')));
      expect(result.errorMessage, contains('稳定版'));
      expect(requests, contains('/releases/latest'));
      expect(requests, contains('/releases'));
      expect(result.downloadPageUrl, '$base/index.html');
    });

    test('beta 等尚未建立的频道清单 404 时主源错误显示为可读的 HTTP 404 说明', () async {
      final service = UpdateService(
        currentVersion: '1.2.1-rc.1',
        baseUrl: base,
        githubApiUrl: '',
      );
      addTearDown(service.close);

      final result = await service.checkForUpdate(channel: 'beta');

      expect(result.isFailed, isTrue);
      expect(result.errorMessage, '主源 R2 返回 HTTP 404');
    });

    test('GitHub /releases/latest 404 时回退 /releases 列表能找到存在的正式版', () async {
      replies = {
        '/releases': _Reply(200, _json([
          _legacyGitHubRelease(),
          _stableGitHubRelease('1.3.0'),
        ])),
      };
      final service = UpdateService(
        currentVersion: '1.2.0',
        baseUrl: base,
        githubApiUrl: '$base/releases/latest',
      );
      addTearDown(service.close);

      final result = await service.checkForUpdate(
        channel: 'stable',
        allowGitHubFallback: true,
      );

      expect(result.hasUpdate, isTrue);
      expect(result.latestVersion, '1.3.0');
      expect(result.channel, 'stable');
      expect(result.sourceLabel, 'GitHub Releases 备用源');
    });

    test('rc GitHub 备用源识别摘要匹配的 v1.2.0 历史预发布版，摘要错误则排除', () async {
      replies = {
        '/gh-list-ok': _Reply(200, _json([_legacyGitHubRelease()])),
        '/gh-list-bad': _Reply(
          200,
          _json([_legacyGitHubRelease(sha: _otherSha)]),
        ),
      };

      final okService = UpdateService(
        currentVersion: '1.2.1-rc.1',
        baseUrl: base,
        githubApiUrl: '$base/gh-list-ok',
      );
      addTearDown(okService.close);
      final ok = await okService.checkForUpdate(channel: 'rc');
      expect(ok.isUpToDate, isTrue);
      expect(ok.latestVersion, '1.2.0');
      expect(ok.channel, 'rc');
      expect(ok.sourceLabel, 'GitHub Releases 备用源');

      final badService = UpdateService(
        currentVersion: '1.2.1-rc.1',
        baseUrl: base,
        githubApiUrl: '$base/gh-list-bad',
      );
      addTearDown(badService.close);
      final bad = await badService.checkForUpdate(channel: 'rc');
      expect(bad.isFailed, isTrue);
      expect(bad.downloadUrl, isNull);
    });
  });
}

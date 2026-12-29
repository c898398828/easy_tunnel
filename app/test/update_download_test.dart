import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:easy_tunnel/services/request_executor.dart';
import 'package:easy_tunnel/services/update_service.dart';

void main() {
  late HttpServer server;
  late String baseUrl;
  late int requestCount;
  Future<void> Function(HttpRequest req)? handler;

  setUp(() async {
    requestCount = 0;
    handler = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      requestCount++;
      if (handler != null) {
        await handler!(req);
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
  });

  List<int> fakeInstaller([String label = 'installer-binary-v1']) {
    return List<int>.from(utf8.encode('MZ$label'.padRight(4096, 'x')));
  }

  UpdateCheckResult resultFor(List<int> bytes, {String? url, String? sha, int? size}) {
    final digest = (sha ?? crypto.sha256.convert(bytes).toString()).toLowerCase();
    return UpdateCheckResult(
      status: UpdateCheckStatus.updateAvailable,
      currentVersion: '1.3.1',
      latestVersion: '1.3.2',
      channel: 'stable',
      channelLabel: '稳定版',
      downloadUrl: url ?? '$baseUrl/EasyTunnel-Setup-v1.3.2.exe',
      downloadPageUrl: 'https://tunnel.0uu0.xyz/index.html',
      fileName: 'EasyTunnel-Setup-v1.3.2.exe',
      fileSize: size ?? bytes.length,
      sha256: digest,
      sourceLabel: '测试源',
    );
  }

  group('UpdateService 安装包下载与校验', () {
    test('下载成功：流式写入后核对大小与 SHA256，改名为最终 exe 且不留 .part', () async {
      final bytes = fakeInstaller();
      handler = (req) async {
        req.response.statusCode = 200;
        req.response.add(bytes.sublist(0, 2000));
        await req.response.flush();
        req.response.add(bytes.sublist(2000));
        await req.response.close();
      };
      final tempDir = await Directory.systemTemp.createTemp('et-dl-ok-');
      addTearDown(() => tempDir.delete(recursive: true));

      final service = UpdateService(timeout: const Duration(seconds: 5));
      addTearDown(service.close);

      final progress = <(int, int)>[];
      final file = await service.downloadUpdatePackage(
        resultFor(bytes),
        targetDirectory: tempDir.path,
        onProgress: (received, total) => progress.add((received, total)),
      );

      expect(file.path.endsWith('.exe'), isTrue);
      expect(file.path.endsWith('.part'), isFalse);
      expect(await file.readAsBytes(), bytes);
      expect(progress, isNotEmpty);
      expect(progress.last.$1, bytes.length);
      expect(progress.last.$2, bytes.length);
      final leftovers = tempDir.listSync().whereType<File>().toList();
      expect(leftovers, hasLength(1));
    });

    test('支持 HTTP 302 跨地址重定向（模拟 GitHub 到 CDN 跳转）', () async {
      final bytes = fakeInstaller('redirected-binary');
      handler = (req) async {
        final path = req.uri.path;
        if (path == '/redirect-start') {
          req.response.statusCode = 302;
          req.response.headers.set('Location', '$baseUrl/cdn-redirected.exe');
          await req.response.close();
          return;
        }
        if (path == '/cdn-redirected.exe') {
          req.response.statusCode = 200;
          req.response.add(bytes);
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      };
      final tempDir = await Directory.systemTemp.createTemp('et-dl-redir-');
      addTearDown(() => tempDir.delete(recursive: true));
      final service = UpdateService(timeout: const Duration(seconds: 5));
      addTearDown(service.close);

      final file = await service.downloadUpdatePackage(
        resultFor(bytes, url: '$baseUrl/redirect-start'),
        targetDirectory: tempDir.path,
      );

      expect(await file.readAsBytes(), bytes);
      expect(requestCount, greaterThanOrEqualTo(2));
    });

    test('SHA256 不匹配：抛错并清理 .part，不留下可执行文件', () async {
      final bytes = fakeInstaller();
      handler = (req) async {
        req.response.add(bytes);
        await req.response.close();
      };
      final tempDir = await Directory.systemTemp.createTemp('et-dl-badsha-');
      addTearDown(() => tempDir.delete(recursive: true));
      final service = UpdateService(timeout: const Duration(seconds: 5));
      addTearDown(service.close);

      await expectLater(
        service.downloadUpdatePackage(resultFor(bytes, sha: 'a' * 64), targetDirectory: tempDir.path),
        throwsA(isA<FormatException>()),
      );
      expect(tempDir.listSync(), isEmpty);
    });

    test('下载字节数与清单大小不符：抛错并清理临时文件', () async {
      final bytes = fakeInstaller();
      handler = (req) async {
        req.response.add(bytes);
        await req.response.close();
      };
      final tempDir = await Directory.systemTemp.createTemp('et-dl-badsize-');
      addTearDown(() => tempDir.delete(recursive: true));
      final service = UpdateService(timeout: const Duration(seconds: 5));
      addTearDown(service.close);

      await expectLater(
        service.downloadUpdatePackage(resultFor(bytes, size: bytes.length + 500), targetDirectory: tempDir.path),
        throwsA(isA<FormatException>()),
      );
      expect(tempDir.listSync(), isEmpty);
    });

    test('清单缺少 SHA256 或大小时拒绝发起下载请求', () async {
      final bytes = fakeInstaller();
      final tempDir = await Directory.systemTemp.createTemp('et-dl-nosha-');
      addTearDown(() => tempDir.delete(recursive: true));
      final service = UpdateService(timeout: const Duration(seconds: 5));
      addTearDown(service.close);

      await expectLater(
        service.downloadUpdatePackage(
          UpdateCheckResult(
            status: UpdateCheckStatus.updateAvailable,
            currentVersion: '1.3.1',
            latestVersion: '1.3.2',
            channel: 'stable',
            channelLabel: '稳定版',
            downloadUrl: '$baseUrl/a.exe',
            fileName: 'EasyTunnel-Setup-v1.3.2.exe',
            fileSize: bytes.length,
            sha256: null,
            sourceLabel: 't',
          ),
          targetDirectory: tempDir.path,
        ),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        service.downloadUpdatePackage(resultFor(bytes, size: 0), targetDirectory: tempDir.path),
        throwsA(isA<FormatException>()),
      );
      expect(requestCount, 0);
    });

    test('取消下载：立即中止请求并清理 .part 临时文件', () async {
      final bytes = fakeInstaller('cancel-body');
      final completer = Completer<void>();
      handler = (req) async {
        req.response.bufferOutput = false;
        req.response.statusCode = 200;
        req.response.add(bytes.sublist(0, 256));
        await req.response.flush();
        await completer.future;
        try { await req.response.close(); } catch (_) {}
      };
      addTearDown(() {
        if (!completer.isCompleted) completer.complete();
      });
      final tempDir = await Directory.systemTemp.createTemp('et-dl-cancel-');
      addTearDown(() => tempDir.delete(recursive: true));
      final service = UpdateService(timeout: const Duration(seconds: 30));
      addTearDown(service.close);

      final cancellation = RequestCancellation();
      final future = service.downloadUpdatePackage(
        resultFor(bytes),
        targetDirectory: tempDir.path,
        cancellation: cancellation,
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      cancellation.cancel();

      await expectLater(future, throwsA(anything));
      for (var i = 0; i < 20; i++) {
        if (tempDir.listSync().isEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(tempDir.listSync(), isEmpty);
    });
  });

  group('启动安装器前二次核验 verifyInstallerPackage', () {
    test('合法文件通过；大小/摘要被替换或非 MZ 可执行头时拒绝', () async {
      final bytes = fakeInstaller('verify-target');
      final tempDir = await Directory.systemTemp.createTemp('et-verify-');
      addTearDown(() => tempDir.delete(recursive: true));
      final file = File('${tempDir.path}/setup.exe');
      await file.writeAsBytes(bytes, flush: true);
      final sha = crypto.sha256.convert(bytes).toString();

      await UpdateService.verifyInstallerPackage(
        file.path,
        expectedSha256: sha,
        expectedSize: bytes.length,
      );

      final txtBytes = utf8.encode('NZ'.padRight(4096, 'z'));
      final txtSha = crypto.sha256.convert(txtBytes).toString();
      final txtFile = File('${tempDir.path}/fake.exe');
      await txtFile.writeAsBytes(txtBytes);
      await expectLater(
        UpdateService.verifyInstallerPackage(
          txtFile.path,
          expectedSha256: txtSha,
          expectedSize: txtBytes.length,
        ),
        throwsA(isA<FormatException>()),
      );

      await file.writeAsBytes(utf8.encode('MZtampered'.padRight(4096, 'y')), flush: true);
      await expectLater(
        UpdateService.verifyInstallerPackage(
          file.path,
          expectedSha256: sha,
          expectedSize: bytes.length,
        ),
        throwsA(isA<FormatException>()),
      );

      await expectLater(
        UpdateService.verifyInstallerPackage(
          txtFile.path,
          expectedSha256: txtSha,
          expectedSize: txtBytes.length + 10,
        ),
        throwsA(isA<FormatException>()),
      );
    });
  });
}

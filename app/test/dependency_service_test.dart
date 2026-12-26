import 'dart:io';
import 'dart:typed_data';

import 'package:easy_tunnel/services/dependency_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _Reply {
  final int status;
  final List<int> body;

  const _Reply(this.status, this.body);
}

List<int> _validExecutable() {
  final bytes = Uint8List(2048);
  bytes[0] = 0x4D;
  bytes[1] = 0x5A;
  bytes[60] = 128;
  bytes[128] = 0x50;
  bytes[129] = 0x45;
  return bytes;
}

List<int> _validZip() {
  final bytes = Uint8List(2048);
  bytes[0] = 0x50;
  bytes[1] = 0x4B;
  return bytes;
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
    response.headers.contentType = ContentType.binary;
    response.contentLength = reply.body.length;
    response.add(reply.body);
    await response.close();
  });
  return server;
}

void main() {
  late Directory tempDir;
  final servers = <HttpServer>[];

  Future<HttpServer> startServer(
    List<String> requests,
    Map<String, _Reply> replies,
  ) async {
    final server = await _startServer(requests, replies);
    servers.add(server);
    return server;
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('easy_tunnel_dependency_');
  });

  tearDown(() async {
    for (final server in servers) {
      await server.close(force: true);
    }
    servers.clear();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('cloudflared 优先从 R2 镜像下载且不访问备用源', () async {
    final requests = <String>[];
    final server = await startServer(requests, {
      '/bin/cloudflared.exe': _Reply(200, _validExecutable()),
      '/official/cloudflared.exe': _Reply(200, _validExecutable()),
    });
    final service = DependencyService(
      tempDir,
      cloudflaredSources: [
        Uri.parse('http://127.0.0.1:${server.port}/bin/cloudflared.exe'),
        Uri.parse('http://127.0.0.1:${server.port}/official/cloudflared.exe'),
      ],
    );

    await service.ensureCloudflared();

    expect(requests, ['/bin/cloudflared.exe']);
    expect(File(service.cloudflaredPath).readAsBytesSync().take(2), [
      0x4D,
      0x5A,
    ]);
  });

  test('cloudflared 镜像返回 404 时回退到官方源', () async {
    final requests = <String>[];
    final server = await startServer(requests, {
      '/bin/cloudflared.exe': const _Reply(404, []),
      '/official/cloudflared.exe': _Reply(200, _validExecutable()),
    });
    final service = DependencyService(
      tempDir,
      cloudflaredSources: [
        Uri.parse('http://127.0.0.1:${server.port}/bin/cloudflared.exe'),
        Uri.parse('http://127.0.0.1:${server.port}/official/cloudflared.exe'),
      ],
    );

    await service.ensureCloudflared();

    expect(requests, ['/bin/cloudflared.exe', '/official/cloudflared.exe']);
    expect(File(service.cloudflaredPath).existsSync(), isTrue);
  });

  test('镜像返回 HTML 时拒绝伪可执行文件并回退', () async {
    final requests = <String>[];
    final server = await startServer(requests, {
      '/bin/cloudflared.exe': _Reply(
        200,
        List<int>.from('<html>not an executable</html>'.codeUnits),
      ),
      '/official/cloudflared.exe': _Reply(200, _validExecutable()),
    });
    final service = DependencyService(
      tempDir,
      cloudflaredSources: [
        Uri.parse('http://127.0.0.1:${server.port}/bin/cloudflared.exe'),
        Uri.parse('http://127.0.0.1:${server.port}/official/cloudflared.exe'),
      ],
    );

    await service.ensureCloudflared();

    expect(requests, ['/bin/cloudflared.exe', '/official/cloudflared.exe']);
    expect(File(service.cloudflaredPath).readAsBytesSync().take(2), [
      0x4D,
      0x5A,
    ]);
  });

  test('ngrok 优先直接下载 R2 镜像中的可执行文件', () async {
    final requests = <String>[];
    final server = await startServer(requests, {
      '/bin/ngrok.exe': _Reply(200, _validExecutable()),
      '/ngrok.zip': _Reply(200, _validZip()),
    });
    final service = DependencyService(
      tempDir,
      ngrokDirectSources: [
        Uri.parse('http://127.0.0.1:${server.port}/bin/ngrok.exe'),
      ],
      ngrokArchiveSource: Uri.parse(
        'http://127.0.0.1:${server.port}/ngrok.zip',
      ),
    );

    await service.ensureNgrok();

    expect(requests, ['/bin/ngrok.exe']);
    expect(File(service.ngrokPath).existsSync(), isTrue);
  });

  test('ngrok 镜像缺失时下载官方压缩包并校验解压结果', () async {
    final requests = <String>[];
    final server = await startServer(requests, {
      '/bin/ngrok.exe': const _Reply(404, []),
      '/ngrok.zip': _Reply(200, _validZip()),
    });
    final service = DependencyService(
      tempDir,
      ngrokDirectSources: [
        Uri.parse('http://127.0.0.1:${server.port}/bin/ngrok.exe'),
      ],
      ngrokArchiveSource: Uri.parse(
        'http://127.0.0.1:${server.port}/ngrok.zip',
      ),
      archiveExtractor: (archive, directory) async {
        expect(await archive.length(), 2048);
        await File(p.join(directory.path, 'ngrok.exe'))
            .writeAsBytes(_validExecutable());
      },
    );

    await service.ensureNgrok();

    expect(requests, ['/bin/ngrok.exe', '/ngrok.zip']);
    expect(File(service.ngrokPath).existsSync(), isTrue);
    expect(File(p.join(tempDir.path, 'ngrok.zip')).existsSync(), isFalse);
  });

  test('全部下载源失败时抛出错误且不保留半成品', () async {
    final requests = <String>[];
    final server = await startServer(requests, {
      '/mirror/cloudflared.exe': const _Reply(404, []),
      '/official/cloudflared.exe': const _Reply(503, []),
    });
    final service = DependencyService(
      tempDir,
      cloudflaredSources: [
        Uri.parse('http://127.0.0.1:${server.port}/mirror/cloudflared.exe'),
        Uri.parse('http://127.0.0.1:${server.port}/official/cloudflared.exe'),
      ],
    );

    await expectLater(service.ensureCloudflared(), throwsA(isA<Exception>()));

    expect(requests, ['/mirror/cloudflared.exe', '/official/cloudflared.exe']);
    expect(File(service.cloudflaredPath).existsSync(), isFalse);
    expect(File('${service.cloudflaredPath}.part').existsSync(), isFalse);
  });

  test('已有依赖文件时直接复用且不访问下载源', () async {
    final requests = <String>[];
    final server = await startServer(requests, {
      '/bin/cloudflared.exe': _Reply(200, _validExecutable()),
    });
    final target = File(p.join(tempDir.path, 'cloudflared.exe'));
    await target.writeAsBytes(_validExecutable());
    final service = DependencyService(
      tempDir,
      cloudflaredSources: [
        Uri.parse('http://127.0.0.1:${server.port}/bin/cloudflared.exe'),
      ],
    );

    await service.ensureCloudflared();

    expect(requests, isEmpty);
    expect(await target.length(), 2048);
  });
}

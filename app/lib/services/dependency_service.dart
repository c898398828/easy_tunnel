import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';
import 'package:crypto/crypto.dart';

import 'storage_service.dart';
import 'request_executor.dart';
import 'safe_errors.dart';

class DependencyService {
  static const String mirrorBaseUrl = 'https://tunnel.0uu0.xyz';
  static const String cloudflaredMirrorUrl =
      '$mirrorBaseUrl/bin/cloudflared.exe';
  static const String ngrokMirrorUrl = '$mirrorBaseUrl/bin/ngrok.exe';
  static const String cloudflaredOfficialUrl =
      'https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.exe';
  static const String ngrokOfficialArchiveUrl =
      'https://bin.equinox.io/c/bNyj1mQVY4c/ngrok-v3-stable-windows-amd64.zip';

  final Directory binDir;
  final List<Uri> _cloudflaredSources;
  final List<Uri> _ngrokDirectSources;
  final Uri _ngrokArchiveSource;
  final HttpClient Function() _httpClientFactory;
  final RequestLimits requestLimits;
  final Map<String, String> expectedHashes;
  late final RequestExecutor _downloads = RequestExecutor(
    clientFactory: _httpClientFactory,
  );
  final Future<void> Function(File archive, Directory targetDirectory)
  _extractArchive;
  Future<void>? _cloudflaredDownload;
  Future<void>? _ngrokDownload;

  DependencyService(
    this.binDir, {
    List<Uri>? cloudflaredSources,
    List<Uri>? ngrokDirectSources,
    Uri? ngrokArchiveSource,
    HttpClient Function()? httpClientFactory,
    this.requestLimits = RequestLimits.download,
    this.expectedHashes = const {},
    Future<void> Function(File archive, Directory targetDirectory)?
    archiveExtractor,
  }) : _cloudflaredSources =
           cloudflaredSources ??
           [Uri.parse(cloudflaredMirrorUrl), Uri.parse(cloudflaredOfficialUrl)],
       _ngrokDirectSources = ngrokDirectSources ?? [Uri.parse(ngrokMirrorUrl)],
       _ngrokArchiveSource =
           ngrokArchiveSource ?? Uri.parse(ngrokOfficialArchiveUrl),
       _httpClientFactory = httpClientFactory ?? (() => HttpClient()),
       _extractArchive = archiveExtractor ?? _extractZip;

  static Future<DependencyService> create([String? customBinPath]) async {
    if (customBinPath != null && customBinPath.isNotEmpty) {
      final d = Directory(customBinPath);
      await d.create(recursive: true);
      return DependencyService(d);
    }

    final baseDir = getPreferredBaseDir();
    final bin = Directory(p.join(baseDir.path, 'bin'));
    await bin.create(recursive: true);

    // 检查旧的 AppData 目录，如果存在已有二进制，自动迁移避免重复下载
    try {
      final oldSupport = await getApplicationSupportDirectory();
      final oldBin = Directory(p.join(oldSupport.path, 'bin'));
      if (await oldBin.exists()) {
        for (final name in ['cloudflared.exe', 'ngrok.exe']) {
          final oldExe = File(p.join(oldBin.path, name));
          final targetExe = File(p.join(bin.path, name));
          if (await oldExe.exists() && !await targetExe.exists()) {
            await oldExe.copy(targetExe.path);
          }
        }
      }
    } catch (_) {}

    return DependencyService(bin);
  }

  String get cloudflaredPath => p.join(binDir.path, 'cloudflared.exe');
  String get ngrokPath => p.join(binDir.path, 'ngrok.exe');

  Future<String?> _findOnPath(String exe) async {
    try {
      final r = await Process.run('where', [exe]);
      if (r.exitCode != 0) return null;
      final out = (r.stdout as String?) ?? '';
      for (final line in out.split(RegExp(r'\r?\n'))) {
        if (line.trim().isNotEmpty) return line.trim();
      }
    } catch (_) {}
    return null;
  }

  Future<String> resolveCloudflared() async {
    final onPath = await _findOnPath('cloudflared.exe');
    if (onPath != null) return onPath;
    await ensureCloudflared();
    return cloudflaredPath;
  }

  Future<String> resolveNgrok() async {
    final onPath = await _findOnPath('ngrok.exe');
    if (onPath != null) return onPath;
    await ensureNgrok();
    return ngrokPath;
  }

  Future<void> ensureCloudflared({void Function(double)? onProgress}) {
    final inFlight = _cloudflaredDownload;
    if (inFlight != null) return inFlight;
    final future = _ensureCloudflared(onProgress)
        .whenComplete(() => _cloudflaredDownload = null);
    _cloudflaredDownload = future;
    return future;
  }

  Future<void> _ensureCloudflared(void Function(double)? onProgress) async {
    final target = File(cloudflaredPath);
    if (await _isValidExecutable(target) && await _matchesExpected(target)) {
      return;
    }
    await _downloadFirstExecutable(
      _cloudflaredSources,
      target,
      onProgress,
      label: 'cloudflared',
    );
  }

  Future<void> ensureNgrok({void Function(double)? onProgress}) {
    final inFlight = _ngrokDownload;
    if (inFlight != null) return inFlight;
    final future = _ensureNgrok(onProgress)
        .whenComplete(() => _ngrokDownload = null);
    _ngrokDownload = future;
    return future;
  }

  Future<void> _ensureNgrok(void Function(double)? onProgress) async {
    final target = File(ngrokPath);
    if (await _isValidExecutable(target) && await _matchesExpected(target)) {
      return;
    }
    final failures = <String>[];
    for (final source in _ngrokDirectSources) {
      try {
        await _downloadExecutable(source, target, onProgress);
        return;
      } catch (error) {
        failures.add(safeUserError(error));
      }
    }

    await binDir.create(recursive: true);
    final staging = await binDir.createTemp('ngrok-');
    final zip = File(p.join(staging.path, 'ngrok.zip'));
    try {
      await _download(_ngrokArchiveSource, zip, onProgress);
      if (!await _hasMagic(zip, const [0x50, 0x4B])) {
        throw HttpException('下载内容不是有效的 ngrok 压缩包: $_ngrokArchiveSource');
      }
      await _extractArchive(zip, staging);
      final extracted = File(p.join(staging.path, 'ngrok.exe'));
      if (!await _isValidExecutable(extracted) ||
          !await _matchesExpected(extracted, name: 'ngrok.exe')) {
        throw Exception('ngrok 压缩包中没有可用的 ngrok.exe');
      }
      await extracted.rename(target.path);
      return;
    } catch (error) {
      failures.add(safeUserError(error));
    } finally {
      await _deleteQuietly(zip);
      if (await staging.exists()) await staging.delete(recursive: true);
    }
    throw Exception(
      'ngrok 下载失败，已尝试 ${failures.length} 个下载源：${failures.join("; ")}',
    );
  }

  Future<void> _downloadFirstExecutable(
    List<Uri> sources,
    File target,
    void Function(double)? onProgress, {
    required String label,
  }) async {
    final failures = <String>[];
    for (final source in sources) {
      try {
        await _downloadExecutable(source, target, onProgress);
        return;
      } catch (error) {
        failures.add(safeUserError(error));
      }
    }
    throw Exception(
      '$label 下载失败，已尝试 ${failures.length} 个下载源：${failures.join("; ")}',
    );
  }

  Future<void> _downloadExecutable(
    Uri source,
    File target,
    void Function(double)? onProgress,
  ) async {
    final staged = File('${target.path}.${const Uuid().v4()}.download');
    try {
      await _download(source, staged, onProgress);
      if (!await _isValidExecutable(staged) ||
          !await _matchesExpected(staged, name: p.basename(target.path))) {
        throw const HttpException('下载内容未通过文件校验');
      }
      await staged.rename(target.path);
    } finally {
      await _deleteQuietly(staged);
    }
  }

  Future<bool> _matchesExpected(File file, {String? name}) async {
    final expected = expectedHashes[name ?? p.basename(file.path)];
    if (expected == null) return true;
    return sha256.convert(await file.readAsBytes()).toString() ==
        expected.toLowerCase();
  }

  static Future<void> _extractZip(
    File archive,
    Directory targetDirectory,
  ) async {
    final result = await Process.run('tar', [
      '-xOf',
      archive.path,
      'ngrok.exe',
    ], stdoutEncoding: null);
    if (result.exitCode != 0) throw const FormatException('ngrok 压缩包中没有可用程序');
    await File(p.join(targetDirectory.path, 'ngrok.exe'))
        .writeAsBytes(result.stdout as List<int>, flush: true);
  }

  Future<void> _download(
    Uri url,
    File target,
    void Function(double)? onProgress,
  ) async {
    await target.parent.create(recursive: true);
    final part = File('${target.path}.${const Uuid().v4()}.part');
    IOSink? sink;
    var completed = false;
    var total = -1;
    var received = 0;
    try {
      await _downloads.execute(
        'GET',
        url,
        limits: requestLimits,
        headers: {HttpHeaders.userAgentHeader: 'EasyTunnel/1.2.1'},
        onHeaders: (response) {
          if (response.statusCode != HttpStatus.ok) {
            throw HttpException('下载源返回 HTTP ${response.statusCode}');
          }
          total = response.contentLength;
          sink = part.openWrite();
          unawaited(sink!.done.catchError((_) {}));
        },
        onChunk: (chunk) {
          sink!.add(chunk);
          received += chunk.length;
          if (total > 0) onProgress?.call(received / total);
        },
      );
      if (total >= 0 && received != total) throw const HttpException('下载内容不完整');
      await sink!.flush();
      await sink!.close();
      sink = null;
      await part.rename(target.path);
      completed = true;
    } finally {
      try {
        await sink?.close();
      } catch (_) {}
      if (!completed) await _deleteQuietly(part);
    }
  }

  void close() => _downloads.close();

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  static Future<bool> _isValidExecutable(File file) async {
    try {
      if (!await file.exists() || await file.length() < 1024) return false;
      final handle = await file.open();
      try {
        final header = await handle.read(64);
        if (header.length != 64 || header[0] != 0x4D || header[1] != 0x5A) {
          return false;
        }
        final offset =
            header[60] |
            (header[61] << 8) |
            (header[62] << 16) |
            (header[63] << 24);
        if (offset < 64 || offset > await handle.length() - 4) return false;
        await handle.setPosition(offset);
        final signature = await handle.read(4);
        return signature.length == 4 &&
            signature[0] == 0x50 &&
            signature[1] == 0x45 &&
            signature[2] == 0 &&
            signature[3] == 0;
      } finally {
        await handle.close();
      }
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _hasMagic(File file, List<int> magic) async {
    RandomAccessFile? handle;
    try {
      if (!await file.exists()) return false;
      handle = await file.open();
      if (await handle.length() < magic.length) return false;
      final bytes = await handle.read(magic.length);
      if (bytes.length != magic.length) return false;
      for (var index = 0; index < magic.length; index++) {
        if (bytes[index] != magic[index]) return false;
      }
      return true;
    } catch (_) {
      return false;
    } finally {
      if (handle != null) {
        try {
          await handle.close();
        } catch (_) {}
      }
    }
  }
}

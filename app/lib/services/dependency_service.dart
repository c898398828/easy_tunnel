import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'storage_service.dart';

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
    if (await target.exists()) return;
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
    if (await target.exists()) return;
    final failures = <String>[];
    for (final source in _ngrokDirectSources) {
      try {
        await _downloadExecutable(source, target, onProgress);
        return;
      } catch (error) {
        failures.add('$source: $error');
        await _deleteQuietly(target);
      }
    }

    final zip = File(p.join(binDir.path, 'ngrok.zip'));
    try {
      await _download(_ngrokArchiveSource, zip, onProgress);
      if (!await _hasMagic(zip, const [0x50, 0x4B])) {
        throw HttpException('下载内容不是有效的 ngrok 压缩包: $_ngrokArchiveSource');
      }
      await _extractArchive(zip, binDir);
      if (!await _isValidExecutable(target)) {
        await _deleteQuietly(target);
        throw Exception('ngrok 压缩包中没有可用的 ngrok.exe');
      }
      return;
    } catch (error) {
      failures.add('$_ngrokArchiveSource: $error');
      await _deleteQuietly(target);
    } finally {
      await _deleteQuietly(zip);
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
        failures.add('$source: $error');
        await _deleteQuietly(target);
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
    await _download(source, target, onProgress);
    if (!await _isValidExecutable(target)) {
      await _deleteQuietly(target);
      throw HttpException('下载内容不是有效的 Windows 可执行文件: $source');
    }
  }

  static Future<void> _extractZip(
    File archive,
    Directory targetDirectory,
  ) async {
    final result = await Process.run('tar', [
      '-xf',
      archive.path,
      '-C',
      targetDirectory.path,
    ]);
    if (result.exitCode != 0) {
      throw Exception('ngrok 解压失败');
    }
  }

  Future<void> _download(
    Uri url,
    File target,
    void Function(double)? onProgress,
  ) async {
    await binDir.create(recursive: true);
    final part = File('${target.path}.part');
    final client = _httpClientFactory();
    client.connectionTimeout = const Duration(seconds: 15);
    IOSink? sink;
    var completed = false;
    try {
      final req = await client.getUrl(url);
      req.headers.set(HttpHeaders.userAgentHeader, 'EasyTunnel/1.2.0');
      final resp = await req.close();
      if (resp.statusCode != HttpStatus.ok) {
        throw HttpException('下载失败 HTTP ${resp.statusCode}: $url');
      }
      sink = part.openWrite();
      final total = resp.contentLength;
      var received = 0;
      await for (final chunk in resp) {
        sink.add(chunk);
        received += chunk.length;
        if (total > 0) onProgress?.call(received / total);
      }
      if (total > 0 && received != total) {
        throw HttpException('下载不完整: $received/$total bytes: $url');
      }
      await sink.flush();
      await sink.close();
      sink = null;
      await part.rename(target.path);
      completed = true;
    } finally {
      try {
        await sink?.close();
      } catch (_) {}
      client.close();
      if (!completed) {
        try {
          await part.delete();
        } catch (_) {}
      }
    }
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  static Future<bool> _isValidExecutable(File file) async {
    try {
      if (!await file.exists() || await file.length() < 1024) return false;
      return await _hasMagic(file, const [0x4D, 0x5A]);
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

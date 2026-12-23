import 'dart:convert';
import 'dart:io';

import '../models/tunnel_model.dart';
import 'parsers.dart';

class TunnelInvocation {
  final String executable;
  final List<String> arguments;

  const TunnelInvocation({required this.executable, required this.arguments});
}

class TunnelEngine {
  static TunnelInvocation buildInvocation(
    TunnelModel tunnel, {
    required String cloudflaredPath,
    required String ngrokPath,
    int? metricsPort,
  }) {
    if (tunnel.provider == 'cloudflare') {
      final token = tunnel.token;
      if (tunnel.mode == 'custom' && token != null && token.isNotEmpty) {
        final args = <String>[
          'tunnel',
          if (metricsPort != null) ...[
            '--no-autoupdate',
            '--metrics',
            '127.0.0.1:$metricsPort',
          ],
          'run',
          '--token',
          token,
        ];
        return TunnelInvocation(executable: cloudflaredPath, arguments: args);
      }
      final args = <String>[
        'tunnel',
        '--url',
        'http://127.0.0.1:${tunnel.targetPort}',
        '--no-autoupdate',
        if (metricsPort != null) ...[
          '--metrics',
          '127.0.0.1:$metricsPort',
        ],
      ];
      return TunnelInvocation(executable: cloudflaredPath, arguments: args);
    }

    final args = <String>[
      'http',
      '127.0.0.1:${tunnel.targetPort}',
      '--log',
      'stdout',
    ];
    final token = tunnel.token;
    if (token != null && token.isNotEmpty) {
      args.addAll(['--authtoken', token]);
    }
    if (tunnel.mode == 'custom' &&
        tunnel.customDomain != null &&
        tunnel.customDomain!.isNotEmpty) {
      args.addAll(['--domain', tunnel.customDomain!]);
    }
    return TunnelInvocation(executable: ngrokPath, arguments: args);
  }

  /// 为当前隧道进程分配一个空闲的本地回环 Metrics 端口，避免多隧道并发串扰。
  static Future<int> allocateFreeMetricsPort({
    required int preferredStart,
    Set<int> reserved = const {},
  }) async {
    final start = preferredStart.clamp(1024, 65000);
    for (var offset = 0; offset < 64; offset++) {
      final candidate = start + offset;
      if (candidate > 65535 || reserved.contains(candidate)) continue;
      try {
        final sock =
            await ServerSocket.bind(InternetAddress.loopbackIPv4, candidate);
        final port = sock.port;
        await sock.close();
        return port;
      } catch (_) {}
    }

    final sock = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = sock.port;
    await sock.close();
    return port;
  }

  Future<Process> start(
    TunnelModel tunnel, {
    required String cloudflaredPath,
    required String ngrokPath,
    required void Function(String line) onLine,
    required void Function(String url) onUrl,
    int? metricsPort,
  }) async {
    final inv = buildInvocation(
      tunnel,
      cloudflaredPath: cloudflaredPath,
      ngrokPath: ngrokPath,
      metricsPort: metricsPort,
    );
    final process = await Process.start(inv.executable, inv.arguments);

    void handle(String line) {
      if (line.trim().isEmpty) return;
      onLine(line);
      final url = extractPublicUrl(line);
      if (url != null) onUrl(url);
    }

    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(handle);
    process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(handle);
    return process;
  }

  /// 终止指定 PID 的进程树。
  /// 返回 true 表示进程已成功终止或本就不存在；返回 false 表示终止命令失败。
  Future<bool> stop(int pid) async {
    try {
      final res =
          await Process.run('taskkill', ['/F', '/T', '/PID', '$pid']);
      if (res.exitCode == 0 || res.exitCode == 128) return true;
      final out = '${res.stdout}\n${res.stderr}'.toLowerCase();
      if (out.contains('not found') ||
          out.contains('no running instance') ||
          out.contains('没有找到')) {
        return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }
}

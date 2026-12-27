import 'dart:async';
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
  final Expando<Future<void>> _outputDrainFutures = Expando<Future<void>>();

  static TunnelInvocation buildInvocation(
    TunnelModel tunnel, {
    required String cloudflaredPath,
    required String ngrokPath,
    int? metricsPort,
  }) {
    if (!tunnel.hasSupportedEngine) {
      throw const FormatException('不支持的隧道服务商或运行模式');
    }
    if (tunnel.provider == 'cloudflare') {
      if (metricsPort == tunnel.targetPort) {
        throw ArgumentError('监控端口不能与目标端口相同');
      }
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

    for (var attempt = 0; attempt < 16; attempt++) {
      final sock = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = sock.port;
      await sock.close();
      if (!reserved.contains(port)) return port;
    }
    throw const SocketException('未找到可用的独立监控端口');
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
      final url = extractProviderPublicUrl(
        tunnel.provider,
        line,
        customDomain: tunnel.customDomain,
      );
      if (url != null) onUrl(url);
    }

    final stdoutDone = Completer<void>();
    final stderrDone = Completer<void>();

    process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(
          handle,
          onError: (_) {
            if (!stdoutDone.isCompleted) stdoutDone.complete();
          },
          onDone: () {
            if (!stdoutDone.isCompleted) stdoutDone.complete();
          },
          cancelOnError: false,
        );
    process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(
          handle,
          onError: (_) {
            if (!stderrDone.isCompleted) stderrDone.complete();
          },
          onDone: () {
            if (!stderrDone.isCompleted) stderrDone.complete();
          },
          cancelOnError: false,
        );

    _outputDrainFutures[process] = Future.wait<void>([
      stdoutDone.future,
      stderrDone.future,
    ]).then((_) {});

    return process;
  }

  /// 等待子进程 stdout/stderr 尾部日志排空（带短超时兜底），避免进程 exit 先于最后一行 stderr 到达。
  Future<void> waitForOutputDrain(
    Process process, {
    Duration timeout = const Duration(milliseconds: 500),
  }) async {
    final drain = _outputDrainFutures[process];
    if (drain == null) return;
    try {
      await drain.timeout(timeout);
    } catch (_) {}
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

import 'dart:async';
import 'dart:io';

import 'parsers.dart';
import 'port_monitor_service.dart';

class DockerService {
  final CommandRunner? _runner;
  final Duration timeout;

  DockerService({this._runner, this.timeout = const Duration(seconds: 10)});

  Future<ProcessResult> _listProcesses() async {
    const args = [
      'ps',
      '--format',
      '{{.ID}}|{{.Names}}|{{.Ports}}|{{.Status}}',
    ];
    final runner = _runner;
    if (runner != null) return runner('docker', args).timeout(timeout);

    final process = await Process.start('docker', args);
    try {
      final result = await (
        process.exitCode,
        process.stdout.transform(systemEncoding.decoder).join(),
        process.stderr.drain<void>(),
      ).wait.timeout(timeout);
      return ProcessResult(process.pid, result.$1, result.$2, '');
    } on TimeoutException {
      process.kill();
      rethrow;
    }
  }

  Future<List<DockerContainer>> listContainers() async {
    try {
      final r = await _listProcesses();
      if (r.exitCode != 0) return const [];
      return parseDockerPs((r.stdout as String?) ?? '');
    } catch (_) {
      return const [];
    }
  }
}

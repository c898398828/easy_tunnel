import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

String _bashExecutable() {
  if (!Platform.isWindows) return 'bash';
  final git = Process.runSync('git', ['--exec-path']);
  if (git.exitCode == 0) {
    final root = path.dirname(
      path.dirname(path.dirname((git.stdout as String).trim())),
    );
    for (final candidate in [
      path.join(root, 'bin', 'bash.exe'),
      path.join(root, 'usr', 'bin', 'bash.exe'),
    ]) {
      if (File(candidate).existsSync()) return candidate;
    }
  }
  throw StateError('Git Bash is required to test the Linux helper script');
}

Future<ProcessResult> _runBash(
  String executable,
  List<String> arguments, {
  String? input,
}) async {
  final process = await Process.start(executable, arguments);
  final output = process.stdout.transform(utf8.decoder).join();
  final errors = process.stderr.transform(utf8.decoder).join();
  if (input != null) process.stdin.write(input);
  await process.stdin.close();
  return ProcessResult(
    process.pid,
    await process.exitCode,
    await output,
    await errors,
  );
}

void main() {
  late Directory directory;
  late String executable;
  late String script;

  setUp(() async {
    executable = _bashExecutable();
    directory = await Directory.systemTemp.createTemp('easy-tunnel-shell-');
    final source = await File('../start-tunnel.sh').readAsString();
    final copied = File(path.join(directory.path, 'start-tunnel.sh'));
    await copied.writeAsString(source.replaceAll('\r\n', '\n'));
    script = copied.path.replaceAll('\\', '/');
  });

  tearDown(() async {
    await directory.delete(recursive: true);
  });

  test('辅助脚本查看配置不输出完整 Token', () async {
    const cloudflare = 'cloudflare-sensitive-value';
    const ngrok = 'ngrok-sensitive-value';
    await File(path.join(directory.path, 'tunnel.conf')).writeAsString(
      'CLOUDFLARED_TOKEN="$cloudflare"\n'
      'NGROK_TOKEN="$ngrok"\n'
      'PORT="8787"\n',
    );
    final result = await _runBash(executable, [script, 'show']);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(result.stdout, isNot(contains(cloudflare)));
    expect(result.stdout, isNot(contains(ngrok)));
    expect(result.stdout, contains('8787'));
    expect(result.stdout, contains('****'));
  });

  test('短 Token 和旧版 TOKEN 字段也完整脱敏', () async {
    for (final token in [
      'x',
      'abcd',
      'eight123',
      'long-legacy-sensitive-value',
    ]) {
      await File(path.join(directory.path, 'tunnel.conf'))
          .writeAsString('TOOL="cloudflared"\nTOKEN="$token"\n');
      final result = await _runBash(executable, [script, 'show']);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout, isNot(contains('TOKEN="$token"')));
      expect(result.stdout, contains('CLOUDFLARED_TOKEN="****"'));
    }
  });

  test('Token 交互不显示已有凭据并接受隐藏输入', () async {
    final result = await _runBash(executable, [
      '-c',
      r'''source "$1" show
value="$(prompt_secret "Token" "old-sensitive-default")"
[[ "$value" == "replacement-value" ]] && printf "accepted\n"
''',
      'security-test',
      script,
    ], input: 'replacement-value\n');
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(result.stdout, contains('accepted'));
    expect(result.stderr, isNot(contains('old-sensitive-default')));
    expect(result.stderr, isNot(contains('replacement-value')));
  });

  test('配置保存原子替换且 Token 特殊字符可安全回读', () async {
    final result = await _runBash(executable, [
      '-c',
      r'''source "$1" show
CLOUDFLARED_TOKEN='literal-$(printf expanded)-"quote"'
NGROK_TOKEN="short"
save_conf
CLOUDFLARED_TOKEN=""
NGROK_TOKEN=""
load_conf
[[ "$CLOUDFLARED_TOKEN" == 'literal-$(printf expanded)-"quote"' ]] || exit 3
[[ "$NGROK_TOKEN" == "short" ]] || exit 4
stat -c "%a" "$CONF_FILE"
printf "accepted\n"
''',
      'security-test',
      script,
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(result.stdout, contains('accepted'));
    if (!Platform.isWindows) expect(result.stdout, contains('600'));
    expect(
      directory.listSync().where((entry) => entry.path.contains('.tmp.')),
      isEmpty,
    );
  });

  test('辅助脚本的凭据配置和 PID 文件被 Git 忽略', () async {
    const files = [
      'tunnel.conf',
      'tunnel.cloudflared.pid',
      'tunnel.ngrok.pid',
      'tunnel.conf.tmp.generated',
    ];
    final result = await Process.run('git', [
      'check-ignore',
      '--no-index',
      '--',
      ...files,
    ], workingDirectory: '..');
    expect(result.exitCode, 0);
    final ignored = (result.stdout as String).trim().split('\n');
    expect(ignored, containsAll(files));
  });
}

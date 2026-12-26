// window_manager 0.7.0 moved the 0.5.x-compatible API to legacy.dart.
// ignore_for_file: deprecated_member_use
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:local_notifier/local_notifier.dart';
import 'package:window_manager/legacy.dart';

import 'app.dart';
import 'providers/tunnel_provider.dart';
import 'theme.dart';
import 'services/safe_errors.dart';
import 'services/update_service.dart';

Future<void> main(List<String> arguments) async {
  if (arguments.contains('--installer-self-check')) {
    stdout.writeln(
      jsonEncode({
        'version': UpdateService.appVersion,
        'buildNumber': UpdateService.appBuildNumber,
      }),
    );
    await stdout.flush();
    exit(0);
  }
  WidgetsFlutterBinding.ensureInitialized();

  await windowManager.ensureInitialized();
  const windowOptions = WindowOptions(
    size: Size(948, 622),
    minimumSize: Size(948, 622),
    center: true,
    title: 'Easy Tunnel',
    backgroundColor: Colors.transparent,
    titleBarStyle: TitleBarStyle.hidden,
  );
  await windowManager.waitUntilReadyToShow(windowOptions, () async {
    await windowManager.setSize(const Size(948, 622));
    await windowManager.setMinimumSize(const Size(948, 622));
    await windowManager.show();
    await windowManager.focus();
  });

  try {
    await LocalNotifier.instance.setup(appName: 'Easy Tunnel');
  } catch (_) {}

  await _loadClient();
}

Future<void> _loadClient() async {
  try {
    await _startClient();
  } on FileSystemException catch (error) {
    var retrying = false;
    runApp(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme(),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => AlertDialog(
              title: const Text('无法读取 Easy Tunnel 数据'),
              content: Text(
                '已暂停写入。请检查文件占用、磁盘空间和目录权限后重试。\n\n${safeUserError(error)}',
              ),
              actions: [
                TextButton(
                  onPressed: windowManager.destroy,
                  child: const Text('退出'),
                ),
                TextButton(
                  onPressed: retrying
                      ? null
                      : () async {
                          if (retrying) return;
                          setState(() => retrying = true);
                          await _loadClient();
                        },
                  child: Text(retrying ? '读取中…' : '重试'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> _startClient() async {
  final provider = await TunnelProvider.bootstrap(
    notify: (title, body) async {
      try {
        final n = LocalNotification(
          identifier: DateTime.now().microsecondsSinceEpoch.toString(),
          title: title,
          body: body,
        );
        await LocalNotifier.instance.notify(n);
      } catch (_) {}
    },
  );
  await provider.init();

  runApp(EasyTunnelApp(provider: provider));
}

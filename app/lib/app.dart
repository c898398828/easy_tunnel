// window_manager 0.7.0 moved the 0.5.x-compatible API to legacy.dart.
// ignore_for_file: deprecated_member_use
import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:window_manager/legacy.dart';

import 'providers/tunnel_provider.dart';
import 'services/tray_window_service.dart';
import 'theme.dart';
import 'ui/dashboard_page.dart';
import 'ui/settings_page.dart';
import 'ui/sidebar.dart';
import 'ui/title_bar.dart';
import 'ui/tunnels_page.dart';

class EasyTunnelApp extends StatefulWidget {
  final TunnelProvider provider;

  const EasyTunnelApp({super.key, required this.provider});

  @override
  State<EasyTunnelApp> createState() => _EasyTunnelAppState();
}

class _EasyTunnelAppState extends State<EasyTunnelApp> {
  final GlobalKey<NavigatorState> _navKey = GlobalKey<NavigatorState>();
  TrayWindowService? _tray;
  bool _trayReady = true;
  bool _exiting = false;

  @override
  void initState() {
    super.initState();
    widget.provider.beforeExitCleanup = _cleanupBeforeProcessExit;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (widget.provider.settings.autoCheckUpdates) {
        unawaited(widget.provider.checkForUpdates(manual: false));
      }
      _tray = TrayWindowService(
        shouldHideOnClose: () =>
            _trayReady && widget.provider.settings.closeToTray,
        onShowApp: () async {
          await windowManager.show();
          await windowManager.focus();
        },
        onStopAll: () => widget.provider.stopAll(),
        onExit: _exitApp,
      );
      try {
        await _tray!.init();
      } catch (_) {
        _trayReady = false;
      }
    });
  }

  @override
  void dispose() {
    if (widget.provider.beforeExitCleanup == _cleanupBeforeProcessExit) {
      widget.provider.beforeExitCleanup = null;
    }
    super.dispose();
  }

  Future<void> _cleanupBeforeProcessExit() async {
    _exiting = true;
    _trayReady = false;
    try {
      await _tray?.disposeService().timeout(const Duration(seconds: 4));
    } catch (_) {}
    try {
      await windowManager.destroy().timeout(const Duration(seconds: 4));
    } catch (_) {}
  }

  Future<void> _exitApp() async {
    if (_exiting) return;
    _exiting = true;
    try {
      await widget.provider.stopAll();
      final failedPids = widget.provider.lastStopAllFailedPids;
      final pendingStarts = widget.provider.lastStopAllPendingStartIds;
      final pendingMutations = widget.provider.pendingMutationCount;
      if (failedPids.isNotEmpty ||
          pendingStarts.isNotEmpty ||
          pendingMutations > 0) {
        final navContext = _navKey.currentContext;
        if (navContext == null || !navContext.mounted) return;
        await windowManager.show();
        await windowManager.focus();
        if (!navContext.mounted) return;
        final forceExit = await showDialog<bool>(
          context: navContext,
          barrierDismissible: false,
          builder: (ctx) => AlertDialog(
            title: const Text('部分隧道任务尚未停止'),
            content: Text(
              [
                if (failedPids.isNotEmpty)
                  '以下隧道进程未能自动终止（PID ${failedPids.join(", ")}）。',
                if (pendingStarts.isNotEmpty)
                  '仍有 ${pendingStarts.length} 个启动任务等待进程返回，应用会继续接管并停止这些进程。',
                if (pendingMutations > 0)
                  '仍有 $pendingMutations 个配置或云端变更任务正在收尾。',
                '取消退出可继续等待或重试停止。强制退出可能留下尚未结束的公网进程或云端变更。',
              ].join('\n\n'),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('取消退出'),
              ),
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: const Text('仍要退出'),
              ),
            ],
          ),
        );
        if (forceExit != true) {
          return;
        }
      }
      try {
        await widget.provider.flushUsageHistory();
      } catch (error) {
        final navContext = _navKey.currentContext;
        await windowManager.show();
        await windowManager.focus();
        if (navContext != null && navContext.mounted) {
          ScaffoldMessenger.of(
            navContext,
          ).showSnackBar(SnackBar(content: Text('请求统计保存失败，请检查磁盘后重试退出：$error')));
        }
        return;
      }
      await _tray?.disposeService();
      await windowManager.destroy();
      exit(0);
    } finally {
      _exiting = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider.value(
      value: widget.provider,
      child: MaterialApp(
        navigatorKey: _navKey,
        title: 'Easy Tunnel',
        debugShowCheckedModeBanner: false,
        theme: buildTheme(),
        home: const AppShell(),
      ),
    );
  }
}

class AppShell extends StatelessWidget {
  const AppShell({super.key});

  @override
  Widget build(BuildContext context) {
    final tab = context.select<TunnelProvider, int>((p) => p.currentTab);
    return Scaffold(
      body: Column(
        children: [
          const TitleBar(),
          Expanded(
            child: Row(
              children: [
                const Sidebar(),
                Expanded(
                  child: Container(
                    decoration: const BoxDecoration(
                      color: AppColors.bg,
                      border: Border(
                          left: BorderSide(color: AppColors.border)),
                    ),
                    child: IndexedStack(
                      index: tab,
                      children: const [
                        DashboardPage(),
                        TunnelsPage(),
                        SettingsPage(),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

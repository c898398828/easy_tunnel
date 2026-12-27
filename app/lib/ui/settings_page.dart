import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../providers/tunnel_provider.dart';
import '../services/update_service.dart';
import '../theme.dart';
import 'widgets/engine_config_dialog.dart';
import 'widgets/modern_switch.dart';
import 'widgets/port_config_dialog.dart';
import 'widgets/update_dialog.dart';

class SettingsPage extends StatefulWidget {
  final Future<ProcessResult> Function(String, List<String>)? startupRunner;

  const SettingsPage({super.key, this.startupRunner});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  bool _changingStartup = false;
  bool? _startupObservedExists;
  bool _startupStateUnknown = false;
  String? _startupWarning;

  static const _readStartupScript = r'''
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software\Microsoft\Windows\CurrentVersion\Run')
try {
  if ($null -eq $key -or $key.GetValueNames() -notcontains 'EasyTunnel') {
    @{ exists = $false } | ConvertTo-Json -Compress
  } else {
    $kind = $key.GetValueKind('EasyTunnel').ToString()
    $raw = $key.GetValue('EasyTunnel', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    switch ($kind) {
      'DWord' { $value = $raw.ToString([Globalization.CultureInfo]::InvariantCulture) }
      'QWord' { $value = $raw.ToString([Globalization.CultureInfo]::InvariantCulture) }
      'Binary' { $value = [Convert]::ToBase64String([byte[]]$raw) }
      'None' { $value = [Convert]::ToBase64String([byte[]]$raw) }
      'MultiString' { $value = [string[]]@($raw) }
      'String' { $value = [string]$raw }
      'ExpandString' { $value = [string]$raw }
      default { throw 'Unsupported startup value kind' }
    }
    @{ exists = $true; kind = $kind; value = $value } | ConvertTo-Json -Compress -Depth 4
  }
} finally {
  if ($null -ne $key) { $key.Dispose() }
}
''';

  Future<ProcessResult> _runStartupScript(String script) {
    final arguments = ['-NoProfile', '-NonInteractive', '-Command', script];
    final runner = widget.startupRunner;
    return runner != null
        ? runner('powershell.exe', arguments)
        : Process.run(
            'powershell.exe',
            arguments,
            stdoutEncoding: utf8,
            stderrEncoding: utf8,
          );
  }

  Future<Map<String, dynamic>> _readStartupValue() async {
    try {
      final result = await _runStartupScript(_readStartupScript);
      if (result.exitCode != 0) throw StateError('无法读取开机启动项');
      final state = jsonDecode(result.stdout as String);
      if (state is! Map<String, dynamic> || state['exists'] is! bool) {
        throw StateError('开机启动项数据无效');
      }
      if (state['exists'] == false) return {'exists': false};
      final kind = state['kind'];
      final value = state['value'];
      if (kind == 'MultiString') {
        if (value is! List || value.any((item) => item is! String)) {
          throw StateError('开机启动项数据无效');
        }
      } else {
        if (value is! String ||
            !const [
              'String',
              'ExpandString',
              'DWord',
              'QWord',
              'Binary',
              'None',
            ].contains(kind)) {
          throw StateError('开机启动项数据无效');
        }
        if (kind == 'DWord' || kind == 'QWord') {
          final number = int.tryParse(value);
          if (number == null ||
              (kind == 'DWord' &&
                  (number < -2147483648 || number > 2147483647))) {
            throw StateError('开机启动项数据无效');
          }
        }
        if (kind == 'Binary' || kind == 'None') base64Decode(value);
      }
      return state;
    } catch (_) {
      throw StateError('开机启动项无法核对');
    }
  }

  bool _ownsStartupValue(Map<String, dynamic> state) {
    if (state['exists'] != true || state['kind'] != 'String') return false;
    final path = Platform.resolvedExecutable.toLowerCase();
    final value = (state['value'] as String).trim().toLowerCase();
    return value == path || value == '"$path"' || value.startsWith('"$path" ');
  }

  Future<void> _writeStartupValue(
    Map<String, dynamic> state, {
    Map<String, dynamic>? expected,
  }) async {
    // 删除和补偿只允许改动刚刚核对过的值，避免覆盖另一安装实例的变更。
    final expectedEncoded = base64Encode(utf8.encode(jsonEncode(expected)));
    final encoded = base64Encode(utf8.encode(jsonEncode(state)));
    final script =
        r"$ErrorActionPreference = 'Stop'"
        '\n'
        r'$state = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('
        "'$encoded')) | ConvertFrom-Json\n"
        r'$expected = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('
        "'$expectedEncoded')) | ConvertFrom-Json\n"
        r'''
$path = 'Software\Microsoft\Windows\CurrentVersion\Run'
$key = if ($state.exists) {
  [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($path)
} else {
  [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($path, $true)
}
try {
  if ($null -ne $expected) {
    $present = $null -ne $key -and $key.GetValueNames() -contains 'EasyTunnel'
    if ($expected.exists -ne $present) { throw 'Startup value has changed' }
    if ($present -and ($key.GetValueKind('EasyTunnel').ToString() -ne 'String' -or
        $key.GetValue('EasyTunnel') -cne $expected.value)) { throw 'Startup owner has changed' }
  }
  if ($state.exists) {
    $kind = [Enum]::Parse([Microsoft.Win32.RegistryValueKind], [string]$state.kind)
    switch ([string]$state.kind) {
      'DWord' { $value = [int]::Parse([string]$state.value, [Globalization.CultureInfo]::InvariantCulture) }
      'QWord' { $value = [long]::Parse([string]$state.value, [Globalization.CultureInfo]::InvariantCulture) }
      'Binary' { $value = [Convert]::FromBase64String([string]$state.value) }
      'None' { $value = [Convert]::FromBase64String([string]$state.value) }
      'MultiString' { $value = [string[]]@($state.value) }
      'String' { $value = [string]$state.value }
      'ExpandString' { $value = [string]$state.value }
      default { throw 'Unsupported startup value kind' }
    }
    $key.SetValue('EasyTunnel', $value, $kind)
  } elseif ($null -ne $key) {
    $key.DeleteValue('EasyTunnel', $false)
  }
} finally {
  if ($null -ne $key) { $key.Dispose() }
}
''';
    final result = await _runStartupScript(script);
    if (result.exitCode != 0) throw StateError('无法修改开机启动项');
  }

  void _showSettingsError(TunnelProvider provider, Object error) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '设置保存失败。${provider.describeError(error)}${_startupWarning ?? ''}',
          style: const TextStyle(fontSize: 12),
        ),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 4),
      ),
    );
  }

  Future<void> _updateSettings(Map<String, dynamic> change) async {
    final provider = context.read<TunnelProvider>();
    try {
      await provider.updateSettings(change);
    } catch (error) {
      _showSettingsError(provider, error);
    }
  }

  Future<void> _setStartup(bool enabled) async {
    if (_changingStartup) return;
    final provider = context.read<TunnelProvider>();
    setState(() => _changingStartup = true);
    Map<String, dynamic>? previous;
    final desired = enabled
        ? <String, dynamic>{
            'exists': true,
            'kind': 'String',
            'value': '"${Platform.resolvedExecutable}"',
          }
        : <String, dynamic>{'exists': false};
    var changeAttempted = false;
    try {
      previous = await _readStartupValue();
      if (enabled || _ownsStartupValue(previous)) {
        changeAttempted = true;
        await _writeStartupValue(desired, expected: enabled ? null : previous);
      }
      await provider.updateSettings({'launchAtStartup': enabled});
      _startupObservedExists = null;
      _startupStateUnknown = false;
      _startupWarning = null;
    } catch (error) {
      if (previous != null && changeAttempted) {
        try {
          final current = await _readStartupValue();
          if (current['exists'] == desired['exists'] &&
              current['kind'] == desired['kind'] &&
              current['value'] == desired['value']) {
            await _writeStartupValue(previous, expected: desired);
          }
          _startupObservedExists = null;
          _startupStateUnknown = false;
          _startupWarning = null;
        } catch (_) {
          _startupWarning = '开机启动项恢复失败，请在系统启动应用中核对实际状态。';
          try {
            final actual = await _readStartupValue();
            _startupObservedExists = _ownsStartupValue(actual);
            _startupStateUnknown = false;
          } catch (_) {
            _startupObservedExists = null;
            _startupStateUnknown = true;
          }
        }
      }
      _showSettingsError(provider, error);
    } finally {
      if (mounted) setState(() => _changingStartup = false);
    }
  }

  String _mask(String token) {
    if (token.length <= 8) return token.isEmpty ? '未配置' : '****';
    return '${token.substring(0, 4)}****${token.substring(token.length - 4)}';
  }

  void _openFolder(String path) {
    try {
      if (Platform.isWindows) {
        Process.run('explorer.exe', [path]);
      }
    } catch (_) {}
  }

  Future<void> _setUpdateChannel(String channel) async {
    final provider = context.read<TunnelProvider>();
    try {
      final normalized = UpdateService.normalizeChannel(channel);
      await provider.setUpdateChannel(normalized);
      if (!mounted || provider.settings.updateChannel != normalized) return;
      final result = await provider.checkForUpdates(manual: false);
      if (!mounted ||
          provider.settings.updateChannel != normalized ||
          !identical(provider.updateResult, result)) {
        return;
      }
      final label = UpdateService.channelLabel(normalized);
      final message = result.hasUpdate
          ? '已切换至$label，发现新版本 ${result.latestVersionDisplay}'
          : result.isUpToDate
          ? '已切换至$label，当前已是最新版本'
          : '已切换至$label，检查更新失败，可稍后重试';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(message, style: const TextStyle(fontSize: 12)),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } catch (error) {
      _showSettingsError(provider, error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<TunnelProvider>();
    final settings = provider.settings;
    final dataDir = provider.storage.file.parent.path;
    final binDirPath = provider.deps.binDir.path;

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 顶部标题栏 + 刷新按钮 (对标参考图 2)
          Row(
            children: [
              const Text(
                '设置',
                style: TextStyle(
                  fontSize: 19,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.3,
                  color: Colors.white,
                ),
              ),
              const Spacer(),
              InkWell(
                onTap: () async {
                  await provider.inspectAllPorts();
                  if (provider.canManageCloudflareApi) {
                    final synced = await provider.syncCloudflareAccount();
                    if (!synced) {
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text(
                            '账号同步已由更新的操作接管',
                            style: TextStyle(fontSize: 12),
                          ),
                          behavior: SnackBarBehavior.floating,
                        ),
                      );
                      return;
                    }
                  }
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('配置状态已同步', style: TextStyle(fontSize: 12)),
                      duration: Duration(seconds: 1),
                      behavior: SnackBarBehavior.floating,
                    ),
                  );
                },
                borderRadius: BorderRadius.circular(6),
                child: Container(
                  padding: const EdgeInsets.all(6),
                  decoration: BoxDecoration(
                    color: AppColors.card,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: AppColors.border),
                  ),
                  child: const Icon(
                    Icons.refresh_rounded,
                    size: 14,
                    color: AppColors.textSub,
                  ),
                ),
              ),
            ],
          ),

          const SizedBox(height: 14),

          // 0. 版本与软件更新
          _SettingCard(
            title: '版本与软件更新',
            actionText: provider.isCheckingUpdate ? '检查中...' : '检查更新',
            onAction: () async {
              if (provider.isCheckingUpdate) return;
              final result = await provider.checkForUpdates(manual: true);
              if (!context.mounted) return;
              if (result.hasUpdate) {
                await showUpdateDialog(context, forceCheck: false);
                return;
              }
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    result.isUpToDate
                        ? '当前已是最新版本 ${result.currentVersionDisplay}'
                        : '检查更新失败：${result.errorMessage ?? "请稍后重试"}',
                    style: const TextStyle(fontSize: 12),
                  ),
                  duration: const Duration(seconds: 2),
                  behavior: SnackBarBehavior.floating,
                ),
              );
            },
            child: Column(
              children: [
                Row(
                  children: [
                    const Text(
                      '当前版本',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSub,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      '${provider.currentVersionDisplay} (Build ${UpdateService.appBuildNumber})',
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontFamily: 'Consolas',
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Divider(height: 1, color: Color(0xFF262626)),
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Text(
                      '更新状态',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSub,
                      ),
                    ),
                    const Spacer(),
                    _UpdateStatusBadge(provider: provider),
                    if (provider.updateResult != null &&
                        !provider.isCheckingUpdate) ...[
                      const SizedBox(width: 8),
                      InkWell(
                        onTap: () =>
                            showUpdateDialog(context, forceCheck: false),
                        borderRadius: BorderRadius.circular(4),
                        child: Text(
                          provider.hasUpdateAvailable ? '查看详情' : '查看结果',
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            color: AppColors.sky,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 8),
                const Divider(height: 1, color: Color(0xFF262626)),
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Text(
                      '更新频道',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSub,
                      ),
                    ),
                    const Spacer(),
                    _ChannelChip(
                      label: '稳定版',
                      selected: provider.settings.updateChannel == 'stable',
                      onTap: () => _setUpdateChannel('stable'),
                    ),
                    const SizedBox(width: 6),
                    _ChannelChip(
                      label: '候选版',
                      selected: provider.settings.updateChannel == 'rc',
                      onTap: () => _setUpdateChannel('rc'),
                    ),
                    const SizedBox(width: 6),
                    _ChannelChip(
                      label: '测试版',
                      selected: provider.settings.updateChannel == 'beta',
                      onTap: () => _setUpdateChannel('beta'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Divider(height: 1, color: Color(0xFF262626)),
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '启动时自动检查更新',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: AppColors.textMain,
                            ),
                          ),
                          SizedBox(height: 2),
                          Text(
                            '后台静默检查最新版本，不会打断正在运行的隧道',
                            style: TextStyle(
                              fontSize: 10.5,
                              color: AppColors.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    ModernSwitch(
                      value: settings.autoCheckUpdates,
                      onChanged: (v) =>
                          _updateSettings({'autoCheckUpdates': v}),
                    ),
                  ],
                ),
                if (provider.hasUpdateAvailable &&
                    provider.updateResult != null) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 9,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF172235),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: AppColors.blue.withValues(alpha: 0.45),
                      ),
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.system_update_rounded,
                          size: 15,
                          color: AppColors.blueLight,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '发现新版本 ${provider.updateResult!.latestVersionDisplay}（${provider.updateResult!.sourceLabel}）',
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: Colors.white,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        InkWell(
                          onTap: () =>
                              showUpdateDialog(context, forceCheck: false),
                          borderRadius: BorderRadius.circular(6),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.blue,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: const Text(
                              '查看更新',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),

          const SizedBox(height: 10),

          // 1. 调用观测 (对标参考图 2 第一张卡片)
          _SettingCard(
            title: '调用观测',
            child: Row(
              children: [
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '详细模式',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                      SizedBox(height: 2),
                      Text(
                        '额外保存完整请求和流响应；默认只保存时间、状态与用量。',
                        style: TextStyle(
                          fontSize: 11,
                          color: AppColors.textSub,
                        ),
                      ),
                    ],
                  ),
                ),
                ModernSwitch(
                  value: settings.detailedLogs,
                  onChanged: (v) => _updateSettings({'detailedLogs': v}),
                ),
              ],
            ),
          ),

          const SizedBox(height: 10),

          // 2. 端口设置 (对标参考图 2 第二张卡片)
          _SettingCard(
            title: '端口设置',
            actionText: '编辑',
            onAction: () => showDialog(
              context: context,
              builder: (_) => const PortConfigDialog(),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Text(
                      '指标起始端口',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSub,
                      ),
                    ),
                    const SizedBox(width: 16),
                    Text(
                      '${settings.metricsPort}',
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontFamily: 'Consolas',
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(width: 32),
                    const Text(
                      '健康巡检',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSub,
                      ),
                    ),
                    const SizedBox(width: 16),
                    Text(
                      '每 ${settings.inspectIntervalSeconds} 秒',
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontFamily: 'Consolas',
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                const Text(
                  '每条 Cloudflare 隧道会从此起始端口自动分配独立的本地指标端口；健康巡检间隔修改后立即生效。',
                  style: TextStyle(fontSize: 10.5, color: AppColors.textMuted),
                ),
              ],
            ),
          ),

          const SizedBox(height: 10),

          // 3. 穿透服务凭证 (对标参考图 2 的双列配置风格)
          _SettingCard(
            title: '穿透服务凭证',
            actionText: '编辑',
            onAction: () => showDialog(
              context: context,
              builder: (_) =>
                  const EngineConfigDialog(engine: EngineType.cloudflare),
            ),
            child: Column(
              children: [
                Row(
                  children: [
                    const Text(
                      'Cloudflare 模式',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSub,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      provider.isCloudflareApiMode
                          ? 'API 全自动（独立 Tunnel）'
                          : '手动 Tunnel Token',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: provider.isCloudflareApiMode
                            ? AppColors.sky
                            : AppColors.amber,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Divider(height: 1, color: Color(0xFF262626)),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Text(
                      provider.isCloudflareApiMode
                          ? 'Cloudflare API Token'
                          : 'Cloudflare Tunnel Token',
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSub,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      _mask(
                        provider.isCloudflareApiMode
                            ? settings.cloudflareApiToken
                            : settings.cloudflareToken,
                      ),
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontFamily: 'Consolas',
                        color: Colors.white,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Divider(height: 1, color: Color(0xFF262626)),
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Text(
                      '本机设备标识',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSub,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      provider.deviceShortId,
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontFamily: 'Consolas',
                        color: Colors.white,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Divider(height: 1, color: Color(0xFF262626)),
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Text(
                      'ngrok Authtoken',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSub,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      _mask(settings.ngrokToken),
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontFamily: 'Consolas',
                        color: Colors.white,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),

          const SizedBox(height: 10),

          _SettingCard(
            title: '数据与环境依赖存储目录',
            child: Column(
              children: [
                Row(
                  children: [
                    const Text(
                      '配置与统计目录',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSub,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        dataDir,
                        style: const TextStyle(
                          fontSize: 11,
                          fontFamily: 'Consolas',
                          color: Colors.white,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    InkWell(
                      onTap: () => _openFolder(dataDir),
                      borderRadius: BorderRadius.circular(4),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFF262626),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: AppColors.borderLight),
                        ),
                        child: const Text(
                          '打开目录',
                          style: TextStyle(
                            fontSize: 10.5,
                            color: AppColors.sky,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Divider(height: 1, color: Color(0xFF262626)),
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Text(
                      '依赖程序目录',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSub,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        binDirPath,
                        style: const TextStyle(
                          fontSize: 11,
                          fontFamily: 'Consolas',
                          color: Colors.white,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    InkWell(
                      onTap: () => _openFolder(binDirPath),
                      borderRadius: BorderRadius.circular(4),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFF262626),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: AppColors.borderLight),
                        ),
                        child: const Text(
                          '打开目录',
                          style: TextStyle(
                            fontSize: 10.5,
                            color: AppColors.sky,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),

          const SizedBox(height: 10),

          // 5. 系统偏好设置 (优雅极简 ModernSwitch，彻底告别粗大丑陋按钮！)
          _SettingCard(
            title: '系统偏好设置',
            child: Column(
              children: [
                Row(
                  children: [
                    const Text(
                      '关闭窗口行为',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSub,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      settings.closeToTray ? '最小化到系统托盘' : '直接退出程序',
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(width: 10),
                    ModernSwitch(
                      value: settings.closeToTray,
                      onChanged: (v) => _updateSettings({'closeToTray': v}),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                const Divider(height: 1, color: Color(0xFF262626)),
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Text(
                      '开机自启动',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSub,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      _changingStartup
                          ? '正在设置'
                          : _startupStateUnknown
                          ? '启动项状态待核对'
                          : _startupObservedExists != null
                          ? (_startupObservedExists!
                                ? '启动项存在，配置待核对'
                                : '启动项不存在，配置待核对')
                          : settings.launchAtStartup
                          ? '已启用'
                          : '未启用',
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(width: 10),
                    ModernSwitch(
                      value: _startupObservedExists ?? settings.launchAtStartup,
                      onChanged: _setStartup,
                    ),
                  ],
                ),
                if (_startupWarning != null) ...[
                  const SizedBox(height: 6),
                  Text(
                    _startupWarning!,
                    style: const TextStyle(
                      fontSize: 11,
                      color: AppColors.amber,
                    ),
                  ),
                ],
              ],
            ),
          ),

          const SizedBox(height: 10),

          // 6. 本地穿透依赖
          _SettingCard(
            title: '本地穿透依赖组件',
            actionText: '重新检测',
            onAction: () async {
              await provider.recheckDependencies();
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('穿透依赖检测完毕', style: TextStyle(fontSize: 12)),
                  duration: Duration(seconds: 1),
                  behavior: SnackBarBehavior.floating,
                ),
              );
            },
            child: Row(
              children: [
                _DepPill(
                  name: 'cloudflared.exe',
                  ready: provider.cloudflaredReady,
                ),
                const SizedBox(width: 14),
                _DepPill(name: 'ngrok.exe', ready: provider.ngrokReady),
                const Spacer(),
                Text(
                  provider.cloudflaredReady && provider.ngrokReady
                      ? '全部组件就绪'
                      : '组件检测就绪',
                  style: const TextStyle(
                    fontSize: 10.5,
                    color: AppColors.textMuted,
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

class _SettingCard extends StatelessWidget {
  final String title;
  final String? actionText;
  final VoidCallback? onAction;
  final Widget child;

  const _SettingCard({
    required this.title,
    this.actionText,
    this.onAction,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
              const Spacer(),
              if (actionText != null && onAction != null)
                InkWell(
                  onTap: onAction,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 2,
                    ),
                    child: Text(
                      actionText!,
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        color: AppColors.sky,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          child,
        ],
      ),
    );
  }
}

class _DepPill extends StatelessWidget {
  final String name;
  final bool ready;

  const _DepPill({required this.name, required this.ready});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: ready
            ? AppColors.green.withValues(alpha: 0.1)
            : AppColors.amber.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(
          color: ready
              ? AppColors.green.withValues(alpha: 0.3)
              : AppColors.amber.withValues(alpha: 0.3),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 5,
            height: 5,
            decoration: BoxDecoration(
              color: ready ? AppColors.green : AppColors.amber,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 5),
          Text(
            name,
            style: TextStyle(
              fontSize: 10.5,
              fontFamily: 'Consolas',
              fontWeight: FontWeight.w600,
              color: ready ? AppColors.green : AppColors.amber,
            ),
          ),
        ],
      ),
    );
  }
}

class _UpdateStatusBadge extends StatelessWidget {
  final TunnelProvider provider;

  const _UpdateStatusBadge({required this.provider});

  @override
  Widget build(BuildContext context) {
    final checking = provider.isCheckingUpdate;
    final result = provider.updateResult;
    final hasUpdate = provider.hasUpdateAvailable;

    final Color color;
    final String label;
    if (checking) {
      color = AppColors.sky;
      label = '检查中...';
    } else if (hasUpdate && result != null) {
      color = AppColors.blueLight;
      label = '发现新版本 ${result.latestVersionDisplay}';
    } else if (result != null && result.isUpToDate) {
      color = AppColors.green;
      label = '已是最新版本';
    } else if (result != null && result.isFailed) {
      color = AppColors.amber;
      label = '检查失败';
    } else {
      color = AppColors.textMuted;
      label = '未检查';
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (checking)
            SizedBox(
              width: 9,
              height: 9,
              child: CircularProgressIndicator(strokeWidth: 1.3, color: color),
            )
          else
            Container(
              width: 5,
              height: 5,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

class _ChannelChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _ChannelChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(5),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: selected
              ? AppColors.blue.withValues(alpha: 0.16)
              : const Color(0xFF181818),
          borderRadius: BorderRadius.circular(5),
          border: Border.all(
            color: selected ? AppColors.blue : AppColors.border,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 10.5,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: selected ? Colors.white : AppColors.textSub,
          ),
        ),
      ),
    );
  }
}

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../models/tunnel_model.dart';
import '../../providers/tunnel_provider.dart';
import '../../services/cloudflare_api_service.dart';
import '../../theme.dart';
import 'cloudflare_conflict_dialog.dart';
import 'edit_tunnel_dialog.dart';

class TunnelCard extends StatelessWidget {
  final TunnelModel tunnel;

  const TunnelCard({super.key, required this.tunnel});

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<TunnelProvider>();
    final portStatus = provider.portStatuses[tunnel.id];
    final orphan = provider.isOrphanOccupied(tunnel);
    final queued = provider.isQuickTunnelQueued(tunnel.id);

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 头部行：服务名称、提供商标签、状态标签、Docker 标签、右侧操作
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 14, 10),
            child: Row(
              children: [
                // 标题与标签组：空间不足时优先压缩名称与容器标签，操作按钮保持完整
                Expanded(
                  child: Row(
                    children: [
                      // 服务名称
                      Flexible(
                        child: Tooltip(
                          message: tunnel.name,
                          waitDuration: const Duration(milliseconds: 400),
                          child: Text(
                            tunnel.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                              letterSpacing: -0.2,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),

                      // 穿透类型微标
                      _ProviderBadge(provider: tunnel.provider, mode: tunnel.mode),
                      const SizedBox(width: 6),

                      // 状态微标
                      _StatusBadge(
                        status: tunnel.status,
                        pid: tunnel.processPid,
                        isQueued: queued,
                        queuePaused: queued && provider.quickQueuePaused,
                        cooldownSeconds: queued
                            ? provider.quickCooldownRemainingSeconds
                            : 0,
                      ),

                      // Docker 容器微标
                      if (tunnel.dockerContainerName != null) ...[
                        const SizedBox(width: 6),
                        Flexible(child: _TagChip(tunnel.dockerContainerName!)),
                      ],
                    ],
                  ),
                ),

                const SizedBox(width: 10),

                // 实时日志按钮
                _ActionButton(
                  icon: Icons.terminal_rounded,
                  label: '实时日志',
                  active: provider.selectedLogTunnelId == tunnel.id,
                  onTap: () => provider.selectedLogTunnelId = tunnel.id,
                ),
                const SizedBox(width: 6),

                // 启动 / 停止 主按钮
                _StartStopButton(tunnel: tunnel),

                const SizedBox(width: 4),

                // 更多菜单
                _MoreMenu(tunnel: tunnel),
              ],
            ),
          ),

          const Divider(height: 1, color: AppColors.border),

          // 第二行：目标端口与监听状态 (极简、无冗余 emoji)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              children: [
                _PortChip('127.0.0.1:${provider.activeTargetPort(tunnel)}'),
                const SizedBox(width: 10),
                Flexible(
                  child: _PortHealth(
                    tunnel: tunnel,
                    orphan: orphan,
                    inUse: portStatus?.inUse,
                    processName: portStatus?.processName,
                    pid: portStatus?.pid,
                  ),
                ),
                if (tunnel.status == TunnelStatus.running) ...[
                  const SizedBox(width: 10),
                  // 空间不足时等比缩小指标徽标，保证端口状态优先显示完整。
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: _TunnelMetricsBadge(tunnel: tunnel),
                    ),
                  ),
                ],
              ],
            ),
          ),

          if (provider.hasPendingTunnelConfiguration(tunnel)) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Text(
                '修改待生效，下次启动使用已保存的配置',
                style: TextStyle(fontSize: 11, color: AppColors.amber),
              ),
            ),
          ],

          // 公网地址栏
          if (tunnel.publicUrl != null) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: _UrlBar(url: tunnel.publicUrl!),
            ),
          ],

          // Cloudflare 独立 Tunnel 标识行
          if (tunnel.provider == 'cloudflare' &&
              tunnel.mode == 'custom' &&
              tunnel.hasDedicatedCloudflareTunnel) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: _CloudflareBindingRow(tunnel: tunnel),
            ),
          ],

          // 云端 Tunnel 缺失告警
          if (provider.isCloudflareTunnelMissing(tunnel)) ...[
            Container(
              margin: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: AppColors.red.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: AppColors.red.withValues(alpha: 0.3)),
              ),
              child: const Row(
                children: [
                  Icon(Icons.cloud_off_rounded, size: 13, color: AppColors.red),
                  SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '绑定的 Cloudflare Tunnel 在云端未找到，可能已在 Dashboard 被删除，请重新创建或切换绑定。',
                      style: TextStyle(fontSize: 11, color: AppColors.red),
                    ),
                  ),
                ],
              ),
            ),
          ],

          // 跨设备便携目录配置归属提醒（避免复制便携目录后双机并发使用同一 Token）
          if (tunnel.managedByApp &&
              tunnel.ownerDeviceId != null &&
              tunnel.ownerDeviceId!.isNotEmpty &&
              provider.deviceId.isNotEmpty &&
              tunnel.ownerDeviceId != provider.deviceId) ...[
            Container(
              margin: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: AppColors.amber.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: AppColors.amber.withValues(alpha: 0.3)),
              ),
              child: const Row(
                children: [
                  Icon(Icons.devices_other_rounded,
                      size: 13, color: AppColors.amber),
                  SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '该独立 Tunnel 由另一台设备创建（可能来自复制的便携目录）。若两台设备同时启动此记录将共用同一连接，请确认原设备已停用或重新新建。',
                      style: TextStyle(fontSize: 10.5, color: AppColors.amber),
                    ),
                  ),
                ],
              ),
            ),
          ],

          // 旧版共享 Tunnel 迁移提示
          if (tunnel.isLegacySharedCloudflare) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: _LegacyMigrationBanner(tunnel: tunnel),
            ),
          ],

          // 错误信息栏（含结构化错误码与一键操作）
          if (tunnel.status == TunnelStatus.error && tunnel.lastError != null) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: _TunnelErrorBanner(tunnel: tunnel),
            ),
          ],
        ],
      ),
    );
  }
}

class _PortHealth extends StatelessWidget {
  final TunnelModel tunnel;
  final bool orphan;
  final bool? inUse;
  final String? processName;
  final int? pid;

  const _PortHealth({
    required this.tunnel,
    required this.orphan,
    this.inUse,
    this.processName,
    this.pid,
  });

  @override
  Widget build(BuildContext context) {
    final provider = context.read<TunnelProvider>();

    // 1. 真正的孤儿旧隧道进程冲突 (cloudflared/ngrok)
    if (orphan) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: AppColors.amber.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: AppColors.amber.withValues(alpha: 0.35)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 5,
                  height: 5,
                  decoration: const BoxDecoration(
                    color: AppColors.amber,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    '残留进程: ${processName ?? "cloudflared"} (PID: $pid)',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 11,
                      fontFamily: 'Consolas',
                      color: AppColors.amber,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          InkWell(
            onTap: () => provider.killOccupant(tunnel.id),
            borderRadius: BorderRadius.circular(4),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
              decoration: BoxDecoration(
                color: AppColors.red,
                borderRadius: BorderRadius.circular(4),
              ),
              child: const Text(
                '释放端口',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ),
          ),
        ],
      );
    }

    // 2. 检测中
    if (inUse == null) {
      return const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 8,
            height: 8,
            child: CircularProgressIndicator(strokeWidth: 1.5, color: AppColors.textMuted),
          ),
          SizedBox(width: 5),
          Text('检测中...', style: TextStyle(fontSize: 11, color: AppColors.textMuted)),
        ],
      );
    }

    // 3. Docker 代理监听中
    final isDocker = tunnel.dockerContainerName != null ||
        (processName?.toLowerCase().contains('docker') ?? false);

    if (inUse == true && isDocker) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: AppColors.green.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: AppColors.green.withValues(alpha: 0.3)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 5,
              height: 5,
              decoration: const BoxDecoration(
                color: AppColors.green,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 5),
            const Text(
              'Docker 代理就绪',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: AppColors.green,
              ),
            ),
          ],
        ),
      );
    }

    // 4. 普通本地服务监听中 (node, python, etc.)
    if (inUse == true) {
      final isRunning = tunnel.status == TunnelStatus.running;
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: isRunning
              ? AppColors.green.withValues(alpha: 0.1)
              : AppColors.sky.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(
            color: isRunning
                ? AppColors.green.withValues(alpha: 0.3)
                : AppColors.sky.withValues(alpha: 0.3),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 5,
              height: 5,
              decoration: BoxDecoration(
                color: isRunning ? AppColors.green : AppColors.sky,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                isRunning
                    ? '本地端口正常'
                    : '本地服务已就绪: ${processName ?? ""}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  color: isRunning ? AppColors.green : AppColors.sky,
                ),
              ),
            ),
          ],
        ),
      );
    }

    // 5. 端口空闲
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 5,
          height: 5,
          decoration: const BoxDecoration(
            color: AppColors.textMuted,
            shape: BoxShape.circle,
          ),
        ),
        const SizedBox(width: 5),
        const Text(
          '端口空闲',
          style: TextStyle(fontSize: 11, color: AppColors.textMuted),
        ),
      ],
    );
  }
}

class _UrlBar extends StatelessWidget {
  final String url;

  const _UrlBar({required this.url});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xFF141414),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: AppColors.border),
      ),
      child: Row(
        children: [
          const Text(
            '公网入口',
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: AppColors.textSub,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: SelectableText(
              url,
              style: const TextStyle(
                fontSize: 11.5,
                fontFamily: 'Consolas',
                fontWeight: FontWeight.w600,
                color: AppColors.sky,
              ),
            ),
          ),
          InkWell(
            onTap: () {
              Clipboard.setData(ClipboardData(text: url));
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text('已复制: $url', style: const TextStyle(fontSize: 11)),
                  duration: const Duration(seconds: 1),
                  behavior: SnackBarBehavior.floating,
                ),
              );
            },
            borderRadius: BorderRadius.circular(4),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
              decoration: BoxDecoration(
                color: const Color(0xFF1F1F1F),
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: AppColors.border),
              ),
              child: const Text('复制', style: TextStyle(fontSize: 10.5, color: AppColors.textSub)),
            ),
          ),
          const SizedBox(width: 5),
          InkWell(
            onTap: () {
              final uri = Uri.tryParse(url.trim());
              if (uri == null ||
                  (uri.scheme != 'http' && uri.scheme != 'https') ||
                  uri.host.isEmpty) {
                return;
              }
              Process.run('explorer.exe', [uri.toString()]);
            },
            borderRadius: BorderRadius.circular(4),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
              decoration: BoxDecoration(
                color: AppColors.blue.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: AppColors.blue.withValues(alpha: 0.4)),
              ),
              child: const Text('打开', style: TextStyle(fontSize: 10.5, color: AppColors.sky)),
            ),
          ),
        ],
      ),
    );
  }
}

class _StartStopButton extends StatelessWidget {
  final TunnelModel tunnel;

  const _StartStopButton({required this.tunnel});

  @override
  Widget build(BuildContext context) {
    final provider = context.read<TunnelProvider>();
    final queued = provider.isQuickTunnelQueued(tunnel.id);
    final running = tunnel.status == TunnelStatus.running ||
        tunnel.status == TunnelStatus.starting ||
        tunnel.status == TunnelStatus.reconnecting ||
        tunnel.processPid != null ||
        queued;

    return InkWell(
      onTap: () async {
        if (running) {
          final stopped = await provider.stopTunnel(tunnel.id);
          if (!stopped && context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  '停止「${tunnel.name}」失败，旧进程仍在运行，请检查权限或手动结束进程',
                  style: const TextStyle(fontSize: 12),
                ),
                behavior: SnackBarBehavior.floating,
                backgroundColor: const Color(0xFF3A1D1D),
              ),
            );
          }
        } else {
          await provider.startTunnel(tunnel.id);
        }
      },
      borderRadius: BorderRadius.circular(6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5.5),
        decoration: BoxDecoration(
          color: running ? const Color(0xFF261C1C) : AppColors.blue,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: running ? AppColors.red.withValues(alpha: 0.5) : AppColors.blue,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              running ? Icons.stop_rounded : Icons.play_arrow_rounded,
              size: 13,
              color: running ? AppColors.red : Colors.white,
            ),
            const SizedBox(width: 4),
            Text(
              queued && tunnel.processPid == null
                  ? '取消排队'
                  : running
                      ? '停止'
                      : '启动',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: running ? AppColors.red : Colors.white,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ActionButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  const _ActionButton({
    required this.icon,
    required this.label,
    this.active = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: active ? const Color(0xFF262626) : const Color(0xFF1A1A1A),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: active ? AppColors.borderLight : AppColors.border,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 12, color: active ? AppColors.sky : AppColors.textSub),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                color: active ? Colors.white : AppColors.textSub,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MoreMenu extends StatelessWidget {
  final TunnelModel tunnel;

  const _MoreMenu({required this.tunnel});

  @override
  Widget build(BuildContext context) {
    final provider = context.read<TunnelProvider>();

    return PopupMenuButton<String>(
      icon: Container(
        width: 26,
        height: 26,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: AppColors.border),
        ),
        child: const Icon(Icons.more_horiz_rounded, size: 14, color: AppColors.textSub),
      ),
      color: const Color(0xFF1E1E1E),
      elevation: 10,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: const BorderSide(color: AppColors.borderLight),
      ),
      onSelected: (v) async {
        if (v == 'edit') {
          await showDialog(
            context: context,
            builder: (_) => EditTunnelDialog(tunnel: tunnel),
          );
        } else if (v == 'migrate') {
          await _migrateLegacyTunnel(context, provider, tunnel);
        } else if (v == 'copy_port') {
          Clipboard.setData(
            ClipboardData(text: '127.0.0.1:${provider.activeTargetPort(tunnel)}'),
          );
        } else if (v == 'delete') {
          final isManagedDedicated =
              tunnel.managedByApp && tunnel.hasDedicatedCloudflareTunnel;
          final canDeleteCloud =
              isManagedDedicated && provider.canManageCloudflareApi;

          // 默认取消勾选，避免误删仍在被其他设备或域名使用的云端资源。
          bool deleteCloud = false;
          final confirmed = await showDialog<bool>(
            context: context,
            builder: (ctx) => StatefulBuilder(
              builder: (ctx, setDialogState) => AlertDialog(
                backgroundColor: const Color(0xFF1E1E1E),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: const BorderSide(color: AppColors.borderLight),
                ),
                title: const Text(
                  '删除隧道',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
                ),
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '确定删除隧道「${tunnel.name}」吗？',
                      style: const TextStyle(fontSize: 12, color: AppColors.textSub),
                    ),
                    if (isManagedDedicated) ...[
                      const SizedBox(height: 12),
                      InkWell(
                        onTap: canDeleteCloud
                            ? () => setDialogState(() => deleteCloud = !deleteCloud)
                            : null,
                        borderRadius: BorderRadius.circular(6),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            SizedBox(
                              width: 18,
                              height: 18,
                              child: Checkbox(
                                value: deleteCloud,
                                onChanged: canDeleteCloud
                                    ? (val) => setDialogState(
                                          () => deleteCloud = val ?? false,
                                        )
                                    : null,
                                activeColor: AppColors.red,
                                side: const BorderSide(color: AppColors.borderLight),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '同时删除 Cloudflare 云端独立 Tunnel 与 DNS 记录',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: canDeleteCloud
                                          ? Colors.white
                                          : AppColors.textMuted,
                                    ),
                                  ),
                                  if (!canDeleteCloud)
                                    const Padding(
                                      padding: EdgeInsets.only(top: 2),
                                      child: Text(
                                        '当前未处于 Cloudflare API 模式，仅移除本地记录。',
                                        style: TextStyle(
                                          fontSize: 10.5,
                                          color: AppColors.textMuted,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ] else if (tunnel.provider == 'cloudflare' &&
                        tunnel.mode == 'custom') ...[
                      const SizedBox(height: 8),
                      const Text(
                        '此操作仅移除本地记录，不会删除外部或共享的 Cloudflare Tunnel 与 DNS 记录。',
                        style: TextStyle(fontSize: 11, color: AppColors.textMuted),
                      ),
                    ],
                  ],
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('取消', style: TextStyle(color: AppColors.textSub)),
                  ),
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('删除', style: TextStyle(color: AppColors.red)),
                  ),
                ],
              ),
            ),
          );
          if (confirmed == true) {
            try {
              await provider.removeTunnel(
                tunnel.id,
                deleteCloudResources: isManagedDedicated && deleteCloud,
              );
            } catch (e) {
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    '删除失败: $e',
                    style: const TextStyle(fontSize: 12),
                  ),
                  behavior: SnackBarBehavior.floating,
                  backgroundColor: const Color(0xFF3A1D1D),
                ),
              );
            }
          }
        }
      },
      itemBuilder: (_) => [
        const PopupMenuItem(
          value: 'edit',
          height: 34,
          child: Text('编辑隧道配置', style: TextStyle(fontSize: 11)),
        ),
        if (tunnel.isLegacySharedCloudflare && provider.canManageCloudflareApi)
          const PopupMenuItem(
            value: 'migrate',
            height: 34,
            child: Text(
              '迁移为独立 Tunnel',
              style: TextStyle(fontSize: 11, color: AppColors.amber),
            ),
          ),
        const PopupMenuItem(
          value: 'copy_port',
          height: 34,
          child: Text('复制本地地址', style: TextStyle(fontSize: 11)),
        ),
        const PopupMenuDivider(height: 1),
        const PopupMenuItem(
          value: 'delete',
          height: 34,
          child: Text('删除隧道', style: TextStyle(fontSize: 11, color: AppColors.red)),
        ),
      ],
    );
  }
}

String _migrationStatusMessage(TunnelModel tunnel) {
  final status = switch (tunnel.status) {
    TunnelStatus.running => '新代理已连接',
    TunnelStatus.starting => '新代理启动中，请等待连接确认',
    _ => '隧道保持停止，可稍后手动启动',
  };
  return '隧道「${tunnel.name}」的独立 Tunnel 配置和 DNS 已保存，$status';
}

Future<bool> _migrateLegacyTunnel(
  BuildContext context,
  TunnelProvider provider,
  TunnelModel tunnel,
) async {
  try {
    await provider.migrateLegacyCloudflareTunnel(tunnel.id);
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            _migrationStatusMessage(tunnel),
            style: const TextStyle(fontSize: 12),
          ),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 2),
        ),
      );
    }
    return true;
  } on CloudflareDnsConflictException catch (conflict) {
    if (!context.mounted) return false;
    final confirmed = await showCloudflareDnsConflictDialog(
      context,
      conflict,
      isMigration: true,
    );
    if (!confirmed) return false;
    try {
      await provider.migrateLegacyCloudflareTunnel(
        tunnel.id,
        allowOverwriteDns: true,
      );
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              _migrationStatusMessage(tunnel),
              style: const TextStyle(fontSize: 12),
            ),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 2),
          ),
        );
      }
      return true;
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              e is CloudflareTunnelSwitchException ? e.message : '迁移失败: $e',
              style: const TextStyle(fontSize: 12),
            ),
            behavior: SnackBarBehavior.floating,
            backgroundColor: const Color(0xFF3A1D1D),
          ),
        );
      }
      return false;
    }
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            e is CloudflareTunnelSwitchException ? e.message : '迁移失败: $e',
            style: const TextStyle(fontSize: 12),
          ),
          behavior: SnackBarBehavior.floating,
          backgroundColor: const Color(0xFF3A1D1D),
        ),
      );
    }
    return false;
  }
}

class _CloudflareBindingRow extends StatelessWidget {
  final TunnelModel tunnel;

  const _CloudflareBindingRow({required this.tunnel});

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<TunnelProvider>();
    final ownerAccount = tunnel.cloudflareAccountId?.trim() ?? '';
    final activeAccount = provider.settings.cloudflareAccountId.trim();
    final otherAccount = ownerAccount.isNotEmpty &&
        activeAccount.isNotEmpty &&
        ownerAccount != activeAccount;
    final verified = ownerAccount.isNotEmpty &&
        ownerAccount == activeAccount &&
        provider.hasCurrentCloudflareSnapshot;
    final tunnelLabel = tunnel.cloudflareTunnelName?.isNotEmpty == true
        ? tunnel.cloudflareTunnelName!
        : (tunnel.cloudflareTunnelId ?? '自定义 Token');
    final badgeText = otherAccount
        ? '属于其他账号'
        : !verified
            ? '待核对'
            : tunnel.managedByApp
                ? (tunnel.autoGeneratedDomain ? '自动专属' : '独立托管')
                : '外部绑定';
    final badgeColor = otherAccount || !verified
        ? AppColors.amber
        : tunnel.managedByApp
            ? (tunnel.autoGeneratedDomain ? AppColors.green : AppColors.sky)
            : AppColors.textSub;

    return Row(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: badgeColor.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: badgeColor.withValues(alpha: 0.3)),
          ),
          child: Text(
            badgeText,
            style: TextStyle(
              fontSize: 9.5,
              fontWeight: FontWeight.w600,
              color: badgeColor,
            ),
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Tooltip(
            message: 'Cloudflare Tunnel: $tunnelLabel',
            waitDuration: const Duration(milliseconds: 400),
            child: Text(
              'Tunnel: $tunnelLabel',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 10.5,
                fontFamily: 'Consolas',
                color: AppColors.textMuted,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _LegacyMigrationBanner extends StatefulWidget {
  final TunnelModel tunnel;

  const _LegacyMigrationBanner({required this.tunnel});

  @override
  State<_LegacyMigrationBanner> createState() => _LegacyMigrationBannerState();
}

class _LegacyMigrationBannerState extends State<_LegacyMigrationBanner> {
  bool _migrating = false;

  Future<void> _handleMigrate() async {
    if (_migrating) return;
    setState(() => _migrating = true);
    final provider = context.read<TunnelProvider>();
    try {
      await _migrateLegacyTunnel(context, provider, widget.tunnel);
    } finally {
      if (mounted) {
        setState(() => _migrating = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<TunnelProvider>();
    final canMigrate = provider.canManageCloudflareApi;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: AppColors.amber.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: AppColors.amber.withValues(alpha: 0.3)),
      ),
      child: Row(
        children: [
          const Icon(Icons.upgrade_rounded, size: 14, color: AppColors.amber),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              canMigrate
                  ? '旧版共享 Tunnel，建议升级为独立 Tunnel 以避免多隧道或多设备冲突。'
                  : '旧版共享 Tunnel，请在设置中配置 Cloudflare API Token 后一键升级。',
              style: const TextStyle(fontSize: 10.5, color: AppColors.amber),
            ),
          ),
          if (canMigrate) ...[
            const SizedBox(width: 8),
            InkWell(
              onTap: _migrating ? null : _handleMigrate,
              borderRadius: BorderRadius.circular(4),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: AppColors.amber.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: AppColors.amber.withValues(alpha: 0.45)),
                ),
                child: _migrating
                    ? const SizedBox(
                        width: 11,
                        height: 11,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.5,
                          color: AppColors.amber,
                        ),
                      )
                    : const Text(
                        '迁移为独立 Tunnel',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: AppColors.amber,
                        ),
                      ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ProviderBadge extends StatelessWidget {
  final String provider;
  final String mode;

  const _ProviderBadge({required this.provider, required this.mode});

  @override
  Widget build(BuildContext context) {
    final isCf = provider == 'cloudflare';
    final label = isCf ? (mode == 'custom' ? 'Cloudflare 专属' : 'Cloudflare 快速') : 'ngrok';
    final color = isCf ? AppColors.amber : AppColors.indigo;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  final TunnelStatus status;
  final int? pid;
  final bool isQueued;
  final bool queuePaused;
  final int cooldownSeconds;

  const _StatusBadge({
    required this.status,
    this.pid,
    this.isQueued = false,
    this.queuePaused = false,
    this.cooldownSeconds = 0,
  });

  @override
  Widget build(BuildContext context) {
    final (color, label) = isQueued
        ? (
            AppColors.amber,
            queuePaused
                ? '排队已暂停'
                : cooldownSeconds > 0
                    ? '冷却排队 (${cooldownSeconds}s)'
                    : '排队申请中...',
          )
        : switch (status) {
            TunnelStatus.running =>
              (AppColors.green, '运行中${pid != null ? " ($pid)" : ""}'),
            TunnelStatus.starting => (AppColors.blue, '启动中...'),
            TunnelStatus.reconnecting => (AppColors.amber, '重连中...'),
            TunnelStatus.error => (AppColors.red, '异常'),
            TunnelStatus.stopped => (AppColors.textMuted, '已停止'),
          };

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 5,
            height: 5,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w500,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

class _TagChip extends StatelessWidget {
  final String text;

  const _TagChip(this.text);

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: '容器: $text',
      waitDuration: const Duration(milliseconds: 400),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
        decoration: BoxDecoration(
          color: const Color(0xFF1E1E1E),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: AppColors.border),
        ),
        child: Text(
          '容器: $text',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          softWrap: false,
          style: const TextStyle(
            fontSize: 10,
            fontFamily: 'Consolas',
            color: AppColors.textSub,
          ),
        ),
      ),
    );
  }
}

class _PortChip extends StatelessWidget {
  final String text;

  const _PortChip(this.text);

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: const Color(0xFF141414),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: AppColors.border),
      ),
      child: Text(
        text,
        style: const TextStyle(
          fontSize: 11,
          fontFamily: 'Consolas',
          fontWeight: FontWeight.w600,
          color: AppColors.textMain,
        ),
      ),
    );
  }
}

class _TunnelMetricsBadge extends StatelessWidget {
  final TunnelModel tunnel;

  const _TunnelMetricsBadge({required this.tunnel});

  @override
  Widget build(BuildContext context) {
    final latency = tunnel.avgLatencyMs > 0 ? tunnel.avgLatencyMs : tunnel.lastLatencyMs;
    final Color latColor = latency == 0
        ? AppColors.textMuted
        : (latency < 60 ? AppColors.green : (latency < 150 ? AppColors.sky : AppColors.amber));

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: const Color(0xFF141414),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: AppColors.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.bolt_rounded, size: 12, color: latColor),
          const SizedBox(width: 4),
          Text(
            '延迟: ${tunnel.latencyDisplay}',
            style: TextStyle(
              fontSize: 10.5,
              fontFamily: 'Consolas',
              fontWeight: FontWeight.w600,
              color: latColor,
            ),
          ),
          const SizedBox(width: 8),
          Text(
            '请求: ${tunnel.requestCount} 次',
            style: const TextStyle(
              fontSize: 10.5,
              fontFamily: 'Consolas',
              color: AppColors.textSub,
            ),
          ),
          if (tunnel.requestCount > 0) ...[
            const SizedBox(width: 8),
            Text(
              '成功率: ${(tunnel.successRate * 100).toStringAsFixed(0)}%',
              style: const TextStyle(
                fontSize: 10.5,
                fontFamily: 'Consolas',
                color: AppColors.green,
              ),
            ),
          ],
          if (tunnel.lastProbeOk == false) ...[
            const SizedBox(width: 8),
            const Tooltip(
              message: '最近一次本地端口 HTTP 探测失败，请检查本地服务是否响应正常',
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.warning_amber_rounded,
                      size: 11, color: AppColors.amber),
                  SizedBox(width: 2),
                  Text(
                    '探测异常',
                    style: TextStyle(
                      fontSize: 10,
                      color: AppColors.amber,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _TunnelErrorBanner extends StatefulWidget {
  final TunnelModel tunnel;

  const _TunnelErrorBanner({required this.tunnel});

  @override
  State<_TunnelErrorBanner> createState() => _TunnelErrorBannerState();
}

class _TunnelErrorBannerState extends State<_TunnelErrorBanner> {
  bool _upgrading = false;

  Future<void> _upgradeToAutoCf(TunnelProvider provider) async {
    if (_upgrading) return;
    final zones = provider.activeAccountCloudflareZones;
    if (zones.isEmpty) return;

    CloudflareZone? chosen = zones.first;
    if (zones.length > 1) {
      chosen = await showDialog<CloudflareZone>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: const Color(0xFF1E1E1E),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
            side: const BorderSide(color: AppColors.borderLight),
          ),
          title: const Text(
            '选择 Cloudflare 主域名',
            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
          ),
          content: SizedBox(
            width: 320,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: zones
                  .map((z) => ListTile(
                        dense: true,
                        title: Text(
                          z.name,
                          style: const TextStyle(
                            fontSize: 12,
                            fontFamily: 'Consolas',
                            color: Colors.white,
                          ),
                        ),
                        onTap: () => Navigator.pop(ctx, z),
                      ))
                  .toList(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消',
                  style: TextStyle(color: AppColors.textSub)),
            ),
          ],
        ),
      );
      if (chosen == null || !mounted) return;
    }

    setState(() => _upgrading = true);
    try {
      final upgraded = await provider.upgradeTunnelToAutoCloudflareCustom(
        widget.tunnel.id,
        zoneId: chosen.id,
        zoneName: chosen.name,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '已切换为 Cloudflare 专属子域名: ${upgraded.customDomain}',
            style: const TextStyle(fontSize: 12),
          ),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('切换专属子域名失败: $e', style: const TextStyle(fontSize: 12)),
          behavior: SnackBarBehavior.floating,
          backgroundColor: const Color(0xFF3A1D1D),
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _upgrading = false);
      }
    }
  }

  Future<void> _stopLocalOccupant(TunnelProvider provider) async {
    final occupant = provider.findLocalNgrokOccupant(
      mode: widget.tunnel.mode,
      customDomain: widget.tunnel.customDomain,
      token: widget.tunnel.token,
      excludeTunnelId: widget.tunnel.id,
    );
    if (occupant != null) {
      final stopped = await provider.stopTunnel(occupant.id);
      if (!mounted) return;
      if (!stopped) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '停止占用隧道「${occupant.name}」失败，旧进程仍在运行，已中止启动「${widget.tunnel.name}」',
              style: const TextStyle(fontSize: 12),
            ),
            behavior: SnackBarBehavior.floating,
            backgroundColor: const Color(0xFF3A1D1D),
          ),
        );
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '已停止占用隧道「${occupant.name}」，正在重新启动「${widget.tunnel.name}」',
            style: const TextStyle(fontSize: 12),
          ),
          behavior: SnackBarBehavior.floating,
        ),
      );
      await provider.startTunnel(widget.tunnel.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<TunnelProvider>();
    final tunnel = widget.tunnel;
    final code = tunnel.lastErrorCode;
    final canUpgradeCf = provider.canManageCloudflareApi &&
        provider.activeAccountCloudflareZones.isNotEmpty &&
        (code == TunnelErrorCode.cfQuick429 ||
            code == TunnelErrorCode.ngrok334 ||
            code == TunnelErrorCode.ngrok108 ||
            code == TunnelErrorCode.ngrokLocalOccupied);

    final is429 = code == TunnelErrorCode.cfQuick429;
    final isLocalOccupied = code == TunnelErrorCode.ngrokLocalOccupied;
    final occupant = isLocalOccupied
        ? provider.findLocalNgrokOccupant(
            mode: tunnel.mode,
            customDomain: tunnel.customDomain,
            token: tunnel.token,
            excludeTunnelId: tunnel.id,
          )
        : null;
    final remaining = provider.quickCooldownRemainingSeconds;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: AppColors.red.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: AppColors.red.withValues(alpha: 0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 1),
                child: Icon(Icons.error_outline_rounded,
                    size: 13, color: AppColors.red),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  is429 && remaining > 0
                      ? '${tunnel.lastError!}（冷却剩余 ${remaining}s）'
                      : tunnel.lastError!,
                  style: const TextStyle(fontSize: 11, color: AppColors.red),
                ),
              ),
            ],
          ),
          if (is429 || occupant != null || canUpgradeCf) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                if (is429)
                  _BannerActionChip(
                    label: remaining > 0 ? '冷却后优先重试' : '立即重试',
                    color: AppColors.amber,
                    onTap: () => provider.retryQuickTunnelNow(tunnel.id),
                  ),
                if (occupant != null)
                  _BannerActionChip(
                    label: '停止「${occupant.name}」并启动',
                    color: AppColors.amber,
                    onTap: () => _stopLocalOccupant(provider),
                  ),
                if (canUpgradeCf)
                  _BannerActionChip(
                    label: _upgrading ? '切换中...' : '一键改用 CF 专属子域名',
                    color: AppColors.green,
                    onTap: _upgrading ? null : () => _upgradeToAutoCf(provider),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _BannerActionChip extends StatelessWidget {
  final String label;
  final Color color;
  final VoidCallback? onTap;

  const _BannerActionChip({
    required this.label,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(4),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.16),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: color.withValues(alpha: 0.45)),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w600,
            color: color,
          ),
        ),
      ),
    );
  }
}

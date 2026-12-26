import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../models/tunnel_model.dart';
import '../providers/tunnel_provider.dart';
import '../theme.dart';
import 'widgets/log_drawer.dart';
import 'widgets/new_tunnel_dialog.dart';
import 'widgets/tunnel_card.dart';

class TunnelsPage extends StatelessWidget {
  const TunnelsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<TunnelProvider>();
    final total = provider.tunnels.length;
    final running = provider.tunnels
        .where((t) => t.status == TunnelStatus.running)
        .length;

    return Column(
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 顶部标题栏
                Row(
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Text(
                              '隧道管理',
                              style: TextStyle(
                                fontSize: 19,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -0.3,
                                color: Colors.white,
                              ),
                            ),
                            const SizedBox(width: 10),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xFF1E232E),
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(
                                  color: const Color(0xFF2C3442),
                                ),
                              ),
                              child: Text(
                                '$running / $total 在线',
                                style: TextStyle(
                                  fontSize: 10,
                                  fontFamily: 'Consolas',
                                  fontWeight: FontWeight.w600,
                                  color: running > 0
                                      ? AppColors.green
                                      : AppColors.textMuted,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Tooltip(
                              message: '当前检测到的 Docker 容器数量',
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0xFF1E232E),
                                  borderRadius: BorderRadius.circular(999),
                                  border: Border.all(
                                    color: const Color(0xFF2C3442),
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(
                                      Icons.dns_outlined,
                                      size: 11,
                                      color: AppColors.sky,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      'Docker ${provider.dockerContainers.length}',
                                      style: const TextStyle(
                                        fontSize: 10,
                                        fontFamily: 'Consolas',
                                        fontWeight: FontWeight.w600,
                                        color: AppColors.textSub,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 3),
                        const Text(
                          '管理本地端口与 Docker 容器上的内网穿透实例，支持双引擎并发托管',
                          style: TextStyle(
                            fontSize: 11,
                            color: AppColors.textSub,
                          ),
                        ),
                      ],
                    ),
                    const Spacer(),

                    // 刷新状态按钮
                    Tooltip(
                      message: '刷新本地端口与 Docker 容器状态',
                      child: InkWell(
                        onTap: () async {
                          await provider.inspectAllPorts();
                          await provider.refreshDocker();
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                '已刷新系统端口与 Docker 状态',
                                style: TextStyle(fontSize: 12),
                              ),
                              duration: Duration(seconds: 1),
                              behavior: SnackBarBehavior.floating,
                            ),
                          );
                        },
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: const Color(0xFF161920),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: const Color(0xFF242A36)),
                          ),
                          child: const Icon(
                            Icons.refresh_rounded,
                            size: 16,
                            color: AppColors.textSub,
                          ),
                        ),
                      ),
                    ),

                    const SizedBox(width: 8),

                    // 新建穿透条目按钮
                    InkWell(
                      onTap: () => showDialog(
                        context: context,
                        builder: (_) => const NewTunnelDialog(),
                      ),
                      borderRadius: BorderRadius.circular(8),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: AppColors.blue,
                          borderRadius: BorderRadius.circular(8),
                          boxShadow: [
                            BoxShadow(
                              color: AppColors.blue.withValues(alpha: 0.35),
                              blurRadius: 10,
                              offset: const Offset(0, 2),
                            ),
                          ],
                        ),
                        child: const Row(
                          children: [
                            Icon(
                              Icons.add_rounded,
                              size: 16,
                              color: Colors.white,
                            ),
                            SizedBox(width: 6),
                            Text(
                              '新建穿透条目',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: Colors.white,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),

                const SizedBox(height: 18),

                if (provider.pendingOperations.isNotEmpty) ...[
                  _PendingOperationsPanel(provider: provider),
                  const SizedBox(height: 12),
                ],

                // Cloudflare Quick Tunnel 排队 / 429 冷却状态栏
                if (provider.quickQueuePaused ||
                    provider.isQuickCooldownActive ||
                    provider.quickQueuedIds.isNotEmpty) ...[
                  _QuickQueueStatusBanner(provider: provider),
                  const SizedBox(height: 12),
                ],

                // 异常回滚遗留的待核对 / 待清理云端资源提示栏
                if (provider.settings.pendingCloudCleanups.isNotEmpty) ...[
                  _PendingCloudCleanupsBanner(provider: provider),
                  const SizedBox(height: 12),
                ],

                // 隧道卡片列表
                if (provider.tunnels.isEmpty)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(vertical: 70),
                    decoration: BoxDecoration(
                      color: const Color(0xFF161920),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: const Color(0xFF232732)),
                    ),
                    child: Column(
                      children: [
                        Container(
                          width: 48,
                          height: 48,
                          decoration: BoxDecoration(
                            color: const Color(0xFF1E232E),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: const Icon(
                            Icons.hub_outlined,
                            size: 24,
                            color: AppColors.textMuted,
                          ),
                        ),
                        const SizedBox(height: 14),
                        const Text(
                          '尚未配置任何内网穿透隧道',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 4),
                        const Text(
                          '点击右上角「新建穿透条目」即可快速配置本地或 Docker 端口',
                          style: TextStyle(
                            fontSize: 11,
                            color: AppColors.textSub,
                          ),
                        ),
                      ],
                    ),
                  )
                else
                  ...provider.tunnels.map((t) => TunnelCard(tunnel: t)),
              ],
            ),
          ),
        ),
        // 底部实时控制台日志抽屉
        const LogDrawer(),
      ],
    );
  }
}

class _PendingOperationsPanel extends StatelessWidget {
  final TunnelProvider provider;

  const _PendingOperationsPanel({required this.provider});

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: AppColors.amber.withValues(alpha: 0.08),
      borderRadius: BorderRadius.circular(10),
      border: Border.all(color: AppColors.amber.withValues(alpha: 0.35)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '待完成的云端删除',
          style: TextStyle(color: AppColors.amber, fontWeight: FontWeight.w600),
        ),
        for (final operation in provider.pendingOperations)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${operation.original.name} · ${operation.statusLabel}',
                        style: const TextStyle(
                          color: AppColors.textSub,
                          fontSize: 12,
                        ),
                      ),
                      Text(
                        '${operation.original.customDomain ?? operation.tunnelId} · 已核对 ${operation.attempts} 次',
                        style: const TextStyle(
                          color: AppColors.textMuted,
                          fontSize: 11,
                        ),
                      ),
                      if (operation.reasonCode == 'account_mismatch')
                        Text(
                          '请切换到账号 ${operation.accountId} 后核对',
                          style: const TextStyle(
                            color: AppColors.amber,
                            fontSize: 11,
                          ),
                        ),
                    ],
                  ),
                ),
                TextButton(
                  onPressed: provider.isPendingOperationRunning(operation.id)
                      ? null
                      : () async {
                          try {
                            await provider.retryPendingOperation(
                              operation.id,
                              manual: true,
                            );
                          } catch (error) {
                            if (!context.mounted) return;
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(provider.describeError(error)),
                              ),
                            );
                          }
                        },
                  child: Text(
                    provider.isPendingOperationRunning(operation.id)
                        ? '核对中…'
                        : '重新核对',
                  ),
                ),
              ],
            ),
          ),
      ],
    ),
  );
}

class _QuickQueueStatusBanner extends StatelessWidget {
  final TunnelProvider provider;

  const _QuickQueueStatusBanner({required this.provider});

  @override
  Widget build(BuildContext context) {
    final isPaused = provider.quickQueuePaused;
    final isCooling = provider.isQuickCooldownActive;
    final remaining = provider.quickCooldownRemainingSeconds;
    final queuedCount = provider.quickQueuedIds.length;

    final Color accent = isPaused
        ? AppColors.red
        : (isCooling ? AppColors.amber : AppColors.sky);
    final IconData icon = isPaused
        ? Icons.pause_circle_outline_rounded
        : (isCooling ? Icons.schedule_rounded : Icons.queue_rounded);

    final String message;
    if (isPaused) {
      message =
          'Cloudflare 临时隧道连续触发 429 限流（${provider.quickRateLimitStreak} 次），自动排队已暂停${isCooling ? "（剩余冷却 ${remaining}s）" : ""}。建议改用自有域名自动专属子域，或稍后手动恢复。';
    } else if (isCooling) {
      message =
          'Cloudflare 临时隧道触发 429 限流冷却中：剩余 ${remaining}s${queuedCount > 0 ? " · 队列等待 $queuedCount 条" : ""}。冷却结束后将自动按序重试。';
    } else {
      message = 'Cloudflare 临时隧道串行申请中：队列等待 $queuedCount 条（逐条错峰申请以避免触发 429 限流）。';
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.09),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: accent.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Icon(icon, size: 15, color: accent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(message, style: TextStyle(fontSize: 11, color: accent)),
          ),
          if (isPaused) ...[
            const SizedBox(width: 10),
            InkWell(
              onTap: () => provider.resumeQuickQueue(),
              borderRadius: BorderRadius.circular(6),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 9,
                  vertical: 4.5,
                ),
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: accent.withValues(alpha: 0.45)),
                ),
                child: Text(
                  isCooling ? '恢复排队（冷却后执行）' : '恢复排队',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: accent,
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

class _PendingCloudCleanupsBanner extends StatelessWidget {
  final TunnelProvider provider;

  const _PendingCloudCleanupsBanner({required this.provider});

  void _showTasks(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('待核对的云端资源'),
        content: SizedBox(
          width: 580,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final item in provider.settings.pendingCloudCleanups)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.hostname ??
                              item.expectedTunnelName ??
                              item.tunnelId ??
                              '待确认资源',
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        Text('账号 ${item.accountId ?? '待确认'}'),
                        if (item.ownerDeviceId != null)
                          Text('设备 ${item.ownerDeviceId}'),
                        if (item.tunnelId != null)
                          Text('Tunnel ${item.tunnelId}'),
                        if (item.expectedTunnelName != null)
                          Text('创建名称 ${item.expectedTunnelName}'),
                        if (item.previousHostname != null)
                          Text('原域名 ${item.previousHostname}'),
                        Text(
                          item.resourceType == 'dns_restore'
                              ? 'DNS 或路由恢复需要人工核对'
                              : item.status == 'needs_manual_review'
                              ? '资源归属或路由需要人工核对'
                              : item.status == 'needs_verification'
                              ? '云端操作结果尚未确认'
                              : '资源清理待重试',
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final items = provider.settings.pendingCloudCleanups;
    final manualCount = items
        .where(
          (e) =>
              e.status == 'needs_manual_review' ||
              e.resourceType == 'dns_restore',
        )
        .length;
    final verifyCount = items
        .where(
          (e) =>
              e.status == 'needs_verification' &&
              e.resourceType != 'dns_restore',
        )
        .length;
    final failedCount = items.length - manualCount - verifyCount;
    final hasAutoCleanable = (items.length - manualCount) > 0;
    final busy = provider.isReconcilingCloudCleanups;
    final canReconcile =
        provider.canManageCloudflareApi && !busy && hasAutoCleanable;

    final summaryParts = <String>[];
    if (manualCount > 0) summaryParts.add('$manualCount 条需人工核对');
    if (verifyCount > 0) summaryParts.add('$verifyCount 条待核对');
    if (failedCount > 0) summaryParts.add('$failedCount 条清理失败');

    final description = manualCount > 0 && !hasAutoCleanable
        ? '检测到 $manualCount 条需人工核对的 Cloudflare 云端记录（如 DNS 覆盖恢复失败，已保护对应 Tunnel 不自动删除），请前往 Cloudflare 控制台确认后再清理。'
        : '检测到 ${items.length} 条未完成回滚的 Cloudflare 云端资源（${summaryParts.join("，")}），建议及时核对清理以免残留孤儿记录。';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: AppColors.amber.withValues(alpha: 0.09),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.amber.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.cleaning_services_outlined,
            size: 15,
            color: AppColors.amber,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              description,
              style: const TextStyle(fontSize: 11, color: AppColors.amber),
            ),
          ),
          const SizedBox(width: 10),
          TextButton(
            onPressed: () => _showTasks(context),
            child: const Text('查看待办'),
          ),
          InkWell(
            onTap: canReconcile
                ? () async {
                    final cleaned = await provider
                        .reconcilePendingCloudCleanups();
                    if (!context.mounted) return;
                    final remainingItems =
                        provider.settings.pendingCloudCleanups;
                    final remaining = remainingItems.length;
                    final remainingManual = remainingItems
                        .where(
                          (e) =>
                              e.status == 'needs_manual_review' ||
                              e.resourceType == 'dns_restore',
                        )
                        .length;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          remaining == 0
                              ? '已完成核对，成功清理 $cleaned 条云端残留记录'
                              : remainingManual == remaining
                              ? '已清理 $cleaned 条；剩余 $remaining 条需前往 Cloudflare 控制台人工核对'
                              : '已清理 $cleaned 条，仍有 $remaining 条需稍后重试、切换对应账号或人工核对',
                          style: const TextStyle(fontSize: 12),
                        ),
                        behavior: SnackBarBehavior.floating,
                      ),
                    );
                  }
                : null,
            borderRadius: BorderRadius.circular(6),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
              decoration: BoxDecoration(
                color: AppColors.amber.withValues(
                  alpha: canReconcile ? 0.18 : 0.08,
                ),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color: AppColors.amber.withValues(
                    alpha: canReconcile ? 0.45 : 0.2,
                  ),
                ),
              ),
              child: Text(
                busy
                    ? '核对中...'
                    : (!hasAutoCleanable
                          ? '需人工核对'
                          : (provider.canManageCloudflareApi
                                ? '立即核对清理'
                                : '需配置 CF API')),
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  color: canReconcile
                      ? AppColors.amber
                      : AppColors.amber.withValues(alpha: 0.6),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

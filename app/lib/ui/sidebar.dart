import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../providers/tunnel_provider.dart';
import '../services/update_service.dart';
import '../theme.dart';
import 'widgets/engine_config_dialog.dart';
import 'widgets/update_dialog.dart';

class Sidebar extends StatelessWidget {
  const Sidebar({super.key});

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<TunnelProvider>();

    return Container(
      width: 200,
      color: AppColors.sidebar,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 顶部导航 (对标图 5: 数据概览 / 隧道管理)
          _NavItem(
            icon: Icons.show_chart_rounded,
            iconColor: AppColors.sky,
            label: '数据概览',
            active: provider.currentTab == 0,
            onTap: () => provider.currentTab = 0,
          ),
          _NavItem(
            icon: Icons.bar_chart_rounded,
            iconColor: AppColors.amber,
            label: '隧道管理',
            active: provider.currentTab == 1,
            onTap: () => provider.currentTab = 1,
          ),

          const SizedBox(height: 16),

          // 穿透引擎配置 (对标图 5: 模型配置 / 已接管 绿色药丸胶囊)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Text(
              '穿透引擎配置',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: AppColors.textMuted,
              ),
            ),
          ),
          _EngineRow(
            icon: Icons.cloud_outlined,
            iconColor: AppColors.amber,
            name: 'Cloudflare',
            badgeText: '已接管',
            isGreen: true,
            onTap: () => showDialog(
              context: context,
              builder: (_) => const EngineConfigDialog(engine: EngineType.cloudflare),
            ),
          ),
          _EngineRow(
            icon: Icons.view_in_ar_outlined,
            iconColor: AppColors.indigo,
            name: 'ngrok',
            badgeText: provider.ngrokReady ? '已就绪' : '未就绪',
            isGreen: provider.ngrokReady,
            onTap: () => showDialog(
              context: context,
              builder: (_) => const EngineConfigDialog(engine: EngineType.ngrok),
            ),
          ),

          const SizedBox(height: 16),

          // 设置分组 (对标图 5)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Text(
              '设置',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                color: AppColors.textMuted,
              ),
            ),
          ),
          _NavItem(
            icon: Icons.settings_outlined,
            iconColor: const Color(0xFF94A3B8),
            label: '系统设置',
            active: provider.currentTab == 2,
            onTap: () => provider.currentTab = 2,
          ),

          const Spacer(),

          // 底部版本与更新状态卡片
          const _SidebarUpdateCard(),
        ],
      ),
    );
  }
}

class _SidebarUpdateCard extends StatefulWidget {
  const _SidebarUpdateCard();

  @override
  State<_SidebarUpdateCard> createState() => _SidebarUpdateCardState();
}

class _SidebarUpdateCardState extends State<_SidebarUpdateCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<TunnelProvider>();
    final checking = provider.isCheckingUpdate;
    final result = provider.updateResult;
    final hasUpdate = provider.hasUpdateAvailable;
    final isFailed = result?.isFailed ?? false;
    final isUpToDate = result?.isUpToDate ?? false;

    final Color iconColor;
    final IconData leadingIcon;
    if (hasUpdate) {
      iconColor = AppColors.blueLight;
      leadingIcon = Icons.system_update_rounded;
    } else if (isFailed) {
      iconColor = AppColors.amber;
      leadingIcon = Icons.sync_problem_rounded;
    } else if (isUpToDate) {
      iconColor = AppColors.green;
      leadingIcon = Icons.verified_outlined;
    } else {
      iconColor = AppColors.textSub;
      leadingIcon = Icons.cloud_sync_outlined;
    }

    final String actionText;
    final Color actionColor;
    if (checking) {
      actionText = '正在检查更新...';
      actionColor = AppColors.sky;
    } else if (hasUpdate) {
      actionText = '发现新版本 ${result!.latestVersionDisplay}';
      actionColor = AppColors.blueLight;
    } else if (isFailed) {
      actionText = '检查失败 · 点击重试';
      actionColor = AppColors.amber;
    } else if (isUpToDate) {
      actionText = '已是最新版本';
      actionColor = AppColors.textSub;
    } else {
      actionText = '检查更新';
      actionColor = AppColors.textSub;
    }

    final Color bgColor = hasUpdate
        ? const Color(0xFF172235)
        : (_hover ? const Color(0xFF242424) : const Color(0xFF1E1E1E));
    final Color borderColor = hasUpdate
        ? AppColors.blue.withValues(alpha: _hover ? 0.75 : 0.5)
        : (_hover ? AppColors.borderLight : AppColors.border);

    return Tooltip(
      message: hasUpdate
          ? '发现新版本 ${result!.latestVersionDisplay}，点击查看更新详情'
          : '当前版本 ${UpdateService.appVersionDisplay}，点击检查更新',
      waitDuration: const Duration(milliseconds: 450),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: () => showUpdateDialog(context),
          behavior: HitTestBehavior.opaque,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: borderColor),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(leadingIcon, size: 14, color: iconColor),
                    const SizedBox(width: 6),
                    const Expanded(
                      child: Text(
                        'Easy Tunnel',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                    ),
                    Text(
                      provider.currentVersionDisplay,
                      style: const TextStyle(
                        fontSize: 10,
                        fontFamily: 'Consolas',
                        color: AppColors.textSub,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    if (checking)
                      const SizedBox(
                        width: 10,
                        height: 10,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.5,
                          color: AppColors.sky,
                        ),
                      )
                    else
                      Icon(
                        hasUpdate
                            ? Icons.arrow_circle_up_rounded
                            : Icons.refresh_rounded,
                        size: 12,
                        color: hasUpdate ? AppColors.blueLight : AppColors.textSub,
                      ),
                    const SizedBox(width: 5),
                    Expanded(
                      child: Text(
                        actionText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight:
                              hasUpdate ? FontWeight.w600 : FontWeight.w400,
                          color: actionColor,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NavItem extends StatefulWidget {
  final IconData icon;
  final Color iconColor;
  final String label;
  final bool active;
  final VoidCallback onTap;

  const _NavItem({
    required this.icon,
    required this.iconColor,
    required this.label,
    required this.active,
    required this.onTap,
  });

  @override
  State<_NavItem> createState() => _NavItemState();
}

class _NavItemState extends State<_NavItem> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          behavior: HitTestBehavior.opaque,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: widget.active
                  ? const Color(0xFF262626)
                  : (_hover ? const Color(0xFF1E1E1E) : Colors.transparent),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              children: [
                Icon(widget.icon, size: 15, color: widget.iconColor),
                const SizedBox(width: 8),
                Text(
                  widget.label,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: widget.active ? FontWeight.w600 : FontWeight.w400,
                    color: widget.active ? Colors.white : AppColors.textSub,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _EngineRow extends StatefulWidget {
  final IconData icon;
  final Color iconColor;
  final String name;
  final String badgeText;
  final bool isGreen;
  final VoidCallback onTap;

  const _EngineRow({
    required this.icon,
    required this.iconColor,
    required this.name,
    required this.badgeText,
    required this.isGreen,
    required this.onTap,
  });

  @override
  State<_EngineRow> createState() => _EngineRowState();
}

class _EngineRowState extends State<_EngineRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          behavior: HitTestBehavior.opaque,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6.5),
            decoration: BoxDecoration(
              color: _hover ? const Color(0xFF1E1E1E) : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              children: [
                Icon(widget.icon, size: 14, color: widget.iconColor),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    widget.name,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w400,
                      color: _hover ? Colors.white : AppColors.textSub,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: widget.isGreen
                        ? AppColors.green.withValues(alpha: 0.1)
                        : const Color(0xFF242424),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: widget.isGreen
                          ? AppColors.green.withValues(alpha: 0.35)
                          : const Color(0xFF333333),
                    ),
                  ),
                  child: Text(
                    widget.badgeText,
                    style: TextStyle(
                      fontSize: 9.5,
                      fontWeight: FontWeight.w500,
                      color: widget.isGreen ? AppColors.green : AppColors.textMuted,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

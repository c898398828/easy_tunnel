// window_manager 0.7.0 moved the 0.5.x-compatible API to legacy.dart.
// ignore_for_file: deprecated_member_use
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:window_manager/legacy.dart';

import '../providers/tunnel_provider.dart';
import '../services/update_service.dart';
import '../theme.dart';
import 'widgets/update_dialog.dart';

class TitleBar extends StatelessWidget {
  const TitleBar({super.key});

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<TunnelProvider>();
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onPanStart: (_) => windowManager.startDragging(),
      child: Container(
        height: 38,
        color: AppColors.sidebar,
        padding: const EdgeInsets.only(left: 14, right: 0),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: Image.asset(
                'assets/tray_icon.ico',
                width: 18,
                height: 18,
                fit: BoxFit.cover,
                errorBuilder: (context, error, stackTrace) => Container(
                  width: 18,
                  height: 18,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(4),
                    color: AppColors.blue,
                  ),
                  child: const Icon(Icons.bolt_rounded, size: 12, color: Colors.white),
                ),
              ),
            ),
            const SizedBox(width: 8),
            const Text(
              'Easy Tunnel',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.2,
                color: Colors.white,
              ),
            ),
            const SizedBox(width: 6),
            _TitleVersionPill(
              provider: provider,
              onTap: () => showUpdateDialog(context),
            ),
            const Spacer(),
            _WindowButton(
              icon: Icons.remove_rounded,
              onTap: () => windowManager.minimize(),
            ),
            _WindowButton(
              icon: Icons.crop_square_rounded,
              iconSize: 13,
              onTap: () async {
                if (await windowManager.isMaximized()) {
                  await windowManager.unmaximize();
                } else {
                  await windowManager.maximize();
                }
              },
            ),
            _WindowButton(
              icon: Icons.close_rounded,
              hoverColor: AppColors.red,
              onTap: () => windowManager.close(),
            ),
          ],
        ),
      ),
    );
  }
}

class _TitleVersionPill extends StatefulWidget {
  final TunnelProvider provider;
  final VoidCallback onTap;

  const _TitleVersionPill({
    required this.provider,
    required this.onTap,
  });

  @override
  State<_TitleVersionPill> createState() => _TitleVersionPillState();
}

class _TitleVersionPillState extends State<_TitleVersionPill> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final provider = widget.provider;
    final hasUpdate = provider.hasUpdateAvailable;
    final checking = provider.isCheckingUpdate;
    final result = provider.updateResult;

    final text = hasUpdate && result != null
        ? '${UpdateService.appVersionDisplay} → ${result.latestVersionDisplay}'
        : UpdateService.appVersionDisplay;

    return Tooltip(
      message: hasUpdate
          ? '发现新版本 ${result?.latestVersionDisplay ?? ''}，点击查看'
          : '当前版本 ${UpdateService.appVersionDisplay}，点击检查更新',
      waitDuration: const Duration(milliseconds: 450),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          behavior: HitTestBehavior.opaque,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: hasUpdate
                  ? AppColors.blue.withValues(alpha: _hover ? 0.26 : 0.16)
                  : (_hover ? const Color(0xFF262626) : Colors.transparent),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: hasUpdate
                    ? AppColors.blue.withValues(alpha: 0.5)
                    : (_hover ? AppColors.borderLight : Colors.transparent),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (checking) ...[
                  const SizedBox(
                    width: 8,
                    height: 8,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.2,
                      color: AppColors.sky,
                    ),
                  ),
                  const SizedBox(width: 4),
                ] else if (hasUpdate) ...[
                  Container(
                    width: 5,
                    height: 5,
                    decoration: const BoxDecoration(
                      color: AppColors.blueLight,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 4),
                ],
                Text(
                  text,
                  style: TextStyle(
                    fontSize: 10,
                    fontFamily: 'Consolas',
                    fontWeight: hasUpdate ? FontWeight.w600 : FontWeight.w400,
                    color: hasUpdate
                        ? AppColors.blueLight
                        : (_hover ? Colors.white : AppColors.textMuted),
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

class _WindowButton extends StatefulWidget {
  final IconData icon;
  final double iconSize;
  final VoidCallback onTap;
  final Color? hoverColor;

  const _WindowButton({
    required this.icon,
    required this.onTap,
    this.iconSize = 15,
    this.hoverColor,
  });

  @override
  State<_WindowButton> createState() => _WindowButtonState();
}

class _WindowButtonState extends State<_WindowButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Container(
          width: 44,
          height: 38,
          color: _hover
              ? (widget.hoverColor ?? const Color(0xFF1E222B))
              : Colors.transparent,
          child: Icon(
            widget.icon,
            size: widget.iconSize,
            color: _hover ? Colors.white : AppColors.textSub,
          ),
        ),
      ),
    );
  }
}

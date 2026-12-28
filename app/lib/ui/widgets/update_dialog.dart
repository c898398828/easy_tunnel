import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../providers/tunnel_provider.dart';
import '../../services/update_service.dart';
import '../../theme.dart';

Future<void> showUpdateDialog(
  BuildContext context, {
  bool forceCheck = true,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => UpdateDialog(forceCheck: forceCheck),
  );
}

class UpdateDialog extends StatefulWidget {
  final bool forceCheck;

  const UpdateDialog({super.key, this.forceCheck = true});

  @override
  State<UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<UpdateDialog> {
  String? _notesText;
  String? _notesLoadedFor;
  bool _loadingNotes = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final provider = context.read<TunnelProvider>();
      if (widget.forceCheck || provider.updateResult == null) {
        _triggerCheck();
      } else {
        _loadNotes(provider.updateResult!);
      }
    });
  }

  Future<void> _triggerCheck() async {
    final provider = context.read<TunnelProvider>();
    setState(() {
      _notesText = null;
      _notesLoadedFor = null;
    });
    final result = await provider.checkForUpdates(manual: true);
    if (!mounted || !identical(provider.updateResult, result)) return;
    _loadNotes(result);
  }

  Future<void> _loadNotes(UpdateCheckResult result) async {
    if (!result.hasUpdate) return;
    final inline = result.releaseNotesText?.trim();
    if (inline != null && inline.isNotEmpty) {
      if (mounted) setState(() => _notesText = inline);
      return;
    }
    final url = result.releaseNotesUrl?.trim();
    if (url == null || url.isEmpty) return;
    final key = '${result.latestVersion}|$url';
    if (_notesLoadedFor == key) return;
    setState(() {
      _notesLoadedFor = key;
      _loadingNotes = true;
    });
    final provider = context.read<TunnelProvider>();
    final text = await provider.updateService.fetchReleaseNotes(url);
    if (!mounted || _notesLoadedFor != key) return;
    setState(() {
      _notesText = text;
      _loadingNotes = false;
    });
  }

  String _formatTime(String? iso) {
    if (iso == null || iso.trim().isEmpty) return '';
    final parsed = DateTime.tryParse(iso.trim());
    if (parsed == null) return iso.trim();
    final local = parsed.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  List<(bool, String)> _parseNotes(String raw) {
    final lines = <(bool, String)>[];
    for (final rawLine in raw.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('# ')) continue;
      var cleaned = line
          .replaceAll('**', '')
          .replaceAll('`', '')
          .trim();
      if (cleaned.isEmpty) continue;
      if (cleaned.startsWith('## ')) {
        final heading = cleaned.substring(3).trim();
        if (heading.isNotEmpty) lines.add((true, heading));
      } else if (cleaned.startsWith('- ') || cleaned.startsWith('* ')) {
        lines.add((false, '• ${cleaned.substring(2).trim()}'));
      } else {
        lines.add((false, cleaned));
      }
      if (lines.length >= 24) break;
    }
    return lines;
  }

  Future<void> _openUrl(String? url) async {
    if (url == null || url.trim().isEmpty) return;
    final ok = await UpdateService.openExternalUrl(url);
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('无法打开浏览器链接', style: TextStyle(fontSize: 12)),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  void _copySha(String sha) {
    Clipboard.setData(ClipboardData(text: sha));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('已复制 SHA256', style: TextStyle(fontSize: 12)),
        duration: Duration(seconds: 1),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<TunnelProvider>();
    final result = provider.updateResult;
    final checking = provider.isCheckingUpdate;
    final channel = UpdateService.normalizeChannel(provider.settings.updateChannel);
    final channelLabel = UpdateService.channelLabel(channel);

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: Container(
        width: 520,
        decoration: BoxDecoration(
          color: AppColors.card,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.borderLight),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.65),
              blurRadius: 24,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 顶栏标题
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
              decoration: const BoxDecoration(
                border: Border(bottom: BorderSide(color: AppColors.border)),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.system_update_rounded,
                    size: 16,
                    color: AppColors.sky,
                  ),
                  const SizedBox(width: 8),
                  const Text(
                    '检查更新',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                  const Spacer(),
                  InkWell(
                    onTap: () => Navigator.pop(context),
                    borderRadius: BorderRadius.circular(4),
                    child: const Padding(
                      padding: EdgeInsets.all(4),
                      child: Icon(
                        Icons.close_rounded,
                        size: 16,
                        color: AppColors.textMuted,
                      ),
                    ),
                  ),
                ],
              ),
            ),

            // 主体内容
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildStatusBox(
                      checking: checking,
                      result: result,
                      channelLabel: channelLabel,
                    ),
                    if (provider.lastUpdateCheckAt != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        '上次检查时间：${_formatTime(provider.lastUpdateCheckAt!.toIso8601String())}',
                        style: const TextStyle(
                          fontSize: 10.5,
                          color: AppColors.textMuted,
                        ),
                      ),
                    ],
                    if (result != null && result.hasUpdate) ...[
                      const SizedBox(height: 14),
                      _buildReleaseDetails(result),
                      const SizedBox(height: 12),
                      _buildNotesSection(result),
                    ],
                  ],
                ),
              ),
            ),

            // 底部操作按钮
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
              decoration: const BoxDecoration(
                color: Color(0xFF161616),
                borderRadius: BorderRadius.vertical(
                  bottom: Radius.circular(14),
                ),
                border: Border(top: BorderSide(color: AppColors.border)),
              ),
              child: Row(
                children: [
                  InkWell(
                    onTap: () => _openUrl(
                      result?.downloadPageUrl ??
                          provider.updateService.pageUrlForChannel(channel),
                    ),
                    borderRadius: BorderRadius.circular(6),
                    child: const Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 4,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '打开下载页',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: AppColors.sky,
                            ),
                          ),
                          SizedBox(width: 3),
                          Icon(
                            Icons.open_in_new_rounded,
                            size: 12,
                            color: AppColors.sky,
                          ),
                        ],
                      ),
                    ),
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text(
                      '关闭',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppColors.textSub,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  _DialogButton(
                    label: checking ? '检查中...' : '重新检查',
                    onTap: checking ? null : _triggerCheck,
                  ),
                  if (result != null && result.hasUpdate) ...[
                    const SizedBox(width: 8),
                    _DialogButton(
                      label: '下载更新',
                      primary: true,
                      onTap: () => _openUrl(
                        result.downloadUrl ?? result.downloadPageUrl,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatusBox({
    required bool checking,
    required UpdateCheckResult? result,
    required String channelLabel,
  }) {
    if (checking) {
      return _statusCard(
        color: const Color(0xFF172235),
        borderColor: AppColors.blue.withValues(alpha: 0.35),
        child: Row(
          children: [
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: AppColors.sky,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '正在检查最新版本...',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '当前版本 ${UpdateService.appVersionDisplay} · 更新频道：$channelLabel',
                    style: const TextStyle(
                      fontSize: 11,
                      color: AppColors.textSub,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    if (result == null) {
      return _statusCard(
        color: const Color(0xFF141414),
        borderColor: AppColors.border,
        child: Text(
          '当前版本 ${UpdateService.appVersionDisplay} · 点击「重新检查」获取最新版本信息',
          style: const TextStyle(fontSize: 12, color: AppColors.textSub),
        ),
      );
    }

    if (result.hasUpdate) {
      return _statusCard(
        color: const Color(0xFF172235),
        borderColor: AppColors.blue.withValues(alpha: 0.5),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  result.currentVersionDisplay,
                  style: const TextStyle(
                    fontSize: 13,
                    fontFamily: 'Consolas',
                    color: AppColors.textSub,
                  ),
                ),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 8),
                  child: Icon(
                    Icons.arrow_forward_rounded,
                    size: 14,
                    color: AppColors.textMuted,
                  ),
                ),
                Text(
                  result.latestVersionDisplay,
                  style: const TextStyle(
                    fontSize: 18,
                    fontFamily: 'Consolas',
                    fontWeight: FontWeight.w700,
                    color: AppColors.blueLight,
                  ),
                ),
                const Spacer(),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.blue.withValues(alpha: 0.22),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: AppColors.blue.withValues(alpha: 0.5),
                    ),
                  ),
                  child: const Text(
                    '发现新版本',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '更新频道：${result.channelLabel} · 检测来源：${result.sourceLabel}',
              style: const TextStyle(
                fontSize: 11,
                color: AppColors.textSub,
              ),
            ),
          ],
        ),
      );
    }

    if (result.isUpToDate) {
      return _statusCard(
        color: AppColors.green.withValues(alpha: 0.07),
        borderColor: AppColors.green.withValues(alpha: 0.3),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.check_circle_rounded,
                  size: 16,
                  color: AppColors.green,
                ),
                const SizedBox(width: 8),
                const Text(
                  '当前已是最新版本',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
                const Spacer(),
                Text(
                  result.currentVersionDisplay,
                  style: const TextStyle(
                    fontSize: 12,
                    fontFamily: 'Consolas',
                    fontWeight: FontWeight.w600,
                    color: AppColors.green,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              '更新频道：${result.channelLabel} · 检测来源：${result.sourceLabel}',
              style: const TextStyle(
                fontSize: 11,
                color: AppColors.textSub,
              ),
            ),
          ],
        ),
      );
    }

    return _statusCard(
      color: AppColors.amber.withValues(alpha: 0.07),
      borderColor: AppColors.amber.withValues(alpha: 0.3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(
                Icons.warning_amber_rounded,
                size: 16,
                color: AppColors.amber,
              ),
              SizedBox(width: 8),
              Text(
                '检查更新失败',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ],
          ),
          if (result.errorMessage != null &&
              result.errorMessage!.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              result.errorMessage!,
              style: const TextStyle(
                fontSize: 11,
                height: 1.45,
                color: AppColors.textSub,
              ),
            ),
          ],
          const SizedBox(height: 4),
          const Text(
            '可稍后重试，或直接打开下载页手动获取安装包。',
            style: TextStyle(fontSize: 11, color: AppColors.textMuted),
          ),
        ],
      ),
    );
  }

  Widget _statusCard({
    required Color color,
    required Color borderColor,
    required Widget child,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: borderColor),
      ),
      child: child,
    );
  }

  Widget _buildReleaseDetails(UpdateCheckResult result) {
    final published = _formatTime(result.publishedAt);
    final size = result.fileSizeDisplay;
    final sha = result.sha256?.trim();
    final mirror = result.primaryMirror;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFF141414),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (published.isNotEmpty)
            _infoRow('发布时间', published),
          if (result.fileName != null && result.fileName!.isNotEmpty)
            _infoRow(
              '安装包',
              size.isEmpty ? result.fileName! : '${result.fileName!} ($size)',
            ),
          if (sha != null && sha.isNotEmpty) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                const SizedBox(
                  width: 58,
                  child: Text(
                    'SHA256',
                    style: TextStyle(
                      fontSize: 11,
                      color: AppColors.textMuted,
                    ),
                  ),
                ),
                Expanded(
                  child: Text(
                    sha,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 10.5,
                      fontFamily: 'Consolas',
                      color: AppColors.textSub,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                InkWell(
                  onTap: () => _copySha(sha),
                  borderRadius: BorderRadius.circular(4),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2.5,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF222222),
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: AppColors.border),
                    ),
                    child: const Text(
                      '复制',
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
          if (mirror.isNotEmpty) ...[
            const SizedBox(height: 8),
            const Divider(height: 1, color: AppColors.border),
            const SizedBox(height: 8),
            Row(
              children: [
                const Expanded(
                  child: Text(
                    '下载完成后运行安装包即可覆盖升级，无需卸载旧版。',
                    style: TextStyle(
                      fontSize: 10.5,
                      color: AppColors.textMuted,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                InkWell(
                  onTap: () => _openUrl(mirror),
                  borderRadius: BorderRadius.circular(4),
                  child: const Text(
                    'GitHub 备用源 ↗',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w500,
                      color: AppColors.sky,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _infoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2.5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 58,
            child: Text(
              label,
              style: const TextStyle(
                fontSize: 11,
                color: AppColors.textMuted,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(
                fontSize: 11.5,
                fontFamily: 'Consolas',
                color: AppColors.textMain,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNotesSection(UpdateCheckResult result) {
    final notesUrl = result.releaseNotesUrl?.trim();
    if (_loadingNotes) {
      return const Row(
        children: [
          SizedBox(
            width: 11,
            height: 11,
            child: CircularProgressIndicator(
              strokeWidth: 1.5,
              color: AppColors.textMuted,
            ),
          ),
          SizedBox(width: 8),
          Text(
            '正在加载更新说明...',
            style: TextStyle(fontSize: 11, color: AppColors.textMuted),
          ),
        ],
      );
    }

    final notes = _notesText?.trim();
    if (notes == null || notes.isEmpty) {
      if (notesUrl == null || notesUrl.isEmpty) {
        return const SizedBox.shrink();
      }
      return InkWell(
        onTap: () => _openUrl(notesUrl),
        borderRadius: BorderRadius.circular(4),
        child: const Padding(
          padding: EdgeInsets.symmetric(vertical: 4),
          child: Text(
            '查看完整更新说明 ↗',
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
              color: AppColors.sky,
            ),
          ),
        ),
      );
    }

    final parsed = _parseNotes(notes);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              '本次更新内容',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: AppColors.textMain,
              ),
            ),
            const Spacer(),
            if (notesUrl != null && notesUrl.isNotEmpty)
              InkWell(
                onTap: () => _openUrl(notesUrl),
                borderRadius: BorderRadius.circular(4),
                child: const Text(
                  '完整说明 ↗',
                  style: TextStyle(fontSize: 10.5, color: AppColors.sky),
                ),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Container(
          width: double.infinity,
          constraints: const BoxConstraints(maxHeight: 126),
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
          decoration: BoxDecoration(
            color: const Color(0xFF141414),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: AppColors.border),
          ),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: parsed.map((entry) {
                final isHeading = entry.$1;
                final text = entry.$2;
                return Padding(
                  padding: EdgeInsets.only(top: isHeading ? 0 : 3, bottom: 3),
                  child: Text(
                    text,
                    style: TextStyle(
                      fontSize: isHeading ? 11.5 : 11,
                      fontWeight: isHeading ? FontWeight.w600 : FontWeight.w400,
                      height: 1.45,
                      color: isHeading
                          ? AppColors.textMain
                          : AppColors.textSub,
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
        ),
      ],
    );
  }
}

class _DialogButton extends StatelessWidget {
  final String label;
  final VoidCallback? onTap;
  final bool primary;

  const _DialogButton({
    required this.label,
    required this.onTap,
    this.primary = false,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
        decoration: BoxDecoration(
          color: primary
              ? (enabled ? AppColors.blue : AppColors.blue.withValues(alpha: 0.4))
              : const Color(0xFF222222),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: primary ? AppColors.blue : AppColors.border,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: enabled ? Colors.white : AppColors.textMuted,
          ),
        ),
      ),
    );
  }
}

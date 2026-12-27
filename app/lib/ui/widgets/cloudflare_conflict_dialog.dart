import 'package:material_ui/material_ui.dart';

import '../../services/cloudflare_api_service.dart';
import '../../theme.dart';

/// 只展示冲突详情，关闭弹窗后由用户更换域名或手动处理。
Future<void> showCloudflareDnsConflictDialog(
  BuildContext context,
  CloudflareDnsConflictException conflict, {
  bool isMigration = false,
}) async {
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      scrollable: true,
      backgroundColor: const Color(0xFF1A1D24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: AppColors.borderLight),
      ),
      title: Row(
        children: [
          const Icon(
            Icons.warning_amber_rounded,
            size: 18,
            color: AppColors.amber,
          ),
          const SizedBox(width: 8),
          Text(
            isMigration ? '迁移已暂停，域名已有解析' : '检测到域名 DNS 记录冲突',
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: Colors.white,
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '域名 ${conflict.hostname} 已有 DNS 记录。本次操作已停止，现有解析保持不变。',
              style: const TextStyle(
                fontSize: 12,
                height: 1.45,
                color: AppColors.textSub,
              ),
            ),
            const SizedBox(height: 10),
            if (conflict.conflictingRecords.isNotEmpty)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFF111318),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: AppColors.amber.withValues(alpha: 0.35),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final r in conflict.conflictingRecords)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Text(
                          '${r.type}  ${r.name}  ->  ${r.content}',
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
            const SizedBox(height: 10),
            Text(
              isMigration
                  ? '请先在 Cloudflare 手动处理冲突，再重新迁移。更改解析可能中断原服务。'
                  : '请更换域名，或在 Cloudflare 手动处理冲突后重试。更改解析可能中断原服务。',
              style: const TextStyle(fontSize: 11, color: AppColors.textMuted),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('知道了', style: TextStyle(color: AppColors.sky)),
        ),
      ],
    ),
  );
}

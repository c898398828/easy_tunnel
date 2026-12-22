import 'package:material_ui/material_ui.dart';

import '../../services/cloudflare_api_service.dart';
import '../../theme.dart';

/// 展示 Cloudflare DNS 冲突确认弹窗。
///
/// 返回 `true` 表示用户显式同意覆盖/迁移已有 DNS 记录；返回 `false` 表示取消操作。
Future<bool> showCloudflareDnsConflictDialog(
  BuildContext context,
  CloudflareDnsConflictException conflict, {
  bool isMigration = false,
}) async {
  final result = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: const Color(0xFF1A1D24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: AppColors.borderLight),
      ),
      title: Row(
        children: [
          const Icon(Icons.warning_amber_rounded,
              size: 18, color: AppColors.amber),
          const SizedBox(width: 8),
          Text(
            isMigration ? '确认切换域名 DNS 解析' : '检测到域名 DNS 记录冲突',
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
              isMigration
                  ? '域名 ${conflict.hostname} 当前已存在解析记录。继续迁移将会把该域名的 DNS 解析切换指向新创建的独立 Tunnel：'
                  : '域名 ${conflict.hostname} 在 Cloudflare 中已被其他 DNS 记录占用。直接覆盖可能导致原站点或另一台设备的服务中断：',
              style: const TextStyle(
                fontSize: 12,
                height: 1.45,
                color: AppColors.textSub,
              ),
            ),
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFF111318),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                    color: AppColors.amber.withValues(alpha: 0.35)),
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
                  ? '如确认这是本机旧共享隧道的记录，可点击「确认迁移并覆盖 DNS」继续。'
                  : '建议更换子域名；如确定要接管该域名，可点击「覆盖原记录并继续」。',
              style: const TextStyle(
                fontSize: 11,
                color: AppColors.textMuted,
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('取消',
              style: TextStyle(fontSize: 12, color: AppColors.textSub)),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(
            isMigration ? '确认迁移并覆盖 DNS' : '覆盖原记录并继续',
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: AppColors.amber,
            ),
          ),
        ),
      ],
    ),
  );
  return result == true;
}

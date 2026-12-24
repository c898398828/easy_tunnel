import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../models/tunnel_model.dart';
import '../../providers/tunnel_provider.dart';
import '../../services/cloudflare_api_service.dart';
import '../../theme.dart';
import 'cloudflare_conflict_dialog.dart';

class EditTunnelDialog extends StatefulWidget {
  final TunnelModel tunnel;

  const EditTunnelDialog({super.key, required this.tunnel});

  @override
  State<EditTunnelDialog> createState() => _EditTunnelDialogState();
}

class _EditTunnelDialogState extends State<EditTunnelDialog> {
  late final TunnelModel _originalTunnel;
  late final TextEditingController _nameCtrl;
  late final TextEditingController _portCtrl;
  late final TextEditingController _domainCtrl;
  late final TextEditingController _tokenCtrl;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _originalTunnel = widget.tunnel.copyWith();
    _nameCtrl = TextEditingController(text: widget.tunnel.name);
    _portCtrl = TextEditingController(text: '${widget.tunnel.targetPort}');
    _domainCtrl = TextEditingController(text: widget.tunnel.customDomain ?? '');
    _tokenCtrl = TextEditingController(text: widget.tunnel.token ?? '');
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _portCtrl.dispose();
    _domainCtrl.dispose();
    _tokenCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _nameCtrl.text.trim();
    final port = int.tryParse(_portCtrl.text.trim());
    if (name.isEmpty || port == null || port < 1 || port > 65535) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('请填写有效名称和端口 (1-65535)', style: TextStyle(fontSize: 12)),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    final domain = _domainCtrl.text.trim();
    if (widget.tunnel.mode == 'custom' && domain.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('自定义域名模式必须填写有效域名', style: TextStyle(fontSize: 12)),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    final provider = context.read<TunnelProvider>();
    final tokenText = _tokenCtrl.text.trim();
    final canEditManualToken =
        !_originalTunnel.hasDedicatedCloudflareTunnel &&
        _originalTunnel.provider == 'cloudflare' &&
        _originalTunnel.mode == 'custom';
    final updated = _originalTunnel.copyWith(
      name: name,
      targetPort: port,
      customDomain: widget.tunnel.mode == 'custom' ? domain : null,
      token: canEditManualToken ? (tokenText.isEmpty ? null : tokenText) : null,
      clearToken: canEditManualToken && tokenText.isEmpty,
      bindingMode: canEditManualToken && tokenText.isNotEmpty ? 'manual' : null,
    );

    setState(() => _saving = true);
    try {
      final matchedZone = widget.tunnel.mode == 'custom'
          ? provider.findZoneForHostname(domain)
          : null;
      try {
        await provider.updateTunnelWithCloudSync(
          updated,
          original: _originalTunnel,
          zoneId: matchedZone?.id,
          allowOverwriteDns: false,
        );
      } on CloudflareDnsConflictException catch (conflict) {
        if (!mounted) return;
        final confirmed =
            await showCloudflareDnsConflictDialog(context, conflict);
        if (!confirmed) {
          if (mounted) setState(() => _saving = false);
          return;
        }
        await provider.updateTunnelWithCloudSync(
          updated,
          original: _originalTunnel,
          zoneId: matchedZone?.id,
          allowOverwriteDns: true,
        );
      }

      if (!mounted) return;
      setState(() => _saving = false);
      Navigator.pop(context);
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('隧道配置已更新', style: TextStyle(fontSize: 12)),
        behavior: SnackBarBehavior.floating,
        duration: Duration(seconds: 2),
      ));
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('更新失败: $e', style: const TextStyle(fontSize: 12)),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 3),
      ));
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.tunnel;
    final provider = context.watch<TunnelProvider>();
    final canEditRoute = provider.canEditCloudflareRoute(t);
    final syncsCf =
        t.provider == 'cloudflare' &&
        t.mode == 'custom' &&
        t.hasDedicatedCloudflareTunnel &&
        provider.canManageCloudflareApi;

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: Container(
        width: 480,
        decoration: BoxDecoration(
          color: const Color(0xFF161920),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: const Color(0xFF2A303C)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
              decoration: const BoxDecoration(
                border: Border(bottom: BorderSide(color: Color(0xFF222631))),
              ),
              child: Row(
                children: [
                  const Icon(Icons.edit_outlined,
                      size: 16, color: AppColors.sky),
                  const SizedBox(width: 8),
                  const Text(
                    '编辑隧道配置',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                  const Spacer(),
                  InkWell(
                    onTap: _saving ? null : () => Navigator.pop(context),
                    child: const Padding(
                      padding: EdgeInsets.all(4),
                      child: Icon(Icons.close_rounded,
                          size: 16, color: AppColors.textMuted),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('隧道显示名称',
                      style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: AppColors.textSub)),
                  const SizedBox(height: 6),
                  TextField(
                    controller: _nameCtrl,
                    style: const TextStyle(fontSize: 12, color: Colors.white),
                    decoration: _inputDecoration('服务名称'),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    '本地目标端口',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: AppColors.textSub,
                    ),
                  ),
                  const SizedBox(height: 6),
                  TextField(
                    controller: _portCtrl,
                    enabled: canEditRoute && !_saving,
                    keyboardType: TextInputType.number,
                    style: const TextStyle(
                      fontSize: 12,
                      fontFamily: 'Consolas',
                      color: Colors.white,
                    ),
                    decoration: _inputDecoration('8080'),
                  ),
                  if (t.mode == 'custom') ...[
                    const SizedBox(height: 12),
                    const Text(
                      '自定义域名',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textSub,
                      ),
                    ),
                    const SizedBox(height: 6),
                    TextField(
                      controller: _domainCtrl,
                      enabled: canEditRoute && !_saving,
                      style: const TextStyle(
                        fontSize: 12,
                        fontFamily: 'Consolas',
                        color: Colors.white,
                      ),
                      decoration: _inputDecoration('app.example.com'),
                    ),
                  ],
                  if (!t.hasDedicatedCloudflareTunnel &&
                      t.provider == 'cloudflare' &&
                      t.mode == 'custom') ...[
                    const SizedBox(height: 12),
                    const Text('本记录专属 Tunnel Token（可选）',
                        style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: AppColors.textSub)),
                    const SizedBox(height: 6),
                    TextField(
                      controller: _tokenCtrl,
                      obscureText: true,
                      style: const TextStyle(
                          fontSize: 12,
                          fontFamily: 'Consolas',
                          color: Colors.white),
                      decoration: _inputDecoration('留空则回退使用全局手动 Token'),
                    ),
                  ],
                  if (!canEditRoute) ...[
                    const SizedBox(height: 10),
                    Text(
                      t.hasDedicatedCloudflareTunnel
                          ? '修改已绑定的端口和域名需要切换到资源所属账号的 Cloudflare API 模式并同步账户。当前仍可修改显示名称。'
                          : '此记录使用手动 Token 或旧版共享隧道，请在 Cloudflare 控制台配置路由，或先关联、迁移为独立 Tunnel。当前仍可修改名称和手动 Token。',
                      style: const TextStyle(
                        fontSize: 10.5,
                        color: AppColors.amber,
                        height: 1.4,
                      ),
                    ),
                  ] else if (syncsCf) ...[
                    const SizedBox(height: 10),
                    Text(
                      '保存时将增量同步更新 Cloudflare Tunnel (${t.cloudflareTunnelName ?? t.cloudflareTunnelId}) 的远端 Ingress 与 DNS 记录（不会清空其他既有规则）。',
                      style: const TextStyle(
                        fontSize: 10.5,
                        color: AppColors.sky,
                        height: 1.4,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
              decoration: const BoxDecoration(
                color: Color(0xFF12141A),
                borderRadius:
                    BorderRadius.vertical(bottom: Radius.circular(14)),
                border: Border(top: BorderSide(color: Color(0xFF222631))),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _saving ? null : () => Navigator.pop(context),
                    child: const Text('取消',
                        style:
                            TextStyle(fontSize: 12, color: AppColors.textSub)),
                  ),
                  const SizedBox(width: 8),
                  InkWell(
                    onTap: _saving ? null : _save,
                    borderRadius: BorderRadius.circular(6),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 7),
                      decoration: BoxDecoration(
                        color: AppColors.blue,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        _saving ? '同步中...' : '保存修改',
                        style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: Colors.white),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  InputDecoration _inputDecoration(String hint) => InputDecoration(
        hintText: hint,
        hintStyle: const TextStyle(fontSize: 11, color: AppColors.textMuted),
        isDense: true,
        filled: true,
        fillColor: const Color(0xFF0F1116),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: Color(0xFF222631)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: Color(0xFF222631)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: AppColors.blue),
        ),
      );
}

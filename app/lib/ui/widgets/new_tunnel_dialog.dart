import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../models/tunnel_model.dart';
import '../../providers/tunnel_provider.dart';
import '../../services/cloudflare_api_service.dart';
import '../../services/port_monitor_service.dart';
import '../../theme.dart';
import 'cloudflare_conflict_dialog.dart';
import 'engine_config_dialog.dart';

class NewTunnelDialog extends StatefulWidget {
  const NewTunnelDialog({super.key});

  @override
  State<NewTunnelDialog> createState() => _NewTunnelDialogState();
}

class _NewTunnelDialogState extends State<NewTunnelDialog> {
  final _nameCtrl = TextEditingController();
  final _portCtrl = TextEditingController(text: '8787');
  final _domainCtrl = TextEditingController();
  final _subDomainCtrl = TextEditingController(text: 't');
  final _manualTokenCtrl = TextEditingController();

  String _provider = 'cloudflare';
  String _mode = 'quick'; // 'quick' | 'auto_custom' | 'custom'
  String _cfBindingMode = 'auto'; // 'auto' | 'existing'
  String? _selectedExistingTunnelId;
  String? _dockerSelection;
  String? _selectedZoneId;
  (String, String)? _selectionScope;
  int _selectionGeneration = 0;
  String? _selectionNotice;
  PortStatus? _probe;
  bool _probeFailed = false;
  bool _probing = false;
  bool _isSaving = false;
  late final String _recordId;

  @override
  void initState() {
    super.initState();
    _recordId = context.read<TunnelProvider>().newId();
  }

  List<T> _uniqueChoices<T>(List<T> choices, String Function(T) id) {
    final counts = <String, int>{};
    for (final choice in choices) {
      counts.update(id(choice), (count) => count + 1, ifAbsent: () => 1);
    }
    return choices
        .where(
          (choice) => id(choice).trim().isNotEmpty && counts[id(choice)] == 1,
        )
        .toList();
  }

  List<CloudflareZone> _zoneChoices(TunnelProvider provider) =>
      provider.canManageCloudflareApi
      ? _uniqueChoices(provider.activeAccountCloudflareZones, (zone) => zone.id)
      : [];

  List<CloudflareTunnelSummary> _tunnelChoices(TunnelProvider provider) =>
      provider.hasCurrentCloudflareSnapshot
      ? _uniqueChoices(provider.cloudflareTunnels, (tunnel) => tunnel.id)
      : [];

  CloudflareZone? _resolveZone(TunnelProvider provider) {
    final matches = _zoneChoices(provider)
        .where((zone) => zone.id == _selectedZoneId)
        .toList();
    return matches.length == 1 ? matches.single : null;
  }

  void _syncCloudflareSelection(TunnelProvider provider) {
    final scope = (
      provider.settings.cloudflareAccountId.trim(),
      provider.settings.cloudflareApiToken,
    );
    if (_selectionScope != null && _selectionScope != scope) {
      _selectedZoneId = null;
      _selectedExistingTunnelId = null;
      _cfBindingMode = 'auto';
      _domainCtrl.clear();
      _subDomainCtrl.clear();
      _manualTokenCtrl.clear();
      _selectionGeneration++;
      _selectionNotice = 'Cloudflare 账号或凭据已变更，请重新选择主域名与 Tunnel。';
    }
    _selectionScope = scope;
    if (_selectedZoneId != null && _resolveZone(provider) == null) {
      _selectedZoneId = null;
      _selectionNotice = '已选主域名已失效或存在重复 ID，请重新选择。';
    }
    if (_selectedExistingTunnelId != null &&
        !_tunnelChoices(provider)
            .any((tunnel) => tunnel.id == _selectedExistingTunnelId)) {
      _selectedExistingTunnelId = null;
      _selectionNotice = '已选 Tunnel 已失效或尚未核对，请重新选择。';
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncCloudflareSelection(context.watch<TunnelProvider>());
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _portCtrl.dispose();
    _domainCtrl.dispose();
    _subDomainCtrl.dispose();
    _manualTokenCtrl.dispose();
    super.dispose();
  }

  Future<void> _probePort() async {
    if (!mounted) return;
    final port = int.tryParse(_portCtrl.text.trim());
    if (port == null || port < 1 || port > 65535) return;
    setState(() {
      _probing = true;
      _probe = null;
      _probeFailed = false;
    });
    final provider = context.read<TunnelProvider>();
    try {
      final result = await provider.inspectPort(port);
      if (mounted && int.tryParse(_portCtrl.text.trim()) == port) {
        setState(() => _probe = result);
      }
    } catch (_) {
      if (mounted && int.tryParse(_portCtrl.text.trim()) == port) {
        setState(() => _probeFailed = true);
      }
    } finally {
      if (mounted) setState(() => _probing = false);
    }
  }

  Future<void> _killProbed() async {
    final probe = _probe;
    if (probe == null || probe.pid == null) return;
    if (int.tryParse(_portCtrl.text.trim()) != probe.port) {
      await _probePort();
      return;
    }
    final provider = context.read<TunnelProvider>();
    await provider.releasePort(probe);
    if (!mounted) return;
    await _probePort();
  }

  void _applyDocker(String? label) {
    if (label == null) return;
    final provider = context.read<TunnelProvider>();
    for (final c in provider.dockerContainers) {
      if (c.label == label && c.hostPorts.isNotEmpty) {
        setState(() {
          _dockerSelection = c.name;
          _portCtrl.text = c.hostPorts.first.toString();
          _probe = null;
          _probeFailed = false;
          if (_nameCtrl.text.isEmpty) _nameCtrl.text = c.name;
        });
        return;
      }
    }
  }

  String _cloudFailureNote(TunnelProvider provider, int pendingBefore) {
    final pending = provider.settings.pendingCloudCleanups.skip(pendingBefore);
    if (pending.any((item) => item.status == 'needs_manual_review')) {
      return '已保留云端资源及恢复快照，请核对顶部待办';
    }
    if (pending.any((item) => item.status == 'needs_verification')) {
      return '存在待核对云端记录，请在顶部栏核对清理';
    }
    if (pending.isNotEmpty) return '部分云端资源清理失败，请在顶部栏重试清理';
    return '已取消保存';
  }

  Future<void> _save() async {
    final port = int.tryParse(_portCtrl.text.trim());
    if (_nameCtrl.text.trim().isEmpty ||
        port == null ||
        port < 1 ||
        port > 65535) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            '请填写隧道名称与合法端口 (1-65535)',
            style: TextStyle(fontSize: 12),
          ),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    final provider = context.read<TunnelProvider>();
    _syncCloudflareSelection(provider);
    final activeZones = provider.activeAccountCloudflareZones;
    final selectedZone = _resolveZone(provider);
    final selectionScope = _selectionScope;
    final selectedExistingTunnelId = _selectedExistingTunnelId;
    final isCfAutoCustom = _provider == 'cloudflare' && _mode == 'auto_custom';
    final canAutoCf =
        _provider == 'cloudflare' &&
        _mode == 'custom' &&
        provider.canManageCloudflareApi &&
        activeZones.isNotEmpty &&
        selectedZone != null;

    if (isCfAutoCustom) {
      if (!provider.canManageCloudflareApi ||
          activeZones.isEmpty ||
          selectedZone == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              '请同步 Cloudflare 当前账号并明确选择一个主域名',
              style: TextStyle(fontSize: 12),
            ),
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
      setState(() => _isSaving = true);
      final pendingBefore = provider.settings.pendingCloudCleanups.length;
      try {
        await provider.createAutoCloudflareCustomTunnel(
          id: _recordId,
          name: _nameCtrl.text.trim(),
          targetPort: port,
          dockerContainerName: _dockerSelection,
          zoneId: selectedZone.id,
          zoneName: selectedZone.name,
        );
        if (!mounted) return;
        setState(() => _isSaving = false);
        Navigator.pop(context);
        return;
      } catch (e) {
        if (!mounted) return;
        setState(() => _isSaving = false);
        final statusNote = _cloudFailureNote(provider, pendingBefore);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '自动生成专属域名失败（$statusNote）。${provider.describeError(e)}',
              style: const TextStyle(fontSize: 12),
            ),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 4),
          ),
        );
        return;
      }
    }

    String? fullCustomDomain;
    if (_mode == 'custom') {
      if (_provider == 'cloudflare' &&
          provider.canManageCloudflareApi &&
          activeZones.isNotEmpty &&
          selectedZone == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('请选择当前账号下有效且唯一的主域名', style: TextStyle(fontSize: 12)),
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
      if (canAutoCf) {
        final sub = _subDomainCtrl.text.trim();
        fullCustomDomain = sub.isEmpty
            ? selectedZone.name
            : '$sub.${selectedZone.name}';
      } else {
        fullCustomDomain = _domainCtrl.text.trim();
      }
      if (fullCustomDomain.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('请填写有效的自定义域名', style: TextStyle(fontSize: 12)),
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
    }

    if (canAutoCf &&
        _cfBindingMode == 'existing' &&
        (selectedExistingTunnelId == null ||
            !_tunnelChoices(provider)
                .any((tunnel) => tunnel.id == selectedExistingTunnelId))) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            '请选择一个要绑定的已有 Cloudflare Tunnel',
            style: TextStyle(fontSize: 12),
          ),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    setState(() => _isSaving = true);

    if (canAutoCf) {
      final pendingBefore = provider.settings.pendingCloudCleanups.length;
      final name = _nameCtrl.text.trim();
      final dockerContainerName = _dockerSelection;
      final useExisting = _cfBindingMode == 'existing';
      try {
        final currentScope = (
          provider.settings.cloudflareAccountId.trim(),
          provider.settings.cloudflareApiToken,
        );
        if (selectionScope != currentScope ||
            _resolveZone(provider)?.id != selectedZone.id ||
            (useExisting &&
                !_tunnelChoices(provider)
                    .any((tunnel) => tunnel.id == selectedExistingTunnelId))) {
          throw StateError('Cloudflare 账号或所选资源已变更，请重新选择');
        }
        await provider.createCloudflareCustomTunnel(
          id: _recordId,
          name: name,
          targetPort: port,
          dockerContainerName: dockerContainerName,
          zoneId: selectedZone.id,
          hostname: fullCustomDomain!,
          existingTunnelId: useExisting ? selectedExistingTunnelId : null,
        );
        if (!mounted) return;
        setState(() => _isSaving = false);
        Navigator.pop(context);
        return;
      } on CloudflareDnsConflictException catch (conflict) {
        if (!mounted) return;
        setState(() => _isSaving = false);
        await showCloudflareDnsConflictDialog(context, conflict);
        return;
      } catch (e) {
        if (!mounted) return;
        setState(() => _isSaving = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Cloudflare 绑定失败（${_cloudFailureNote(provider, pendingBefore)}）。${provider.describeError(e)}',
              style: const TextStyle(fontSize: 12),
            ),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 4),
          ),
        );
        return;
      }
    }

    final manualToken = _manualTokenCtrl.text.trim();
    final isManualCfStandalone =
        _provider == 'cloudflare' &&
        _mode == 'custom' &&
        manualToken.isNotEmpty;
    final tunnel = TunnelModel(
      id: _recordId,
      name: _nameCtrl.text.trim(),
      targetPort: port,
      dockerContainerName: _dockerSelection,
      provider: _provider,
      mode: _mode,
      customDomain: fullCustomDomain,
      token: isManualCfStandalone ? manualToken : null,
      bindingMode: isManualCfStandalone ? 'manual' : null,
    );

    try {
      await provider.addTunnel(tunnel);
    } catch (error) {
      if (!mounted) return;
      setState(() => _isSaving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '保存穿透配置失败。${provider.describeError(error)}',
            style: const TextStyle(fontSize: 12),
          ),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    if (!mounted) return;
    setState(() => _isSaving = false);
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<TunnelProvider>();
    final dockerList = provider.dockerContainers
        .where((c) => c.hostPorts.isNotEmpty)
        .toList();
    final activeZones = _zoneChoices(provider);
    final cloudflareTunnels = _tunnelChoices(provider);
    final selectedZone = _resolveZone(provider);
    final hasCfApi = provider.canManageCloudflareApi && activeZones.isNotEmpty;

    String fullDomainPreview = '';
    if (_provider == 'cloudflare' && hasCfApi && selectedZone != null) {
      final sub = _subDomainCtrl.text.trim();
      fullDomainPreview = sub.isEmpty
          ? selectedZone.name
          : '$sub.${selectedZone.name}';
    }

    final ngrokOccupant = _provider == 'ngrok'
        ? provider.findLocalNgrokOccupant(
            mode: _mode == 'custom' ? 'custom' : 'quick',
            customDomain: _mode == 'custom' ? _domainCtrl.text.trim() : null,
          )
        : null;

    final maxDialogHeight = MediaQuery.of(context).size.height * 0.85;

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxDialogHeight),
        child: Container(
          width: 550,
          decoration: BoxDecoration(
            color: const Color(0xFF161920),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0xFF2A303C)),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.6),
                blurRadius: 30,
                offset: const Offset(0, 10),
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 顶栏标题
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 16,
                ),
                decoration: const BoxDecoration(
                  border: Border(bottom: BorderSide(color: Color(0xFF222631))),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                        color: AppColors.blue.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: AppColors.blue.withValues(alpha: 0.3),
                        ),
                      ),
                      child: const Icon(
                        Icons.add_rounded,
                        size: 18,
                        color: AppColors.sky,
                      ),
                    ),
                    const SizedBox(width: 12),
                    const Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '新建内网穿透条目',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                          ),
                        ),
                        SizedBox(height: 2),
                        Text(
                          '将本地端口或 Docker 容器服务暴露发布至公网',
                          style: TextStyle(
                            fontSize: 11,
                            color: AppColors.textSub,
                          ),
                        ),
                      ],
                    ),
                    const Spacer(),
                    IconButton(
                      icon: const Icon(
                        Icons.close,
                        size: 18,
                        color: AppColors.textMuted,
                      ),
                      hoverColor: const Color(0xFF222631),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
              ),

              // 表单内容（支持滚动，防止屏幕较矮时溢出）
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const _FieldLabel('隧道显示名称'),
                      TextField(
                        controller: _nameCtrl,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.white,
                        ),
                        decoration: _inputDecoration('例如: 业务前端开发服务'),
                      ),

                      const SizedBox(height: 14),

                      Row(
                        children: [
                          const _FieldLabel('本地映射端口 (Target Port)'),
                          const Spacer(),
                          InkWell(
                            onTap: _probing ? null : _probePort,
                            borderRadius: BorderRadius.circular(4),
                            child: Text(
                              _probing ? '探测中...' : '探测端口占用',
                              style: const TextStyle(
                                fontSize: 11,
                                color: AppColors.sky,
                              ),
                            ),
                          ),
                        ],
                      ),
                      Row(
                        children: [
                          SizedBox(
                            width: 130,
                            child: TextField(
                              controller: _portCtrl,
                              onChanged: (_) => setState(() {
                                _probe = null;
                                _probeFailed = false;
                              }),
                              keyboardType: TextInputType.number,
                              style: const TextStyle(
                                fontSize: 13,
                                fontFamily: 'Consolas',
                                fontWeight: FontWeight.w600,
                                color: Colors.white,
                              ),
                              decoration: _inputDecoration('8080'),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: DropdownButtonFormField<String>(
                              isExpanded: true,
                              dropdownColor: const Color(0xFF161920),
                              style: const TextStyle(
                                fontSize: 12,
                                color: AppColors.textSub,
                              ),
                              decoration: _inputDecoration(
                                '从运行中的 Docker 容器快捷选择',
                              ),
                              icon: const Icon(
                                Icons.keyboard_arrow_down_rounded,
                                size: 16,
                                color: AppColors.textMuted,
                              ),
                              items: dockerList
                                  .map(
                                    (c) => DropdownMenuItem(
                                      value: c.label,
                                      child: Row(
                                        children: [
                                          const Icon(
                                            Icons.dns_outlined,
                                            size: 13,
                                            color: AppColors.sky,
                                          ),
                                          const SizedBox(width: 6),
                                          Expanded(
                                            child: Text(
                                              c.label,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                fontSize: 12,
                                                color: Colors.white,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  )
                                  .toList(),
                              onChanged: _applyDocker,
                            ),
                          ),
                        ],
                      ),

                      if (_probe != null) ...[
                        const SizedBox(height: 8),
                        _ProbeResult(probe: _probe!, onKill: _killProbed),
                      ],
                      if (_probeFailed) ...[
                        const SizedBox(height: 8),
                        const Text(
                          '暂时无法确认端口占用情况，请重试。',
                          style: TextStyle(
                            fontSize: 11,
                            color: AppColors.amber,
                          ),
                        ),
                      ],

                      const SizedBox(height: 14),

                      const _FieldLabel('穿透服务商'),
                      Row(
                        children: [
                          _ChoiceTile(
                            icon: Icons.cloud_outlined,
                            iconColor: AppColors.amber,
                            label: 'Cloudflare',
                            subtitle: '免费临时穿透 · 支持自有域名',
                            selected: _provider == 'cloudflare',
                            onTap: () => setState(() {
                              _provider = 'cloudflare';
                              if (_mode == 'auto_custom' && !hasCfApi) {
                                _mode = 'quick';
                              }
                            }),
                          ),
                          const SizedBox(width: 10),
                          _ChoiceTile(
                            icon: Icons.view_in_ar,
                            iconColor: AppColors.indigo,
                            label: 'ngrok',
                            subtitle: '账号默认域名 / 指定域名',
                            selected: _provider == 'ngrok',
                            onTap: () => setState(() {
                              _provider = 'ngrok';
                              if (_mode == 'auto_custom') {
                                _mode = 'quick';
                              }
                            }),
                          ),
                        ],
                      ),

                      const SizedBox(height: 14),

                      const _FieldLabel('公网域名分配'),
                      if (_provider == 'cloudflare') ...[
                        Row(
                          children: [
                            _ChoiceTile(
                              icon: Icons.shuffle_rounded,
                              label: '临时随机域名',
                              subtitle: '免账号，可能限流、重启变化',
                              selected: _mode == 'quick',
                              onTap: () => setState(() => _mode = 'quick'),
                            ),
                            const SizedBox(width: 8),
                            _ChoiceTile(
                              icon: Icons.auto_awesome_rounded,
                              iconColor: AppColors.green,
                              label: '自动专属域名',
                              subtitle: hasCfApi
                                  ? '推荐：独立子域 + Tunnel'
                                  : '需先配置 CF API',
                              selected: _mode == 'auto_custom',
                              onTap: () =>
                                  setState(() => _mode = 'auto_custom'),
                            ),
                            const SizedBox(width: 8),
                            _ChoiceTile(
                              icon: Icons.lock_outline_rounded,
                              label: '自定义域名',
                              subtitle: '手动指定域名与 Tunnel',
                              selected: _mode == 'custom',
                              onTap: () => setState(() => _mode = 'custom'),
                            ),
                          ],
                        ),
                        if (_selectionNotice != null) ...[
                          const SizedBox(height: 8),
                          Text(
                            _selectionNotice!,
                            style: const TextStyle(
                              fontSize: 11,
                              color: AppColors.amber,
                            ),
                          ),
                        ],
                        if (_mode == 'quick' &&
                            (provider.isQuickCooldownActive ||
                                provider.quickQueuePaused)) ...[
                          const SizedBox(height: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 7,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.amber.withValues(alpha: 0.1),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: AppColors.amber.withValues(alpha: 0.35),
                              ),
                            ),
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.schedule_rounded,
                                  size: 13,
                                  color: AppColors.amber,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    provider.quickQueuePaused
                                        ? 'Cloudflare 临时出口连续 429 限流已暂停排队，建议改用「自动专属域名」。'
                                        : 'Cloudflare 临时出口正在 429 冷却中（剩余 ${provider.quickCooldownRemainingSeconds}s），建议改用「自动专属域名」。',
                                    style: const TextStyle(
                                      fontSize: 10.5,
                                      color: AppColors.amber,
                                    ),
                                  ),
                                ),
                                if (hasCfApi) ...[
                                  const SizedBox(width: 6),
                                  InkWell(
                                    onTap: () =>
                                        setState(() => _mode = 'auto_custom'),
                                    borderRadius: BorderRadius.circular(4),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 7,
                                        vertical: 3,
                                      ),
                                      decoration: BoxDecoration(
                                        color: AppColors.amber.withValues(
                                          alpha: 0.2,
                                        ),
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: const Text(
                                        '切换',
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.w600,
                                          color: AppColors.amber,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                        if (_mode == 'auto_custom') ...[
                          const SizedBox(height: 12),
                          if (hasCfApi) ...[
                            DropdownButtonFormField<String>(
                              key: ValueKey((
                                'auto-zone',
                                _selectedZoneId,
                                _selectionGeneration,
                              )),
                              initialValue: _selectedZoneId,
                              isExpanded: true,
                              dropdownColor: const Color(0xFF161920),
                              style: const TextStyle(
                                fontSize: 12,
                                color: Colors.white,
                              ),
                              decoration: _inputDecoration('选择主域名'),
                              icon: const Icon(
                                Icons.keyboard_arrow_down_rounded,
                                size: 16,
                                color: AppColors.textMuted,
                              ),
                              items: activeZones
                                  .map(
                                    (z) => DropdownMenuItem(
                                      value: z.id,
                                      child: Text(
                                        z.name,
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontFamily: 'Consolas',
                                          color: Colors.white,
                                        ),
                                      ),
                                    ),
                                  )
                                  .toList(),
                              onChanged: (id) => setState(() {
                                _selectedZoneId = id;
                                _selectionNotice = null;
                              }),
                            ),
                            const SizedBox(height: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 7,
                              ),
                              decoration: BoxDecoration(
                                color: AppColors.green.withValues(alpha: 0.08),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: AppColors.green.withValues(alpha: 0.3),
                                ),
                              ),
                              child: Row(
                                children: [
                                  const Icon(
                                    Icons.auto_awesome_rounded,
                                    size: 13,
                                    color: AppColors.green,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      selectedZone == null
                                          ? '选择主域名后，保存时自动生成专属域名并创建独立 Tunnel。'
                                          : '保存时自动生成 et-<10位随机>.${selectedZone.name}，独立 Tunnel 隔离、不受 trycloudflare 429 限流，且绝不覆盖已有 DNS 记录。',
                                      style: const TextStyle(
                                        fontSize: 10.5,
                                        color: AppColors.green,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ] else ...[
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: AppColors.amber.withValues(alpha: 0.08),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: AppColors.amber.withValues(alpha: 0.3),
                                ),
                              ),
                              child: Row(
                                children: [
                                  const Icon(
                                    Icons.info_outline_rounded,
                                    size: 14,
                                    color: AppColors.amber,
                                  ),
                                  const SizedBox(width: 6),
                                  const Expanded(
                                    child: Text(
                                      '自动生成专属域名需要先在 Cloudflare 引擎配置中填写 API Token 并同步域名。',
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        color: AppColors.amber,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  InkWell(
                                    onTap: () {
                                      showDialog(
                                        context: context,
                                        builder: (_) =>
                                            const EngineConfigDialog(
                                              engine: EngineType.cloudflare,
                                            ),
                                      );
                                    },
                                    child: const Text(
                                      '去配置',
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w600,
                                        color: AppColors.sky,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ],
                      ] else ...[
                        Row(
                          children: [
                            _ChoiceTile(
                              icon: Icons.public_rounded,
                              label: '账号默认域名',
                              subtitle: '重启复用同一网址，适合单服务测试',
                              selected: _mode == 'quick',
                              onTap: () => setState(() => _mode = 'quick'),
                            ),
                            const SizedBox(width: 10),
                            _ChoiceTile(
                              icon: Icons.lock_outline_rounded,
                              label: '指定公网域名',
                              subtitle: '绑定账号独立域名，支持多服务并发',
                              selected: _mode == 'custom',
                              onTap: () => setState(() => _mode = 'custom'),
                            ),
                          ],
                        ),
                      ],

                      if (ngrokOccupant != null) ...[
                        const SizedBox(height: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 7,
                          ),
                          decoration: BoxDecoration(
                            color: AppColors.amber.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: AppColors.amber.withValues(alpha: 0.35),
                            ),
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.warning_amber_rounded,
                                size: 13,
                                color: AppColors.amber,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  '本机隧道「${ngrokOccupant.name}」正在占用该 ngrok 出口，启动时将发生冲突。建议先停止该隧道、改用独立域名或切换到 Cloudflare。',
                                  style: const TextStyle(
                                    fontSize: 10.5,
                                    color: AppColors.amber,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],

                      if (_mode == 'custom') ...[
                        const SizedBox(height: 12),
                        if (_provider == 'cloudflare' && hasCfApi) ...[
                          Row(
                            children: [
                              SizedBox(
                                width: 130,
                                child: TextField(
                                  controller: _subDomainCtrl,
                                  onChanged: (_) => setState(() {}),
                                  style: const TextStyle(
                                    fontSize: 13,
                                    fontFamily: 'Consolas',
                                    fontWeight: FontWeight.w600,
                                    color: Colors.white,
                                  ),
                                  decoration: _inputDecoration('子域 (如 t)'),
                                ),
                              ),
                              const Padding(
                                padding: EdgeInsets.symmetric(horizontal: 6),
                                child: Text(
                                  '.',
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.bold,
                                    color: AppColors.textMuted,
                                  ),
                                ),
                              ),
                              Expanded(
                                child: DropdownButtonFormField<String>(
                                  key: ValueKey((
                                    'custom-zone',
                                    _selectedZoneId,
                                    _selectionGeneration,
                                  )),
                                  initialValue: _selectedZoneId,
                                  isExpanded: true,
                                  dropdownColor: const Color(0xFF161920),
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: Colors.white,
                                  ),
                                  decoration: _inputDecoration('选择主域名'),
                                  icon: const Icon(
                                    Icons.keyboard_arrow_down_rounded,
                                    size: 16,
                                    color: AppColors.textMuted,
                                  ),
                                  items: activeZones
                                      .map(
                                        (z) => DropdownMenuItem(
                                          value: z.id,
                                          child: Text(
                                            z.name,
                                            style: const TextStyle(
                                              fontSize: 12,
                                              fontFamily: 'Consolas',
                                              color: Colors.white,
                                            ),
                                          ),
                                        ),
                                      )
                                      .toList(),
                                  onChanged: (id) => setState(() {
                                    _selectedZoneId = id;
                                    _selectionNotice = null;
                                  }),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          const _FieldLabel('Cloudflare Tunnel 归属策略'),
                          Row(
                            children: [
                              _ChoiceTile(
                                icon: Icons.shield_outlined,
                                iconColor: AppColors.green,
                                label: '自动创建独立 Tunnel',
                                subtitle: '推荐：多设备隔离、独立启停',
                                selected: _cfBindingMode == 'auto',
                                onTap: () =>
                                    setState(() => _cfBindingMode = 'auto'),
                              ),
                              const SizedBox(width: 10),
                              _ChoiceTile(
                                icon: Icons.hub_outlined,
                                iconColor: AppColors.amber,
                                label: '绑定已有 Tunnel',
                                subtitle: '高级：复用云端指定 Tunnel',
                                selected: _cfBindingMode == 'existing',
                                onTap: () =>
                                    setState(() => _cfBindingMode = 'existing'),
                              ),
                            ],
                          ),
                          if (_cfBindingMode == 'existing') ...[
                            const SizedBox(height: 8),
                            if (cloudflareTunnels.isEmpty)
                              Text(
                                provider.hasCurrentCloudflareSnapshot
                                    ? '当前账号下尚无可用的已有 Tunnel，请改用「自动创建独立 Tunnel」。'
                                    : '当前账号的 Tunnel 列表尚未核对，请先同步账号。',
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: AppColors.amber,
                                ),
                              )
                            else ...[
                              DropdownButtonFormField<String>(
                                key: ValueKey((
                                  'existing-tunnel',
                                  _selectedExistingTunnelId,
                                  _selectionGeneration,
                                )),
                                initialValue: _selectedExistingTunnelId,
                                isExpanded: true,
                                dropdownColor: const Color(0xFF161920),
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: Colors.white,
                                ),
                                decoration: _inputDecoration('选择已有 Tunnel'),
                                icon: const Icon(
                                  Icons.keyboard_arrow_down_rounded,
                                  size: 16,
                                  color: AppColors.textMuted,
                                ),
                                items: cloudflareTunnels
                                    .map(
                                      (ct) => DropdownMenuItem(
                                        value: ct.id,
                                        child: Text(
                                          '${ct.name} (${ct.status})',
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 12,
                                            fontFamily: 'Consolas',
                                            color: Colors.white,
                                          ),
                                        ),
                                      ),
                                    )
                                    .toList(),
                                onChanged: (v) => setState(
                                  () => _selectedExistingTunnelId = v,
                                ),
                              ),
                              const SizedBox(height: 6),
                              const Text(
                                '注意：复用已有 Tunnel 时，若另有其他进程也连接该 Tunnel，停止本条记录不会切断其他副本转发的流量。',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  color: AppColors.amber,
                                ),
                              ),
                            ],
                          ],
                          const SizedBox(height: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFF121418),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color: const Color(0xFF222631),
                              ),
                            ),
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.auto_awesome,
                                  size: 12,
                                  color: AppColors.sky,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    _cfBindingMode == 'auto'
                                        ? '完整主机名: $fullDomainPreview（保存时自动新建独立 Tunnel、Ingress 与 DNS，冲突会提前提示）'
                                        : '完整主机名: $fullDomainPreview（追加到所选 Tunnel 的 Ingress 与 DNS，冲突会提前提示）',
                                    style: const TextStyle(
                                      fontSize: 10.5,
                                      fontFamily: 'Consolas',
                                      color: AppColors.sky,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ] else ...[
                          // 手动输入模式
                          TextField(
                            controller: _domainCtrl,
                            onChanged: (_) => setState(() {}),
                            style: const TextStyle(
                              fontSize: 12,
                              fontFamily: 'Consolas',
                              color: Colors.white,
                            ),
                            decoration: _inputDecoration(
                              '输入自定义域名，如 app.mydomain.com',
                            ),
                          ),
                          if (_provider == 'cloudflare') ...[
                            const SizedBox(height: 8),
                            TextField(
                              controller: _manualTokenCtrl,
                              obscureText: true,
                              style: const TextStyle(
                                fontSize: 12,
                                fontFamily: 'Consolas',
                                color: Colors.white,
                              ),
                              decoration: _inputDecoration(
                                '可选：本记录专属 Tunnel Token（留空则使用全局手动 Token）',
                              ),
                            ),
                            const SizedBox(height: 6),
                            InkWell(
                              onTap: () {
                                showDialog(
                                  context: context,
                                  builder: (_) => const EngineConfigDialog(
                                    engine: EngineType.cloudflare,
                                  ),
                                );
                              },
                              child: const Text(
                                '提示：在左侧 Cloudflare 配置中启用 API 全自动模式并同步，可为每条记录自动创建独立 Tunnel 与 DNS',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  color: AppColors.sky,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ],
                    ],
                  ),
                ),
              ),

              // 底部操作按钮
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 14,
                ),
                decoration: const BoxDecoration(
                  color: Color(0xFF12141A),
                  borderRadius: BorderRadius.vertical(
                    bottom: Radius.circular(16),
                  ),
                  border: Border(top: BorderSide(color: Color(0xFF222631))),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: _isSaving
                          ? null
                          : () => Navigator.pop(context),
                      child: const Text(
                        '取消',
                        style: TextStyle(
                          fontSize: 12,
                          color: AppColors.textSub,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    InkWell(
                      onTap: _isSaving ? null : _save,
                      borderRadius: BorderRadius.circular(8),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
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
                        child: Row(
                          children: [
                            if (_isSaving) ...[
                              const SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.5,
                                  color: Colors.white,
                                ),
                              ),
                              const SizedBox(width: 6),
                            ],
                            Text(
                              _isSaving ? '云端配置中...' : '保存并加入',
                              style: const TextStyle(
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
              ),
            ],
          ),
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
    contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: const BorderSide(color: Color(0xFF222631)),
    ),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: const BorderSide(color: Color(0xFF222631)),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(10),
      borderSide: const BorderSide(color: AppColors.blue),
    ),
  );
}

class _FieldLabel extends StatelessWidget {
  final String text;

  const _FieldLabel(this.text);

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Text(
      text,
      style: const TextStyle(
        fontSize: 11,
        fontWeight: FontWeight.w600,
        color: AppColors.textSub,
      ),
    ),
  );
}

class _ChoiceTile extends StatelessWidget {
  final IconData icon;
  final Color? iconColor;
  final String label;
  final String? subtitle;
  final bool selected;
  final VoidCallback onTap;

  const _ChoiceTile({
    required this.icon,
    this.iconColor,
    required this.label,
    this.subtitle,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: selected ? const Color(0xFF1E232E) : const Color(0xFF0F1116),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: selected ? AppColors.blue : const Color(0xFF222631),
              width: selected ? 1.5 : 1.0,
            ),
          ),
          child: Row(
            children: [
              Icon(
                icon,
                size: 16,
                color:
                    iconColor ??
                    (selected ? AppColors.blue : AppColors.textMuted),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: selected ? Colors.white : AppColors.textMain,
                      ),
                    ),
                    if (subtitle != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitle!,
                        style: const TextStyle(
                          fontSize: 9.5,
                          color: AppColors.textMuted,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ProbeResult extends StatelessWidget {
  final PortStatus probe;
  final VoidCallback onKill;

  const _ProbeResult({required this.probe, required this.onKill});

  @override
  Widget build(BuildContext context) {
    if (!probe.inUse) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: AppColors.green.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: AppColors.green.withValues(alpha: 0.3)),
        ),
        child: Row(
          children: [
            const Icon(
              Icons.check_circle_rounded,
              size: 12,
              color: AppColors.green,
            ),
            const SizedBox(width: 6),
            Text(
              '端口 ${probe.port} 空闲，可以立即进行穿透',
              style: const TextStyle(fontSize: 11, color: AppColors.green),
            ),
          ],
        ),
      );
    }

    final isDocker =
        probe.processName?.toLowerCase().contains('docker') ?? false;
    final isOrphanTunnel =
        (probe.processName?.toLowerCase().contains('cloudflared') ?? false) ||
        (probe.processName?.toLowerCase().contains('ngrok') ?? false);

    if (isDocker) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: AppColors.green.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: AppColors.green.withValues(alpha: 0.3)),
        ),
        child: Row(
          children: [
            const Icon(
              Icons.check_circle_rounded,
              size: 12,
              color: AppColors.green,
            ),
            const SizedBox(width: 6),
            Text(
              '端口 ${probe.port} 已由 Docker 容器正常监听中',
              style: const TextStyle(fontSize: 11, color: AppColors.green),
            ),
          ],
        ),
      );
    }

    if (!isOrphanTunnel) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: AppColors.sky.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: AppColors.sky.withValues(alpha: 0.3)),
        ),
        child: Row(
          children: [
            const Icon(Icons.sensors_rounded, size: 12, color: AppColors.sky),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '端口 ${probe.port} 已有本地服务监听: ${probe.processName ?? "未知"} (PID: ${probe.pid})',
                style: const TextStyle(fontSize: 11, color: AppColors.sky),
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: AppColors.amber.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppColors.amber.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.warning_amber_rounded,
            size: 13,
            color: AppColors.amber,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '端口 ${probe.port} 被残留隧道进程 ${probe.processName} (PID: ${probe.pid}) 占用',
              style: const TextStyle(fontSize: 11, color: AppColors.amber),
            ),
          ),
          InkWell(
            onTap: onKill,
            borderRadius: BorderRadius.circular(6),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: AppColors.red,
                borderRadius: BorderRadius.circular(6),
              ),
              child: const Text(
                '强杀释放',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

import '../models/tunnel_model.dart';
import 'cloudflare_api_service.dart';
import 'storage_service.dart';

/// 人工恢复只做远端读回。网络失败、证据不完整或原路由未恢复时保留待办。
class CloudflareRecoveryService {
  final CloudflareApiService api;
  const CloudflareRecoveryService(this.api);

  Future<void> verify(
    PendingCloudCleanup task, {
    required String accountId,
    required TunnelModel? local,
  }) async {
    final tunnelId = task.tunnelId?.trim() ?? '';
    final hostname = task.hostname?.trim().toLowerCase() ?? '';
    final oldHost = task.previousHostname?.trim().toLowerCase() ?? '';
    var zoneId = task.zoneId?.trim() ?? '';
    var retainingBinding = false;
    final name = task.expectedTunnelName?.trim() ?? '';
    if (accountId.isEmpty ||
        task.accountId?.trim() != accountId ||
        !await api.verifyToken()) {
      throw StateError('无法确认当前账号的访问权限');
    }

    if (task.resourceType == 'tunnel') {
      if (tunnelId.isEmpty && name.isEmpty) {
        throw StateError('缺少可核对的 Tunnel ID 或创建名称');
      }
      final tunnels = await api.listTunnels(accountId);
      final matches = tunnels
          .where(
            (t) =>
                (tunnelId.isNotEmpty && t.id == tunnelId) ||
                (name.isNotEmpty && t.name == name),
          )
          .toList();
      if (matches.isNotEmpty) {
        // 创建响应丢失后，用户可能已经通过“绑定已有”接管该 Tunnel。
        // 身份、账号、实际路由都吻合才允许保留资源，原域名仍要核对。
        if (local == null ||
            local.effectiveBindingMode != 'existing' ||
            local.cloudflareAccountId != accountId ||
            task.tunnelDeleted ||
            name.isEmpty ||
            matches.length != 1 ||
            matches.single.name != name ||
            matches.single.id != local.cloudflareTunnelId ||
            (tunnelId.isNotEmpty && matches.single.id != tunnelId)) {
          throw StateError('待清理的 Tunnel 仍存在，请先在 Cloudflare 控制台核对');
        }
        final configuration = await api.getTunnelConfiguration(
          accountId: accountId,
          tunnelId: matches.single.id,
        );
        final domain = local.customDomain?.trim().toLowerCase() ?? '';
        if (CloudflareApiService.defaultRouteService(configuration, domain) !=
            'http://localhost:${local.targetPort}') {
          throw StateError('已绑定的域名或端口与云端路由不一致，请先核对');
        }
        retainingBinding = true;
      } else if (tunnelId.isNotEmpty &&
          !await api.confirmTunnelAbsent(
            accountId: accountId,
            tunnelId: tunnelId,
            listed: tunnels,
          )) {
        throw StateError('列表中未找到该 Tunnel，但仍可读取配置，请稍后重新核对');
      }
      if (name.isEmpty && hostname.isEmpty && task.previousDnsRecords.isEmpty) {
        return;
      }
    } else if (task.resourceType == 'dns_restore') {
      if (tunnelId.isEmpty || hostname.isEmpty) {
        throw StateError('恢复任务缺少域名或 Tunnel ID');
      }
      final previous = task.previousTunnelConfiguration;
      if (previous != null) {
        final current = await api.getTunnelConfiguration(
          accountId: accountId,
          tunnelId: tunnelId,
        );
        // 404 既可能是未配置，也可能是 Tunnel 已不存在。只有在原先没有
        // 路由且该 Tunnel 仍列在当前账号中时，才可接受空配置。
        if (current == null) {
          final originalRules = previous['ingress'];
          if ((originalRules != null &&
                  (originalRules is! List || originalRules.isNotEmpty)) ||
              !(await api.listTunnels(accountId))
                  .any((tunnel) => tunnel.id == tunnelId)) {
            throw StateError('无法确认原 Tunnel 和 Ingress 配置');
          }
        }
        if (!CloudflareApiService.matchesIngressSnapshot(
          current ?? const {},
          previous,
          {hostname, if (oldHost.isNotEmpty) oldHost},
        )) {
          throw StateError('请先恢复修改前的 Ingress 路由及规则顺序');
        }
        // 旧版没有记录写入范围，用同域名修改前后的路由判断是否只改端口。
        // 仅移除本地记录不应改变恢复任务所需的证据。
        if (oldHost.isEmpty &&
            task.previousDnsRecords.isEmpty &&
            (task.dnsWritePlanned == false ||
                (task.dnsWritePlanned == null &&
                    task.recordId != null &&
                    CloudflareApiService.defaultRouteService(
                          previous,
                          hostname,
                        ) !=
                        null &&
                    CloudflareApiService.defaultRouteService(
                          task.writtenTunnelConfiguration,
                          hostname,
                        ) ==
                        'http://localhost:${task.targetPort}'))) {
          return;
        }
      } else if (task.writtenTunnelConfiguration != null) {
        throw StateError('缺少原始 Ingress 快照，无法验证恢复状态');
      }
    } else if (task.resourceType != 'dns' || tunnelId.isEmpty) {
      throw StateError('缺少可核对的 DNS 归属信息');
    }

    final zones = await api.listZones();
    if (hostname.isNotEmpty) {
      final actual = CloudflareZone.forHostname(zones, accountId, hostname);
      if (actual == null ||
          (actual.id != zoneId && task.resourceType != 'dns')) {
        throw StateError('无法确认域名所属的 Cloudflare 账号或 Zone');
      }
      zoneId = actual.id;
    } else if (zoneId.isEmpty ||
        !zones.any(
          (zone) => zone.id == zoneId && zone.accountId == accountId,
        )) {
      throw StateError('无法确认域名所属的 Cloudflare 账号');
    }
    bool pointsToTunnel(CloudflareDnsRecord record) =>
        record.pointsToTunnel(tunnelId);
    if (task.resourceType == 'dns' &&
        zoneId == task.zoneId &&
        (task.dnsRecordId ?? '').isNotEmpty) {
      final record = await api.getDnsRecord(
        zoneId: zoneId,
        recordId: task.dnsRecordId!,
      );
      if (record != null && pointsToTunnel(record)) {
        throw StateError('原 DNS 记录仍然指向该 Tunnel');
      }
      if (hostname.isEmpty) return;
    }
    if (hostname.isEmpty) throw StateError('缺少待核对的域名');
    final records = await api.listDnsRecords(
      zoneId: zoneId,
      hostname: hostname,
    );
    if (retainingBinding &&
        local?.customDomain?.trim().toLowerCase() == hostname) {
      if (!records.any(
        (r) => r.pointsToTunnel(local!.cloudflareTunnelId!, hostname: hostname),
      )) {
        throw StateError('当前 DNS 尚未指向已绑定的 Tunnel');
      }
      return;
    }
    if (task.resourceType == 'dns' ||
        (task.resourceType == 'tunnel' &&
            name.isEmpty &&
            task.previousDnsRecords.isEmpty)) {
      if (records.any(pointsToTunnel)) {
        throw StateError('域名仍然指向待清理的 Tunnel');
      }
      return;
    }
    if (!CloudflareApiService.matchesDnsSnapshot(
      hostname,
      records,
      task.previousDnsRecords.map(CloudflareDnsRecord.fromJson).toList(),
    )) {
      throw StateError('当前 DNS 与操作前的快照不一致，请核对解析目标和代理设置');
    }
  }
}

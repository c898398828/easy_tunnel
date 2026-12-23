import 'package:flutter_test/flutter_test.dart';
import 'package:easy_tunnel/models/tunnel_model.dart';

void main() {
  test('toJson/fromJson 往返保持全部持久化字段', () {
    final t = TunnelModel(
      id: 'u1',
      name: '前端',
      targetPort: 8080,
      dockerContainerName: 'ops-center-web',
      provider: 'ngrok',
      mode: 'custom',
      customDomain: 'app.example.com',
      token: 'tok_123',
    );
    final restored = TunnelModel.fromJson(t.toJson());
    expect(restored.id, 'u1');
    expect(restored.name, '前端');
    expect(restored.targetPort, 8080);
    expect(restored.dockerContainerName, 'ops-center-web');
    expect(restored.provider, 'ngrok');
    expect(restored.mode, 'custom');
    expect(restored.customDomain, 'app.example.com');
    expect(restored.token, 'tok_123');
    expect(restored.status, TunnelStatus.stopped);
    expect(restored.logs, isEmpty);
  });

  test('fromJson 容忍缺失可选字段并使用默认值', () {
    final restored = TunnelModel.fromJson({
      'id': 'u2',
      'name': 'api',
      'targetPort': 3000,
    });
    expect(restored.provider, 'cloudflare');
    expect(restored.mode, 'quick');
    expect(restored.token, isNull);
    expect(restored.status, TunnelStatus.stopped);
  });

  test('copyWith 只覆盖传入字段', () {
    final t = TunnelModel(id: 'u3', name: 'a', targetPort: 80, token: 'old');
    final c = t.copyWith(token: 'new');
    expect(c.token, 'new');
    expect(c.name, 'a');
    expect(t.token, 'old');
  });

  test('Cloudflare 独立 Tunnel 元数据往返与旧版共享判定', () {
    final dedicated = TunnelModel(
      id: 'cf1',
      name: 'API',
      targetPort: 3000,
      provider: 'cloudflare',
      mode: 'custom',
      customDomain: 'api.example.com',
      token: 'tok-1',
      cloudflareTunnelId: 'tun-1',
      cloudflareTunnelName: 'easy-tunnel-abc123-cf1',
      zoneId: 'zone-1',
      dnsRecordId: 'dns-1',
      managedByApp: true,
    );
    final restored = TunnelModel.fromJson(dedicated.toJson());
    expect(restored.cloudflareTunnelId, 'tun-1');
    expect(restored.cloudflareTunnelName, 'easy-tunnel-abc123-cf1');
    expect(restored.zoneId, 'zone-1');
    expect(restored.dnsRecordId, 'dns-1');
    expect(restored.managedByApp, isTrue);
    expect(restored.hasDedicatedCloudflareTunnel, isTrue);
    expect(restored.isLegacySharedCloudflare, isFalse);

    final legacy = TunnelModel(
      id: 'cf-old',
      name: 'Legacy',
      targetPort: 3001,
      provider: 'cloudflare',
      mode: 'custom',
      customDomain: 'old.example.com',
    );
    expect(legacy.hasDedicatedCloudflareTunnel, isFalse);
    expect(legacy.isLegacySharedCloudflare, isTrue);

    final cleared = restored.copyWith(
      clearCloudflareTunnelId: true,
      clearDnsRecordId: true,
    );
    expect(cleared.cloudflareTunnelId, isNull);
    expect(cleared.dnsRecordId, isNull);
  });

  test('bindingMode、ownerDeviceId 与手动独立 Token 模式判定', () {
    final dedicated = TunnelModel(
      id: 'd1',
      name: 'Dedicated',
      targetPort: 3000,
      provider: 'cloudflare',
      mode: 'custom',
      customDomain: 'd1.example.com',
      cloudflareTunnelId: 'tun-d1',
      managedByApp: true,
      bindingMode: 'dedicated',
      ownerDeviceId: 'dev-aaa',
    );
    final restored = TunnelModel.fromJson(dedicated.toJson());
    expect(restored.bindingMode, 'dedicated');
    expect(restored.ownerDeviceId, 'dev-aaa');
    expect(restored.effectiveBindingMode, 'dedicated');
    expect(restored.isManualStandaloneCloudflare, isFalse);
    expect(restored.isLegacySharedCloudflare, isFalse);

    final cleared = restored.copyWith(
      clearBindingMode: true,
      clearOwnerDeviceId: true,
    );
    expect(cleared.bindingMode, isNull);
    expect(cleared.ownerDeviceId, isNull);
    expect(cleared.effectiveBindingMode, 'dedicated');

    final existing = TunnelModel(
      id: 'e1',
      name: 'Existing',
      targetPort: 3001,
      provider: 'cloudflare',
      mode: 'custom',
      customDomain: 'e1.example.com',
      cloudflareTunnelId: 'tun-ext',
      managedByApp: false,
    );
    expect(existing.effectiveBindingMode, 'existing');
    expect(existing.isLegacySharedCloudflare, isFalse);

    final manual = TunnelModel(
      id: 'm1',
      name: 'Manual',
      targetPort: 3002,
      provider: 'cloudflare',
      mode: 'custom',
      customDomain: 'm1.example.com',
      token: 'manual-per-record-token',
    );
    expect(manual.isManualStandaloneCloudflare, isTrue);
    expect(manual.isLegacySharedCloudflare, isFalse);
    expect(manual.effectiveBindingMode, 'manual');
  });
}

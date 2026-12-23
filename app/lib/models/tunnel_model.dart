enum TunnelStatus { stopped, starting, running, reconnecting, error }

class TunnelModel {
  final String id;
  String name;
  int targetPort;
  String? dockerContainerName;
  String provider; // 'cloudflare' | 'ngrok'
  String mode; // 'quick' | 'custom'
  String? customDomain;
  String? token;
  String? cloudflareTunnelId;
  String? cloudflareTunnelName;
  String? zoneId;
  String? dnsRecordId;
  bool managedByApp;
  String? bindingMode; // 'dedicated' | 'existing' | 'manual' | 'legacy'
  String? ownerDeviceId;
  TunnelStatus status;
  String? publicUrl;
  int? processPid;
  String? lastError;
  final List<String> logs;

  // 运行态性能与监控数据 (延迟、请求统计等)
  int requestCount;
  int successCount;
  int errorCount;
  double avgLatencyMs;
  double lastLatencyMs;
  DateTime? lastActiveTime;
  String? metricsUrl;

  double get successRate =>
      requestCount == 0 ? 1.0 : (successCount / requestCount).clamp(0.0, 1.0);

  String get latencyDisplay =>
      avgLatencyMs > 0 ? '${avgLatencyMs.toStringAsFixed(0)}ms' : (lastLatencyMs > 0 ? '${lastLatencyMs.toStringAsFixed(0)}ms' : '--');

  bool get hasDedicatedCloudflareTunnel =>
      provider == 'cloudflare' &&
      mode == 'custom' &&
      cloudflareTunnelId != null &&
      cloudflareTunnelId!.isNotEmpty;

  bool get isManualStandaloneCloudflare =>
      provider == 'cloudflare' &&
      mode == 'custom' &&
      (cloudflareTunnelId == null || cloudflareTunnelId!.isEmpty) &&
      (bindingMode == 'manual' || (token != null && token!.isNotEmpty));

  bool get isLegacySharedCloudflare =>
      provider == 'cloudflare' &&
      mode == 'custom' &&
      (cloudflareTunnelId == null || cloudflareTunnelId!.isEmpty) &&
      !isManualStandaloneCloudflare;

  String get effectiveBindingMode {
    if (bindingMode != null && bindingMode!.isNotEmpty) return bindingMode!;
    if (hasDedicatedCloudflareTunnel) {
      return managedByApp ? 'dedicated' : 'existing';
    }
    if (isManualStandaloneCloudflare) return 'manual';
    if (isLegacySharedCloudflare) return 'legacy';
    return mode;
  }

  TunnelModel({
    required this.id,
    required this.name,
    required this.targetPort,
    this.dockerContainerName,
    this.provider = 'cloudflare',
    this.mode = 'quick',
    this.customDomain,
    this.token,
    this.cloudflareTunnelId,
    this.cloudflareTunnelName,
    this.zoneId,
    this.dnsRecordId,
    this.managedByApp = false,
    this.bindingMode,
    this.ownerDeviceId,
    this.status = TunnelStatus.stopped,
    this.publicUrl,
    this.processPid,
    this.lastError,
    List<String>? logs,
    this.requestCount = 0,
    this.successCount = 0,
    this.errorCount = 0,
    this.avgLatencyMs = 0.0,
    this.lastLatencyMs = 0.0,
    this.lastActiveTime,
    this.metricsUrl,
  }) : logs = logs ?? [];

  TunnelModel copyWith({
    String? name,
    int? targetPort,
    String? dockerContainerName,
    bool clearDockerContainerName = false,
    String? provider,
    String? mode,
    String? customDomain,
    bool clearCustomDomain = false,
    String? token,
    bool clearToken = false,
    String? cloudflareTunnelId,
    bool clearCloudflareTunnelId = false,
    String? cloudflareTunnelName,
    bool clearCloudflareTunnelName = false,
    String? zoneId,
    bool clearZoneId = false,
    String? dnsRecordId,
    bool clearDnsRecordId = false,
    bool? managedByApp,
    String? bindingMode,
    bool clearBindingMode = false,
    String? ownerDeviceId,
    bool clearOwnerDeviceId = false,
  }) {
    return TunnelModel(
      id: id,
      name: name ?? this.name,
      targetPort: targetPort ?? this.targetPort,
      dockerContainerName: clearDockerContainerName
          ? null
          : (dockerContainerName ?? this.dockerContainerName),
      provider: provider ?? this.provider,
      mode: mode ?? this.mode,
      customDomain:
          clearCustomDomain ? null : (customDomain ?? this.customDomain),
      token: clearToken ? null : (token ?? this.token),
      cloudflareTunnelId: clearCloudflareTunnelId
          ? null
          : (cloudflareTunnelId ?? this.cloudflareTunnelId),
      cloudflareTunnelName: clearCloudflareTunnelName
          ? null
          : (cloudflareTunnelName ?? this.cloudflareTunnelName),
      zoneId: clearZoneId ? null : (zoneId ?? this.zoneId),
      dnsRecordId: clearDnsRecordId ? null : (dnsRecordId ?? this.dnsRecordId),
      managedByApp: managedByApp ?? this.managedByApp,
      bindingMode: clearBindingMode ? null : (bindingMode ?? this.bindingMode),
      ownerDeviceId:
          clearOwnerDeviceId ? null : (ownerDeviceId ?? this.ownerDeviceId),
      status: status,
      publicUrl: publicUrl,
      processPid: processPid,
      lastError: lastError,
      logs: logs,
      requestCount: requestCount,
      successCount: successCount,
      errorCount: errorCount,
      avgLatencyMs: avgLatencyMs,
      lastLatencyMs: lastLatencyMs,
      lastActiveTime: lastActiveTime,
      metricsUrl: metricsUrl,
    );
  }

  factory TunnelModel.fromJson(Map<String, dynamic> json) {
    return TunnelModel(
      id: json['id'] as String,
      name: json['name'] as String,
      targetPort: json['targetPort'] as int,
      dockerContainerName: json['dockerContainerName'] as String?,
      provider: (json['provider'] as String?) ?? 'cloudflare',
      mode: (json['mode'] as String?) ?? 'quick',
      customDomain: json['customDomain'] as String?,
      token: json['token'] as String?,
      cloudflareTunnelId: json['cloudflareTunnelId'] as String?,
      cloudflareTunnelName: json['cloudflareTunnelName'] as String?,
      zoneId: json['zoneId'] as String?,
      dnsRecordId: json['dnsRecordId'] as String?,
      managedByApp: (json['managedByApp'] as bool?) ?? false,
      bindingMode: json['bindingMode'] as String?,
      ownerDeviceId: json['ownerDeviceId'] as String?,
      status: TunnelStatus.values.firstWhere(
        (s) => s.name == json['status'],
        orElse: () => TunnelStatus.stopped,
      ),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'targetPort': targetPort,
        'dockerContainerName': dockerContainerName,
        'provider': provider,
        'mode': mode,
        'customDomain': customDomain,
        'token': token,
        'cloudflareTunnelId': cloudflareTunnelId,
        'cloudflareTunnelName': cloudflareTunnelName,
        'zoneId': zoneId,
        'dnsRecordId': dnsRecordId,
        'managedByApp': managedByApp,
        'bindingMode': bindingMode,
        'ownerDeviceId': ownerDeviceId,
        'status': status.name,
      };
}

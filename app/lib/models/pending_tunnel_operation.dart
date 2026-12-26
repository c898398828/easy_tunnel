import 'tunnel_model.dart';

class PendingTunnelOperation {
  static const phases = {
    'intent',
    'tunnel_deleted',
    'needs_verification',
    'needs_manual_review',
  };
  static const reasons = {
    'pending',
    'network_unconfirmed',
    'protected_resource',
    'account_mismatch',
    'write_failed',
    'manual_review',
  };
  final String id;
  final String recordId;
  final String accountId;
  final String deviceId;
  final String tunnelId;
  final int revision;
  final String phase;
  final String reasonCode;
  final int attempts;
  final bool tunnelDeleted;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? nextRetryAt;
  final TunnelModel original;

  PendingTunnelOperation({
    required this.id,
    required this.accountId,
    required this.deviceId,
    required this.tunnelId,
    required this.original,
    required this.createdAt,
    required this.updatedAt,
    this.phase = 'intent',
    this.reasonCode = 'pending',
    this.attempts = 0,
    this.tunnelDeleted = false,
    this.nextRetryAt,
  }) : recordId = original.id,
       revision = original.revision;

  PendingTunnelOperation copyWith({
    String? phase,
    String? reasonCode,
    int? attempts,
    DateTime? updatedAt,
    DateTime? nextRetryAt,
    bool clearRetry = false,
    bool? tunnelDeleted,
  }) => PendingTunnelOperation(
    id: id,
    accountId: accountId,
    deviceId: deviceId,
    tunnelId: tunnelId,
    original: original,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    phase: phase ?? this.phase,
    reasonCode: reasonCode ?? this.reasonCode,
    attempts: attempts ?? this.attempts,
    tunnelDeleted:
        tunnelDeleted ?? (this.tunnelDeleted || phase == 'tunnel_deleted'),
    nextRetryAt: clearRetry ? null : nextRetryAt ?? this.nextRetryAt,
  );

  factory PendingTunnelOperation.fromJson(
    Map<String, dynamic> json, {
    String path = 'pendingOperations',
  }) {
    String identity(String name) {
      final value = json[name];
      if (value is! String || value.trim().isEmpty || value != value.trim()) {
        throw FormatException('$path.$name 无效');
      }
      return value;
    }

    final id = identity('id');
    final account = identity('accountId');
    final device = identity('deviceId');
    final tunnel = identity('tunnelId');
    if (json['type'] != 'delete_tunnel' ||
        json['deleteCloudResources'] != true ||
        !phases.contains(json['phase']) ||
        !reasons.contains(json['reasonCode']) ||
        json['attempts'] is! int ||
        (json['attempts'] as int) < 0 ||
        json['original'] is! Map<String, dynamic>) {
      throw FormatException('$path 操作结构无效');
    }
    final original = TunnelModel.fromJson(
      json['original'] as Map<String, dynamic>,
    );
    if (json['recordId'] != original.id ||
        json['revision'] != original.revision ||
        !original.managedByApp ||
        original.effectiveBindingMode != 'dedicated' ||
        !original.hasDedicatedCloudflareTunnel ||
        original.cloudflareTunnelId != tunnel ||
        original.ownerDeviceId != device) {
      throw FormatException('$path 记录与归属不一致');
    }
    if (original.revision < 0 ||
        original.targetPort < 1 ||
        original.targetPort > 65535 ||
        original.id.trim().isEmpty ||
        original.id != original.id.trim() ||
        ((original.cloudflareAccountId?.trim() ?? '').isNotEmpty &&
            original.cloudflareAccountId!.trim() != account) ||
        (json['tunnelDeleted'] != null && json['tunnelDeleted'] is! bool)) {
      throw FormatException('$path 原记录或确认状态无效');
    }
    DateTime timestamp(String field) {
      final value = json[field];
      if (value is! String || DateTime.tryParse(value) == null) {
        throw FormatException('$path.$field 无效');
      }
      return DateTime.parse(value);
    }

    return PendingTunnelOperation(
      id: id,
      accountId: account,
      deviceId: device,
      tunnelId: tunnel,
      original: original,
      phase: json['phase'] as String,
      reasonCode: json['reasonCode'] as String,
      attempts: json['attempts'] as int,
      tunnelDeleted:
          json['tunnelDeleted'] == true || json['phase'] == 'tunnel_deleted',
      createdAt: timestamp('createdAt'),
      updatedAt: timestamp('updatedAt'),
      nextRetryAt: json['nextRetryAt'] == null
          ? null
          : timestamp('nextRetryAt'),
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'type': 'delete_tunnel',
    'recordId': recordId,
    'revision': revision,
    'accountId': accountId,
    'deviceId': deviceId,
    'tunnelId': tunnelId,
    'deleteCloudResources': true,
    'phase': phase,
    'reasonCode': reasonCode,
    'attempts': attempts,
    'tunnelDeleted': tunnelDeleted,
    'createdAt': createdAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
    if (nextRetryAt != null) 'nextRetryAt': nextRetryAt!.toIso8601String(),
    'original': original.toJson(),
  };

  String get statusLabel => switch (phase) {
    'intent' => '待删除',
    'tunnel_deleted' => 'Tunnel 已删除，正在核对 DNS',
    'needs_verification' => '结果待核实',
    _ => '待人工核对',
  };
}

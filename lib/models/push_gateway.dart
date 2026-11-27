import 'package:meteor/models/json.dart';

/// What the server of a UnifiedPush endpoint says about a Matrix push gateway
/// of its own. Mirrors `PushGatewayData` in `native/meteor-dto/src/push.rs`.
class PushGateway {
  const PushGateway({required this.gatewayUrl});

  /// The gateway's `/_matrix/push/v1/notify`, `null` where the server has
  /// none.
  final String? gatewayUrl;

  factory PushGateway.fromJson(JsonMap json) =>
      PushGateway(gatewayUrl: json.stringOrNull('gatewayUrl'));
}

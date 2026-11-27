import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/push_gateway.dart';
import 'package:meteor/services/atomic_file.dart';
import 'package:meteor/services/native/hub.dart';

/// UnifiedPush's public Matrix gateway, for endpoints whose server has none of
/// its own. It learns the endpoint, room and event ids and unread counts of
/// the pushes it hands on, never their content.
const defaultUnifiedPushGateway =
    'https://matrix.gateway.unifiedpush.org/_matrix/push/v1/notify';

/// Picks the Matrix push gateway for a UnifiedPush endpoint as Element X does:
/// the one on the endpoint's own server where that server has one, the
/// default gateway where it says it has none, and while it can't say, the
/// gateway last picked for the same endpoint.
class PushGatewayChoice {
  PushGatewayChoice({
    required String dataDir,
    Future<PushGateway> Function(String endpoint)? discover,
    String? defaultGateway,
  }) : _memory = File('$dataDir${Platform.pathSeparator}$_fileName'),
       _discover = discover ?? Hub.discoverPushGateway,
       _defaultGateway =
           defaultGateway ??
           debugDefaultGatewayOverride ??
           defaultUnifiedPushGateway;

  /// Lets end-to-end scenarios stand a local gateway in for the public one,
  /// which no test may reach.
  @visibleForTesting
  static String? debugDefaultGatewayOverride;

  static const _fileName = 'unifiedpush_gateway.json';

  final File _memory;
  final Future<PushGateway> Function(String endpoint) _discover;
  final String _defaultGateway;

  Future<String> gatewayFor(String endpoint) async {
    final PushGateway found;
    try {
      found = await _discover(endpoint);
    } on HubException catch (error) {
      debugPrint('PushGatewayChoice: no answer about a gateway: $error');
      return await _lastGatewayOf(endpoint) ?? _defaultGateway;
    }
    final gateway = found.gatewayUrl ?? _defaultGateway;
    await _remember(endpoint, gateway);
    return gateway;
  }

  Future<String?> _lastGatewayOf(String endpoint) async {
    try {
      final json = jsonDecode(await _memory.readAsString());
      if (json
          case {
            'endpoint': final String remembered,
            'gateway': final String gateway,
          }
          when remembered == endpoint) {
        return gateway;
      }
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
    return null;
  }

  /// Only the current endpoint's gateway is kept: an endpoint that changed is
  /// never asked about again.
  Future<void> _remember(String endpoint, String gateway) async {
    try {
      await writeFileAtomically(
        _memory,
        jsonEncode({'endpoint': endpoint, 'gateway': gateway}),
      );
    } on FileSystemException catch (error) {
      debugPrint('PushGatewayChoice: gateway not remembered: $error');
    }
  }
}

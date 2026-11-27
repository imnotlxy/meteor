@DefaultAsset('package:meteor/hub')
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/services/push/push_provider.dart';

@Native<Pointer<Utf8> Function(Pointer<Uint8>, Size)>(
  symbol: 'meteor_parse_gateway_push',
)
external Pointer<Utf8> _parseGatewayPush(Pointer<Uint8> body, int length);

@Native<Void Function(Pointer<Utf8>)>(symbol: 'meteor_string_free')
external void _freeString(Pointer<Utf8> string);

/// The push a Matrix push gateway handed on unchanged, as UnifiedPush delivers
/// it, read by the same Rust code as the Linux helper's
/// (`meteor_matrix::notify::parse_gateway_push`). `null` for anything else and
/// for a push without an event.
PushMessage? gatewayPushOf(Uint8List body) {
  final bytes = malloc<Uint8>(body.isEmpty ? 1 : body.length);
  Pointer<Utf8> result = nullptr;
  try {
    bytes.asTypedList(body.length).setAll(0, body);
    result = _parseGatewayPush(bytes, body.length);
    if (result == nullptr) {
      return null;
    }
    final json = jsonDecode(result.toDartString()) as JsonMap;
    return PushMessage(
      roomId: json.string('roomId'),
      eventId: json.string('eventId'),
      accountId: json.stringOrNull('accountId'),
      unreadCount: (json['unreadCount'] as num?)?.toInt(),
    );
  } finally {
    if (result != nullptr) {
      _freeString(result);
    }
    malloc.free(bytes);
  }
}

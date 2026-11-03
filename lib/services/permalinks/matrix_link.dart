import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/discovery.dart';

/// A link to a Matrix room, event or user, as found in messages
/// (`https://matrix.to/#/...`) or handed to the app (`matrix:...`), see
/// https://spec.matrix.org/latest/appendices/#uris.
sealed class MatrixLink {
  const MatrixLink();

  /// The link [url] names, or `null` when it is not a link to a room, an
  /// event or a user.
  static MatrixLink? tryParse(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null) {
      return null;
    }
    return switch (uri.scheme.toLowerCase()) {
      'http' ||
      'https' when uri.host.toLowerCase() == 'matrix.to' => _parseMatrixTo(uri),
      'matrix' => _parseMatrixUri(uri),
      _ => null,
    };
  }

  /// `https://matrix.to/#/<identifier>[/<event id>][?via=<server>...]`, where
  /// the identifiers may or may not be percent-encoded.
  static MatrixLink? _parseMatrixTo(Uri uri) {
    final fragment = uri.fragment;
    if (!fragment.startsWith('/')) {
      return null;
    }
    final queryStart = fragment.indexOf('?');
    final path = fragment.substring(
      1,
      queryStart < 0 ? fragment.length : queryStart,
    );
    final query = queryStart < 0 ? '' : fragment.substring(queryStart + 1);
    final segments = path.split('/').map(_decode).toList();
    if (segments.length > 2 || segments.contains(null)) {
      return null;
    }
    final identifier = segments.first!;
    final eventId = segments.length > 1 ? segments[1] : null;
    if (eventId != null) {
      return _isEventId(eventId) && _isRoomIdOrAlias(identifier)
          ? MatrixRoomLink(identifier, eventId: eventId, via: _viaOf(query))
          : null;
    }
    if (_isUserId(identifier)) {
      return MatrixUserLink(identifier);
    }
    if (!_isRoomIdOrAlias(identifier)) {
      return null;
    }
    return MatrixRoomLink(identifier, via: _viaOf(query));
  }

  /// `matrix:[//<authority>/](r|roomid|u)/<id>[/e/<event id>][?via=...]`,
  /// with the IDs written without their sigils. Per MSC2312 the authority does not change
  /// what the link names, and the type letters are case-insensitive while
  /// the identifiers are not.
  static MatrixLink? _parseMatrixUri(Uri uri) {
    var path = uri.path;
    if (uri.hasAuthority) {
      if (!path.startsWith('/')) {
        return null;
      }
      path = path.substring(1);
    }
    final segments = path.split('/').map(_decode).toList();
    if ((segments.length != 2 && segments.length != 4) ||
        segments.contains(null)) {
      return null;
    }
    final [kind!, id!, ...event] = segments;
    String? eventId;
    if (event case [final String eventKind, final String eventIdWithoutSigil]
        when eventKind.toLowerCase() == 'e') {
      eventId = '\$$eventIdWithoutSigil';
      if (!_isEventId(eventId)) {
        return null;
      }
    } else if (event.isNotEmpty) {
      return null;
    }
    final via = _viaOf(uri.query);
    switch (kind.toLowerCase()) {
      case 'u' when eventId == null && _isUserId('@$id'):
        return MatrixUserLink('@$id');
      case 'r' when _isRoomIdOrAlias('#$id'):
        return MatrixRoomLink('#$id', eventId: eventId, via: via);
      case 'roomid' when _isRoomIdOrAlias('!$id'):
        return MatrixRoomLink('!$id', eventId: eventId, via: via);
    }
    return null;
  }

  static String? _decode(String component) {
    try {
      return Uri.decodeComponent(component);
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  static List<String> _viaOf(String query) {
    if (query.isEmpty) {
      return const [];
    }
    try {
      return Uri(query: query).queryParametersAll['via'] ?? const [];
    } on FormatException {
      return const [];
    }
  }

  static bool _isUserId(String id) =>
      _isIdentifier(id, '@', requiresServer: true);

  /// Event IDs of room version 3 and later do not name a server.
  static bool _isEventId(String id) =>
      _isIdentifier(id, r'$', requiresServer: false);

  /// Room IDs of version 12 rooms no longer name a server.
  static bool _isRoomIdOrAlias(String id) =>
      _isIdentifier(id, '!', requiresServer: false) ||
      _isIdentifier(id, '#', requiresServer: true);

  /// The grammar shared by all Matrix identifiers: a sigil, a non-empty
  /// localpart and, when there is a colon, a non-empty server name; no
  /// control characters and at most 255 bytes, which servers would reject
  /// anyway.
  static bool _isIdentifier(
    String id,
    String sigil, {
    required bool requiresServer,
  }) {
    if (!id.startsWith(sigil) ||
        utf8.encode(id).length > _maxIdentifierBytes ||
        id.runes.any(_isControlCharacter)) {
      return false;
    }
    final colon = id.indexOf(':');
    if (colon < 0) {
      return !requiresServer && id.length > sigil.length;
    }
    return colon > sigil.length && colon < id.length - 1;
  }

  static const _maxIdentifierBytes = 255;

  static bool _isControlCharacter(int rune) =>
      rune < 0x20 || (rune >= 0x7f && rune < 0xa0);
}

/// A link to a room by its ID or alias, or to an event in it.
final class MatrixRoomLink extends MatrixLink {
  /// A room ID (`!...`) or alias (`#...:server`).
  final String roomIdOrAlias;

  final String? eventId;

  /// Servers that know the room, to find or join it through when it is not
  /// known yet.
  final List<String> via;

  const MatrixRoomLink(this.roomIdOrAlias, {this.eventId, this.via = const []});

  /// The alias when the room has one: it stays readable and survives room
  /// upgrades.
  factory MatrixRoomLink.toRoom(RoomPermalinkTarget target) =>
      switch (target.alias) {
        final alias? => MatrixRoomLink(alias),
        null => MatrixRoomLink(target.roomId, via: target.via),
      };

  /// Always by room ID, since an alias may later point to another room.
  factory MatrixRoomLink.toEvent(RoomPermalinkTarget target, String eventId) =>
      MatrixRoomLink(target.roomId, eventId: eventId, via: target.via);

  bool get isAlias => roomIdOrAlias.startsWith('#');

  /// The `https://matrix.to` form, which works for anyone, including those
  /// without a Matrix client.
  String toMatrixToUrl() {
    final path = [roomIdOrAlias, ?eventId].map(Uri.encodeComponent).join('/');
    final query = via
        .map((server) => 'via=${Uri.encodeQueryComponent(server)}')
        .join('&');
    return 'https://matrix.to/#/$path${query.isEmpty ? '' : '?$query'}';
  }

  @override
  bool operator ==(Object other) =>
      other is MatrixRoomLink &&
      other.roomIdOrAlias == roomIdOrAlias &&
      other.eventId == eventId &&
      listEquals(other.via, via);

  @override
  int get hashCode => Object.hash(roomIdOrAlias, eventId, Object.hashAll(via));

  @override
  String toString() => 'MatrixRoomLink(${toMatrixToUrl()})';
}

/// A link to a user's profile.
final class MatrixUserLink extends MatrixLink {
  final String userId;

  const MatrixUserLink(this.userId);

  /// The `https://matrix.to` form, which works for anyone, including those
  /// without a Matrix client.
  String toMatrixToUrl() =>
      'https://matrix.to/#/${Uri.encodeComponent(userId)}';

  @override
  bool operator ==(Object other) =>
      other is MatrixUserLink && other.userId == userId;

  @override
  int get hashCode => userId.hashCode;

  @override
  String toString() => 'MatrixUserLink($userId)';
}

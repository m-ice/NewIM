import 'dart:convert';

const protocolVersion = 1;
const methodChannelName = 'io.newim/flutter/session';
const eventChannelName = 'io.newim/flutter/events';

/// Stable failure returned by the session bridge.
final class NewIMException implements Exception {
  const NewIMException(this.code);
  final String code;

  @override
  String toString() => 'NewIMException($code)';
}

typedef WireMap = Map<String, Object?>;

WireMap wireMap(Object? value) {
  if (value case final Map<Object?, Object?> fields) {
    if (fields.keys.every((key) => key is String)) {
      return Map<String, Object?>.from(fields);
    }
  }
  throw const NewIMException('invalid_response');
}

WireMap decodeBody(Object? body) {
  if (body is! String) {
    throw const NewIMException('invalid_response');
  }
  try {
    return wireMap(jsonDecode(body));
  } on FormatException {
    throw const NewIMException('invalid_response');
  }
}

T requiredField<T>(WireMap value, String name) {
  final field = value[name];
  if (field is T) return field;
  throw const NewIMException('invalid_response');
}

T? optionalField<T>(WireMap value, String name) {
  if (value[name] == null) return null;
  return requiredField<T>(value, name);
}

/// A committed SDK event, scoped to one open session.
final class NewIMEvent {
  NewIMEvent.fromBody(WireMap body)
    : type = requiredField<String>(body, 'type'),
      data = Map.unmodifiable(body);

  final String type;
  final WireMap data;
}

final class NewIMPage<T> {
  NewIMPage.fromBody(
    WireMap body,
    String type,
    T Function(WireMap item) decode, {
    String? conversationId,
  }) : items = List.unmodifiable(
         requiredField<List<Object?>>(
           body,
           'items',
         ).map((row) => decode(wireMap(row))),
       ),
       next = optionalField<String>(body, 'next') {
    if (body['type'] != type ||
        (conversationId != null && body['conversationId'] != conversationId)) {
      throw const NewIMException('invalid_response');
    }
  }

  final List<T> items;
  final String? next;
}

final class NewIMConversation {
  NewIMConversation.fromBody(WireMap body)
    : id = requiredField<String>(body, 'conversationId'),
      latestSequence = requiredField<String>(body, 'latestSeq'),
      latestServerMessageId = optionalField<String>(body, 'latestServerMsgId'),
      lastReadSequence = optionalField<String>(body, 'lastReadSeq'),
      unreadCount = optionalField<String>(body, 'unreadCount'),
      settings = body['settings'] == null
          ? null
          : NewIMConversationSettings.fromBody(wireMap(body['settings']));

  final String id;
  final String latestSequence;
  final String? latestServerMessageId;
  final String? lastReadSequence;
  final String? unreadCount;
  final NewIMConversationSettings? settings;
}

final class NewIMConversationSettings {
  NewIMConversationSettings.fromBody(WireMap body)
    : version = requiredField<String>(body, 'version'),
      pinned = requiredField<bool>(body, 'pinned'),
      muted = requiredField<bool>(body, 'muted'),
      draft = optionalField<String>(body, 'draft'),
      clearThroughSequence = requiredField<String>(body, 'clearThroughSeq'),
      deleted = optionalField<bool>(body, 'deleted') ?? false;

  final String version;
  final bool pinned;
  final bool muted;
  final String? draft;
  final String clearThroughSequence;
  final bool deleted;
}

enum NewIMFriendApplicationDirection { incoming, outgoing }

final class NewIMFriendCursor {
  NewIMFriendCursor.fromBody(WireMap body)
    : id = requiredField<String>(body, 'id'),
      requestId = optionalField<String>(body, 'requestId');

  final String id;
  final String? requestId;
}

final class NewIMFriendPage<T> {
  NewIMFriendPage.fromBody(WireMap body, T Function(WireMap) decode)
    : revision = optionalField<String>(body, 'revision'),
      items = List.unmodifiable(
        requiredField<List<Object?>>(
          body,
          'items',
        ).map((row) => decode(wireMap(row))),
      ),
      next = body['next'] == null
          ? null
          : NewIMFriendCursor.fromBody(wireMap(body['next']));

  /// The published revision, or null before the first cache publication.
  final String? revision;
  final List<T> items;
  final NewIMFriendCursor? next;
}

final class NewIMFriendSync {
  NewIMFriendSync.fromBody(WireMap body)
    : revision = optionalField<String>(body, 'revision'),
      hasMore = requiredField<bool>(body, 'hasMore');

  final String? revision;
  final bool hasMore;
}

final class NewIMFriend {
  NewIMFriend.fromBody(WireMap body)
    : this._(wireMap(body['profile']), requiredField<String>(body, 'remark'));

  NewIMFriend._(WireMap profile, this.remark)
    : id = requiredField<String>(profile, 'userId'),
      nickname = requiredField<String>(profile, 'nickname'),
      faceUrl = optionalField<String>(profile, 'faceUrl') ?? '',
      ex = optionalField<String>(profile, 'ex') ?? '';

  final String id;
  final String nickname;
  final String faceUrl;
  final String ex;
  final String remark;
}

final class NewIMFriendApplication {
  NewIMFriendApplication.fromBody(WireMap body)
    : id = requiredField<String>(body, 'requestId'),
      applicantId = requiredField<String>(body, 'applicantId'),
      recipientId = requiredField<String>(body, 'recipientId'),
      message = requiredField<String>(body, 'message'),
      state = requiredField<String>(body, 'state');

  final String id;
  final String applicantId;
  final String recipientId;
  final String message;
  final String state;
}

final class NewIMMessage {
  NewIMMessage.fromBody(WireMap body)
    : id = requiredField<String>(body, 'serverMsgId'),
      clientId = requiredField<String>(body, 'clientMsgId'),
      senderId = requiredField<String>(body, 'senderId'),
      sequence = requiredField<String>(body, 'conversationSeq'),
      serverTime = requiredField<String>(body, 'serverTime'),
      type = requiredField<String>(body, 'messageType'),
      schemaVersion = requiredField<int>(body, 'schemaVersion'),
      payload = optionalField<String>(body, 'payload');

  final String id;
  final String clientId;
  final String senderId;
  final String sequence;
  final String serverTime;
  final String type;
  final int schemaVersion;
  final String? payload;
}

final class NewIMPending {
  NewIMPending.fromBody(WireMap body)
    : clientId = requiredField<String>(body, 'clientMsgId'),
      conversationId = requiredField<String>(body, 'conversationId'),
      state = requiredField<String>(body, 'state'),
      attempts = requiredField<int>(body, 'attempts'),
      deadlineMs = optionalField<int>(body, 'deadlineMs'),
      lastCode = optionalField<String>(body, 'lastCode'),
      type = requiredField<String>(body, 'messageType'),
      payload = requiredField<String>(body, 'payload');

  final String clientId;
  final String conversationId;
  final String state;
  final int attempts;
  final int? deadlineMs;
  final String? lastCode;
  final String type;
  final String payload;
}

import 'dart:async';
import 'dart:convert';

import 'package:newim_flutter/src/contract.dart';
import 'package:newim_flutter/src/session.dart';

typedef Response = FutureOr<Object?> Function(String method, WireMap args);

final class TransportFixture implements SessionTransport {
  final _events = StreamController<Object?>.broadcast(sync: true);
  final history = <(String, WireMap)>[];
  Response? response;
  String? session;

  @override
  Stream<Object?> get events => _events.stream;

  void attach() => _events.add({'version': 1, 'type': 'stream_ready'});

  void emit(String type, {String? forSession, WireMap data = const {}}) {
    _events.add({
      'version': 1,
      'session': forSession ?? session,
      'body': jsonEncode({'type': type, ...data}),
    });
  }

  @override
  Future<Object?> invoke(String method, WireMap arguments) async {
    history.add((method, arguments));
    final id = arguments['session'] as String;
    if (method == 'open') {
      session = id;
      emit('ready');
    } else if (method == 'close' && session == id) {
      session = null;
    }
    final body = await response?.call(method, arguments);
    return {'version': 1, 'session': id, 'body': body};
  }

  Future<void> dispose() => _events.close();
}

void require(bool condition, String description) {
  if (!condition) throw StateError(description);
}

Future<void> expectCode(Future<Object?> action, String code) async {
  try {
    await action;
  } on NewIMException catch (error) {
    require(error.code == code, 'Expected $code, got ${error.code}');
    return;
  }
  throw StateError('Expected $code');
}

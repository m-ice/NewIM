import 'package:flutter/services.dart';

import 'contract.dart';
import 'session.dart';

/// Opens a Flutter client on the engine's platform channels.
NewIMClient createNewIMClient({BinaryMessenger? messenger}) =>
    NewIMClient(_MethodTransport(messenger));

final class _MethodTransport implements SessionTransport {
  _MethodTransport(BinaryMessenger? messenger)
    : _methods = MethodChannel(
        methodChannelName,
        const StandardMethodCodec(),
        messenger,
      ),
      _events = EventChannel(
        eventChannelName,
        const StandardMethodCodec(),
        messenger,
      );

  final MethodChannel _methods;
  final EventChannel _events;

  @override
  Stream<Object?> get events => _events.receiveBroadcastStream();

  @override
  Future<Object?> invoke(String method, WireMap arguments) async {
    try {
      return await _methods.invokeMethod<Object?>(method, arguments);
    } on PlatformException catch (error) {
      throw NewIMException(error.code);
    } on MissingPluginException {
      throw const NewIMException('channel_unavailable');
    }
  }
}

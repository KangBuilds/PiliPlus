import 'dart:async' show StreamSubscription;
import 'dart:io' show Platform;

import 'package:flutter/services.dart';

/// What iOS says about power, heat and what the network costs, kept current
/// from the time [listen] is called. Before the first answer, and on other
/// platforms, nothing is saved on.
abstract final class DeviceConditions {
  static const _channel = EventChannel('com.PiliPlus/device_conditions');

  // Listens for as long as the app runs
  // ignore: cancel_subscriptions
  static StreamSubscription<dynamic>? _subscription;

  /// Low Power Mode is on.
  static bool lowPower = false;

  /// `ProcessInfo.ThermalState`: 0 nominal, 1 fair, 2 serious, 3 critical.
  static int thermal = 0;

  /// The network is in Low Data Mode.
  static bool constrained = false;

  /// The network is cellular, or Wi-Fi from a phone's hotspot.
  static bool expensive = false;

  /// Bytes cost the user: Low Data Mode, or a hotspot.
  static bool get metered => constrained || expensive;

  /// Work that can wait should: Low Power Mode, or a device hot enough that
  /// iOS slows it down.
  static bool get saving => lowPower || thermal >= 2;

  static void listen() {
    if (!Platform.isIOS || _subscription != null) return;
    _subscription = _channel.receiveBroadcastStream().listen(
      (event) {
        if (event is! Map) return;
        lowPower = event['lowPower'] == true;
        thermal = event['thermal'] is int ? event['thermal'] as int : 0;
        constrained = event['constrained'] == true;
        expensive = event['expensive'] == true;
      },
      // Not known: nothing is saved on
      onError: (_) {},
    );
  }
}

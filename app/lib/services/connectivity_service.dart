import 'dart:async';
import 'dart:io' show Platform;

import 'package:connectivity_plus/connectivity_plus.dart';

/// Avisa cuando el celular pasa de estar sin conexión a tener conexión.
abstract class ConnectivityMonitor {
  Stream<bool> get onConnectedChanged;
}

class NoopConnectivityMonitor implements ConnectivityMonitor {
  const NoopConnectivityMonitor();

  @override
  Stream<bool> get onConnectedChanged => const Stream<bool>.empty();
}

class PluginConnectivityMonitor implements ConnectivityMonitor {
  PluginConnectivityMonitor([Connectivity? connectivity])
    : _connectivity = connectivity ?? Connectivity();

  final Connectivity _connectivity;

  @override
  Stream<bool> get onConnectedChanged =>
      _connectivity.onConnectivityChanged.map(
        (results) => results.any((result) => result != ConnectivityResult.none),
      );
}

ConnectivityMonitor createConnectivityMonitor() {
  return Platform.isAndroid
      ? PluginConnectivityMonitor()
      : const NoopConnectivityMonitor();
}

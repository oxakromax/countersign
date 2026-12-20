import 'dart:async';
import 'dart:io' show exit;

import 'package:flutter/widgets.dart';

import 'agent/agent_client.dart';
import 'agent/agent_watch.dart';
import 'app.dart';
import 'desktop/desktop_host.dart';
import 'desktop/single_instance.dart';
import 'state/csign_controller.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final hidden = args.contains('--oculta');

  final client = AgentClient();
  final watch = AgentWatch();
  final controller = CsignController(api: client, watch: watch);
  final host = DesktopHost(controller: controller);

  controller.onPendingArrived = (_) {
    unawaited(host.showWindowForRequest());
  };
  controller.onAllResolvedElsewhere = (_) => host.dismissAutoShown();

  // Una sola copia por sesión: si ya hay otra, se le pide mostrar la ventana
  // (salvo al arrancar oculta, p. ej. desde el inicio de sesión) y se sale.
  final instancePath = SingleInstance.defaultPath();
  if (instancePath != null) {
    final instance = await SingleInstance.acquire(
      path: instancePath,
      show: !hidden,
      onShow: () => unawaited(host.showWindow()),
    );
    if (instance == null) {
      exit(0);
    }
  }

  final hostInit = host.init(hidden: hidden);
  controller.start();
  runApp(CsApp(controller: controller));
  await hostInit;
}

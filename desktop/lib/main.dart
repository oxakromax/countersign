import 'dart:async';

import 'package:flutter/widgets.dart';

import 'agent/agent_client.dart';
import 'agent/agent_watch.dart';
import 'app.dart';
import 'desktop/desktop_host.dart';
import 'state/vb_controller.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final hidden = args.contains('--oculta');

  final client = AgentClient();
  final watch = AgentWatch();
  final controller = VbController(api: client, watch: watch);
  final host = DesktopHost(controller: controller);

  controller.onPendingArrived = (_) {
    unawaited(host.showWindow());
  };

  final hostInit = host.init(hidden: hidden);
  controller.start();
  runApp(VbApp(controller: controller));
  await hostInit;
}

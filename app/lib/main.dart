import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';

import 'app.dart';
import 'services/push_service.dart';
import 'services/security_service.dart';
import 'services/worker_client.dart';
import 'state/app_controller.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (FcmConfig.isConfigured) {
    FirebaseMessaging.onBackgroundMessage(countersignFcmBackgroundHandler);
  }
  final controller = AppController(
    security: MethodChannelSecurityService(),
    worker: HttpWorkerClient(),
    push: createPushService(),
  );
  runApp(CountersignApp(controller: controller));
}

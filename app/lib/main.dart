import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';

import 'app.dart';
import 'services/push_service.dart';
import 'services/security_service.dart';
import 'services/update_service.dart';
import 'services/worker_client.dart';
import 'state/app_controller.dart';
import 'state/update_controller.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (FcmConfig.isConfigured) {
    FirebaseMessaging.onBackgroundMessage(countersignFcmBackgroundHandler);
  }
  final security = MethodChannelSecurityService();
  final controller = AppController(
    security: security,
    worker: HttpWorkerClient(),
    push: createPushService(),
  );
  // Solo en el isolate de la interfaz: el de FCM nunca consulta actualizaciones.
  final updates = UpdateController(
    service: UpdateService(
      platform: MethodChannelUpdatePlatform(),
      store: SecureUpdateStore(security),
    ),
  );
  runApp(CountersignApp(controller: controller, updates: updates));
}

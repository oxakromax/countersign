import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart' show kDebugMode, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../l10n/l10n.dart';
import '../protocol/protocol.dart' show SyncMessage;
import '../state/app_controller.dart';
import '../text/untrusted.dart' show escapeUntrusted;
import 'security_service.dart';
import 'worker_client.dart';

/// Texto genérico de la notificación: nunca incluye motivo, comando, etiqueta
/// ni identificadores visibles.
String get pendingNotificationText => deviceL10n.pushPending;

const String _channelId = 'csign_requests';
const String _autoChannelId = 'csign_auto_delivered';
const String _vaultChannelId = 'csign_vault';

/// Cambios en la bóveda de un PC. Con [message] nulo hay que pedirlos.
class SyncPush {
  const SyncPush({required this.mailbox, this.message});

  final String mailbox;
  final SyncMessage? message;
}

/// Lee un aviso de sincronización. Su contenido no está autenticado: el
/// controlador verifica el mensaje antes de usarlo.
SyncPush? syncPushFromData(Map<String, dynamic> data) {
  final mailbox = data['m'];
  final raw = data['sync'];
  if (mailbox is! String ||
      mailbox.isEmpty ||
      mailbox.length > 512 ||
      raw is! String) {
    return null;
  }
  try {
    return SyncPush(
      mailbox: mailbox,
      message: raw.isEmpty ? null : SyncMessage.fromJson(jsonDecode(raw)),
    );
  } catch (_) {
    return SyncPush(mailbox: mailbox);
  }
}

const String _syncPayloadPrefix = 'sync:';

String encodeSyncPayload(String mailbox) => '$_syncPayloadPrefix$mailbox';

String? decodeSyncPayload(String? payload) {
  if (payload == null ||
      !payload.startsWith(_syncPayloadPrefix) ||
      payload.length == _syncPayloadPrefix.length ||
      payload.length > 512) {
    return null;
  }
  return payload.substring(_syncPayloadPrefix.length);
}

String autoDeliveredNotificationText(
  List<String> credentialNames,
  String pcName,
) {
  final credentials = credentialNames.map(escapeUntrusted).join(', ');
  return deviceL10n.pushAutoDelivered(credentials, escapeUntrusted(pcName));
}

class PushTarget {
  const PushTarget({required this.mailbox, required this.requestId});

  final String mailbox;
  final String requestId;

  @override
  bool operator ==(Object other) =>
      other is PushTarget &&
      other.mailbox == mailbox &&
      other.requestId == requestId;

  @override
  int get hashCode => Object.hash(mailbox, requestId);
}

String encodePushPayload(PushTarget target) {
  return jsonEncode(<String, String>{
    'm': target.mailbox,
    'id': target.requestId,
  });
}

PushTarget? decodePushPayload(String? payload) {
  if (payload == null || payload.isEmpty) {
    return null;
  }
  try {
    final decoded = jsonDecode(payload);
    if (decoded is! Map) {
      return null;
    }
    final mailbox = decoded['m'];
    final id = decoded['id'];
    if (mailbox is! String ||
        id is! String ||
        mailbox.isEmpty ||
        id.isEmpty ||
        mailbox.length > 512 ||
        id.length > 512) {
      return null;
    }
    return PushTarget(mailbox: mailbox, requestId: id);
  } catch (_) {
    return null;
  }
}

PushTarget? pushTargetFromData(Map<String, dynamic> data) {
  final mailbox = data['m'];
  final id = data['id'];
  if (mailbox is! String ||
      id is! String ||
      mailbox.isEmpty ||
      id.isEmpty ||
      mailbox.length > 512 ||
      id.length > 512) {
    return null;
  }
  return PushTarget(mailbox: mailbox, requestId: id);
}

class FcmConfig {
  static const String apiKey = String.fromEnvironment('CSIGN_FCM_API_KEY');
  static const String appId = String.fromEnvironment('CSIGN_FCM_APP_ID');
  static const String senderId = String.fromEnvironment('CSIGN_FCM_SENDER_ID');
  static const String projectId = String.fromEnvironment(
    'CSIGN_FCM_PROJECT_ID',
  );

  static bool get isConfigured =>
      apiKey.isNotEmpty &&
      appId.isNotEmpty &&
      senderId.isNotEmpty &&
      projectId.isNotEmpty;

  static FirebaseOptions get options => FirebaseOptions(
    apiKey: apiKey,
    appId: appId,
    messagingSenderId: senderId,
    projectId: projectId,
  );
}

abstract class PushService {
  Future<void> initialize();
  Future<String?> getToken();
  Stream<PushTarget> get onNotificationOpened;
  Stream<PushTarget> get onMessage;
  Stream<String> get onTokenRefresh;

  /// Cambios de la bóveda de un PC con la app a la vista.
  Stream<SyncPush> get onSync;

  /// Buzones cuyo aviso de cambios se tocó.
  Stream<String> get onSyncOpened;

  /// Quita los avisos de cambios: con la app abierta se ven en ella.
  Future<void> clearSyncNotices();

  /// Indica si el sistema deja que un aviso encienda la pantalla y abra la
  /// solicitud cuando el celular está bloqueado (Android 14+ lo pide aparte).
  Future<bool> fullScreenAllowed();

  /// Abre el ajuste del sistema para permitirlo. Devuelve el estado final.
  Future<bool> requestFullScreen();

  /// Cancela los avisos de solicitudes que ya no están en [stillPending].
  Future<void> syncPendingNotifications(Iterable<PushTarget> stillPending);

  /// Aviso posterior cuando una regla automática respondió una solicitud.
  Future<void> notifyAutoDelivered({
    required List<String> credentialNames,
    required String pcName,
    String? mailbox,
    String? requestId,
  });
  Future<void> dispose();
}

class NoopPushService implements PushService {
  const NoopPushService();

  @override
  Future<void> initialize() async {}

  @override
  Future<String?> getToken() async => null;

  @override
  Stream<PushTarget> get onNotificationOpened =>
      const Stream<PushTarget>.empty();

  @override
  Stream<PushTarget> get onMessage => const Stream<PushTarget>.empty();

  @override
  Stream<String> get onTokenRefresh => const Stream<String>.empty();

  @override
  Stream<SyncPush> get onSync => const Stream<SyncPush>.empty();

  @override
  Stream<String> get onSyncOpened => const Stream<String>.empty();

  @override
  Future<void> clearSyncNotices() async {}

  @override
  Future<bool> fullScreenAllowed() async => true;

  @override
  Future<bool> requestFullScreen() async => true;

  @override
  Future<void> syncPendingNotifications(
    Iterable<PushTarget> stillPending,
  ) async {}

  @override
  Future<void> notifyAutoDelivered({
    required List<String> credentialNames,
    required String pcName,
    String? mailbox,
    String? requestId,
  }) async {}

  @override
  Future<void> dispose() async {}
}

const AndroidInitializationSettings _androidInitSettings =
    AndroidInitializationSettings('@drawable/ic_stat_countersign');
const InitializationSettings _initSettings = InitializationSettings(
  android: _androidInitSettings,
);

AndroidNotificationDetails _pendingDetails() => AndroidNotificationDetails(
  _channelId,
  deviceL10n.pushChannelRequests,
  channelDescription: deviceL10n.pushChannelRequestsDescription,
  importance: Importance.high,
  priority: Priority.high,
  autoCancel: true,
  fullScreenIntent: true,
  // Ninguna solicitud dura más de 15 minutos: el aviso se va solo.
  timeoutAfter: 900000,
);

/// Cuánto queda en la bandeja el aviso de una entrega automática. Es la única
/// señal de que una credencial salió sin huella (docs/AMENAZAS.md), así que
/// dura lo suficiente para verlo en el día, pero no se acumula para siempre.
const Duration autoDeliveredNoticeLifetime = Duration(hours: 8);

@visibleForTesting
AndroidNotificationDetails autoDeliveredDetails() => _autoDetails();

AndroidNotificationDetails _autoDetails() => AndroidNotificationDetails(
  _autoChannelId,
  deviceL10n.pushChannelAuto,
  channelDescription: deviceL10n.pushChannelAutoDescription,
  importance: Importance.high,
  priority: Priority.high,
  autoCancel: true,
  timeoutAfter: autoDeliveredNoticeLifetime.inMilliseconds,
);

int _notificationIdFor(PushTarget target) {
  return (target.mailbox.hashCode * 31 + target.requestId.hashCode) &
      0x7fffffff;
}

int _autoNotificationId() => DateTime.now().microsecondsSinceEpoch & 0x7fffffff;

Future<void> _showPendingOn(
  FlutterLocalNotificationsPlugin plugin,
  PushTarget target,
) async {
  await plugin.show(
    id: _notificationIdFor(target),
    title: pendingNotificationText,
    body: null,
    notificationDetails: NotificationDetails(android: _pendingDetails()),
    payload: encodePushPayload(target),
  );
}

Future<void> _showAutoDeliveredOn(
  FlutterLocalNotificationsPlugin plugin, {
  required List<String> credentialNames,
  required String pcName,
  String? mailbox,
  String? requestId,
}) async {
  if (mailbox != null && requestId != null) {
    try {
      await plugin.cancel(
        id: _notificationIdFor(
          PushTarget(mailbox: mailbox, requestId: requestId),
        ),
      );
    } catch (_) {
      // No había aviso pendiente que cancelar.
    }
  }
  await plugin.show(
    id: _autoNotificationId(),
    title: autoDeliveredNotificationText(credentialNames, pcName),
    body: null,
    notificationDetails: NotificationDetails(android: _autoDetails()),
  );
}

/// Muestra la notificación local genérica. También se usa desde el isolate de
/// fondo de FCM.
Future<void> showPendingNotification(PushTarget target) async {
  final plugin = FlutterLocalNotificationsPlugin();
  await plugin.initialize(settings: _initSettings);
  await _showPendingOn(plugin, target);
}

Future<void> showAutoDeliveredNotification({
  required List<String> credentialNames,
  required String pcName,
  String? mailbox,
  String? requestId,
}) async {
  final plugin = FlutterLocalNotificationsPlugin();
  await plugin.initialize(settings: _initSettings);
  await _showAutoDeliveredOn(
    plugin,
    credentialNames: credentialNames,
    pcName: pcName,
    mailbox: mailbox,
    requestId: requestId,
  );
}

AndroidNotificationDetails _vaultDetails() => AndroidNotificationDetails(
  _vaultChannelId,
  deviceL10n.pushChannelVault,
  channelDescription: deviceL10n.pushChannelVaultDescription,
  autoCancel: true,
  onlyAlertOnce: true,
);

/// Aviso genérico de cambios en la bóveda de un PC. Uno por PC: los cambios
/// seguidos actualizan el mismo y suenan una sola vez.
Future<void> showVaultNotification(String mailbox) async {
  final plugin = FlutterLocalNotificationsPlugin();
  await plugin.initialize(settings: _initSettings);
  await plugin.show(
    id: 'vault/$mailbox'.hashCode & 0x7fffffff,
    title: deviceL10n.pushVaultTitle,
    body: deviceL10n.pushVaultBody,
    notificationDetails: NotificationDetails(android: _vaultDetails()),
    payload: encodeSyncPayload(mailbox),
  );
}

class _BackgroundPushService implements PushService {
  const _BackgroundPushService();

  @override
  Future<void> initialize() async {}

  @override
  Future<String?> getToken() async => null;

  @override
  Stream<PushTarget> get onNotificationOpened =>
      const Stream<PushTarget>.empty();

  @override
  Stream<PushTarget> get onMessage => const Stream<PushTarget>.empty();

  @override
  Stream<String> get onTokenRefresh => const Stream<String>.empty();

  @override
  Stream<SyncPush> get onSync => const Stream<SyncPush>.empty();

  @override
  Stream<String> get onSyncOpened => const Stream<String>.empty();

  @override
  Future<void> clearSyncNotices() async {}

  @override
  Future<bool> fullScreenAllowed() async => true;

  @override
  Future<bool> requestFullScreen() async => true;

  @override
  Future<void> syncPendingNotifications(
    Iterable<PushTarget> stillPending,
  ) async {}

  @override
  Future<void> notifyAutoDelivered({
    required List<String> credentialNames,
    required String pcName,
    String? mailbox,
    String? requestId,
  }) {
    return showAutoDeliveredNotification(
      credentialNames: credentialNames,
      pcName: pcName,
      mailbox: mailbox,
      requestId: requestId,
    );
  }

  @override
  Future<void> dispose() async {}
}

/// Procesa un aviso en el isolate de fondo con las dependencias indicadas.
/// Devuelve true si la solicitud del aviso se respondió automáticamente.
Future<bool> runBackgroundAutoDelivery(
  PushTarget target, {
  required SecurityService security,
  required WorkerClient worker,
  required PushService push,
  DateTime Function()? clock,
}) async {
  final controller = AppController(
    security: security,
    worker: worker,
    push: push,
    clock: clock,
    pollInterval: const Duration(hours: 1),
    syncVaults: false,
  );
  try {
    await controller.initialize();
    return controller.wasAutoApproved(target.mailbox, target.requestId);
  } finally {
    controller.dispose();
  }
}

/// Procesa en el isolate de fondo un aviso de cambios en la bóveda de un PC:
/// los guarda sellados (ver `receiveSyncInBackground`). Devuelve true si
/// quedaron guardados y no hay nada que avisar.
Future<bool> runBackgroundVaultSync(
  SyncPush sync, {
  required SecurityService security,
  required WorkerClient worker,
  required PushService push,
  DateTime Function()? clock,
}) async {
  final controller = AppController(
    security: security,
    worker: worker,
    push: push,
    clock: clock,
    pollInterval: const Duration(hours: 1),
    syncVaults: false,
  );
  try {
    return await controller.receiveSyncInBackground(sync);
  } finally {
    controller.dispose();
  }
}

/// [runBackgroundVaultSync] y, si no se pudo, el aviso genérico por [notify].
/// Un fallo nunca muestra detalles: el cambio sigue en el Worker.
Future<void> processBackgroundSyncPush(
  SyncPush sync, {
  required SecurityService security,
  required WorkerClient worker,
  required PushService push,
  required Future<void> Function(String mailbox) notify,
  DateTime Function()? clock,
}) async {
  var stored = false;
  try {
    stored = await runBackgroundVaultSync(
      sync,
      security: security,
      worker: worker,
      push: push,
      clock: clock,
    );
  } catch (error) {
    if (kDebugMode) {
      debugPrint('countersign sync: bg ${error.runtimeType}');
    }
  }
  if (!stored) {
    await notify(sync.mailbox);
  }
}

@pragma('vm:entry-point')
Future<void> countersignFcmBackgroundHandler(RemoteMessage message) async {
  PushTarget? target;
  try {
    if (!FcmConfig.isConfigured) {
      return;
    }
    ui.DartPluginRegistrant.ensureInitialized();
    WidgetsFlutterBinding.ensureInitialized();
    final sync = syncPushFromData(message.data);
    if (sync != null) {
      // Los cambios se guardan aquí mismo, sellados y sin huella. Solo si no se
      // pudo (o hay una bóveda nueva que aceptar) se avisa, y la app recoge lo
      // pendiente al abrirse, junto con las solicitudes.
      await processBackgroundSyncPush(
        sync,
        security: MethodChannelSecurityService(),
        worker: HttpWorkerClient(),
        push: const _BackgroundPushService(),
        notify: showVaultNotification,
      );
      return;
    }
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(options: FcmConfig.options);
    }
    target = pushTargetFromData(message.data);
    if (target == null) {
      return;
    }
    final handled = await runBackgroundAutoDelivery(
      target,
      security: MethodChannelSecurityService(),
      worker: HttpWorkerClient(),
      push: const _BackgroundPushService(),
    );
    if (!handled) {
      await showPendingNotification(target);
    }
  } catch (error) {
    if (kDebugMode) {
      debugPrint('countersign auto: bg ${error.runtimeType}');
    }
    // Un fallo de push nunca muestra detalles ni rompe la app. Si el aviso
    // tiene destino, se deja la notificación genérica para abrir la app.
    if (target != null) {
      try {
        await showPendingNotification(target);
      } catch (_) {
        // Tampoco se pudo mostrar el aviso genérico.
      }
    }
  }
}

class FcmPushService implements PushService {
  FcmPushService({FlutterLocalNotificationsPlugin? localNotifications})
    : _localNotifications =
          localNotifications ?? FlutterLocalNotificationsPlugin();

  final FlutterLocalNotificationsPlugin _localNotifications;
  final StreamController<PushTarget> _openedController =
      StreamController<PushTarget>.broadcast();
  final StreamController<PushTarget> _messageController =
      StreamController<PushTarget>.broadcast();
  final StreamController<String> _tokenController =
      StreamController<String>.broadcast();
  final StreamController<SyncPush> _syncController =
      StreamController<SyncPush>.broadcast();
  final StreamController<String> _syncOpenedController =
      StreamController<String>.broadcast();

  StreamSubscription<RemoteMessage>? _onMessageSub;
  StreamSubscription<RemoteMessage>? _onOpenedSub;
  StreamSubscription<String>? _tokenSub;
  bool _initialized = false;

  @override
  Stream<PushTarget> get onNotificationOpened => _openedController.stream;

  @override
  Stream<PushTarget> get onMessage => _messageController.stream;

  @override
  Stream<String> get onTokenRefresh => _tokenController.stream;

  @override
  Stream<SyncPush> get onSync => _syncController.stream;

  @override
  Stream<String> get onSyncOpened => _syncOpenedController.stream;

  void _handlePayload(String? payload) {
    final vault = decodeSyncPayload(payload);
    if (vault != null && !_syncOpenedController.isClosed) {
      _syncOpenedController.add(vault);
      return;
    }
    final target = decodePushPayload(payload);
    if (target != null && !_openedController.isClosed) {
      _openedController.add(target);
    }
  }

  @override
  Future<void> initialize() async {
    if (_initialized) {
      return;
    }
    _initialized = true;
    if (!FcmConfig.isConfigured) {
      return;
    }
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(options: FcmConfig.options);
    }
    await _localNotifications.initialize(
      settings: _initSettings,
      onDidReceiveNotificationResponse: (response) {
        _handlePayload(response.payload);
      },
    );
    final launchDetails = await _localNotifications
        .getNotificationAppLaunchDetails();
    if (launchDetails?.didNotificationLaunchApp == true) {
      _handlePayload(launchDetails?.notificationResponse?.payload);
    }
    final androidPlugin = _localNotifications
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    try {
      await androidPlugin?.requestNotificationsPermission();
    } catch (_) {
      // Sin permiso se puede seguir usando la app; solo no habrá avisos.
    }
    final messaging = FirebaseMessaging.instance;
    try {
      await messaging.requestPermission();
    } catch (_) {
      // Igual que arriba.
    }
    _onMessageSub = FirebaseMessaging.onMessage.listen((message) async {
      final sync = syncPushFromData(message.data);
      if (sync != null) {
        if (!_syncController.isClosed) {
          _syncController.add(sync);
        }
        return;
      }
      final target = pushTargetFromData(message.data);
      if (target == null) {
        return;
      }
      // Con la app a la vista no se publica aviso del sistema: la propia app
      // abre la solicitud. Un aviso de pantalla completa aquí queda fijo
      // arriba aunque la solicitud ya se haya resuelto.
      if (!_messageController.isClosed) {
        _messageController.add(target);
      }
    });
    _onOpenedSub = FirebaseMessaging.onMessageOpenedApp.listen((message) {
      final target = pushTargetFromData(message.data);
      if (target != null && !_openedController.isClosed) {
        _openedController.add(target);
      }
    });
    try {
      final initial = await messaging.getInitialMessage();
      if (initial != null) {
        final target = pushTargetFromData(initial.data);
        if (target != null && !_openedController.isClosed) {
          _openedController.add(target);
        }
      }
    } catch (_) {
      // Sin mensaje inicial.
    }
    // ignore: deprecated_member_use
    _tokenSub = messaging.onTokenRefresh.listen((token) {
      if (!_tokenController.isClosed) {
        _tokenController.add(token);
      }
    });
  }

  @override
  Future<String?> getToken() async {
    if (!FcmConfig.isConfigured) {
      return null;
    }
    try {
      if (Firebase.apps.isEmpty) {
        await Firebase.initializeApp(options: FcmConfig.options);
      }
      // ignore: deprecated_member_use
      final token = await FirebaseMessaging.instance.getToken();
      return (token == null || token.isEmpty) ? null : token;
    } catch (_) {
      return null;
    }
  }

  static const MethodChannel _securityChannel = MethodChannel(
    'dev.slimes.countersign/security',
  );

  @override
  Future<bool> fullScreenAllowed() async {
    try {
      final allowed = await _securityChannel.invokeMethod<bool>(
        'canUseFullScreenIntent',
      );
      return allowed ?? true;
    } catch (_) {
      // Si no se puede saber, no molestamos con un aviso que no aplica.
      return true;
    }
  }

  @override
  Future<void> syncPendingNotifications(Iterable<PushTarget> stillPending) {
    final keep = stillPending.map(_notificationIdFor).toSet();
    return _cancelNotices(_channelId, keep: keep);
  }

  @override
  Future<void> clearSyncNotices() => _cancelNotices(_vaultChannelId);

  Future<void> _cancelNotices(
    String channelId, {
    Set<int> keep = const <int>{},
  }) async {
    final androidPlugin = _localNotifications
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    if (androidPlugin == null) {
      return;
    }
    try {
      final active = await androidPlugin.getActiveNotifications();
      for (final n in active) {
        final id = n.id;
        if (n.channelId == channelId && id != null && !keep.contains(id)) {
          await _localNotifications.cancel(id: id);
        }
      }
    } catch (_) {
      // Si no se puede leer la lista, el vencimiento del aviso lo quita igual.
    }
  }

  @override
  Future<bool> requestFullScreen() async {
    final androidPlugin = _localNotifications
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    try {
      await androidPlugin?.requestFullScreenIntentPermission();
    } catch (_) {
      // El ajuste puede no existir en esta versión del sistema.
    }
    return fullScreenAllowed();
  }

  @override
  Future<void> notifyAutoDelivered({
    required List<String> credentialNames,
    required String pcName,
    String? mailbox,
    String? requestId,
  }) async {
    await _showAutoDeliveredOn(
      _localNotifications,
      credentialNames: credentialNames,
      pcName: pcName,
      mailbox: mailbox,
      requestId: requestId,
    );
  }

  @override
  Future<void> dispose() async {
    await _onMessageSub?.cancel();
    await _onOpenedSub?.cancel();
    await _tokenSub?.cancel();
    await _openedController.close();
    await _messageController.close();
    await _tokenController.close();
    await _syncController.close();
    await _syncOpenedController.close();
  }
}

PushService createPushService() {
  return FcmConfig.isConfigured ? FcmPushService() : const NoopPushService();
}

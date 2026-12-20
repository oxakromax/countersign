import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../protocol/protocol.dart';

enum WorkerErrorKind {
  offline,
  unauthorized,
  notFound,
  conflict,
  gone,
  badResponse,
  server,
}

class WorkerException implements Exception {
  const WorkerException(this.kind, {this.statusCode, this.code});

  final WorkerErrorKind kind;
  final int? statusCode;
  final String? code;

  @override
  String toString() => 'WorkerException(${kind.name}, $statusCode, $code)';
}

/// Solicitudes pendientes y, si se pidieron, los cambios de la bóveda del PC.
class RequestsPage {
  const RequestsPage(this.requests, [this.sync = const <SyncMessage>[]]);

  final List<RequestEnvelope> requests;
  final List<SyncMessage> sync;
}

enum ResponseUploadResult { sent, alreadyAnswered, expired, cancelledByPc }

abstract class WorkerClient {
  Future<void> putPairing({
    required Uri baseUrl,
    required String mailbox,
    required String pairToken,
    required String spki,
    required String ephPub,
    required String name,
    required String mac,
    required String pushToken,
  });

  /// Devuelve la revelación del PC o null si todavía no está disponible.
  Future<PairReveal?> getPairingReveal({
    required Uri baseUrl,
    required String mailbox,
    required String pairToken,
  });

  /// Con [syncAck] (último cambio de la bóveda ya guardado) trae en la misma
  /// llamada los cambios que esperan, para no gastar otra.
  Future<RequestsPage> getRequests({
    required Uri baseUrl,
    required String mailbox,
    required String token,
    int? syncAck,
  });

  /// Deja un cambio para el PC (si hay), confirma los recibidos hasta [ack] y
  /// devuelve los que esperan.
  Future<List<SyncMessage>> sync({
    required Uri baseUrl,
    required String mailbox,
    required String token,
    required int ack,
    SyncMessage? message,
  });

  Future<ResponseUploadResult> putResponse({
    required Uri baseUrl,
    required String mailbox,
    required String token,
    required String requestId,
    required WireResponse response,
  });

  Future<void> putPush({
    required Uri baseUrl,
    required String mailbox,
    required String token,
    required String pushToken,
  });

  Future<void> deleteMailbox({
    required Uri baseUrl,
    required String mailbox,
    required String token,
  });
}

class HttpWorkerClient implements WorkerClient {
  HttpWorkerClient({
    http.Client? client,
    bool? allowLocalHttp,
    this.timeout = const Duration(seconds: 12),
  }) : _client = client ?? http.Client(),
       _allowLocalHttp = allowLocalHttp ?? kDebugMode;

  final http.Client _client;
  final bool _allowLocalHttp;
  final Duration timeout;

  static const int maxResponseBytes = 512 * 1024;

  Uri _endpoint(
    Uri baseUrl,
    List<String> segments, {
    Map<String, String>? query,
  }) {
    final base = validateWorkerUrl(
      baseUrl.toString(),
      allowLocalHttp: _allowLocalHttp,
    );
    final baseSegments = base.pathSegments
        .where((segment) => segment.isNotEmpty)
        .toList(growable: false);
    return Uri(
      scheme: base.scheme,
      host: base.host,
      port: base.hasPort ? base.port : null,
      pathSegments: <String>[...baseSegments, 'v1', ...segments],
      queryParameters: query,
    );
  }

  Future<Uint8List> _readLimited(Stream<List<int>> stream) {
    final completer = Completer<Uint8List>();
    final builder = BytesBuilder(copy: false);
    StreamSubscription<List<int>>? subscription;
    Timer? timer;
    var settled = false;

    void fail(Object error, [StackTrace? stackTrace]) {
      if (settled) {
        return;
      }
      settled = true;
      timer?.cancel();
      final current = subscription;
      if (current != null) {
        unawaited(current.cancel());
      }
      completer.completeError(error, stackTrace);
    }

    subscription = stream.listen(
      (chunk) {
        if (settled) {
          return;
        }
        if (chunk.length > maxResponseBytes - builder.length) {
          // Se corta la lectura en cuanto se supera el límite.
          fail(const WorkerException(WorkerErrorKind.badResponse));
          return;
        }
        builder.add(chunk);
      },
      onError: (Object error, StackTrace stackTrace) {
        fail(error, stackTrace);
      },
      onDone: () {
        if (settled) {
          return;
        }
        settled = true;
        timer?.cancel();
        completer.complete(builder.takeBytes());
      },
      cancelOnError: true,
    );
    if (settled) {
      unawaited(subscription.cancel());
    }
    timer = Timer(timeout, () {
      fail(const WorkerException(WorkerErrorKind.offline));
    });
    if (settled) {
      timer.cancel();
    }
    return completer.future;
  }

  Future<http.Response> _send(
    String method,
    Uri uri, {
    required String token,
    Object? jsonBody,
  }) async {
    final request = http.Request(method, uri)..followRedirects = false;
    request.headers['Authorization'] = 'Bearer $token';
    request.headers['Accept'] = 'application/json';
    if (jsonBody != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(jsonBody);
    }
    try {
      final streamed = await _client.send(request).timeout(timeout);
      final bytes = await _readLimited(streamed.stream);
      return http.Response.bytes(
        bytes,
        streamed.statusCode,
        headers: streamed.headers,
        reasonPhrase: streamed.reasonPhrase,
        request: streamed.request,
      );
    } on WorkerException {
      rethrow;
    } on TimeoutException {
      throw const WorkerException(WorkerErrorKind.offline);
    } on IOException {
      throw const WorkerException(WorkerErrorKind.offline);
    } on http.ClientException {
      throw const WorkerException(WorkerErrorKind.offline);
    }
  }

  String? _errorCode(http.Response response) {
    try {
      final decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: false),
      );
      if (decoded is Map && decoded['error'] is String) {
        return decoded['error'] as String;
      }
    } catch (_) {
      // El cuerpo de error no es JSON válido.
    }
    return null;
  }

  Never _throwForStatus(http.Response response) {
    final code = _errorCode(response);
    switch (response.statusCode) {
      case 401:
        throw WorkerException(
          WorkerErrorKind.unauthorized,
          statusCode: response.statusCode,
          code: code,
        );
      case 404:
        throw WorkerException(
          WorkerErrorKind.notFound,
          statusCode: response.statusCode,
          code: code,
        );
      case 409:
        throw WorkerException(
          WorkerErrorKind.conflict,
          statusCode: response.statusCode,
          code: code,
        );
      case 410:
        throw WorkerException(
          WorkerErrorKind.gone,
          statusCode: response.statusCode,
          code: code,
        );
      default:
        throw WorkerException(
          WorkerErrorKind.server,
          statusCode: response.statusCode,
          code: code,
        );
    }
  }

  void _expectNoContent(http.Response response) {
    if (response.statusCode != 204) {
      _throwForStatus(response);
    }
  }

  @override
  Future<void> putPairing({
    required Uri baseUrl,
    required String mailbox,
    required String pairToken,
    required String spki,
    required String ephPub,
    required String name,
    required String mac,
    required String pushToken,
  }) async {
    final uri = _endpoint(baseUrl, ['mailboxes', mailbox, 'pairing']);
    final response = await _send(
      'PUT',
      uri,
      token: pairToken,
      jsonBody: <String, dynamic>{
        'spki': spki,
        'ephPub': ephPub,
        'name': name,
        'mac': mac,
        'pushToken': pushToken,
      },
    );
    _expectNoContent(response);
  }

  @override
  Future<PairReveal?> getPairingReveal({
    required Uri baseUrl,
    required String mailbox,
    required String pairToken,
  }) async {
    final uri = _endpoint(baseUrl, ['mailboxes', mailbox, 'pairing', 'reveal']);
    final response = await _send('GET', uri, token: pairToken);
    if (response.statusCode == 404) {
      return null;
    }
    if (response.statusCode != 200) {
      _throwForStatus(response);
    }
    try {
      final decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: false),
      );
      if (decoded is! Map) {
        throw const ProtocolException();
      }
      final map = <String, dynamic>{};
      for (final entry in decoded.entries) {
        if (entry.key is! String) {
          throw const ProtocolException();
        }
        map[entry.key as String] = entry.value;
      }
      return PairReveal.fromJson(map);
    } on ProtocolException {
      throw const WorkerException(WorkerErrorKind.badResponse);
    } on FormatException {
      throw const WorkerException(WorkerErrorKind.badResponse);
    }
  }

  /// Lee un objeto JSON de una respuesta 200 y lo interpreta con [parse].
  T _parseOk<T>(
    http.Response response,
    T Function(Map<String, dynamic> map) parse,
  ) {
    if (response.statusCode != 200) {
      _throwForStatus(response);
    }
    try {
      final decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: false),
      );
      if (decoded is! Map<String, dynamic>) {
        throw const ProtocolException();
      }
      return parse(decoded);
    } on ProtocolException {
      throw const WorkerException(WorkerErrorKind.badResponse);
    } on FormatException {
      throw const WorkerException(WorkerErrorKind.badResponse);
    }
  }

  static List<T> _parseList<T>(Object? raw, T Function(Object? item) parse) {
    if (raw is! List) {
      throw const ProtocolException();
    }
    return raw.map(parse).toList();
  }

  static RequestEnvelope _parseEnvelope(Object? item) {
    if (item is! Map<String, dynamic>) {
      throw const ProtocolException();
    }
    return RequestEnvelope.fromJson(item);
  }

  @override
  Future<RequestsPage> getRequests({
    required Uri baseUrl,
    required String mailbox,
    required String token,
    int? syncAck,
  }) async {
    final uri = _endpoint(baseUrl, [
      'mailboxes',
      mailbox,
      'requests',
    ], query: syncAck == null ? null : <String, String>{'sync': '$syncAck'});
    return _parseOk(
      await _send('GET', uri, token: token),
      (map) => RequestsPage(
        _parseList(map['requests'], _parseEnvelope),
        _parseList(map['sync'] ?? const <Object?>[], SyncMessage.fromJson),
      ),
    );
  }

  @override
  Future<List<SyncMessage>> sync({
    required Uri baseUrl,
    required String mailbox,
    required String token,
    required int ack,
    SyncMessage? message,
  }) async {
    final uri = _endpoint(baseUrl, ['mailboxes', mailbox, 'sync']);
    return _parseOk(
      await _send(
        'POST',
        uri,
        token: token,
        jsonBody: <String, dynamic>{'ack': ack, 'message': message?.toJson()},
      ),
      (map) => _parseList(map['messages'], SyncMessage.fromJson),
    );
  }

  @override
  Future<ResponseUploadResult> putResponse({
    required Uri baseUrl,
    required String mailbox,
    required String token,
    required String requestId,
    required WireResponse response,
  }) async {
    final uri = _endpoint(baseUrl, [
      'mailboxes',
      mailbox,
      'requests',
      requestId,
      'response',
    ]);
    final httpResponse = await _send(
      'PUT',
      uri,
      token: token,
      jsonBody: response.toJson(),
    );
    switch (httpResponse.statusCode) {
      case 204:
        return ResponseUploadResult.sent;
      case 409:
        return ResponseUploadResult.alreadyAnswered;
      case 410:
        return ResponseUploadResult.expired;
      case 404:
        return ResponseUploadResult.cancelledByPc;
      default:
        _throwForStatus(httpResponse);
    }
  }

  @override
  Future<void> putPush({
    required Uri baseUrl,
    required String mailbox,
    required String token,
    required String pushToken,
  }) async {
    final uri = _endpoint(baseUrl, ['mailboxes', mailbox, 'push']);
    final response = await _send(
      'PUT',
      uri,
      token: token,
      jsonBody: <String, dynamic>{'pushToken': pushToken},
    );
    _expectNoContent(response);
  }

  @override
  Future<void> deleteMailbox({
    required Uri baseUrl,
    required String mailbox,
    required String token,
  }) async {
    final uri = _endpoint(baseUrl, ['mailboxes', mailbox]);
    final response = await _send('DELETE', uri, token: token);
    _expectNoContent(response);
  }
}

/// Comprueba que una URL de Worker cumple la política de transporte.
Uri validateWorkerBaseUrl(String raw, {required bool allowLocalHttp}) {
  return validateWorkerUrl(raw, allowLocalHttp: allowLocalHttp);
}

Uint8List? tryDecodeB64(String value) {
  try {
    return b64Decode(value);
  } on ProtocolException {
    return null;
  }
}

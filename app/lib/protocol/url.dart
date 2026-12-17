import 'encoding.dart';

/// Valida la URL base del Worker. Solo HTTPS; en depuración también HTTP a
/// localhost y 127.0.0.1.
Uri validateWorkerUrl(String raw, {required bool allowLocalHttp}) {
  if (raw.isEmpty || raw.trim() != raw) {
    throw const ProtocolException();
  }
  final uri = Uri.tryParse(raw);
  if (uri == null || uri.host.isEmpty) {
    throw const ProtocolException();
  }
  if (uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) {
    throw const ProtocolException();
  }
  final isLocalHttp =
      uri.scheme == 'http' &&
      allowLocalHttp &&
      (uri.host == 'localhost' || uri.host == '127.0.0.1');
  if (uri.scheme != 'https' && !isLocalHttp) {
    throw const ProtocolException();
  }
  if (uri.pathSegments.any((segment) => segment == '..')) {
    throw const ProtocolException();
  }
  var normalizedPath = uri.path;
  while (normalizedPath.endsWith('/')) {
    normalizedPath = normalizedPath.substring(0, normalizedPath.length - 1);
  }
  return Uri(
    scheme: uri.scheme,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: normalizedPath,
  );
}

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../protocol/protocol.dart';
import '../state/app_controller.dart';
import 'common.dart';
import 'theme.dart';

typedef QrScannerBuilder = Widget Function(
  BuildContext context,
  ValueChanged<String> onDetected,
);

class PairScreen extends StatefulWidget {
  const PairScreen({
    super.key,
    required this.controller,
    this.scannerBuilder,
    this.requiresRepairMessage,
  });

  final AppController controller;
  final QrScannerBuilder? scannerBuilder;
  final String? requiresRepairMessage;

  @override
  State<PairScreen> createState() => _PairScreenState();
}

class _PairScreenState extends State<PairScreen> {
  bool _busy = false;
  String? _errorMessage;
  String? _infoMessage;
  bool _infoWarning = false;
  PairingResult? _result;
  bool _scanning = true;

  AppController get controller => widget.controller;

  Future<void> _onDetected(String raw) async {
    if (_busy || _result != null || !_scanning) {
      return;
    }
    setState(() {
      _busy = true;
      _scanning = false;
      _errorMessage = null;
      _infoMessage = null;
    });
    try {
      final invite = await parsePairingQr(
        raw,
        allowLocalHttp: controller.debugAllowsLocalHttp,
      );
      final result = await controller.pairWithInvite(invite);
      if (!mounted) {
        return;
      }
      setState(() {
        _result = result;
      });
    } on ProtocolException {
      _setError('El código QR no es válido o no es de vistobueno.');
    } on PairingException catch (error) {
      _setError(_messageForCode(error.code));
    } catch (_) {
      _setError('No se pudo emparejar. Inténtalo de nuevo.');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
  }

  void _setError(String message) {
    if (!mounted) {
      return;
    }
    setState(() {
      _errorMessage = message;
      _scanning = false;
      _busy = false;
    });
  }

  String _messageForCode(String code) {
    return switch (code) {
      'expired' => 'El código QR venció. Genera uno nuevo en el PC.',
      'alreadyPaired' => 'Este código QR ya se usó. Si no fuiste tú, cancela en el PC y genera otro.',
      'hardware' =>
        'No se pudo crear una clave protegida por hardware en este teléfono. '
            'Por seguridad no se emparejó.',
      'offline' => 'No hay conexión con el servidor del PC. Revisa la red e inténtalo de nuevo.',
      'invalidQr' => 'El código QR no es válido o no es de vistobueno.',
      'secureStore' =>
        'No se pudieron guardar los datos cifrados del emparejamiento.',
      _ => 'No se pudo emparejar. Inténtalo de nuevo.',
    };
  }

  void _retry() {
    setState(() {
      _errorMessage = null;
      _infoMessage = null;
      _infoWarning = false;
      _scanning = true;
      _busy = false;
    });
  }

  Future<void> _noMatch() async {
    final result = _result;
    if (result == null || _busy) {
      return;
    }
    setState(() {
      _busy = true;
    });
    final remoteOk = await controller.unpair(result.pairing);
    if (!mounted) {
      return;
    }
    setState(() {
      _busy = false;
      _result = null;
      _scanning = true;
      _errorMessage = null;
      _infoWarning = !remoteOk;
      _infoMessage = remoteOk
          ? 'Se borró el emparejamiento de este teléfono.'
          : 'Se borraron los datos en este teléfono, pero no se pudo avisar '
                'al servidor. Cancela también el emparejamiento en el PC.';
    });
  }

  void _confirmed() {
    Navigator.of(context).maybePop();
  }

  Widget _buildScanner(BuildContext context) {
    final builder = widget.scannerBuilder;
    if (builder != null) {
      return builder(context, (value) {
        unawaited(_onDetected(value));
      });
    }
    return _CameraQrScanner(
      onDetected: (value) {
        unawaited(_onDetected(value));
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = VbColors.of(context);
    final result = _result;
    return Scaffold(
      appBar: AppBar(
        leading: VbIconButton(
          icon: Icons.arrow_back,
          label: 'Volver',
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        automaticallyImplyLeading: false,
        title: const Text('Emparejar'),
      ),
      body: result != null
          ? _buildSuccess(context, result)
          : SingleChildScrollView(
              padding: const EdgeInsets.all(VbSpace.screenPadding),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (widget.requiresRepairMessage != null) ...[
                    WarningNotice(
                      icon: Icons.warning_amber_rounded,
                      title: 'Vuelve a emparejar',
                      message: widget.requiresRepairMessage!,
                    ),
                    const SizedBox(height: VbSpace.s12),
                  ],
                  if (_infoMessage != null) ...[
                    if (_infoWarning)
                      WarningNotice(
                        key: const ValueKey('pair-no-match-warning'),
                        icon: Icons.warning_amber_rounded,
                        title: 'No se pudo avisar al PC',
                        message: _infoMessage!,
                        liveRegion: true,
                      )
                    else
                      VbCard(
                        child: Text(
                          _infoMessage!,
                          style: VbType.body.copyWith(color: colors.text),
                        ),
                      ),
                    const SizedBox(height: VbSpace.s12),
                  ],
                  if (_errorMessage != null) ...[
                    WarningNotice(
                      key: const ValueKey('pair-error'),
                      icon: Icons.error_outline,
                      title: 'No se pudo emparejar',
                      message: _errorMessage!,
                      liveRegion: true,
                    ),
                    const SizedBox(height: VbSpace.s12),
                  ],
                  Text(
                    'Apunta la cámara al código QR que muestra tu PC.',
                    style: VbType.body.copyWith(color: colors.text),
                  ),
                  const SizedBox(height: VbSpace.s12),
                  if (_busy)
                    Semantics(
                      label: 'Emparejando con el PC',
                      child: const Padding(
                        padding: EdgeInsets.symmetric(vertical: VbSpace.s24),
                        child: Column(
                          children: [
                            CircularProgressIndicator(),
                            SizedBox(height: VbSpace.s12),
                            Text('Emparejando con el PC…'),
                          ],
                        ),
                      ),
                    )
                  else if (_scanning)
                    Container(
                      clipBehavior: Clip.antiAlias,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(VbSpace.radiusCard),
                        border: Border.all(color: colors.line),
                      ),
                      child: AspectRatio(
                        aspectRatio: 1,
                        child: Semantics(
                          label: 'Cámara para escanear el código QR del PC',
                          child: _buildScanner(context),
                        ),
                      ),
                    )
                  else
                    OutlinedButton.icon(
                      onPressed: _retry,
                      icon: const Icon(Icons.qr_code_scanner),
                      label: const Text('Intentar de nuevo'),
                    ),
                ],
              ),
            ),
    );
  }

  Widget _buildSuccess(BuildContext context, PairingResult result) {
    final colors = VbColors.of(context);
    final spacedDigits = result.sas.split('').join(' ');
    final spacedCode = result.sas.length == 6
        ? '${result.sas.substring(0, 3)} ${result.sas.substring(3)}'
        : result.sas;
    final pcName = escapeUntrusted(result.pcName);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(
              horizontal: VbSpace.s28,
              vertical: VbSpace.s16,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: VbSpace.s24),
                Semantics(
                  header: true,
                  child: Text(
                    'Compara este código con el de tu PC',
                    style: VbType.reason.copyWith(color: colors.text),
                  ),
                ),
                const SizedBox(height: VbSpace.s16),
                Semantics(
                  label: 'Código de comparación: $spacedDigits',
                  child: ExcludeSemantics(
                    child: Text(
                      spacedCode,
                      key: const ValueKey('pairing-sas'),
                      style: VbType.sas.copyWith(color: colors.text),
                      textDirection: TextDirection.ltr,
                    ),
                  ),
                ),
                const SizedBox(height: VbSpace.s20),
                Text(
                  'Si es idéntico, confírmalo en $pcName. Si cambia un solo '
                  'número, elige «No coincide»: alguien puede estar en medio.',
                  style: VbType.body.copyWith(color: colors.secondary),
                ),
              ],
            ),
          ),
        ),
        Container(
          decoration: BoxDecoration(
            color: colors.background,
            border: Border(top: BorderSide(color: colors.line)),
          ),
          padding: const EdgeInsets.fromLTRB(
            VbSpace.screenPadding,
            VbSpace.s12,
            VbSpace.screenPadding,
            VbSpace.s28,
          ),
          child: SafeArea(
            top: false,
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: const ValueKey('pair-no-match-button'),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: VbSpace.s8,
                        vertical: VbSpace.s12,
                      ),
                    ),
                    onPressed: _busy ? null : () => unawaited(_noMatch()),
                    child: const Text(
                      'No coincide',
                      textAlign: TextAlign.center,
                      softWrap: true,
                    ),
                  ),
                ),
                const SizedBox(width: VbSpace.s12),
                Expanded(
                  child: FilledButton(
                    key: const ValueKey('pair-confirmed-button'),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: VbSpace.s8,
                        vertical: VbSpace.s12,
                      ),
                    ),
                    onPressed: _busy ? null : _confirmed,
                    child: const Text(
                      'Ya confirmé en el PC',
                      textAlign: TextAlign.center,
                      softWrap: true,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _CameraQrScanner extends StatefulWidget {
  const _CameraQrScanner({required this.onDetected});

  final ValueChanged<String> onDetected;

  @override
  State<_CameraQrScanner> createState() => _CameraQrScannerState();
}

class _CameraQrScannerState extends State<_CameraQrScanner> {
  late final MobileScannerController _controller;
  bool _reported = false;

  @override
  void initState() {
    super.initState();
    _controller = MobileScannerController(
      formats: const [BarcodeFormat.qrCode],
      detectionSpeed: DetectionSpeed.noDuplicates,
      facing: CameraFacing.back,
    );
  }

  @override
  void dispose() {
    unawaited(_controller.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MobileScanner(
      controller: _controller,
      onDetect: (capture) {
        if (_reported) {
          return;
        }
        for (final barcode in capture.barcodes) {
          final value = barcode.rawValue;
          if (value != null && value.isNotEmpty) {
            _reported = true;
            widget.onDetected(value);
            return;
          }
        }
      },
      errorBuilder: (context, error) {
        return const ColoredBox(
          color: Colors.black,
          child: Center(
            child: Padding(
              padding: EdgeInsets.all(VbSpace.s16),
              child: Text(
                'No se pudo abrir la cámara. Revisa el permiso de cámara.',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white),
              ),
            ),
          ),
        );
      },
    );
  }
}

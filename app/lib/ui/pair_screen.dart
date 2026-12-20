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
  bool _pairingInProgress = false;
  String? _checkMessage;

  AppController get controller => widget.controller;

  @override
  void dispose() {
    if (_pairingInProgress) {
      controller.cancelPairingAttempt();
    }
    super.dispose();
  }

  Future<void> _onDetected(String raw) async {
    if (_busy || _result != null || !_scanning) {
      return;
    }
    setState(() {
      _busy = true;
      _pairingInProgress = true;
      _scanning = false;
      _errorMessage = null;
      _infoMessage = null;
      _checkMessage = null;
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
      _setError('El código QR no es válido o no es de countersign.');
    } on PairingException catch (error) {
      _setError(_messageForCode(error.code));
    } catch (_) {
      _setError('No se pudo emparejar. Inténtalo de nuevo.');
    } finally {
      _pairingInProgress = false;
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
      'commitMismatch' => 'El PC no coincide con el código QR. Se borró el buzón y no se emparejó.',
      'invalidReveal' =>
        'El PC envió una revelación inválida. Se borró el buzón y no se '
            'emparejó.',
      'changed' =>
        'Las huellas de este celular cambiaron. Hay que volver a emparejar '
            'y crear llaves nuevas.',
      'unavailable' =>
        'El teléfono no pudo preparar la llave protegida. Inténtalo de nuevo. '
            'Si sigue igual, desempareja los PC guardados y empareja otra vez.',
      'hardware' =>
        'No se pudo crear una clave protegida por hardware en este teléfono. '
            'Por seguridad no se emparejó.',
      'offline' =>
        'No hay conexión con el servidor del PC. Revisa la red e inténtalo '
            'de nuevo.',
      'invalidQr' => 'El código QR no es válido o no es de countersign.',
      'secureStore' =>
        'No se pudieron guardar los datos cifrados del emparejamiento.',
      'stateUnavailable' => 'No se pudieron leer los datos guardados. Reintenta antes de emparejar.',
      _ => 'No se pudo emparejar. Inténtalo de nuevo.',
    };
  }

  void _retry() {
    setState(() {
      _errorMessage = null;
      _infoMessage = null;
      _infoWarning = false;
      _checkMessage = null;
      _scanning = true;
      _busy = false;
    });
  }

  Future<void> _cancelPairing() async {
    final result = _result;
    if (result == null || _busy) {
      return;
    }
    setState(() {
      _busy = true;
      _checkMessage = null;
    });
    try {
      final remoteOk = await controller.unpairPending(result.pending);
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
    } on CredentialException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _checkMessage = switch (error.code) {
          'secureStore' => 'No se pudo borrar en este teléfono. No se canceló el emparejamiento.',
          'keyDeleteFailed' => 'No se pudieron borrar las llaves del teléfono. No se canceló el emparejamiento.',
          _ => 'No se pudo cancelar el emparejamiento. Inténtalo de nuevo.',
        };
      });
    }
  }

  Future<void> _checkConfirmed() async {
    final result = _result;
    if (result == null || _busy) {
      return;
    }
    setState(() {
      _busy = true;
      _checkMessage = null;
    });
    try {
      final outcome = await controller.checkPendingPairing(result.pending);
      if (!mounted) {
        return;
      }
      switch (outcome) {
        case PairingCheckOutcome.confirmed:
          Navigator.of(context).maybePop();
          return;
        case PairingCheckOutcome.pending:
          setState(() {
            _checkMessage =
                'El PC todavía no confirma. Revisa que escribiste el código.';
          });
        case PairingCheckOutcome.expired:
          setState(() {
            _checkMessage = 'El emparejamiento venció. Bórralo y genera otro código en el PC.';
          });
        case PairingCheckOutcome.offline:
          setState(() {
            _checkMessage = 'No se pudo comprobar. Revisa la conexión e inténtalo de nuevo.';
          });
        case PairingCheckOutcome.gone:
          setState(() {
            _checkMessage =
                'El emparejamiento ya no existe en el servidor. Cancela para '
                'borrarlo de este teléfono.';
          });
        case PairingCheckOutcome.failed:
          setState(() {
            _checkMessage =
                'No se pudo comprobar el emparejamiento. Inténtalo de nuevo.';
          });
      }
    } on PairingException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _checkMessage = error.code == 'secureStore'
            ? 'No se pudo guardar el emparejamiento. Inténtalo de nuevo.'
            : 'No se pudo comprobar el emparejamiento. Inténtalo de nuevo.';
      });
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
        });
      }
    }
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
    final colors = CsColors.of(context);
    final result = _result;
    return Scaffold(
      appBar: AppBar(
        leading: CsIconButton(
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
              padding: const EdgeInsets.all(CsSpace.screenPadding),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (widget.requiresRepairMessage != null) ...[
                    WarningNotice(
                      icon: Icons.warning_amber_rounded,
                      title: 'Vuelve a emparejar',
                      message: widget.requiresRepairMessage!,
                    ),
                    const SizedBox(height: CsSpace.s12),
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
                      CsCard(
                        child: Text(
                          _infoMessage!,
                          style: CsType.body.copyWith(color: colors.text),
                        ),
                      ),
                    const SizedBox(height: CsSpace.s12),
                  ],
                  if (_errorMessage != null) ...[
                    WarningNotice(
                      key: const ValueKey('pair-error'),
                      icon: Icons.error_outline,
                      title: 'No se pudo emparejar',
                      message: _errorMessage!,
                      liveRegion: true,
                    ),
                    const SizedBox(height: CsSpace.s12),
                  ],
                  Text(
                    'Apunta la cámara al código QR que muestra tu PC.',
                    style: CsType.body.copyWith(color: colors.text),
                  ),
                  const SizedBox(height: CsSpace.s12),
                  if (_busy)
                    Semantics(
                      label: 'Conectando con el PC',
                      child: const Padding(
                        padding: EdgeInsets.symmetric(vertical: CsSpace.s24),
                        child: Column(
                          children: [
                            CircularProgressIndicator(),
                            SizedBox(height: CsSpace.s12),
                            Text('Emparejando con el PC…'),
                          ],
                        ),
                      ),
                    )
                  else if (_scanning)
                    Container(
                      clipBehavior: Clip.antiAlias,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(CsSpace.radiusCard),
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
    final colors = CsColors.of(context);
    final spacedDigits = result.sas.split('').join(' ');
    final spacedCode = result.sas.length == 6
        ? '${result.sas.substring(0, 3)} ${result.sas.substring(3)}'
        : result.sas;
    final pcName = escapeUntrusted(result.pending.pcName);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(
              horizontal: CsSpace.s28,
              vertical: CsSpace.s16,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: CsSpace.s24),
                Semantics(
                  header: true,
                  child: Text(
                    'Escribe este código en el PC',
                    style: CsType.reason.copyWith(color: colors.text),
                  ),
                ),
                const SizedBox(height: CsSpace.s16),
                Semantics(
                  label: 'Código de emparejamiento: $spacedDigits',
                  child: ExcludeSemantics(
                    child: Text(
                      spacedCode,
                      key: const ValueKey('pairing-sas'),
                      style: CsType.sas.copyWith(color: colors.text),
                      textDirection: TextDirection.ltr,
                    ),
                  ),
                ),
                const SizedBox(height: CsSpace.s20),
                Text(
                  'Escríbelo en $pcName para confirmar. Si el PC no lo acepta, '
                  'revisa que los números coincidan.',
                  style: CsType.body.copyWith(color: colors.secondary),
                ),
                const SizedBox(height: CsSpace.s12),
                Text(
                  'El emparejamiento queda sin confirmar hasta que el PC lo '
                  'acepte.',
                  style: CsType.secondary.copyWith(color: colors.secondary),
                ),
                if (_checkMessage != null) ...[
                  const SizedBox(height: CsSpace.s16),
                  Semantics(
                    liveRegion: true,
                    child: WarningNotice(
                      key: const ValueKey('pair-check-message'),
                      icon: Icons.info_outline,
                      title: 'Emparejamiento sin confirmar',
                      message: _checkMessage!,
                    ),
                  ),
                ],
                if (_busy) ...[
                  const SizedBox(height: CsSpace.s16),
                  const Center(child: CircularProgressIndicator()),
                ],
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
            CsSpace.screenPadding,
            CsSpace.s12,
            CsSpace.screenPadding,
            CsSpace.s28,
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
                        horizontal: CsSpace.s8,
                        vertical: CsSpace.s12,
                      ),
                    ),
                    onPressed: _busy ? null : () => unawaited(_cancelPairing()),
                    child: const Text(
                      'Cancelar',
                      textAlign: TextAlign.center,
                      softWrap: true,
                    ),
                  ),
                ),
                const SizedBox(width: CsSpace.s12),
                Expanded(
                  child: FilledButton(
                    key: const ValueKey('pair-confirmed-button'),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: CsSpace.s8,
                        vertical: CsSpace.s12,
                      ),
                    ),
                    onPressed: _busy
                        ? null
                        : () => unawaited(_checkConfirmed()),
                    child: const Text(
                      'Ya lo escribí',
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
              padding: EdgeInsets.all(CsSpace.s16),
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

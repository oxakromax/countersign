import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../protocol/protocol.dart';
import '../state/app_controller.dart';
import 'common.dart';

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
  PairingResult? _result;
  bool _scanning = true;

  Future<void> _onDetected(String raw) async {
    if (_busy || _result != null || !_scanning) {
      return;
    }
    setState(() {
      _busy = true;
      _scanning = false;
      _errorMessage = null;
    });
    try {
      final invite = await parsePairingQr(
        raw,
        allowLocalHttp: widget.controller.debugAllowsLocalHttp,
      );
      final result = await widget.controller.pairWithInvite(invite);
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
      'alreadyPaired' => 'Este PC ya está emparejado con este teléfono.',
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
      _scanning = true;
      _busy = false;
    });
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
    final result = _result;
    return Scaffold(
      appBar: AppBar(title: const Text('Emparejar PC')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.requiresRepairMessage != null) ...[
              MessageCard(
                icon: Icons.warning_amber_rounded,
                title: 'Vuelve a emparejar',
                message: widget.requiresRepairMessage!,
                tone: Theme.of(context).colorScheme.error,
              ),
              const SizedBox(height: 12),
            ],
            if (result != null)
              _PairingSuccess(result: result)
            else ...[
              Text(
                'Apunta la cámara al código QR que muestra tu PC.',
                style: Theme.of(context).textTheme.bodyLarge,
              ),
              const SizedBox(height: 12),
              if (_errorMessage != null) ...[
                MessageCard(
                  icon: Icons.error_outline,
                  title: 'No se pudo emparejar',
                  message: _errorMessage!,
                  tone: Theme.of(context).colorScheme.error,
                  liveRegion: true,
                ),
                const SizedBox(height: 12),
              ],
              if (_busy)
                Semantics(
                  label: 'Emparejando con el PC',
                  child: const Padding(
                    padding: EdgeInsets.symmetric(vertical: 24),
                    child: Column(
                      children: [
                        CircularProgressIndicator(),
                        SizedBox(height: 12),
                        Text('Emparejando con el PC…'),
                      ],
                    ),
                  ),
                )
              else if (_scanning) ...[
                Container(
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: Theme.of(context).colorScheme.outline,
                    ),
                  ),
                  child: AspectRatio(
                    aspectRatio: 1,
                    child: Semantics(
                      label: 'Cámara para escanear el código QR del PC',
                      child: _buildScanner(context),
                    ),
                  ),
                ),
              ] else
                FilledButton.icon(
                  onPressed: _retry,
                  icon: const Icon(Icons.qr_code_scanner),
                  label: const Text('Intentar de nuevo'),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

class _PairingSuccess extends StatelessWidget {
  const _PairingSuccess({required this.result});

  final PairingResult result;

  @override
  Widget build(BuildContext context) {
    final digits = result.sas.split('').join(' ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        MessageCard(
          icon: Icons.check_circle_outline,
          title: 'PC emparejado',
          message:
              'Comprueba que el código coincide con el que muestra tu PC '
              'y confirma el emparejamiento en el PC.',
          tone: Theme.of(context).colorScheme.primary,
        ),
        const SizedBox(height: 12),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Computadora',
                  style: Theme.of(context).textTheme.labelLarge,
                ),
                const SizedBox(height: 4),
                UntrustedText(
                  result.pcName,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: 20),
                Text(
                  'Código de comparación',
                  style: Theme.of(context).textTheme.labelLarge,
                ),
                const SizedBox(height: 8),
                Semantics(
                  label:
                      'Código de comparación: '
                      '${result.sas.split('').join(' ')}',
                  child: ExcludeSemantics(
                    child: Text(
                      digits,
                      key: const ValueKey('pairing-sas'),
                      style: Theme.of(context).textTheme.displaySmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        letterSpacing: 2,
                      ),
                      textDirection: TextDirection.ltr,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        FilledButton(
          key: const ValueKey('pairing-done-button'),
          onPressed: () {
            Navigator.of(context).pop(result);
          },
          child: const Text('Listo'),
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
              padding: EdgeInsets.all(16),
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

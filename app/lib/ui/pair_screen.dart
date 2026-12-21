import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../l10n/l10n.dart';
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
    final l10n = context.l10n;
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
      _setError(l10n.pairInvalidQr);
    } on PairingException catch (error) {
      _setError(_messageForCode(l10n, error.code));
    } catch (_) {
      _setError(l10n.pairFailedRetry);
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

  String _messageForCode(AppLocalizations l10n, String code) {
    return switch (code) {
      'expired' => l10n.pairCodeExpired,
      'alreadyPaired' => l10n.pairCodeAlreadyUsed,
      'commitMismatch' => l10n.pairCommitMismatch,
      'invalidReveal' => l10n.pairInvalidReveal,
      'changed' => l10n.pairKeysChanged,
      'unavailable' => l10n.pairKeyUnavailable,
      'hardware' => l10n.pairHardwareKeyFailed,
      'offline' => l10n.pairOffline,
      'invalidQr' => l10n.pairInvalidQr,
      'secureStore' => l10n.pairSecureStoreFailed,
      'stateUnavailable' => l10n.pairStateUnavailable,
      _ => l10n.pairFailedRetry,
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
    final l10n = context.l10n;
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
            ? l10n.pairCanceled
            : l10n.pairCanceledLocalOnly;
      });
    } on CredentialException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _checkMessage = switch (error.code) {
          'secureStore' => l10n.pairCancelFailed,
          'keyDeleteFailed' => l10n.pairKeyDeleteFailed,
          _ => l10n.pairCancelError,
        };
      });
    }
  }

  Future<void> _checkConfirmed() async {
    final result = _result;
    if (result == null || _busy) {
      return;
    }
    final l10n = context.l10n;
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
            _checkMessage = l10n.pairStillPending;
          });
        case PairingCheckOutcome.expired:
          setState(() {
            _checkMessage = l10n.pairPairingExpired;
          });
        case PairingCheckOutcome.offline:
          setState(() {
            _checkMessage = l10n.pairCheckOffline;
          });
        case PairingCheckOutcome.gone:
          setState(() {
            _checkMessage = l10n.pairPairingGone;
          });
        case PairingCheckOutcome.failed:
          setState(() {
            _checkMessage = l10n.pairCheckFailed;
          });
      }
    } on PairingException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _checkMessage = error.code == 'secureStore'
            ? l10n.pairSaveFailed
            : l10n.pairCheckFailed;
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
    final l10n = context.l10n;
    final result = _result;
    return Scaffold(
      appBar: AppBar(
        leading: CsIconButton(
          icon: Icons.arrow_back,
          label: l10n.pairBack,
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        automaticallyImplyLeading: false,
        title: Text(l10n.pairTitle),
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
                      title: l10n.pairPairAgain,
                      message: widget.requiresRepairMessage!,
                    ),
                    const SizedBox(height: CsSpace.s12),
                  ],
                  if (_infoMessage != null) ...[
                    if (_infoWarning)
                      WarningNotice(
                        key: const ValueKey('pair-no-match-warning'),
                        icon: Icons.warning_amber_rounded,
                        title: l10n.pairNotifyPcFailedTitle,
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
                      title: l10n.pairFailedTitle,
                      message: _errorMessage!,
                      liveRegion: true,
                    ),
                    const SizedBox(height: CsSpace.s12),
                  ],
                  Text(
                    l10n.pairScanHint,
                    style: CsType.body.copyWith(color: colors.text),
                  ),
                  const SizedBox(height: CsSpace.s12),
                  if (_busy)
                    Semantics(
                      label: l10n.pairConnecting,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: CsSpace.s24,
                        ),
                        child: Column(
                          children: [
                            const CircularProgressIndicator(),
                            const SizedBox(height: CsSpace.s12),
                            Text(l10n.pairPairingWithPc),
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
                          label: l10n.pairScannerSemantics,
                          child: _buildScanner(context),
                        ),
                      ),
                    )
                  else
                    OutlinedButton.icon(
                      onPressed: _retry,
                      icon: const Icon(Icons.qr_code_scanner),
                      label: Text(l10n.pairRetryButton),
                    ),
                ],
              ),
            ),
    );
  }

  Widget _buildSuccess(BuildContext context, PairingResult result) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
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
              horizontal: CsSpace.screenPadding,
              vertical: CsSpace.s16,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: CsSpace.s24),
                Semantics(
                  header: true,
                  child: Text(
                    l10n.pairEnterCodeTitle,
                    style: CsType.reason.copyWith(color: colors.text),
                  ),
                ),
                const SizedBox(height: CsSpace.s16),
                Semantics(
                  label: l10n.pairCodeSemantics(spacedDigits),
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
                  l10n.pairEnterCodeMessage(pcName),
                  style: CsType.body.copyWith(color: colors.secondary),
                ),
                const SizedBox(height: CsSpace.s12),
                Text(
                  l10n.pairPendingUntilAccepted,
                  style: CsType.secondary.copyWith(color: colors.secondary),
                ),
                if (_checkMessage != null) ...[
                  const SizedBox(height: CsSpace.s16),
                  Semantics(
                    liveRegion: true,
                    child: WarningNotice(
                      key: const ValueKey('pair-check-message'),
                      icon: Icons.info_outline,
                      title: l10n.pairPendingTitle,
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
                    child: Text(
                      l10n.pairCancelButton,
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
                    child: Text(
                      l10n.pairCodeEnteredButton,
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
        return ColoredBox(
          color: Colors.black,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(CsSpace.s16),
              child: Text(
                context.l10n.pairCameraError,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white),
              ),
            ),
          ),
        );
      },
    );
  }
}

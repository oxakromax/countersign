import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr/qr.dart';

import '../agent/pairing.dart';
import '../l10n/l10n.dart';
import '../state/csign_controller.dart';
import 'common.dart';
import 'theme.dart';

const String installPage = 'countersign.slimes.dev';

/// Empareja un celular desde la ventana: muestra el QR, pide los 6 dígitos y
/// confirma. No hace falta cuenta ni terminal.
class PairingCard extends StatefulWidget {
  const PairingCard({super.key, required this.controller});

  final CsignController controller;

  @override
  State<PairingCard> createState() => _PairingCardState();
}

class _PairingCardState extends State<PairingCard> {
  final TextEditingController _codeController = TextEditingController();
  String? _codeError;

  CsignController get controller => widget.controller;

  @override
  void dispose() {
    _codeController.clear();
    _codeController.dispose();
    super.dispose();
  }

  void _start() {
    _codeController.clear();
    _codeError = null;
    controller.startPairing();
  }

  void _sendCode() {
    final code = _codeController.text.replaceAll(' ', '');
    if (!RegExp(r'^[0-9]{6}$').hasMatch(code)) {
      // No se envía: un código incompleto gastaría uno de los intentos.
      setState(() {
        _codeError = context.l10n.pairingCodeInvalidDigits;
      });
      return;
    }
    _codeController.clear();
    setState(() {
      _codeError = null;
    });
    controller.sendPairingCode(code);
  }

  @override
  Widget build(BuildContext context) {
    return CsCard(
      key: const ValueKey('pairing-card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: switch (controller.pairing) {
          PairingIdle() => _idle(context),
          PairingStarting() => _waiting(context, context.l10n.pairingPreparing),
          PairingChecking() => _waiting(context, context.l10n.pairingChecking),
          PairingShowing(progress: final PairingQr qr) => _qr(context, qr),
          PairingShowing(progress: final PairingCode code) => _code(
            context,
            code,
          ),
          PairingShowing(progress: final PairingDone done) => _done(
            context,
            done,
          ),
          PairingShowing(progress: final PairingFailed failed) => _failed(
            context,
            failed,
          ),
        },
      ),
    );
  }

  Widget _title(BuildContext context, String text) {
    return Text(
      text,
      style: CsType.cardTitle.copyWith(color: CsColors.of(context).text),
    );
  }

  Widget _detail(BuildContext context, String text, {Key? key}) {
    return Text(
      text,
      key: key,
      style: CsType.secondary.copyWith(color: CsColors.of(context).secondary),
    );
  }

  Widget _cancelButton(BuildContext context) {
    return TextButton(
      key: const ValueKey('pair-cancel'),
      onPressed: controller.cancelPairing,
      child: Text(context.l10n.pairingCancel),
    );
  }

  List<Widget> _idle(BuildContext context) {
    return [
      _title(context, context.l10n.pairingIdleTitle),
      const SizedBox(height: CsSpace.s4),
      _detail(context, context.l10n.pairingIdleDetail),
      const SizedBox(height: CsSpace.s12),
      FilledButton.icon(
        key: const ValueKey('pair-start'),
        onPressed: _start,
        icon: const Icon(Icons.qr_code_2),
        label: Text(context.l10n.pairingShowQr),
      ),
      const SizedBox(height: CsSpace.s12),
      _detail(context, context.l10n.pairingInstallHint),
      SelectableText(
        installPage,
        key: const ValueKey('install-page'),
        style: CsType.monoSmall.copyWith(color: CsColors.of(context).text),
      ),
    ];
  }

  List<Widget> _waiting(BuildContext context, String text) {
    return [
      _title(context, text),
      const SizedBox(height: CsSpace.s12),
      const LinearProgressIndicator(),
      const SizedBox(height: CsSpace.s4),
      _cancelButton(context),
    ];
  }

  List<Widget> _qr(BuildContext context, PairingQr qr) {
    final left = qr.expires.difference(DateTime.now()).inSeconds;
    return [
      _title(context, context.l10n.pairingQrTitle),
      const SizedBox(height: CsSpace.s4),
      _detail(context, context.l10n.pairingQrDetail),
      const SizedBox(height: CsSpace.s16),
      Center(child: QrView(data: qr.uri)),
      const SizedBox(height: CsSpace.s12),
      Center(
        child: _detail(
          context,
          context.l10n.pairingExpiresIn(formatRemaining(left)),
          key: const ValueKey('pair-time'),
        ),
      ),
      _cancelButton(context),
    ];
  }

  List<Widget> _code(BuildContext context, PairingCode code) {
    final colors = CsColors.of(context);
    final wrong = code.left < controller.pairingAttempts;
    final error =
        _codeError ?? (wrong ? context.l10n.pairingCodeWrong(code.left) : null);
    return [
      _title(context, context.l10n.pairingCodeTitle),
      const SizedBox(height: CsSpace.s4),
      Text(
        code.phone.isEmpty
            ? context.l10n.pairingCodePhoneUnknown
            : context.l10n.pairingCodePhoneResponded(
                escapeUntrusted(code.phone),
              ),
        key: const ValueKey('pair-phone'),
        style: CsType.secondary.copyWith(color: colors.secondary),
      ),
      _detail(context, context.l10n.pairingCodeDetail),
      const SizedBox(height: CsSpace.s12),
      TextField(
        key: const ValueKey('pair-code'),
        controller: _codeController,
        autofocus: true,
        enableSuggestions: false,
        autocorrect: false,
        keyboardType: TextInputType.number,
        inputFormatters: [
          FilteringTextInputFormatter.allow(RegExp('[0-9 ]')),
          LengthLimitingTextInputFormatter(7),
        ],
        onSubmitted: (_) => _sendCode(),
        style: CsType.monoBody.copyWith(
          color: colors.text,
          fontSize: 22,
          letterSpacing: 4,
        ),
        decoration: InputDecoration(
          labelText: context.l10n.pairingCodeLabel,
          errorText: error,
        ),
      ),
      const SizedBox(height: CsSpace.s12),
      FilledButton(
        key: const ValueKey('pair-confirm'),
        onPressed: _sendCode,
        child: Text(context.l10n.pairingConfirm),
      ),
      const SizedBox(height: CsSpace.s4),
      _cancelButton(context),
    ];
  }

  List<Widget> _done(BuildContext context, PairingDone done) {
    return [
      _title(context, context.l10n.pairingDoneTitle),
      const SizedBox(height: CsSpace.s4),
      _detail(
        context,
        done.phone.isEmpty
            ? context.l10n.pairingDoneDetail
            : context.l10n.pairingDoneDetailPhone(escapeUntrusted(done.phone)),
        key: const ValueKey('pair-done'),
      ),
      const SizedBox(height: CsSpace.s12),
      FilledButton(
        key: const ValueKey('pair-close'),
        onPressed: controller.cancelPairing,
        child: Text(context.l10n.pairingDoneButton),
      ),
    ];
  }

  List<Widget> _failed(BuildContext context, PairingFailed failed) {
    return [
      _title(context, context.l10n.pairingFailedTitle),
      const SizedBox(height: CsSpace.s4),
      Text(
        pairingErrorMessage(failed.reason, context.l10n),
        key: const ValueKey('pair-error'),
        style: CsType.secondary.copyWith(color: CsColors.of(context).bad),
      ),
      const SizedBox(height: CsSpace.s12),
      FilledButton(
        key: const ValueKey('pair-retry'),
        onPressed: _start,
        child: Text(context.l10n.pairingRetry),
      ),
      const SizedBox(height: CsSpace.s4),
      TextButton(
        key: const ValueKey('pair-cancel'),
        onPressed: controller.cancelPairing,
        child: Text(context.l10n.pairingClose),
      ),
    ];
  }
}

String pairingErrorMessage(String reason, AppLocalizations l10n) {
  return switch (reason) {
    'pair_busy' => l10n.pairingErrorBusy,
    'paired' => l10n.pairingErrorPaired,
    'keyring' => l10n.pairingErrorKeyring,
    'network' => l10n.pairingErrorNetwork,
    'worker_busy' => l10n.pairingErrorWorkerBusy,
    'worker_full' => l10n.pairingErrorWorkerFull,
    'expired' => l10n.pairingErrorExpired,
    'verification' => l10n.pairingErrorVerification,
    'denied' => l10n.pairingErrorDenied,
    'offline' => l10n.pairingErrorOffline,
    _ => l10n.pairingErrorUnexpected,
  };
}

/// Dibuja un QR siempre en negro sobre blanco, con su margen: varios lectores
/// no reconocen los invertidos del tema oscuro.
class QrView extends StatefulWidget {
  const QrView({super.key, required this.data, this.size = 264});

  final String data;
  final double size;

  @override
  State<QrView> createState() => _QrViewState();
}

class _QrViewState extends State<QrView> {
  late QrImage _image = _encode(widget.data);

  static QrImage _encode(String data) => QrImage(
    QrCode(
      payload: QrPayload.fromString(data),
      errorCorrectLevel: QrErrorCorrectLevel.low,
    ),
  );

  @override
  void didUpdateWidget(QrView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.data != widget.data) {
      _image = _encode(widget.data);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: context.l10n.pairingQrSemantics,
      image: true,
      child: CustomPaint(
        size: Size.square(widget.size),
        painter: _QrPainter(_image),
      ),
    );
  }
}

class _QrPainter extends CustomPainter {
  const _QrPainter(this.image);

  static const int _quietZone = 4;

  final QrImage image;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRRect(
      RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(12)),
      Paint()..color = const Color(0xFFFFFFFF),
    );
    final count = image.moduleCount;
    final module = size.width / (count + 2 * _quietZone);
    final dark = Paint()
      ..color = const Color(0xFF000000)
      ..isAntiAlias = false;
    for (var row = 0; row < count; row++) {
      for (var col = 0; col < count; col++) {
        if (image.isDark(row, col)) {
          canvas.drawRect(
            Rect.fromLTWH(
              (col + _quietZone) * module,
              (row + _quietZone) * module,
              module,
              module,
            ),
            dark,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(_QrPainter oldDelegate) => oldDelegate.image != image;
}

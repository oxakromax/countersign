import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr/qr.dart';

import '../agent/pairing.dart';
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
        _codeError = 'Escribe los 6 dígitos que muestra el celular.';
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
          PairingStarting() => _waiting(context, 'Preparando el código…'),
          PairingChecking() => _waiting(context, 'Comprobando el código…'),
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

  Widget _cancelButton() {
    return TextButton(
      key: const ValueKey('pair-cancel'),
      onPressed: controller.cancelPairing,
      child: const Text('Cancelar'),
    );
  }

  List<Widget> _idle(BuildContext context) {
    return [
      _title(context, 'Conecta tu celular'),
      const SizedBox(height: CsSpace.s4),
      _detail(
        context,
        'Escanea un código con la app Countersign. No necesitas crear una '
        'cuenta.',
      ),
      const SizedBox(height: CsSpace.s12),
      FilledButton.icon(
        key: const ValueKey('pair-start'),
        onPressed: _start,
        icon: const Icon(Icons.qr_code_2),
        label: const Text('Mostrar código QR'),
      ),
      const SizedBox(height: CsSpace.s12),
      _detail(
        context,
        '¿Aún no tienes la app? Abre esta página en el celular:',
      ),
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
      _cancelButton(),
    ];
  }

  List<Widget> _qr(BuildContext context, PairingQr qr) {
    final left = qr.expires.difference(DateTime.now()).inSeconds;
    return [
      _title(context, 'Escanea este código con tu celular'),
      const SizedBox(height: CsSpace.s4),
      _detail(
        context,
        'En la app Countersign, toca «Emparejar PC» y apunta aquí.',
      ),
      const SizedBox(height: CsSpace.s16),
      Center(child: QrView(data: qr.uri)),
      const SizedBox(height: CsSpace.s12),
      Center(
        child: _detail(
          context,
          'Vence en ${formatRemaining(left)}',
          key: const ValueKey('pair-time'),
        ),
      ),
      _cancelButton(),
    ];
  }

  List<Widget> _code(BuildContext context, PairingCode code) {
    final colors = CsColors.of(context);
    final wrong = code.left < controller.pairingAttempts;
    final error =
        _codeError ??
        (wrong
            ? 'El código no coincide. '
                  '${code.left == 1 ? 'Queda 1 intento.' : 'Quedan ${code.left} intentos.'}'
            : null);
    return [
      _title(context, 'Escribe el código del celular'),
      const SizedBox(height: CsSpace.s4),
      Text(
        code.phone.isEmpty
            ? 'Un celular escaneó el código.'
            : 'Respondió «${escapeUntrusted(code.phone)}».',
        key: const ValueKey('pair-phone'),
        style: CsType.secondary.copyWith(color: colors.secondary),
      ),
      _detail(
        context,
        'Si no es el tuyo, cancela. Los 6 dígitos confirman que nadie se metió '
        'en medio.',
      ),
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
          labelText: 'Código de 6 dígitos',
          errorText: error,
        ),
      ),
      const SizedBox(height: CsSpace.s12),
      FilledButton(
        key: const ValueKey('pair-confirm'),
        onPressed: _sendCode,
        child: const Text('Confirmar'),
      ),
      const SizedBox(height: CsSpace.s4),
      _cancelButton(),
    ];
  }

  List<Widget> _done(BuildContext context, PairingDone done) {
    return [
      _title(context, 'Celular conectado'),
      const SizedBox(height: CsSpace.s4),
      _detail(
        context,
        done.phone.isEmpty
            ? 'Desde ahora las solicitudes llegan a tu celular.'
            : 'Desde ahora las solicitudes llegan a '
                  '«${escapeUntrusted(done.phone)}».',
        key: const ValueKey('pair-done'),
      ),
      const SizedBox(height: CsSpace.s12),
      FilledButton(
        key: const ValueKey('pair-close'),
        onPressed: controller.cancelPairing,
        child: const Text('Listo'),
      ),
    ];
  }

  List<Widget> _failed(BuildContext context, PairingFailed failed) {
    return [
      _title(context, 'No se pudo emparejar'),
      const SizedBox(height: CsSpace.s4),
      Text(
        pairingErrorMessage(failed.reason),
        key: const ValueKey('pair-error'),
        style: CsType.secondary.copyWith(color: CsColors.of(context).bad),
      ),
      const SizedBox(height: CsSpace.s12),
      FilledButton(
        key: const ValueKey('pair-retry'),
        onPressed: _start,
        child: const Text('Intentar de nuevo'),
      ),
      const SizedBox(height: CsSpace.s4),
      TextButton(
        key: const ValueKey('pair-cancel'),
        onPressed: controller.cancelPairing,
        child: const Text('Cerrar'),
      ),
    ];
  }
}

String pairingErrorMessage(String reason) {
  return switch (reason) {
    'pair_busy' => 'Ya hay otro emparejamiento en curso en este PC.',
    'paired' => 'Este PC ya está emparejado con un celular.',
    'keyring' =>
      'El llavero del sistema no está disponible. Desbloquéalo e intenta de '
          'nuevo.',
    'network' => 'No se pudo conectar con el servidor. Revisa tu conexión.',
    'worker_busy' =>
      'El servidor está recibiendo demasiados emparejamientos. Intenta en unos '
          'minutos.',
    'expired' => 'El código venció antes de terminar.',
    'verification' =>
      'La respuesta del celular no pasó la verificación. No se guardó nada.',
    'denied' => 'El código no coincidió. No se guardó nada.',
    'offline' => 'Se perdió la conexión con el agente.',
    _ => 'Ocurrió un problema inesperado. No se guardó nada.',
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
      label: 'Código QR para emparejar el celular',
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

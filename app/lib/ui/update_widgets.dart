import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../services/update_service.dart';
import '../state/update_controller.dart';
import 'common.dart';
import 'theme.dart';

String _problemText(AppLocalizations l10n, UpdateProblem? problem) =>
    switch (problem) {
      UpdateProblem.network => l10n.updateErrorNetwork,
      UpdateProblem.invalid => l10n.updateErrorInvalid,
      UpdateProblem.storage => l10n.updateErrorStorage,
      UpdateProblem.permission => l10n.updatePermissionMessage,
      UpdateProblem.other || null => l10n.updateErrorOther,
    };

/// Botón de la fila: qué dice, qué hace y de qué tipo es.
class _UpdateAction {
  const _UpdateAction({
    required this.key,
    required this.label,
    required this.onPressed,
    this.filled = true,
    this.busy = false,
  });

  final Key key;
  final String label;
  final VoidCallback? onPressed;

  /// Relleno para lo que avanza; contorno para «Buscar».
  final bool filled;

  /// Mientras busca: deshabilitado y con un indicador en lugar del texto.
  final bool busy;
}

/// Qué muestra la fila de actualización en cada fase.
class _UpdateView {
  const _UpdateView({
    required this.icon,
    required this.title,
    this.subtitle,
    this.isError = false,
    this.action,
    this.progress,
    this.downloading = false,
    this.support,
    this.titleIsHeader = false,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final bool isError;
  final _UpdateAction? action;
  final double? progress;
  final bool downloading;

  /// Texto de apoyo bajo la fila (el permiso largo).
  final String? support;
  final bool titleIsHeader;
}

_UpdateView _viewForUpdate(
  BuildContext context,
  UpdateController updates, {
  bool titleIsHeader = false,
}) {
  final l10n = context.l10n;
  final info = updates.info!;
  final title = l10n.updateBannerTitle(info.version);
  final installed = updates.installedVersion;
  const icon = Icons.system_update;
  _UpdateAction start() => _UpdateAction(
    key: const ValueKey('update-start'),
    label: l10n.updateAction,
    onPressed: () => unawaited(updates.startUpdate()),
  );
  switch (updates.phase) {
    case UpdatePhase.downloading:
      final progress = updates.progress;
      return _UpdateView(
        icon: icon,
        title: title,
        subtitle: progress == null
            ? l10n.updateDownloading
            : l10n.updateDownloadingPercent((progress * 100).floor()),
        downloading: true,
        progress: progress,
        titleIsHeader: titleIsHeader,
      );
    case UpdatePhase.needsPermission:
      return _UpdateView(
        icon: icon,
        title: title,
        subtitle: l10n.updatePermissionShort,
        support: l10n.updatePermissionMessage,
        titleIsHeader: titleIsHeader,
        action: _UpdateAction(
          key: const ValueKey('update-open-settings'),
          label: l10n.updateOpenSettings,
          onPressed: () => unawaited(updates.openInstallSettings()),
        ),
      );
    case UpdatePhase.ready:
      return _UpdateView(
        icon: icon,
        title: title,
        subtitle: l10n.updateReadyMessage,
        titleIsHeader: titleIsHeader,
        action: _UpdateAction(
          key: const ValueKey('update-install'),
          label: l10n.updateInstall,
          onPressed: () => unawaited(updates.install()),
        ),
      );
    case UpdatePhase.failed:
      return _UpdateView(
        icon: icon,
        title: title,
        subtitle: _problemText(l10n, updates.problem),
        isError: true,
        titleIsHeader: titleIsHeader,
        action: start(),
      );
    case UpdatePhase.available:
    case UpdatePhase.installerOpened:
    case UpdatePhase.idle:
      return _UpdateView(
        icon: icon,
        title: title,
        subtitle: installed == null ? null : l10n.updateInstalledIs(installed),
        titleIsHeader: titleIsHeader,
        action: start(),
      );
  }
}

/// Fila común del aviso y de ajustes: ícono, texto y el botón a la derecha.
/// Con texto grande el botón baja a su línea para no aplastar el título.
class _UpdateRow extends StatelessWidget {
  const _UpdateRow({required this.view, this.trailing});

  final _UpdateView view;

  /// Cuarta columna (la X del aviso).
  final Widget? trailing;

  Widget _button(BuildContext context, _UpdateAction action) {
    final shape = ButtonStyle(
      minimumSize: const WidgetStatePropertyAll(Size(0, 40)),
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: 20, vertical: 8),
      ),
      textStyle: const WidgetStatePropertyAll(CsType.button),
    );
    final Widget child = action.busy
        ? Semantics(
            label: context.l10n.updateChecking,
            liveRegion: true,
            child: const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          )
        : Text(action.label);
    final onPressed = action.busy ? null : action.onPressed;
    return action.filled
        ? FilledButton(
            key: action.key,
            style: shape,
            onPressed: onPressed,
            child: child,
          )
        : OutlinedButton(
            key: action.key,
            style: shape,
            onPressed: onPressed,
            child: child,
          );
  }

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final secondary = CsType.secondary.copyWith(color: colors.secondary);
    final large = MediaQuery.textScalerOf(context).scale(14) > 18;
    final action = view.action;
    Widget title = Text(
      view.title,
      style: CsType.rowTitle.copyWith(color: colors.text),
    );
    if (view.titleIsHeader) title = Semantics(header: true, child: title);
    final subtitle = view.subtitle;
    final texts = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        title,
        if (subtitle != null) ...[
          const SizedBox(height: CsSpace.s2),
          Semantics(
            liveRegion: view.downloading || view.isError,
            child: Text(
              subtitle,
              style: view.isError
                  ? secondary.copyWith(color: colors.bad)
                  : secondary,
            ),
          ),
        ],
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: large
              ? CrossAxisAlignment.start
              : CrossAxisAlignment.center,
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: colors.selection,
                shape: BoxShape.circle,
              ),
              alignment: Alignment.center,
              child: ExcludeSemantics(
                child: Icon(view.icon, size: 22, color: colors.primary),
              ),
            ),
            const SizedBox(width: CsSpace.s12),
            Expanded(child: texts),
            if (action != null && !large) ...[
              const SizedBox(width: CsSpace.s12),
              _button(context, action),
            ],
            ?trailing,
          ],
        ),
        if (action != null && large) ...[
          const SizedBox(height: CsSpace.s12),
          Align(
            alignment: Alignment.centerRight,
            child: _button(context, action),
          ),
        ],
        if (view.downloading) ...[
          const SizedBox(height: CsSpace.s12),
          LinearProgressIndicator(
            value: view.progress,
            minHeight: 6,
            borderRadius: BorderRadius.circular(3),
          ),
        ],
        if (view.support != null) ...[
          const SizedBox(height: CsSpace.s8),
          Semantics(
            liveRegion: true,
            child: Text(view.support!, style: secondary),
          ),
        ],
      ],
    );
  }
}

/// Aviso de la pantalla principal: la fila de actualización y la X para
/// cerrarlo. No ocupa nada si no hay versión nueva o si la persona lo cerró
/// para esa versión.
class UpdateBanner extends StatelessWidget {
  const UpdateBanner({super.key, required this.updates});

  final UpdateController updates;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: updates,
      builder: (context, _) {
        if (!updates.bannerVisible) return const SizedBox.shrink();
        final l10n = context.l10n;
        final closable = updates.phase != UpdatePhase.downloading;
        return Padding(
          key: const ValueKey('update-banner'),
          padding: const EdgeInsets.only(bottom: CsSpace.s12),
          child: CsCard(
            padding: const EdgeInsets.all(CsSpace.cardPadding),
            child: _UpdateRow(
              view: _viewForUpdate(context, updates),
              trailing: closable
                  ? CsIconButton(
                      key: const ValueKey('update-dismiss'),
                      icon: Icons.close,
                      label: l10n.updateDismiss,
                      visualDensity: VisualDensity.compact,
                      onPressed: () => unawaited(updates.dismiss()),
                    )
                  : null,
            ),
          ),
        );
      },
    );
  }
}

/// Sección de ajustes: la versión instalada y «Buscar», o la actualización
/// disponible en la misma fila.
class UpdateSettingsSection extends StatefulWidget {
  const UpdateSettingsSection({super.key, required this.updates});

  final UpdateController updates;

  @override
  State<UpdateSettingsSection> createState() => _UpdateSettingsSectionState();
}

class _UpdateSettingsSectionState extends State<UpdateSettingsSection> {
  UpdateCheckStatus? _last;

  Future<void> _check() async {
    final status = await widget.updates.checkNow();
    if (!mounted) return;
    setState(() => _last = status);
  }

  _UpdateView _idleView(BuildContext context, UpdateController updates) {
    final l10n = context.l10n;
    final version = updates.installedVersion;
    final (String subtitle, bool isError) = switch (_last) {
      UpdateCheckStatus.upToDate => (l10n.updateUpToDate, false),
      UpdateCheckStatus.failed => (l10n.updateCheckFailed, true),
      _ => (l10n.updateCheckHint, false),
    };
    return _UpdateView(
      icon: Icons.verified_outlined,
      title: version == null
          ? 'Countersign'
          : l10n.updateSettingsAppTitle(version),
      subtitle: subtitle,
      isError: isError,
      titleIsHeader: true,
      action: _UpdateAction(
        key: const ValueKey('update-check'),
        label: l10n.updateCheckShort,
        filled: false,
        busy: updates.checking,
        onPressed: () => unawaited(_check()),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final updates = widget.updates;
    return ListenableBuilder(
      listenable: updates,
      builder: (context, _) {
        final view = updates.hasUpdate
            ? _viewForUpdate(context, updates, titleIsHeader: true)
            : _idleView(context, updates);
        return KeyedSubtree(
          key: const ValueKey('update-settings'),
          child: CsCard(
            padding: const EdgeInsets.all(CsSpace.cardPadding),
            child: _UpdateRow(view: view),
          ),
        );
      },
    );
  }
}

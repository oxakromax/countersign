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

/// Cuerpo común del aviso y de la sección de ajustes: qué pasa y el botón que toca.
class _UpdateBody extends StatelessWidget {
  const _UpdateBody({required this.updates});

  final UpdateController updates;

  @override
  Widget build(BuildContext context) {
    final colors = CsColors.of(context);
    final l10n = context.l10n;
    final info = updates.info!;
    final secondary = CsType.secondary.copyWith(color: colors.secondary);
    final Widget status;
    final Widget? action;
    switch (updates.phase) {
      case UpdatePhase.downloading:
        final progress = updates.progress;
        status = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(
              liveRegion: true,
              child: Text(
                progress == null
                    ? l10n.updateDownloading
                    : l10n.updateDownloadingPercent((progress * 100).floor()),
                style: secondary,
              ),
            ),
            const SizedBox(height: CsSpace.s8),
            LinearProgressIndicator(value: progress),
          ],
        );
        action = null;
      case UpdatePhase.needsPermission:
        status = Semantics(
          liveRegion: true,
          child: Text(l10n.updatePermissionMessage, style: secondary),
        );
        action = FilledButton(
          key: const ValueKey('update-open-settings'),
          onPressed: () => unawaited(updates.openInstallSettings()),
          child: Text(l10n.updateOpenSettings),
        );
      case UpdatePhase.ready:
        status = Text(l10n.updateReadyMessage, style: secondary);
        action = FilledButton(
          key: const ValueKey('update-install'),
          onPressed: () => unawaited(updates.install()),
          child: Text(l10n.updateInstall),
        );
      case UpdatePhase.failed:
        status = Semantics(
          liveRegion: true,
          child: Text(
            _problemText(l10n, updates.problem),
            style: secondary.copyWith(color: colors.bad),
          ),
        );
        action = FilledButton(
          key: const ValueKey('update-start'),
          onPressed: () => unawaited(updates.startUpdate()),
          child: Text(l10n.updateAction),
        );
      case UpdatePhase.available:
      case UpdatePhase.installerOpened:
      case UpdatePhase.idle:
        status = const SizedBox.shrink();
        action = FilledButton(
          key: const ValueKey('update-start'),
          onPressed: () => unawaited(updates.startUpdate()),
          child: Text(l10n.updateAction),
        );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.updateBannerTitle(info.version),
          style: CsType.title.copyWith(color: colors.text),
        ),
        if (updates.phase != UpdatePhase.available &&
            updates.phase != UpdatePhase.installerOpened) ...[
          const SizedBox(height: CsSpace.s4),
          status,
        ],
        if (action != null) ...[
          const SizedBox(height: CsSpace.s12),
          Align(alignment: Alignment.centerLeft, child: action),
        ],
      ],
    );
  }
}

/// Aviso de la pantalla principal: una fila con el título y un solo botón.
/// No ocupa nada si no hay versión nueva o si la persona lo cerró para esa
/// versión. El botón relleno queda para «Instalar», que cierra el proceso.
class UpdateBanner extends StatelessWidget {
  const UpdateBanner({super.key, required this.updates});

  final UpdateController updates;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: updates,
      builder: (context, _) {
        if (!updates.bannerVisible) return const SizedBox.shrink();
        final colors = CsColors.of(context);
        final l10n = context.l10n;
        final closable = updates.phase != UpdatePhase.downloading;
        final info = updates.info!;
        final secondary = CsType.secondary.copyWith(color: colors.secondary);
        final Widget? action;
        final Widget? detail;
        switch (updates.phase) {
          case UpdatePhase.downloading:
            final progress = updates.progress;
            action = null;
            detail = Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  liveRegion: true,
                  child: Text(
                    progress == null
                        ? l10n.updateDownloading
                        : l10n.updateDownloadingPercent(
                            (progress * 100).floor(),
                          ),
                    style: secondary,
                  ),
                ),
                const SizedBox(height: CsSpace.s8),
                LinearProgressIndicator(value: progress),
              ],
            );
          case UpdatePhase.needsPermission:
            detail = Semantics(
              liveRegion: true,
              child: Text(l10n.updatePermissionMessage, style: secondary),
            );
            action = TextButton(
              key: const ValueKey('update-open-settings'),
              onPressed: () => unawaited(updates.openInstallSettings()),
              child: Text(l10n.updateOpenSettings),
            );
          case UpdatePhase.ready:
            detail = Text(l10n.updateReadyMessage, style: secondary);
            action = FilledButton(
              key: const ValueKey('update-install'),
              onPressed: () => unawaited(updates.install()),
              child: Text(l10n.updateInstall),
            );
          case UpdatePhase.failed:
            detail = Semantics(
              liveRegion: true,
              child: Text(
                _problemText(l10n, updates.problem),
                style: secondary.copyWith(color: colors.bad),
              ),
            );
            action = TextButton(
              key: const ValueKey('update-start'),
              onPressed: () => unawaited(updates.startUpdate()),
              child: Text(l10n.updateAction),
            );
          case UpdatePhase.available:
          case UpdatePhase.installerOpened:
          case UpdatePhase.idle:
            detail = null;
            action = TextButton(
              key: const ValueKey('update-start'),
              onPressed: () => unawaited(updates.startUpdate()),
              child: Text(l10n.updateAction),
            );
        }
        final title = Row(
          children: [
            Expanded(
              child: Text(
                l10n.updateBannerTitle(info.version),
                style: CsType.sectionTitle.copyWith(color: colors.text),
              ),
            ),
            if (action != null && detail == null) action,
            if (closable)
              CsIconButton(
                key: const ValueKey('update-dismiss'),
                icon: Icons.close,
                label: l10n.updateDismiss,
                onPressed: () => unawaited(updates.dismiss()),
              ),
          ],
        );
        return Padding(
          key: const ValueKey('update-banner'),
          padding: const EdgeInsets.only(bottom: CsSpace.s12),
          child: CsCard(
            padding: const EdgeInsets.fromLTRB(
              CsSpace.cardPadding,
              CsSpace.s4,
              CsSpace.s4,
              CsSpace.s4,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: CsSpace.s12),
                  child: ExcludeSemantics(child: Icon(Icons.system_update)),
                ),
                const SizedBox(width: CsSpace.s12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      title,
                      if (detail != null) ...[
                        detail,
                        if (action != null) ...[
                          const SizedBox(height: CsSpace.s8),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: action,
                          ),
                        ],
                        const SizedBox(height: CsSpace.s8),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Sección de ajustes: versión instalada y «Buscar actualizaciones».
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

  @override
  Widget build(BuildContext context) {
    final updates = widget.updates;
    return ListenableBuilder(
      listenable: updates,
      builder: (context, _) {
        final colors = CsColors.of(context);
        final l10n = context.l10n;
        final secondary = CsType.secondary.copyWith(color: colors.secondary);
        final version = updates.installedVersion;
        final String? note;
        if (updates.hasUpdate) {
          note = null;
        } else {
          note = switch (_last) {
            UpdateCheckStatus.upToDate => l10n.updateUpToDate,
            UpdateCheckStatus.failed => l10n.updateCheckFailed,
            _ => null,
          };
        }
        return Column(
          key: const ValueKey('update-settings'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: CsSpace.s16),
            CsCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Semantics(
                    header: true,
                    child: Text(
                      l10n.updateSettingsTitle,
                      style: CsType.title.copyWith(color: colors.text),
                    ),
                  ),
                  if (version != null) ...[
                    const SizedBox(height: CsSpace.s4),
                    Text(
                      l10n.updateInstalledVersion(version),
                      style: secondary,
                    ),
                  ],
                  if (updates.hasUpdate) ...[
                    const SizedBox(height: CsSpace.s12),
                    _UpdateBody(updates: updates),
                  ],
                  if (note != null) ...[
                    const SizedBox(height: CsSpace.s8),
                    Semantics(
                      liveRegion: true,
                      child: Text(note, style: secondary),
                    ),
                  ],
                  const SizedBox(height: CsSpace.s12),
                  OutlinedButton.icon(
                    key: const ValueKey('update-check'),
                    onPressed: updates.checking
                        ? null
                        : () => unawaited(_check()),
                    icon: const Icon(Icons.refresh),
                    label: Text(
                      updates.checking
                          ? l10n.updateChecking
                          : l10n.updateCheckButton,
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

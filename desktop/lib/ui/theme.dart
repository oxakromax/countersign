import 'package:flutter/material.dart';

/// Colores, medidas y tipografía de la app en un solo lugar.
class CsColors extends ThemeExtension<CsColors> {
  const CsColors({
    required this.background,
    required this.surface,
    required this.text,
    required this.secondary,
    required this.line,
    required this.controlBorder,
    required this.primary,
    required this.onPrimary,
    required this.selection,
    required this.warningBackground,
    required this.warningText,
    required this.warningBorder,
    required this.bad,
  });

  final Color background;
  final Color surface;
  final Color text;
  final Color secondary;
  final Color line;
  final Color controlBorder;
  final Color primary;
  final Color onPrimary;
  final Color selection;
  final Color warningBackground;
  final Color warningText;
  final Color warningBorder;
  final Color bad;

  static const CsColors light = CsColors(
    background: Color(0xFFF7F7F5),
    surface: Color(0xFFFFFFFF),
    text: Color(0xFF1B1D22),
    secondary: Color(0xFF5A5E68),
    line: Color(0xFFD3D4D1),
    controlBorder: Color(0xFF7B7F88),
    primary: Color(0xFF27407A),
    onPrimary: Color(0xFFFFFFFF),
    selection: Color(0xFFE6EAF4),
    warningBackground: Color(0xFFFDEECB),
    warningText: Color(0xFF5C3D00),
    warningBorder: Color(0xFFA87400),
    bad: Color(0xFF9C2B22),
  );

  static const CsColors dark = CsColors(
    background: Color(0xFF121317),
    surface: Color(0xFF1C1E24),
    text: Color(0xFFECEEF2),
    secondary: Color(0xFFA9ADB8),
    line: Color(0xFF363943),
    controlBorder: Color(0xFF858A96),
    primary: Color(0xFFB3C5F5),
    onPrimary: Color(0xFF13234D),
    selection: Color(0xFF27304A),
    warningBackground: Color(0xFF3D2E0C),
    warningText: Color(0xFFFFDF9A),
    warningBorder: Color(0xFFD09B2C),
    bad: Color(0xFFFFB4A9),
  );

  static CsColors of(BuildContext context) {
    final colors = Theme.of(context).extension<CsColors>();
    if (colors != null) {
      return colors;
    }
    return Theme.of(context).brightness == Brightness.dark ? dark : light;
  }

  @override
  CsColors copyWith({
    Color? background,
    Color? surface,
    Color? text,
    Color? secondary,
    Color? line,
    Color? controlBorder,
    Color? primary,
    Color? onPrimary,
    Color? selection,
    Color? warningBackground,
    Color? warningText,
    Color? warningBorder,
    Color? bad,
  }) {
    return CsColors(
      background: background ?? this.background,
      surface: surface ?? this.surface,
      text: text ?? this.text,
      secondary: secondary ?? this.secondary,
      line: line ?? this.line,
      controlBorder: controlBorder ?? this.controlBorder,
      primary: primary ?? this.primary,
      onPrimary: onPrimary ?? this.onPrimary,
      selection: selection ?? this.selection,
      warningBackground: warningBackground ?? this.warningBackground,
      warningText: warningText ?? this.warningText,
      warningBorder: warningBorder ?? this.warningBorder,
      bad: bad ?? this.bad,
    );
  }

  @override
  CsColors lerp(ThemeExtension<CsColors>? other, double t) {
    if (other is! CsColors) {
      return this;
    }
    return CsColors(
      background: Color.lerp(background, other.background, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      text: Color.lerp(text, other.text, t)!,
      secondary: Color.lerp(secondary, other.secondary, t)!,
      line: Color.lerp(line, other.line, t)!,
      controlBorder: Color.lerp(controlBorder, other.controlBorder, t)!,
      primary: Color.lerp(primary, other.primary, t)!,
      onPrimary: Color.lerp(onPrimary, other.onPrimary, t)!,
      selection: Color.lerp(selection, other.selection, t)!,
      warningBackground: Color.lerp(
        warningBackground,
        other.warningBackground,
        t,
      )!,
      warningText: Color.lerp(warningText, other.warningText, t)!,
      warningBorder: Color.lerp(warningBorder, other.warningBorder, t)!,
      bad: Color.lerp(bad, other.bad, t)!,
    );
  }
}

class CsSpace {
  static const double zero = 0;
  static const double s2 = 2;
  static const double s4 = 4;
  static const double s6 = 6;
  static const double s8 = 8;
  static const double s10 = 10;
  static const double s12 = 12;
  static const double s14 = 14;
  static const double s16 = 16;
  static const double s18 = 18;
  static const double s20 = 20;
  static const double s24 = 24;
  static const double s28 = 28;
  static const double s32 = 32;
  static const double s36 = 36;
  static const double s40 = 40;
  static const double screenPadding = 24;
  static const double cardPadding = 16;
  static const double iconTarget = 48;
  static const double iconSize = 24;

  /// Alto de los botones: medida de escritorio (el celular usa 56).
  static const double buttonHeight = 44;
  static const double fieldMinHeight = 44;
  static const double optionMinHeight = 44;
  static const double rowMinHeight = 64;
  static const double navTarget = 48;
  static const double appBarHeight = 56;

  /// El contenido llena la ventana hasta este ancho; con más, se centra.
  static const double maxBodyWidth = 1040;

  /// Contenido corto y centrado: el PIN de la bóveda, los estados vacíos.
  static const double paneWidth = 520;

  /// Formularios cortos (PIN, crear bóveda, código).
  static const double formWidth = 420;

  /// Diálogos de formulario y de confirmación.
  static const double dialogWidth = 440;

  /// Diálogo de emparejar (QR a la izquierda, pasos a la derecha).
  static const double pairDialogWidth = 560;

  /// Desde este ancho la navegación es un riel lateral y las solicitudes se
  /// ven como lista y detalle; con menos, barra inferior y pantalla completa.
  static const double wideBreakpoint = 840;

  /// Desde este ancho la solicitud se reparte en dos columnas.
  static const double twoColumnBreakpoint = 640;
  static const double masterWidth = 340;
  static const double sideColumnWidth = 320;
  static const double radiusSmall = 4;
  static const double radiusField = 12;
  static const double radiusCard = 16;
  static const double radiusButton = 28;
  static const double border = 1;
  static const double borderSelected = 2;
  static const double sasLetterSpacing = 4;
  static const double divider = 1;
  static const double radioOuter = 20;
  static const double radioInner = 8;
}

class CsType {
  static const String sans = 'Roboto';
  static const String mono = 'RobotoMono';

  static const TextStyle body = TextStyle(
    fontFamily: sans,
    fontSize: 16,
    height: 1.45,
    fontWeight: FontWeight.w400,
  );
  static const TextStyle secondary = TextStyle(
    fontFamily: sans,
    fontSize: 14,
    height: 1.4,
    fontWeight: FontWeight.w400,
  );
  static const TextStyle label = TextStyle(
    fontFamily: sans,
    fontSize: 14,
    height: 1.4,
    fontWeight: FontWeight.w500,
  );

  /// Título de la pantalla o de la sección, en la barra superior.
  static const TextStyle screenTitle = TextStyle(
    fontFamily: sans,
    fontSize: 22,
    height: 1.3,
    fontWeight: FontWeight.w600,
  );

  /// Encabezado de una tarjeta o de un diálogo.
  static const TextStyle cardHeading = TextStyle(
    fontFamily: sans,
    fontSize: 18,
    height: 1.3,
    fontWeight: FontWeight.w600,
  );

  /// Título de una fila de lista.
  static const TextStyle rowTitle = TextStyle(
    fontFamily: sans,
    fontSize: 16,
    height: 1.35,
    fontWeight: FontWeight.w600,
  );

  /// Encabezado de una sección dentro de una pantalla.
  static const TextStyle sectionTitle = TextStyle(
    fontFamily: sans,
    fontSize: 14,
    height: 1.4,
    fontWeight: FontWeight.w600,
  );

  /// El motivo de una solicitud.
  static const TextStyle reason = TextStyle(
    fontFamily: sans,
    fontSize: 22,
    height: 1.25,
    fontWeight: FontWeight.w600,
  );

  /// Cuenta regresiva: cifras del mismo ancho para que no baile al contar.
  static const TextStyle countdown = TextStyle(
    fontFamily: sans,
    fontSize: 14,
    height: 1.4,
    fontWeight: FontWeight.w500,
    fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
  );

  /// [countdown] con el color que toca: en el último minuto va en rojo y más
  /// grueso.
  static TextStyle countdownFor(CsColors colors, int remainingSeconds) {
    final urgent = remainingSeconds < 60;
    return countdown.copyWith(
      color: urgent ? colors.bad : colors.secondary,
      fontWeight: urgent ? FontWeight.w700 : FontWeight.w500,
    );
  }

  static const TextStyle button = TextStyle(
    fontFamily: sans,
    fontSize: 16,
    height: 1.2,
    fontWeight: FontWeight.w500,
  );
  static const TextStyle monoBody = TextStyle(
    fontFamily: mono,
    fontSize: 15,
    height: 1.4,
    fontWeight: FontWeight.w400,
  );
  static const TextStyle monoBold = TextStyle(
    fontFamily: mono,
    fontSize: 16,
    height: 1.4,
    fontWeight: FontWeight.w600,
  );
  static const TextStyle monoSmall = TextStyle(
    fontFamily: mono,
    fontSize: 13,
    height: 1.4,
    fontWeight: FontWeight.w400,
  );
  static const TextStyle monoFooter = TextStyle(
    fontFamily: mono,
    fontSize: 14,
    height: 1.4,
    fontWeight: FontWeight.w400,
  );
  static const TextStyle sas = TextStyle(
    fontFamily: mono,
    fontSize: 44,
    height: 1.2,
    fontWeight: FontWeight.w600,
    letterSpacing: CsSpace.sasLetterSpacing,
  );
}

ThemeData buildCsTheme(Brightness brightness) {
  final colors = brightness == Brightness.dark ? CsColors.dark : CsColors.light;
  final scheme =
      ColorScheme.fromSeed(
        seedColor: colors.primary,
        brightness: brightness,
        primary: colors.primary,
        onPrimary: colors.onPrimary,
        secondary: colors.primary,
        onSecondary: colors.onPrimary,
        error: colors.bad,
        onError: brightness == Brightness.dark
            ? const Color(0xFF1B1D22)
            : const Color(0xFFFFFFFF),
        surface: colors.surface,
        onSurface: colors.text,
        outline: colors.controlBorder,
        outlineVariant: colors.line,
      ).copyWith(
        surfaceContainerHighest: colors.selection,
        surfaceContainer: colors.surface,
        surfaceContainerLow: colors.surface,
        surfaceTint: Colors.transparent,
      );
  final textTheme = TextTheme(
    bodyLarge: CsType.body.copyWith(color: colors.text),
    bodyMedium: CsType.secondary.copyWith(color: colors.secondary),
    bodySmall: CsType.secondary.copyWith(color: colors.secondary),
    labelLarge: CsType.label.copyWith(color: colors.text),
    labelMedium: CsType.label.copyWith(color: colors.secondary),
    titleLarge: CsType.screenTitle.copyWith(color: colors.text),
    titleMedium: CsType.label.copyWith(color: colors.text, fontSize: 16),
    headlineMedium: CsType.reason.copyWith(color: colors.text),
  );
  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    fontFamily: CsType.sans,
    scaffoldBackgroundColor: colors.background,
    canvasColor: colors.background,
    colorScheme: scheme,
    extensions: <ThemeExtension<dynamic>>[colors],
    textTheme: textTheme,
    dividerColor: colors.line,
    splashFactory: NoSplash.splashFactory,
    highlightColor: Colors.transparent,
    appBarTheme: AppBarTheme(
      backgroundColor: colors.background,
      foregroundColor: colors.text,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      toolbarHeight: CsSpace.appBarHeight,
      titleSpacing: CsSpace.s24,
      titleTextStyle: CsType.screenTitle.copyWith(color: colors.text),
      iconTheme: IconThemeData(color: colors.text, size: CsSpace.iconSize),
    ),
    iconTheme: IconThemeData(color: colors.text, size: CsSpace.iconSize),
    focusColor: colors.selection,
    dividerTheme: DividerThemeData(
      color: colors.line,
      thickness: CsSpace.divider,
      space: CsSpace.divider,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: colors.surface,
      contentPadding: const EdgeInsets.symmetric(
        horizontal: CsSpace.s14,
        vertical: CsSpace.s12,
      ),
      labelStyle: CsType.secondary.copyWith(color: colors.secondary),
      helperStyle: CsType.secondary.copyWith(color: colors.secondary),
      helperMaxLines: 4,
      errorStyle: CsType.secondary.copyWith(color: colors.bad),
      errorMaxLines: 4,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(CsSpace.radiusField),
        borderSide: BorderSide(color: colors.controlBorder),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(CsSpace.radiusField),
        borderSide: BorderSide(color: colors.controlBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(CsSpace.radiusField),
        borderSide: BorderSide(
          color: colors.primary,
          width: CsSpace.borderSelected,
        ),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(CsSpace.radiusField),
        borderSide: BorderSide(color: colors.bad),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll(
          Size(CsSpace.iconTarget, CsSpace.buttonHeight),
        ),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: CsSpace.s20, vertical: CsSpace.s10),
        ),
        shape: const WidgetStatePropertyAll(StadiumBorder()),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return colors.selection;
          }
          return colors.primary;
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return colors.secondary;
          }
          return colors.onPrimary;
        }),
        overlayColor: const WidgetStatePropertyAll(Colors.transparent),
        // El relleno ya es del color primario: el aro de foco va en el color
        // del texto para que se vea sobre él.
        side: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return BorderSide.none;
          }
          if (states.contains(WidgetState.focused)) {
            return BorderSide(
              color: colors.text,
              width: CsSpace.borderSelected,
            );
          }
          return BorderSide(color: colors.primary);
        }),
        textStyle: const WidgetStatePropertyAll(CsType.button),
        elevation: const WidgetStatePropertyAll(0),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll(
          Size(CsSpace.iconTarget, CsSpace.buttonHeight),
        ),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: CsSpace.s20, vertical: CsSpace.s10),
        ),
        shape: const WidgetStatePropertyAll(StadiumBorder()),
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return colors.selection.withValues(alpha: 0.5);
          }
          return Colors.transparent;
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return colors.secondary;
          }
          return colors.text;
        }),
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused) ||
              states.contains(WidgetState.hovered)) {
            return colors.selection.withValues(alpha: 0.6);
          }
          return Colors.transparent;
        }),
        side: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return BorderSide.none;
          }
          if (states.contains(WidgetState.focused)) {
            return BorderSide(
              color: colors.primary,
              width: CsSpace.borderSelected,
            );
          }
          return BorderSide(color: colors.controlBorder);
        }),
        textStyle: const WidgetStatePropertyAll(CsType.button),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll(
          Size(CsSpace.iconTarget, CsSpace.buttonHeight),
        ),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: CsSpace.s16, vertical: CsSpace.s10),
        ),
        shape: const WidgetStatePropertyAll(StadiumBorder()),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return colors.secondary.withValues(alpha: 0.6);
          }
          return colors.primary;
        }),
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused) ||
              states.contains(WidgetState.hovered)) {
            return colors.selection.withValues(alpha: 0.6);
          }
          return Colors.transparent;
        }),
        side: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return BorderSide(
              color: colors.primary,
              width: CsSpace.borderSelected,
            );
          }
          return BorderSide.none;
        }),
        textStyle: const WidgetStatePropertyAll(CsType.button),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll(Size(40, 40)),
        padding: const WidgetStatePropertyAll(EdgeInsets.all(CsSpace.s8)),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused) ||
              states.contains(WidgetState.hovered)) {
            return colors.selection;
          }
          return Colors.transparent;
        }),
        side: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return BorderSide(
              color: colors.primary,
              width: CsSpace.borderSelected,
            );
          }
          return BorderSide.none;
        }),
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        visualDensity: VisualDensity.compact,
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return colors.selection;
          }
          return Colors.transparent;
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return colors.secondary.withValues(alpha: 0.6);
          }
          return colors.text;
        }),
        iconColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return colors.secondary.withValues(alpha: 0.6);
          }
          return states.contains(WidgetState.selected)
              ? colors.primary
              : colors.secondary;
        }),
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused) ||
              states.contains(WidgetState.hovered)) {
            return colors.selection.withValues(alpha: 0.6);
          }
          return Colors.transparent;
        }),
        side: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.focused)) {
            return BorderSide(
              color: colors.primary,
              width: CsSpace.borderSelected,
            );
          }
          return BorderSide(color: colors.controlBorder);
        }),
        textStyle: const WidgetStatePropertyAll(CsType.label),
      ),
    ),
    checkboxTheme: CheckboxThemeData(
      fillColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return colors.primary;
        }
        return Colors.transparent;
      }),
      checkColor: WidgetStatePropertyAll(colors.onPrimary),
      overlayColor: WidgetStatePropertyAll(colors.selection),
      side: WidgetStateBorderSide.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return BorderSide(color: colors.primary, width: 2);
        }
        return BorderSide(color: colors.controlBorder, width: 2);
      }),
      visualDensity: VisualDensity.compact,
    ),
    navigationBarTheme: NavigationBarThemeData(
      height: 68,
      backgroundColor: colors.surface,
      surfaceTintColor: Colors.transparent,
      indicatorColor: colors.selection,
      indicatorShape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(CsSpace.radiusCard),
      ),
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return CsType.secondary.copyWith(
          color: selected ? colors.text : colors.secondary,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          fontSize: 13,
        );
      }),
      iconTheme: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return IconThemeData(
          color: selected ? colors.text : colors.secondary,
          size: CsSpace.iconSize,
        );
      }),
    ),
    navigationRailTheme: NavigationRailThemeData(
      backgroundColor: colors.surface,
      indicatorColor: colors.selection,
      indicatorShape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(CsSpace.radiusCard),
      ),
      labelType: NavigationRailLabelType.all,
      minWidth: 88,
      selectedLabelTextStyle: CsType.secondary.copyWith(
        color: colors.text,
        fontWeight: FontWeight.w600,
        fontSize: 13,
      ),
      unselectedLabelTextStyle: CsType.secondary.copyWith(
        color: colors.secondary,
        fontSize: 13,
      ),
      selectedIconTheme: IconThemeData(
        color: colors.text,
        size: CsSpace.iconSize,
      ),
      unselectedIconTheme: IconThemeData(
        color: colors.secondary,
        size: CsSpace.iconSize,
      ),
    ),
    badgeTheme: BadgeThemeData(
      backgroundColor: colors.primary,
      textColor: colors.onPrimary,
      textStyle: CsType.label.copyWith(fontSize: 11),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: colors.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(CsSpace.radiusField),
        side: BorderSide(color: colors.line),
      ),
      textStyle: CsType.body.copyWith(color: colors.text),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: colors.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(CsSpace.radiusCard),
      ),
      titleTextStyle: CsType.cardHeading.copyWith(color: colors.text),
      contentTextStyle: CsType.secondary.copyWith(
        color: colors.text,
        fontSize: 15,
      ),
      insetPadding: const EdgeInsets.symmetric(
        horizontal: CsSpace.s24,
        vertical: CsSpace.s24,
      ),
      actionsPadding: const EdgeInsets.fromLTRB(
        CsSpace.s24,
        CsSpace.zero,
        CsSpace.s24,
        CsSpace.s20,
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: colors.text,
      contentTextStyle: CsType.body.copyWith(color: colors.background),
      behavior: SnackBarBehavior.floating,
      width: CsSpace.formWidth,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(CsSpace.radiusField),
      ),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: colors.primary),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return colors.onPrimary;
        }
        return colors.controlBorder;
      }),
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return colors.primary;
        }
        return colors.surface;
      }),
      trackOutlineColor: WidgetStatePropertyAll(colors.controlBorder),
    ),
    radioTheme: RadioThemeData(
      fillColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return colors.primary;
        }
        return colors.controlBorder;
      }),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: colors.text,
        borderRadius: BorderRadius.circular(CsSpace.radiusSmall),
      ),
      textStyle: CsType.secondary.copyWith(color: colors.background),
    ),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: colors.primary,
      selectionColor: colors.selection,
      selectionHandleColor: colors.primary,
    ),
  );
}

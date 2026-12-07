import 'package:flutter/material.dart';

/// Palet & primitif gaya ZAgents (v1.54.1) untuk OAgents — semua layar
/// memakai konstanta ini supaya palet lama (tembok #1A2330 / terracotta
/// #D4875A) tidak pernah muncul kembali.
///
/// Struktur warna:
///  - dark:  bg #0D0E12 · surface kartu #161821 · surfaceAlt input/bubble
///           asisten #1F2230 · border #2A2D3A · muted #9AA0B4;
///  - light: bg #F4F5FA · surface #FFFFFF · surfaceAlt #ECEEF6 · border
///           #D9DCE8 · muted #666D85 (aksen sama di kedua tema);
///  - aksen: primary #5B7CFA (seed ColorScheme), secondary #8A5BFA —
///           brand gradient topLeft→bottomRight dipakai konsisten di
///           bubble user, tombol kirim, badge aktif, header drawer.
abstract final class ZPalette {
  // Aksen (sama di kedua tema).
  static const Color primary = Color(0xFF5B7CFA);
  static const Color secondary = Color(0xFF8A5BFA);

  /// Semantik: success / danger(stop) / error-teks-tool / warning.
  static const Color success = Color(0xFF4ADE80);
  static const Color danger = Color(0xFFE5484D);
  static const Color toolError = Color(0xFFF87171);
  static const Color warning = Color(0xFFF59E0B);
  static const Color warningAlt = Color(0xFFFFB020);

  /// Dark.
  static const Color darkBg = Color(0xFF0D0E12);
  static const Color darkSurface = Color(0xFF161821);
  static const Color darkSurfaceAlt = Color(0xFF1F2230);
  static const Color darkBorder = Color(0xFF2A2D3A);
  static const Color darkMuted = Color(0xFF9AA0B4);

  /// Light.
  static const Color lightBg = Color(0xFFF4F5FA);
  static const Color lightSurface = Color(0xFFFFFFFF);
  static const Color lightSurfaceAlt = Color(0xFFECEEF6);
  static const Color lightBorder = Color(0xFFD9DCE8);
  static const Color lightMuted = Color(0xFF666D85);

  /// Brand gradient #5B7CFA → #8A5BFA, topLeft → bottomRight — dipakai
  /// konsisten: bubble user, tombol kirim, badge aktif, header drawer,
  /// BrandMark, FAB.
  static const LinearGradient brandGradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [primary, secondary],
  );

  /// Radius standar kartu flat bordered: 12-16.
  static const double cardRadius = 16;
  static const double smallRadius = 12;
}

/// BrandMark ZAgents: kotak gradient radius ±30% berisi huruf "O".
/// Ukuran default 28 (AppBar); ganti [size] untuk empty state (64).
class BrandMark extends StatelessWidget {
  const BrandMark({super.key, this.size = 28});

  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        gradient: ZPalette.brandGradient,
        borderRadius: BorderRadius.circular(size * 0.3),
      ),
      alignment: Alignment.center,
      child: Text(
        'O',
        style: TextStyle(
          color: Colors.white,
          fontSize: size * 0.62,
          fontWeight: FontWeight.w800,
          height: 1,
        ),
      ),
    );
  }
}

/// Tema gelap ZAgents: seed ColorScheme dari primary #5B7CFA, scaffold
/// #0D0E12, surface kartu #161821 — aksen identik di kedua tema.
ThemeData buildZAgentsTheme() {
  final scheme = ColorScheme.fromSeed(
    seedColor: ZPalette.primary,
    brightness: Brightness.dark,
    primary: ZPalette.primary,
    secondary: ZPalette.secondary,
    surface: ZPalette.darkSurface,
    error: ZPalette.danger,
  );
  return ThemeData(
    brightness: Brightness.dark,
    useMaterial3: true,
    colorScheme: scheme.copyWith(surfaceContainerLowest: ZPalette.darkBg),
    scaffoldBackgroundColor: ZPalette.darkBg,
    appBarTheme: const AppBarTheme(
      backgroundColor: Colors.transparent,
      foregroundColor: Colors.white,
      elevation: 0,
      centerTitle: false,
    ),
    cardTheme: const CardTheme(
      elevation: 0,
      color: ZPalette.darkSurface,
    ),
    dividerTheme: const DividerThemeData(
      color: ZPalette.darkBorder,
      thickness: 1,
      space: 1,
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: ZPalette.darkBg,
      indicatorColor: ZPalette.primary.withOpacity(0.15),
      height: 64,
      iconTheme: WidgetStateProperty.resolveWith((states) {
        return IconThemeData(
          size: 24,
          color: states.contains(WidgetState.selected)
              ? ZPalette.primary
              : ZPalette.darkMuted,
        );
      }),
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        return TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: states.contains(WidgetState.selected)
              ? ZPalette.primary
              : ZPalette.darkMuted,
        );
      }),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: ZPalette.primary,
        foregroundColor: Colors.white,
      ),
    ),
    progressIndicatorTheme: const ProgressIndicatorThemeData(
      color: ZPalette.primary,
    ),
    dividerColor: ZPalette.darkBorder,
  );
}

// Gold + black premium theme, matching the Android app.
// Theme colours (Android Theme.kt): gold, red, blue, jade, thingyan.
// Light background is pure white (Android v1.4.7 rule).

import 'package:material_ui/material_ui.dart';

class AccentPalette {
  final String id;
  final String nameMy;
  final String nameEn;
  final Color accent;
  final Color onAccent;
  const AccentPalette({
    required this.id,
    required this.nameMy,
    required this.nameEn,
    required this.accent,
    required this.onAccent,
  });
}

const List<AccentPalette> kAccents = [
  AccentPalette(
      id: 'gold',
      nameMy: 'ရွှေ',
      nameEn: 'Gold',
      accent: Color(0xFFD9A92C),
      onAccent: Color(0xFF0A0A0A)),
  AccentPalette(
      id: 'red',
      nameMy: 'အနီ',
      nameEn: 'Red',
      accent: Color(0xFFE0115F),
      onAccent: Color(0xFFFFFFFF)),
  AccentPalette(
      id: 'blue',
      nameMy: 'အပြာ',
      nameEn: 'Blue',
      accent: Color(0xFF42A5F5),
      onAccent: Color(0xFF0A0A0A)),
  AccentPalette(
      id: 'jade',
      nameMy: 'ကျောက်',
      nameEn: 'Jade',
      accent: Color(0xFF2ECC71),
      onAccent: Color(0xFF0A0A0A)),
  AccentPalette(
      id: 'thingyan',
      nameMy: 'သင်္ကြန်',
      nameEn: 'Thingyan',
      accent: Color(0xFF4DD0E1),
      onAccent: Color(0xFF0A0A0A)),
];

AccentPalette accentById(String id) =>
    kAccents.firstWhere((a) => a.id == id, orElse: () => kAccents[0]);

ThemeData buildTheme(String themeMode, String accentId) {
  final accent = accentById(accentId);
  final dark = themeMode == 'dark' ||
      (themeMode == 'system' &&
          WidgetsBinding.instance.platformDispatcher.platformBrightness ==
              Brightness.dark);
  if (dark) {
    return ThemeData(
      brightness: Brightness.dark,
      scaffoldBackgroundColor: const Color(0xFF0B0B0D),
      colorScheme: ColorScheme.dark(
        primary: accent.accent,
        onPrimary: accent.onAccent,
        secondary: accent.accent,
        surface: const Color(0xFF17171B),
      ),
      cardColor: const Color(0xFF17171B),
      dividerColor: const Color(0xFF2A2A30),
      appBarTheme: const AppBarTheme(
        backgroundColor: Color(0xFF0B0B0D),
        foregroundColor: Colors.white,
        elevation: 0,
      ),
      bottomNavigationBarTheme: BottomNavigationBarThemeData(
        backgroundColor: const Color(0xFF101013),
        selectedItemColor: accent.accent,
        unselectedItemColor: Colors.white54,
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.selected) ? accent.onAccent : Colors.grey),
        trackColor: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.selected) ? accent.accent : Colors.white24),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: accent.accent,
          foregroundColor: accent.onAccent,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 20),
        ),
      ),
      useMaterial3: true,
    );
  }
  return ThemeData(
    brightness: Brightness.light,
    scaffoldBackgroundColor: const Color(0xFFFFFFFF),
    colorScheme: ColorScheme.light(
      primary: accent.accent,
      onPrimary: accent.onAccent,
      secondary: accent.accent,
      surface: const Color(0xFFF5F5F5),
    ),
    cardColor: const Color(0xFFF5F5F5),
    dividerColor: const Color(0xFFE0E0E0),
    appBarTheme: AppBarTheme(
      backgroundColor: const Color(0xFFFFFFFF),
      foregroundColor: Colors.black87,
      elevation: 0,
    ),
    bottomNavigationBarTheme: BottomNavigationBarThemeData(
      backgroundColor: const Color(0xFFFFFFFF),
      selectedItemColor: accent.accent,
      unselectedItemColor: Colors.black45,
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((s) =>
          s.contains(WidgetState.selected) ? accent.onAccent : Colors.grey),
      trackColor: WidgetStateProperty.resolveWith((s) =>
          s.contains(WidgetState.selected) ? accent.accent : Colors.black26),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        backgroundColor: accent.accent,
        foregroundColor: accent.onAccent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 20),
      ),
    ),
    useMaterial3: true,
  );
}

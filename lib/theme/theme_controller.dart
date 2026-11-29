import 'package:flutter/material.dart';

import '../core/services/settings_store.dart';

class ThemeController extends ChangeNotifier {
  ThemeController._();
  static final ThemeController instance = ThemeController._();

  String appearance = 'light';

  bool get isDark {
    switch (appearance) {
      case 'darkgray':
      case 'darkblue':
      case 'black':
        return true;
      default:
        return false;
    }
  }

  ThemeMode get mode => isDark ? ThemeMode.dark : ThemeMode.light;

  void setAppearance(String key) {
    if (key == appearance) return;
    appearance = key;
    notifyListeners();
    SettingsStore.instance
        .update((s) => s['appearance'] = key)
        .catchError((_) {});
  }

  Future<void> restore() async {
    try {
      final s = await SettingsStore.instance.load();
      appearance = s['appearance']?.toString() ?? 'light';
      notifyListeners();
    } catch (_) {}
  }
}

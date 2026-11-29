import '../../l10n/app_strings.dart';

bool looksLikeEmail(String s) =>
    RegExp(r'^[\w.+-]+@[\w-]+(\.[\w-]+)+$').hasMatch(s.trim());

class PasswordPolicy {
  PasswordPolicy._();

  static const specials = '!@#\$%^&*()_+-=[]{}|;:,.<>?';

  static int kindsOf(String pwd) {
    var hasUpper = false;
    var hasLower = false;
    var hasDigit = false;
    var hasSpecial = false;
    for (final c in pwd.runes) {
      if (c >= 0x41 && c <= 0x5A) {
        hasUpper = true;
      } else if (c >= 0x61 && c <= 0x7A) {
        hasLower = true;
      } else if (c >= 0x30 && c <= 0x39) {
        hasDigit = true;
      } else if (specials.contains(String.fromCharCode(c))) {
        hasSpecial = true;
      }
    }
    var kinds = 0;
    if (hasUpper) kinds++;
    if (hasLower) kinds++;
    if (hasDigit) kinds++;
    if (hasSpecial) kinds++;
    return kinds;
  }

  static String? errorFor(String pwd) {
    if (pwd.length < 8) return AppStrings.t('pwd_short');
    if (kindsOf(pwd) < 3) return AppStrings.t('pwd_weak');
    return null;
  }

  static String get hint => AppStrings.t('new_pwd_hint');
}

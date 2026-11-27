import 'dart:ui';

import 'app_language_catalog.dart';

enum _AppLanguage { simplifiedChinese, traditionalChinese, english }

_AppLanguage _language = _AppLanguage.simplifiedChinese;
final _placeholder = RegExp(r'\{([0-9]+)\}');

void updateAppLanguage(List<Locale>? systemLocales) {
  final locale = systemLocales
      ?.where(
        (locale) => locale.languageCode == 'zh' || locale.languageCode == 'en',
      )
      .firstOrNull;
  if (locale?.languageCode != 'zh') {
    _language = _AppLanguage.english;
    return;
  }
  final traditional =
      locale!.scriptCode == 'Hant' ||
      (locale.scriptCode == null &&
          const {'TW', 'HK', 'MO'}.contains(locale.countryCode));
  _language = traditional
      ? _AppLanguage.traditionalChinese
      : _AppLanguage.simplifiedChinese;
}

String appText(String message, [List<Object?> arguments = const []]) {
  final translated = switch (_language) {
    _AppLanguage.simplifiedChinese => message,
    _AppLanguage.traditionalChinese =>
      traditionalAppMessages[message] ?? message,
    _AppLanguage.english => englishAppMessages[message] ?? message,
  };
  if (arguments.isEmpty) return translated;
  return translated.replaceAllMapped(_placeholder, (match) {
    final index = int.parse(match[1]!);
    return index < arguments.length ? '${arguments[index]}' : match[0]!;
  });
}

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

Future<String?> loadBundledAppVersion() async {
  try {
    final metadata = await rootBundle.loadString('pubspec.yaml');
    return RegExp(
      r'^version:[ \t]*([^\s#]+)',
      multiLine: true,
    ).firstMatch(metadata)?.group(1);
  } on FlutterError {
    return null;
  }
}

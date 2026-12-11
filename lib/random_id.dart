import 'dart:math';

String randomHexId({int byteCount = 16}) {
  final random = Random.secure();
  return List.generate(
    byteCount,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

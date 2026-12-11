import 'dart:convert';
import 'dart:typed_data';

Future<String> readBoundedUtf8(
  Stream<List<int>> source, {
  required int maxBytes,
  required Duration timeout,
  required Exception Function() limitError,
}) async {
  final bytes = BytesBuilder();
  await for (final chunk in source.timeout(timeout)) {
    if (chunk.length > maxBytes - bytes.length) throw limitError();
    bytes.add(chunk);
  }
  return utf8.decode(bytes.takeBytes());
}

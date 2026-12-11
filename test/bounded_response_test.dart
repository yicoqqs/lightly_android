import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/bounded_response.dart';

void main() {
  test('joins UTF-8 chunks at the exact byte limit', () async {
    final bytes = utf8.encode('轻');
    final source = Stream.fromIterable([bytes.sublist(0, 1), bytes.sublist(1)]);
    expect(
      await readBoundedUtf8(
        source,
        maxBytes: bytes.length,
        timeout: const Duration(seconds: 1),
        limitError: () => const FormatException('Too large'),
      ),
      '轻',
    );
  });

  test('rejects the chunk that exceeds the byte limit', () async {
    final source = Stream.fromIterable([
      [65, 66],
      [67],
    ]);
    const error = FormatException('Over limit');
    await expectLater(
      readBoundedUtf8(
        source,
        maxBytes: 2,
        timeout: const Duration(seconds: 1),
        limitError: () => error,
      ),
      throwsA(same(error)),
    );
  });

  test('times out while waiting for response data', () async {
    final source = StreamController<List<int>>();
    addTearDown(source.close);
    await expectLater(
      readBoundedUtf8(
        source.stream,
        maxBytes: 2,
        timeout: Duration.zero,
        limitError: () => const FormatException('Over limit'),
      ),
      throwsA(isA<TimeoutException>()),
    );
  });
}

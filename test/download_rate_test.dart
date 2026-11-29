import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/download_rate.dart';

void main() {
  test('smooths short bursts and falls to zero when the transfer stalls', () {
    final rate = DownloadRate();
    const megabyte = 1000000;
    expect(rate.sample(0, Duration.zero), 0);
    for (var second = 1; second <= 5; second++) {
      expect(
        rate.sample(second * 5 * megabyte, Duration(seconds: second)),
        5 * megabyte,
      );
    }
    expect(rate.sample(25500000, const Duration(seconds: 6)), 4100000);
    expect(rate.sample(35000000, const Duration(seconds: 7)), 5000000);
    expect(rate.sample(35000000, const Duration(seconds: 12)), 0);
  });

  test('uses elapsed time and discards the sample history on reset', () {
    final rate = DownloadRate();
    expect(rate.sample(0, Duration.zero), 0);
    expect(rate.sample(4000, const Duration(seconds: 2)), 2000);
    expect(rate.sample(12000, const Duration(seconds: 6)), 2000);
    expect(rate.sample(100, const Duration(seconds: 7)), 0);

    rate.reset();
    expect(
      rate.sample(85000, const Duration(seconds: 9), initialRate: 4000),
      4000,
    );
    expect(rate.sample(85000, const Duration(seconds: 14)), 0);
  });
}

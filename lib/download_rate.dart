import 'dart:collection';
import 'dart:math';

/// Measures bytes per second over a five-second window using monotonic time.
class DownloadRate {
  final _samples = Queue<({Duration time, int bytes})>();
  int _rate = 0;

  int get bytesPerSecond => _rate;

  int sample(int bytes, Duration time, {int initialRate = 0}) {
    if (_samples.isNotEmpty &&
        (time < _samples.last.time || bytes < _samples.last.bytes)) {
      reset();
    }
    if (_samples.isEmpty) {
      // The HTTP engine can supply its latest one-second sample at startup.
      _rate = min(bytes, max(0, initialRate));
      if (_rate > 0) {
        _samples.add((
          time: time - const Duration(seconds: 1),
          bytes: bytes - _rate,
        ));
      }
      _samples.add((time: time, bytes: bytes));
      return _rate;
    }
    if (time == _samples.last.time) return _rate;

    _samples.add((time: time, bytes: bytes));
    final cutoff = time - const Duration(seconds: 5);
    while (_samples.length > 1 && _samples.elementAt(1).time <= cutoff) {
      _samples.removeFirst();
    }

    final baseline = _samples.first;
    final start = baseline.time < cutoff ? cutoff : baseline.time;
    var transferred = (bytes - baseline.bytes).toDouble();
    if (start != baseline.time) {
      final next = _samples.elementAt(1);
      final portion =
          (start - baseline.time).inMicroseconds /
          (next.time - baseline.time).inMicroseconds;
      transferred -= (next.bytes - baseline.bytes) * portion;
    }
    _rate =
        (transferred *
                Duration.microsecondsPerSecond /
                (time - start).inMicroseconds)
            .round();
    return _rate;
  }

  void reset() {
    _samples.clear();
    _rate = 0;
  }
}

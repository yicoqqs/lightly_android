import 'app_language.dart';

enum MediaClockFormat { totalMinutes, optionalHours, paddedHours }

String formatMediaClock(Duration duration, MediaClockFormat format) {
  final hours = duration.inHours;
  final minutes = duration.inMinutes;
  final seconds = _twoDigits(duration.inSeconds % 60);
  final clock = '${_twoDigits(minutes % 60)}:$seconds';
  return switch (format) {
    MediaClockFormat.totalMinutes => '$minutes:$seconds',
    MediaClockFormat.optionalHours => hours == 0 ? clock : '$hours:$clock',
    MediaClockFormat.paddedHours => '${_twoDigits(hours)}:$clock',
  };
}

String _twoDigits(int value) => value.toString().padLeft(2, '0');

String formatTransferBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
  if (bytes < 1024 * 1024 * 1024 * 1024) {
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }
  return '${(bytes / 1024 / 1024 / 1024 / 1024).toStringAsFixed(2)} TB';
}

String formatTransferTimeLeft(int seconds) {
  final time = Duration(seconds: seconds);
  if (time.inDays > 0) {
    return appText('{0}天{1}小时', [time.inDays, time.inHours % 24]);
  }
  if (time.inHours > 0) {
    return appText('{0}小时{1}分', [time.inHours, time.inMinutes % 60]);
  }
  if (time.inMinutes > 0) {
    return appText('{0}分{1}秒', [time.inMinutes, time.inSeconds % 60]);
  }
  return appText('{0}秒', [time.inSeconds]);
}

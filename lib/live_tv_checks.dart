import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'android_storage.dart';
import 'live_tv_playlist.dart';

enum _ProbeResult { playable, missing, decoderBusy, unverified }

class LiveTvCheckBatch {
  LiveTvCheckBatch._(LiveTvPlaylist source, {required bool retry})
    : sourceId = source.sourceId,
      _retry = retry,
      _previous = source.checks,
      _targets = {
        for (final channel in source.channels)
          if (!retry ||
              source.checks[channel.url] == null ||
              source.checks[channel.url] == LiveTvCheck.unverified)
            channel.url,
      };

  final String? sourceId;
  final bool _retry;
  final Map<Uri, LiveTvCheck> _previous;
  final Set<Uri> _targets;
  final _results = <Uri, LiveTvCheck>{};
  final _rechecks = <Uri, _ProbeResult>{};
  bool _finished = false;

  LiveTvCheck? status(Uri url, LiveTvCheck? saved) =>
      _targets.contains(url) ? _results[url] : saved;

  bool isRechecking(Uri url) => _rechecks.containsKey(url);
  bool includes(Uri url) => _targets.contains(url);
}

typedef LiveTvCheckCompletion = ({LiveTvLibrary? library, int removed});

/// Keeps one native probe batch running independently of the live TV route.
class LiveTvChecks extends ChangeNotifier {
  LiveTvChecks({File? file, LiveTvProfile? profile})
    : _file = file,
      _profile = profile;

  final File? _file;
  final LiveTvProfile? _profile;
  LiveTvLibrary? _memory;
  LiveTvCheckBatch? _batch;
  LiveTvCheckCompletion? _completion;
  Future<void>? _work;
  int _generation = 0;
  int _resultHolds = 0;
  bool _localPlayback = false;
  bool _disposed = false;

  bool get running => _batch != null;
  LiveTvCheckBatch? batchFor(String? sourceId) {
    final batch = _batch;
    return batch?.sourceId == sourceId ? batch : null;
  }

  LiveTvCheckCompletion? get completion => _completion;

  LiveTvLibrary read() =>
      _profile?.read() ??
      (_file == null ? _memory ?? LiveTvLibrary() : LiveTvLibrary.read(_file));

  void remember(LiveTvLibrary library) {
    if (_profile == null && _file == null) _memory = library;
  }

  void start(LiveTvLibrary library, {required bool retry}) {
    if (_disposed || running || library.current.channels.isEmpty) return;
    remember(library);
    _completion = null;
    _batch = LiveTvCheckBatch._(library.current, retry: retry);
    notifyListeners();
    _continueProbes();
  }

  // The probes can finish while a screen is using channel indices. Apply
  // changes to the saved list once that screen releases its snapshot.
  void holdResults() => _resultHolds++;

  void releaseResults() {
    _resultHolds--;
    _saveFinishedBatch();
  }

  Future<void> pauseForLocalPlayback() async {
    _localPlayback = true;
    final work = _work;
    if (work == null) return;
    _generation++;
    await _cancelPlatformChecks();
    await work;
  }

  void resumeAfterLocalPlayback() {
    _localPlayback = false;
    _continueProbes();
  }

  void _continueProbes() {
    final batch = _batch;
    if (_disposed ||
        _localPlayback ||
        _work != null ||
        batch == null ||
        batch._finished) {
      return;
    }
    final generation = ++_generation;
    _work = _run(batch, generation).whenComplete(() {
      _work = null;
      if (batch._finished) {
        _saveFinishedBatch();
      } else {
        _continueProbes();
      }
    });
    unawaited(_work);
  }

  Future<void> _run(LiveTvCheckBatch batch, int generation) async {
    bool current() => !_disposed && generation == _generation;

    Future<void> runChecks(
      Iterable<Uri> addresses,
      int limit, {
      _ProbeResult? confirming,
    }) async {
      final pending = addresses.toList();
      final queue = pending.iterator;
      Future<void> worker() async {
        while (current() && queue.moveNext()) {
          final url = queue.current;
          final result = await _probe(
            url,
            quick: !batch._retry && confirming != _ProbeResult.decoderBusy,
          );
          if (!current()) return;
          if (confirming == null &&
              (result == _ProbeResult.missing ||
                  result == _ProbeResult.decoderBusy)) {
            batch._rechecks[url] = result;
          } else {
            batch._rechecks.remove(url);
            batch._results[url] = switch (result) {
              _ProbeResult.playable => LiveTvCheck.playable,
              _ProbeResult.missing when confirming == _ProbeResult.missing =>
                LiveTvCheck.unavailable,
              _ => LiveTvCheck.unverified,
            };
          }
          notifyListeners();
        }
      }

      await Future.wait([
        for (var slot = 0; slot < limit && slot < pending.length; slot++)
          worker(),
      ]);
    }

    await runChecks(
      batch._targets.where(
        (url) =>
            !batch._results.containsKey(url) &&
            !batch._rechecks.containsKey(url),
      ),
      4,
    );
    await runChecks(
      batch._rechecks.keys.where(
        (url) => batch._rechecks[url] == _ProbeResult.missing,
      ),
      4,
      confirming: _ProbeResult.missing,
    );
    await runChecks(
      batch._rechecks.keys.where(
        (url) => batch._rechecks[url] == _ProbeResult.decoderBusy,
      ),
      1,
      confirming: _ProbeResult.decoderBusy,
    );
    if (current()) batch._finished = true;
  }

  void _saveFinishedBatch() {
    final batch = _batch;
    if (_disposed || batch == null || !batch._finished || _resultHolds != 0)
      return;
    _batch = null;
    try {
      final latest = read();
      final sourceIndex = batch.sourceId == null
          ? null
          : latest.sources.indexWhere(
              (source) => source.sourceId == batch.sourceId,
            );
      if (sourceIndex == -1) {
        _completion = (library: latest, removed: 0);
      } else {
        final source = sourceIndex == null
            ? latest.manual
            : latest.sources[sourceIndex];
        final newChecks = {
          for (final channel in source.channels)
            if (batch._results[channel.url] case final result?
                when source.checks[channel.url] == batch._previous[channel.url])
              channel.url: result,
        };
        final invalid = {
          for (final (index, channel) in source.channels.indexed)
            if (newChecks[channel.url] == LiveTvCheck.unavailable) index,
        };
        final checked = source.withChecks({...source.checks, ...newChecks});
        final updated = latest
            .selectSource(sourceIndex)
            .updateCurrent(
              invalid.isEmpty ? checked : checked.removeChannels(invalid),
            )
            .selectSource(latest.activeSource);
        if (_profile case final profile?) {
          profile.save(latest, updated);
        } else {
          updated.save(_file);
        }
        remember(updated);
        _completion = (library: updated, removed: invalid.length);
      }
    } on Exception {
      _completion = (library: null, removed: 0);
    }
    notifyListeners();
  }

  Future<_ProbeResult> _probe(Uri url, {required bool quick}) async {
    try {
      final result = await androidDownloads.invokeMethod<String>(
        'checkLiveTv',
        {'source': url.toString(), 'quick': quick},
      );
      return switch (result) {
        'playable' => _ProbeResult.playable,
        'missing' => _ProbeResult.missing,
        'decoderBusy' => _ProbeResult.decoderBusy,
        _ => _ProbeResult.unverified,
      };
    } on PlatformException {
      return _ProbeResult.unverified;
    } on MissingPluginException {
      return _ProbeResult.unverified;
    }
  }

  Future<void> _cancelPlatformChecks() async {
    try {
      await androidDownloads.invokeMethod<void>('cancelLiveTvChecks');
    } on PlatformException {
      // The player also has a timeout for abandoned checks.
    } on MissingPluginException {
      // No native player is running.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    if (_work != null) unawaited(_cancelPlatformChecks());
    super.dispose();
  }
}

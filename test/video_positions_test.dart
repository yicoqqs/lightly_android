import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/storage_file_operations.dart';
import 'package:lightly_android/video_positions.dart';

void main() {
  test('local and document progress survive reload and follow moves', () async {
    final root = await Directory.systemTemp.createTemp('lightly-resume-');
    addTearDown(() => root.delete(recursive: true));
    final file = File.fromUri(root.uri.resolve('video-positions.json'));
    final before = File.fromUri(root.uri.resolve('old/第1集%25%23.mp4')).path;
    final after = File.fromUri(root.uri.resolve('new/第1集%25%23.mp4')).path;
    const document = 'content://media/external/video/media/42';
    final store = VideoPositions(file);
    store.save(before, 12000);
    store.save(document, 3000);
    expect(VideoPositions(file).read(before), 12000);
    expect(VideoPositions(file).read(document), 3000);

    store.relocate(
      StorageEntryChange(
        File.fromUri(root.uri.resolve('old')).path,
        File.fromUri(root.uri.resolve('new')).path,
        folder: true,
      ),
    );
    final reopened = VideoPositions(file);
    expect(reopened.read(before), 0);
    expect(reopened.read(after), 12000);
    reopened.save(document, 0);
    expect(VideoPositions(file).read(document), 0);
    reopened.relocate(StorageEntryChange(after, null, folder: false));
    expect(VideoPositions(file).read(after), 0);
  });
}

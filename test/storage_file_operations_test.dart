import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lightly_android/storage_file_operations.dart';

void main() {
  late Directory root;
  late StorageFileOperations files;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('lightly-storage-test-');
    files = StorageFileOperations(root);
  });

  tearDown(() => root.delete(recursive: true));

  test('copies, moves, renames and deletes selected entries', () async {
    final source = await Directory('${root.path}/来源').create();
    await File('${source.path}/文件.txt').writeAsString('sample');
    final target = await Directory('${root.path}/目标').create();

    await files.transfer(source, target, '来源', move: false);
    expect(await File('${target.path}/来源/文件.txt').readAsString(), 'sample');
    expect(await source.exists(), isTrue);

    await files.rename(source, '新名称');
    final renamed = Directory('${root.path}/新名称');
    await files.transfer(renamed, target, '新名称', move: true);
    expect(await renamed.exists(), isFalse);
    expect(await File('${target.path}/新名称/文件.txt').readAsString(), 'sample');

    await files.delete(Directory('${target.path}/新名称'));
    expect(await Directory('${target.path}/新名称').exists(), isFalse);
    expect(await Directory('${target.path}/来源').exists(), isTrue);
  });

  test('refuses collisions and copying a folder into itself', () async {
    final folder = await Directory('${root.path}/父目录').create();
    final child = await Directory('${folder.path}/子目录').create();
    final file = await File('${root.path}/文件.txt').writeAsString('untouched');
    final original = await File(
      '${child.path}/文件.txt',
    ).writeAsString('original');

    await expectLater(
      files.transfer(file, child, '文件.txt', move: false),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      files.transfer(folder, child, '父目录', move: false),
      throwsA(isA<FileSystemException>()),
    );
    expect(await original.readAsString(), 'original');
    expect(await file.readAsString(), 'untouched');
    expect(await child.list().length, 1);
  });
}

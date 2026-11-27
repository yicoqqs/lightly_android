import 'package:flutter/services.dart';

const androidDownloads = MethodChannel('clear_download/android_downloads');
const androidQuarkLogin = MethodChannel('clear_download/quark_login');

class AndroidStorage {
  static late String files;
  static late String downloads;
  static String? publicDownloads;
  static String? directPublicDownloads;
  static late String nativeLibraries;

  static Future<void> initialize() async {
    final paths = (await androidDownloads.invokeMapMethod<String, String>(
      'paths',
    ))!;
    files = paths['files']!;
    downloads = paths['downloads']!;
    publicDownloads = paths['publicDownloads'];
    directPublicDownloads = paths['directPublicDownloads'];
    nativeLibraries = paths['nativeLibraries']!;
  }
}

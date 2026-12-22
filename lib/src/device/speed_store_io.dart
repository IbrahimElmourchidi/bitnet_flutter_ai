import 'dart:io';

import '../cache/cache_location_io.dart';

Future<File> _file() async =>
    File('${(await modelCacheDirectory()).path}/measured_speeds.json');

Future<String?> readSpeeds() async {
  final file = await _file();
  return await file.exists() ? file.readAsString() : null;
}

Future<void> writeSpeeds(String json) async {
  final file = await _file();
  await file.parent.create(recursive: true);
  await file.writeAsString(json, flush: true);
}

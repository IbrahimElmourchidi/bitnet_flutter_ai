import 'package:web/web.dart' as web;

const _key = 'bitnet_measured_speeds';

Future<String?> readSpeeds() async => web.window.localStorage.getItem(_key);

Future<void> writeSpeeds(String json) async =>
    web.window.localStorage.setItem(_key, json);

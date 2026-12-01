import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;
import 'package:sqflite/sqflite.dart';

import 'music_database.dart';

Future<MusicDatabase> createPlatformDatabase() async {
  if (Platform.isWindows) {
    ffi.sqfliteFfiInit();
    return MusicDatabase(
      factory: ffi.databaseFactoryFfi,
      path: path.join(
        (await getApplicationSupportDirectory()).path,
        'cta2000-device-cache.db',
      ),
    );
  }
  return MusicDatabase(
    factory: databaseFactory,
    path: path.join(await getDatabasesPath(), 'cta2000.db'),
  );
}

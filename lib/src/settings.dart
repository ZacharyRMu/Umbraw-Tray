// Remembers the destination folder and options between launches, in a small
// JSON file in the platform's usual settings location.

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

class AppSettings {
  const AppSettings({
    this.destination,
    this.deleteAfterImport = false,
    this.rawOnly = false,
    this.separateJpegs = false,
    this.jpegDestination,
    this.wipeCard = false,
  });

  final String? destination;
  final bool deleteAfterImport;

  /// Skip the JPEG half of RAW+JPEG pairs.
  final bool rawOnly;

  /// File JPEGs into [jpegDestination] instead of [destination].
  final bool separateJpegs;

  /// Remembered even while [separateJpegs] is off.
  final String? jpegDestination;

  /// Empty the card's DCIM folder after a clean import.
  final bool wipeCard;

  /// The JPEG folder to use for an import, or null for "same as destination".
  String? get activeJpegDestination => separateJpegs ? jpegDestination : null;

  AppSettings _copy({
    String? Function()? destination,
    bool? deleteAfterImport,
    bool? rawOnly,
    bool? separateJpegs,
    String? Function()? jpegDestination,
    bool? wipeCard,
  }) =>
      AppSettings(
        destination: destination != null ? destination() : this.destination,
        deleteAfterImport: deleteAfterImport ?? this.deleteAfterImport,
        rawOnly: rawOnly ?? this.rawOnly,
        separateJpegs: separateJpegs ?? this.separateJpegs,
        jpegDestination:
            jpegDestination != null ? jpegDestination() : this.jpegDestination,
        wipeCard: wipeCard ?? this.wipeCard,
      );

  AppSettings withDestination(String? value) => _copy(destination: () => value);

  AppSettings withDeleteAfterImport(bool value) =>
      _copy(deleteAfterImport: value);

  AppSettings withRawOnly(bool value) => _copy(rawOnly: value);

  AppSettings withSeparateJpegs(bool value) => _copy(separateJpegs: value);

  AppSettings withJpegDestination(String? value) =>
      _copy(jpegDestination: () => value);

  AppSettings withWipeCard(bool value) => _copy(wipeCard: value);

  Map<String, Object?> toJson() => {
        'destination': destination,
        'deleteAfterImport': deleteAfterImport,
        'rawOnly': rawOnly,
        'separateJpegs': separateJpegs,
        'jpegDestination': jpegDestination,
        'wipeCard': wipeCard,
      };

  factory AppSettings.fromJson(Object? json) {
    if (json is! Map) return const AppSettings();
    String? path(Object? v) => v is String && v.isNotEmpty ? v : null;
    bool flag(Object? v) => v is bool && v;
    return AppSettings(
      destination: path(json['destination']),
      deleteAfterImport: flag(json['deleteAfterImport']),
      rawOnly: flag(json['rawOnly']),
      separateJpegs: flag(json['separateJpegs']),
      jpegDestination: path(json['jpegDestination']),
      wipeCard: flag(json['wipeCard']),
    );
  }
}

/// [legacy] is the folder the app used when it was called "EOS Ingest".
File _settingsFile({bool legacy = false}) {
  final env = Platform.environment;
  final home = env['HOME'] ?? env['USERPROFILE'] ?? '.';
  final String dir;
  if (Platform.isWindows) {
    dir = p.join(env['APPDATA'] ?? home, legacy ? 'EOS Ingest' : 'Umbraw Tray');
  } else if (Platform.isMacOS) {
    dir = p.join(home, 'Library', 'Application Support',
        legacy ? 'EOS Ingest' : 'Umbraw Tray');
  } else {
    final xdg = env['XDG_CONFIG_HOME'];
    dir = p.join(
        (xdg != null && xdg.isNotEmpty) ? xdg : p.join(home, '.config'),
        legacy ? 'eos-ingest' : 'umbraw-tray');
  }
  return File(p.join(dir, 'settings.json'));
}

Future<AppSettings> loadSettings() async {
  for (final legacy in [false, true]) {
    try {
      return AppSettings.fromJson(
          jsonDecode(await _settingsFile(legacy: legacy).readAsString()));
    } on FileSystemException {
      continue;
    } on FormatException {
      continue;
    }
  }
  return const AppSettings();
}

Future<void> saveSettings(AppSettings settings) async {
  try {
    final file = _settingsFile();
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode(settings.toJson()));
  } on FileSystemException {
    // Not being able to remember settings shouldn't block an import.
  }
}
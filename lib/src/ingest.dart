// The ingest engine: scan sources, file each item into <repo>/YYYY/MM,
// verify every copy by SHA-1, and keep a ledger of what has been imported.
//
// The ledger (_ingest-ledger.json) uses the same format as the Python
// eos_ingest.py script, so existing repositories carry straight over.

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'exif.dart';

const ledgerName = '_ingest-ledger.json';

/// Everything a T7 can write, plus Sony and Fujifilm raw.
const defaultExtensions = {
  '.jpg', '.jpeg', // JPEG stills
  '.cr2', // Canon raw
  '.mp4', '.mov', '.avi', // video
  '.wav', // sound memo
  '.arw', // Sony raw
  '.raf', // Fujifilm raw
};

/// Raw formats: these win over a same-named JPEG under "RAW only".
const rawExtensions = {'.cr2', '.arw', '.raf'};

/// [IngestProgress.current] while cards are being emptied after an import.
const wipingLabel = 'Emptying card…';
const jpegExtensions = {'.jpg', '.jpeg'};

class IngestError implements Exception {
  const IngestError(this.message);
  final String message;
  @override
  String toString() => message;
}

class CancelToken {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
}

class _Cancelled implements Exception {
  const _Cancelled();
}

enum Outcome { copied, skipped, failed }

const videoExtensions = {'.mp4', '.mov', '.avi'};

class FileResult {
  const FileResult(
    this.name,
    this.outcome,
    this.detail, {
    this.thumbnail,
    this.quarterTurns = 0,
  });

  final String name;
  final Outcome outcome;
  final String detail;

  /// The camera's embedded preview JPEG, when the file has one.
  final Uint8List? thumbnail;

  /// Clockwise quarter turns to show [thumbnail] upright.
  final int quarterTurns;

  bool get isVideo => videoExtensions.contains(p.extension(name).toLowerCase());
}

class SourceStats {
  const SourceStats(this.files, this.bytes);
  final int files;
  final int bytes;
}

/// Count the media files under [path] and their total size.
///
/// With [rawOnly], a JPEG is left out when a RAW file of the same name sits
/// next to it (the JPEG half of a RAW+JPEG pair). JPEG-only shots still count.
Future<SourceStats> measureSource(String path,
    {Set<String> extensions = defaultExtensions, bool rawOnly = false}) async {
  final files = <File>[];
  if (await FileSystemEntity.isFile(path)) {
    files.add(File(path));
  } else {
    await _walk(Directory(path), files, extensions, rawOnly);
  }
  var bytes = 0;
  for (final f in files) {
    try {
      bytes += await f.length();
    } on FileSystemException {
      // Unreadable files still count; their size just isn't known.
    }
  }
  return SourceStats(files.length, bytes);
}

enum IngestPhase { scanning, working }

class IngestProgress {
  const IngestProgress({
    required this.phase,
    this.filesDone = 0,
    this.filesTotal = 0,
    this.bytesDone = 0,
    this.bytesTotal = 0,
    this.bytesCopied = 0,
    this.current,
  });

  final IngestPhase phase;
  final int filesDone;
  final int filesTotal;

  /// Bytes of files finished (copied, skipped or failed) plus the current copy.
  final int bytesDone;
  final int bytesTotal;

  /// Bytes actually written so far; use this for transfer speed.
  final int bytesCopied;
  final String? current;
}

class IngestSummary {
  IngestSummary({required this.dryRun});
  final bool dryRun;
  int total = 0;
  int imported = 0;
  int skipped = 0;
  int failed = 0;
  int fallbackDates = 0;
  bool cancelled = false;

  /// What happened to the cards' DCIM folders, when emptying was asked for.
  /// Null when it wasn't.
  String? wipeNote;
}

/// SHA-1 of a file, computed on a background isolate so the UI stays smooth.
Future<String> sha1OfFile(String path) => Isolate.run(() => _sha1(path));

Future<String> _sha1(String path) async =>
    (await sha1.bind(File(path).openRead()).first).toString();

/// One destination folder and its ledger.
class _Library {
  _Library(this.root, this.ledger);
  final String root;
  final Map<String, String> ledger;
  bool dirty = false;
  int sinceSave = 0;

  /// Preview only: digest -> path this run would give it.
  final planned = <String, String>{};

  Future<void> save() async {
    if (!dirty) return;
    await _saveLedger(root, ledger);
    dirty = false;
    sinceSave = 0;
  }
}

Future<IngestSummary> runIngest({
  required List<String> sources,
  required String destRoot,

  /// When set, JPEGs are filed here (by the same YYYY/MM rule, with their own
  /// ledger) instead of in [destRoot].
  String? jpegRoot,
  Set<String> extensions = defaultExtensions,

  /// Skip the JPEG half of RAW+JPEG pairs; see [measureSource].
  bool rawOnly = false,
  bool move = false,

  /// Card DCIM folders to empty after the import, but only if it finished
  /// cleanly: nothing failed and it wasn't stopped. Each must also be one of
  /// [sources]. See [_wipeDcim] for exactly what is removed.
  List<String> wipeAfter = const [],
  bool dryRun = false,
  CancelToken? cancel,
  void Function(IngestProgress progress)? onProgress,
  void Function(FileResult result)? onResult,
}) async {
  final token = cancel ?? CancelToken();
  final summary = IngestSummary(dryRun: dryRun);

  if (sources.isEmpty) throw const IngestError('No source selected.');

  Future<String> checkRoot(String path, String what) async {
    if (!await Directory(path).exists()) {
      throw IngestError('$what not found: $path\nIs its drive connected?');
    }
    return _realPath(path);
  }

  final root = await checkRoot(destRoot, 'Destination folder');
  final jpegDest = jpegRoot == null
      ? null
      : await checkRoot(jpegRoot, 'JPEG destination folder');
  final roots = [root, if (jpegDest != null && !p.equals(jpegDest, root)) jpegDest];

  bool insideAnyRoot(String path) =>
      roots.any((r) => p.equals(r, path) || p.isWithin(r, path));

  for (final source in sources) {
    if (await FileSystemEntity.type(source) == FileSystemEntityType.notFound) {
      throw IngestError('Source not found: $source');
    }
    final src = await _realPath(source);
    for (final r in roots) {
      if (p.equals(src, r) || p.isWithin(src, r)) {
        throw IngestError('A destination is inside the card ($source). '
            'Pick a destination somewhere else.');
      }
      // The reverse is worse: importing from inside the library would match
      // every file against itself, and "delete from card" would then remove
      // the library's only copy.
      if (p.isWithin(r, src)) {
        throw IngestError('This source is inside a destination ($source). '
            'Remove it from the sources, or pick a different destination.');
      }
    }
  }

  // ---- Scan --------------------------------------------------------------
  onProgress?.call(const IngestProgress(phase: IngestPhase.scanning));
  final files = <File>[];
  for (final source in sources) {
    if (await FileSystemEntity.isFile(source)) {
      files.add(File(source));
    } else {
      await _walk(Directory(source), files, extensions, rawOnly);
    }
  }
  final sizes = <int>[];
  for (final f in files) {
    try {
      sizes.add(await f.length());
    } on FileSystemException {
      sizes.add(0);
    }
  }
  final bytesTotal = sizes.fold<int>(0, (a, b) => a + b);
  summary.total = files.length;
  if (files.isEmpty) return summary;

  // ---- Import ------------------------------------------------------------
  final mainLib = _Library(root, await _loadLedger(root));
  final jpegLib = roots.length > 1
      ? _Library(roots[1], await _loadLedger(roots[1]))
      : mainLib;
  final libraries = {mainLib, jpegLib}.toList();

  // Library copies are re-hashed before anything is deleted from the card.
  final verifyKnown = (move || wipeAfter.isNotEmpty) && !dryRun;

  /// Card files that are safely in a library: copied and verified this run,
  /// or found already there. Only these (and their paired JPEGs) are wiped.
  final handled = <String>{};

  var bytesDone = 0;
  var bytesCopied = 0;
  var filesDone = 0;
  String? current;
  final clock = Stopwatch()..start();

  void emit({bool force = false}) {
    if (!force && clock.elapsedMilliseconds < 80) return;
    clock.reset();
    onProgress?.call(IngestProgress(
      phase: IngestPhase.working,
      filesDone: filesDone,
      filesTotal: files.length,
      bytesDone: bytesDone,
      bytesTotal: bytesTotal,
      bytesCopied: bytesCopied,
      current: current,
    ));
  }

  void report(String name, Outcome outcome, String detail, CaptureInfo? info) {
    switch (outcome) {
      case Outcome.copied:
        summary.imported++;
      case Outcome.skipped:
        summary.skipped++;
      case Outcome.failed:
        summary.failed++;
    }
    onResult?.call(FileResult(
      name,
      outcome,
      detail,
      thumbnail: info?.thumbnail,
      quarterTurns: info?.quarterTurns ?? 0,
    ));
  }

  /// Note [src] as safely imported, and delete it if moving.
  Future<String> settled(File src) async {
    if (dryRun) return '';
    handled.add(p.canonicalize(src.path));
    if (!move) return '';
    // Second line of defence: never delete anything that lives in a library.
    if (insideAnyRoot(await _realPath(src.path))) {
      return ', kept (it is inside a destination)';
    }
    try {
      await src.delete();
      return ', removed from card';
    } on FileSystemException catch (e) {
      return ', but could not remove from card (${_describe(e)})';
    }
  }

  /// Where [digest] already is, if a library copy is really there: [lib]'s
  /// ledger first, then the other library's (so turning the JPEG folder on
  /// doesn't re-import JPEGs that went into the main library before). Before
  /// a card copy is deleted, the library copy is re-hashed too; if it has
  /// changed or gone bad, the file is treated as new and imported again.
  Future<String?> knownCopy(_Library lib, String digest) async {
    for (final l in [lib, ...libraries.where((x) => x != lib)]) {
      final known = l.ledger[digest];
      if (known == null) continue;
      final libraryCopy = _fromLedger(l.root, known);
      if (!await File(libraryCopy).exists()) continue;
      if (verifyKnown && await sha1OfFile(libraryCopy) != digest) continue;
      return l == mainLib ? known : '${p.basename(l.root)}/$known';
    }
    return null;
  }

  // Preview copies nothing and doesn't touch the ledgers, so it keeps its own
  // record of what this run would do (each library's [planned] map, and the
  // paths handed out here), so duplicates and name clashes come out as they
  // would in a real import.
  final claimed = <String>{};

  try {
    for (var i = 0; i < files.length; i++) {
      if (token.isCancelled) {
        summary.cancelled = true;
        break;
      }
      final src = files[i];
      final name = p.basename(src.path);
      final lib = jpegExtensions.contains(p.extension(name).toLowerCase())
          ? jpegLib
          : mainLib;
      final bytesBefore = bytesDone;
      current = name;
      emit(force: true);
      CaptureInfo? info;

      try {
        final date = await readCaptureInfo(src);
        info = date;
        final yyyy = date.date.year.toString().padLeft(4, '0');
        final mm = date.date.month.toString().padLeft(2, '0');
        final destDir = p.join(lib.root, yyyy, mm);
        final firstDest = p.join(destDir, name);
        // Shown in the table; JPEG-folder paths get the folder's name.
        String shown(String rel) =>
            lib == mainLib ? rel : '${p.basename(lib.root)}/$rel';

        // Hashing the source up front costs a full read of the card. Only do
        // it when it can settle something without copying: in a preview
        // (which copies nothing), or when a same-named file of the same size
        // is already in the library. Otherwise the hash is taken during the
        // copy itself, so new files are read from the card only once.
        final lookalikes = await _sameSizeSiblings(firstDest, sizes[i]);
        String? digest;
        if (dryRun || lookalikes.isNotEmpty) {
          final d = await sha1OfFile(src.path);
          digest = d;

          final known = await knownCopy(lib, d);
          if (known != null) {
            report(name, Outcome.skipped,
                'already imported ($known)${await settled(src)}', info);
            continue;
          }

          String? match;
          for (final candidate in lookalikes) {
            if (await sha1OfFile(candidate) == d) {
              match = candidate;
              break;
            }
          }
          if (match != null) {
            lib.ledger[d] = '$yyyy/$mm/${p.basename(match)}';
            lib.dirty = true;
            report(name, Outcome.skipped,
                'already in ${shown('$yyyy/$mm')}${await settled(src)}', info);
            continue;
          }

          final earlier = lib.planned[d];
          if (earlier != null) {
            report(name, Outcome.skipped,
                'same as ${shown(earlier)}, earlier in this import', info);
            continue;
          }
        }

        final dest = await _freePath(firstDest, claimed);
        final rel = '$yyyy/$mm/${p.basename(dest)}';
        final dateNote = date.fromExif ? '' : ' (date from file timestamp)';

        if (dryRun) {
          lib.planned[digest!] = rel;
          claimed.add(p.canonicalize(dest));
          if (!date.fromExif) summary.fallbackDates++;
          report(name, Outcome.copied, '→ ${shown(rel)}$dateNote', info);
          continue;
        }

        // If the copy turns out to be something already in a library under
        // another name, the .part file is thrown away and the file skipped.
        String? knownAs;
        await Directory(destDir).create(recursive: true);
        final copied = await _copyVerified(
          src,
          dest,
          token,
          expected: digest,
          onBytes: (n) {
            bytesDone += n;
            bytesCopied += n;
            emit();
          },
          keep: (d) async => (knownAs = await knownCopy(lib, d)) == null,
        );
        if (copied == null) {
          report(name, Outcome.skipped,
              'already imported ($knownAs)${await settled(src)}', info);
          continue;
        }

        lib.ledger[copied] = rel;
        lib.dirty = true;
        if (!date.fromExif) summary.fallbackDates++;
        report(name, Outcome.copied,
            '→ ${shown(rel)}$dateNote${await settled(src)}', info);

        if (++lib.sinceSave >= 25) await lib.save();
      } on _Cancelled {
        summary.cancelled = true;
        break;
      } on FileSystemException catch (e) {
        report(name, Outcome.failed, _describe(e), info);
      } on IngestError catch (e) {
        report(name, Outcome.failed, e.message, info);
      } finally {
        bytesDone = bytesBefore + sizes[i];
        filesDone = i + 1;
      }
    }
  } finally {
    if (!dryRun) {
      for (final l in libraries) {
        await l.save();
      }
    }
  }

  // ---- Empty the cards ---------------------------------------------------
  final toWipe = [
    for (final w in wipeAfter)
      if (sources.any((s) => p.equals(s, w))) w,
  ];
  if (toWipe.isNotEmpty && !dryRun) {
    if (summary.cancelled) {
      summary.wipeNote = 'Card not emptied: import was stopped';
    } else if (summary.failed > 0) {
      summary.wipeNote = 'Card not emptied: ${summary.failed} '
          '${summary.failed == 1 ? 'file' : 'files'} failed';
    } else {
      current = wipingLabel;
      emit(force: true);
      var removed = 0, kept = 0, errors = 0;
      for (final dcim in toWipe) {
        final r = await _wipeDcim(dcim, handled, rawOnly, insideAnyRoot);
        removed += r.removed;
        kept += r.kept;
        errors += r.errors;
      }
      summary.wipeNote = [
        'Card emptied ($removed removed)',
        if (kept > 0) '$kept unrecognised ${kept == 1 ? 'file' : 'files'} left on card',
        if (errors > 0) '$errors could not be removed',
      ].join(' · ');
    }
  }

  current = null;
  emit(force: true);
  return summary;
}

/// Camera housekeeping files that are safe to remove with the photos:
/// Canon's folder catalogue (.CTG), video thumbnails (.THM) and GoPro/DJI
/// low-res proxies (.LRV).
const _cameraClutter = {'.ctg', '.thm', '.lrv'};

/// Empty a card's DCIM folder after a clean import.
///
/// Removes files that were safely imported (or found already in the library)
/// this run, JPEGs paired with such a RAW (left out by "RAW only"), macOS
/// "._" files and known camera clutter, then any folders left empty. Anything
/// else (e.g. a format the app doesn't import yet) is left in place and
/// counted, so nothing is lost unseen. The DCIM folder itself stays.
Future<({int removed, int kept, int errors})> _wipeDcim(
  String dcim,
  Set<String> handled,
  bool rawOnly,
  bool Function(String path) insideLibrary,
) async {
  var removed = 0, kept = 0, errors = 0;

  Future<void> visit(Directory dir) async {
    List<FileSystemEntity> entries;
    try {
      entries = await dir.list(followLinks: false).toList();
    } on FileSystemException {
      errors++;
      return;
    }

    final handledRawStems = <String>{
      for (final e in entries)
        if (e is File &&
            rawExtensions.contains(p.extension(e.path).toLowerCase()) &&
            handled.contains(p.canonicalize(e.path)))
          p.basenameWithoutExtension(e.path).toUpperCase(),
    };
    // A RAW already deleted by "delete from card" isn't listed any more, so
    // also count handled RAWs from this folder that are gone.
    for (final h in handled) {
      if (p.equals(p.dirname(h), p.canonicalize(dir.path)) &&
          rawExtensions.contains(p.extension(h).toLowerCase())) {
        handledRawStems.add(p.basenameWithoutExtension(h).toUpperCase());
      }
    }

    for (final entry in entries) {
      if (entry is Directory) {
        await visit(entry);
        try {
          await entry.delete(); // only succeeds if now empty
        } on FileSystemException {
          // Not empty: something was kept.
        }
        continue;
      }
      if (entry is! File) {
        kept++;
        continue;
      }
      final name = p.basename(entry.path);
      final ext = p.extension(name).toLowerCase();
      final stem = p.basenameWithoutExtension(name).toUpperCase();
      final safe = handled.contains(p.canonicalize(entry.path)) ||
          (rawOnly &&
              jpegExtensions.contains(ext) &&
              handledRawStems.contains(stem)) ||
          name.startsWith('._') ||
          _cameraClutter.contains(ext);
      if (!safe || insideLibrary(await _realPath(entry.path))) {
        kept++;
        continue;
      }
      try {
        await entry.delete();
        removed++;
      } on FileSystemException {
        errors++;
      }
    }
  }

  await visit(Directory(dcim));
  return (removed: removed, kept: kept, errors: errors);
}

// ---------------------------------------------------------------------------

Future<void> _walk(
    Directory dir, List<File> out, Set<String> exts, bool rawOnly) async {
  var entries = <FileSystemEntity>[];
  try {
    entries = await dir.list(followLinks: false).toList();
  } on FileSystemException {
    return;
  }
  entries.sort((a, b) => a.path.compareTo(b.path));

  // Cameras write both halves of a RAW+JPEG pair to the same folder with the
  // same name (IMG_0412.CR2 + IMG_0412.JPG), so pairs are matched per folder.
  final rawStems = <String>{};
  if (rawOnly) {
    for (final entry in entries) {
      final name = p.basename(entry.path);
      if (entry is File &&
          rawExtensions.contains(p.extension(name).toLowerCase())) {
        rawStems.add(p.basenameWithoutExtension(name).toUpperCase());
      }
    }
  }

  for (final entry in entries) {
    final name = p.basename(entry.path);
    // macOS litters cards with "._IMG_0001.JPG" files and hidden folders
    // like .Trashes and .Spotlight-V100; they are never media.
    if (name.startsWith('.')) continue;
    if (entry is Directory) {
      await _walk(entry, out, exts, rawOnly);
      continue;
    }
    if (entry is! File) continue;
    final ext = p.extension(name).toLowerCase();
    if (!exts.contains(ext)) continue;
    if (jpegExtensions.contains(ext) &&
        rawStems.contains(p.basenameWithoutExtension(name).toUpperCase())) {
      continue; // JPEG half of a RAW+JPEG pair
    }
    out.add(entry);
  }
}

/// Receives the single digest a chunked hash produces.
class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

/// Copy [src] to [dest] via a .part file, hashing the source as it is read so
/// the card is read only once. Returns the source's SHA-1.
///
/// If [expected] is given, the bytes read must match it (catches a flaky
/// card read). Once the hash is known, [keep] decides whether the copy is
/// wanted; if not, the .part is removed and null is returned. A kept copy is
/// re-hashed from disk before it is renamed into place.
Future<String?> _copyVerified(
  File src,
  String dest,
  CancelToken token, {
  String? expected,
  required void Function(int bytes) onBytes,
  required Future<bool> Function(String digest) keep,
}) async {
  // Copy to a .part file first so an interrupted copy never looks finished.
  final part = File('$dest.part');
  final modified = await src.lastModified();
  final sink = part.openWrite();
  final hashOut = _DigestSink();
  final hasher = sha1.startChunkedConversion(hashOut);
  var done = false;
  try {
    await sink.addStream(src.openRead().map((chunk) {
      if (token.isCancelled) throw const _Cancelled();
      hasher.add(chunk);
      onBytes(chunk.length);
      return chunk;
    }));
    await sink.close();
    hasher.close();
    final digest = hashOut.value!.toString();

    if (expected != null && digest != expected) {
      throw const IngestError('source read differently twice; check the card');
    }
    if (!await keep(digest)) return null;

    await part.setLastModified(modified);
    if (await sha1OfFile(part.path) != digest) {
      throw const IngestError('checksum mismatch after copy');
    }
    await part.rename(dest);
    done = true;
    return digest;
  } finally {
    if (!done) {
      try {
        await sink.close();
      } catch (_) {}
      try {
        await part.delete();
      } catch (_) {}
    }
  }
}

/// [path] and its numbered variants (name_1.ext, name_2.ext, ...) that
/// already exist and are exactly [size] bytes: the only library files that
/// could be identical to a source of that name and size.
Future<List<String>> _sameSizeSiblings(String path, int size) async {
  final stem = p.withoutExtension(path);
  final ext = p.extension(path);
  final out = <String>[];
  for (var n = 0;; n++) {
    final candidate = n == 0 ? path : '${stem}_$n$ext';
    final stat = await FileStat.stat(candidate);
    if (stat.type == FileSystemEntityType.notFound) return out;
    if (stat.type == FileSystemEntityType.file && stat.size == size) {
      out.add(candidate);
    }
  }
}

/// [path] if it is free, else the first free name_N.ext. "Free" means not on
/// disk and not already promised to another file in this run ([claimed]).
Future<String> _freePath(String path, Set<String> claimed) async {
  Future<bool> taken(String c) async =>
      claimed.contains(p.canonicalize(c)) ||
      await FileSystemEntity.type(c, followLinks: false) !=
          FileSystemEntityType.notFound;

  if (!await taken(path)) return path;
  final stem = p.withoutExtension(path);
  final ext = p.extension(path);
  for (var n = 1;; n++) {
    final candidate = '${stem}_$n$ext';
    if (!await taken(candidate)) return candidate;
  }
}

Future<String> _realPath(String path) async {
  try {
    if (await FileSystemEntity.isFile(path)) {
      return await File(path).resolveSymbolicLinks();
    }
    return await Directory(path).resolveSymbolicLinks();
  } on FileSystemException {
    return p.normalize(p.absolute(path));
  }
}

/// Ledger paths are stored with '/', but older Windows ledgers may use '\'.
String _fromLedger(String root, String stored) => p.joinAll([
      root,
      ...stored.replaceAll('\\', '/').split('/').where((s) => s.isNotEmpty),
    ]);

Future<Map<String, String>> _loadLedger(String root) async {
  try {
    final data =
        jsonDecode(await File(p.join(root, ledgerName)).readAsString());
    if (data is Map) {
      return {
        for (final e in data.entries)
          if (e.value is String) e.key.toString(): e.value as String,
      };
    }
  } on FileSystemException {
    // No ledger yet.
  } on FormatException {
    // Corrupt ledger: start fresh; the same-name check still prevents dupes.
  }
  return {};
}

Future<void> _saveLedger(String root, Map<String, String> ledger) async {
  final keys = ledger.keys.toList()..sort();
  final text = const JsonEncoder.withIndent(' ')
      .convert({for (final k in keys) k: ledger[k]});
  final path = p.join(root, ledgerName);
  final tmp = File('$path.tmp');
  await tmp.writeAsString(text, flush: true);
  await tmp.rename(path);
}

String _describe(FileSystemException e) {
  final os = e.osError?.message;
  return (os == null || os.isEmpty) ? e.message : '${e.message}: $os';
}
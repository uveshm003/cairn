/// Backup, export and import (requirements.md S11) — MVP, not later.
///
/// "Offline means *you* are the only backup." Losing everything on a reinstall
/// would be fatal to trust, so this ships in v1.
///
/// The archive is a plain zip: a versioned `manifest.json` plus the media files
/// under their original relative paths. Nothing proprietary — if this app
/// disappears tomorrow the user can still unzip their recordings and read the
/// manifest in a text editor. That property is worth more than a compact format.
///
/// Identity across devices: rows use autoincrement ids, which are meaningless on
/// another install. But every media file is named `{uuid}.{ext}` (S9), so the
/// filename *is* a stable global identity. Merges key on that rather than on
/// row ids, which is what makes importing the same archive twice a no-op instead
/// of a duplicate.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:archive/archive_io.dart';
import 'package:drift/drift.dart' show Value;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../data/database.dart';
import '../domain/recording_markers.dart';
import '../media/media_store.dart';

/// Bump when the manifest shape changes. Readers refuse anything newer than
/// they understand rather than guessing (S11: "keep the manifest schema
/// versioned from v1 so future formats can migrate").
const manifestVersion = 2;

const manifestFileName = 'manifest.json';

const _archivePrefix = 'cairn-backup-';

enum ImportMode {
  /// Add what is missing, leave existing entries alone.
  merge,

  /// Delete everything currently in the app, then restore the archive.
  replace,
}

class BackupProgress {
  const BackupProgress({required this.message, this.fraction});

  final String message;
  final double? fraction;
}

class ExportResult {
  const ExportResult({
    required this.archivePath,
    required this.entryCount,
    required this.bytes,
  });

  final String archivePath;
  final int entryCount;
  final int bytes;
}

class ImportResult {
  const ImportResult({
    required this.imported,
    required this.skipped,
    required this.missingMedia,
  });

  final int imported;
  final int skipped;

  /// Entries in the manifest whose media file was absent from the archive.
  /// Reported rather than silently dropped.
  final int missingMedia;
}

class BackupException implements Exception {
  BackupException(this.message);

  final String message;

  @override
  String toString() => message;
}

class BackupService {
  BackupService(this._db, this._store);

  final CairnDatabase _db;
  final MediaStore _store;

  // ---------------------------------------------------------------- export

  /// Writes an archive of everything and returns where it landed.
  ///
  /// The file goes to a temporary directory: the user then chooses a real
  /// destination through the system share sheet. Cairn never writes to Drive or
  /// anywhere else itself, which keeps the no-network promise intact — handing a
  /// file to the OS is not a network call by this app.
  Future<ExportResult> exportArchive({
    void Function(BackupProgress)? onProgress,

    /// Where to write the archive. Defaults to the OS temporary directory;
    /// injectable so the round-trip can be tested without a plugin host.
    Directory? outputDirectory,
  }) async {
    onProgress?.call(const BackupProgress(message: 'Gathering entries'));

    final entries = await _db.allEntriesIncludingTrash();
    final types = await _db.allTypes();
    final tags = await _db.allTags();

    final entryTagPairs = <Map<String, int>>[];
    for (final entry in entries) {
      for (final tagId in await _db.tagIdsFor(entry.id)) {
        entryTagPairs.add({'entryId': entry.id, 'tagId': tagId});
      }
    }

    final manifest = {
      'manifestVersion': manifestVersion,
      'app': 'cairn',
      'exportedAt': DateTime.now().toIso8601String(),
      'entryTypes': types.map(_typeToJson).toList(),
      'tags': tags.map(_tagToJson).toList(),
      'entries': entries.map(_entryToJson).toList(),
      // Flat and keyed by entry id, mirroring how entryTags is stored -- the
      // restore path already knows how to remap ids in that shape.
      'markers': [
        for (final entry in entries)
          for (final marker in await _db.markersFor(entry.id))
            {'entryId': entry.id, 'offsetMs': marker.offsetMs},
      ],
      'entryTags': entryTagPairs,
    };

    final tempDir = outputDirectory ?? await getTemporaryDirectory();
    final stamp =
        DateTime.now().toIso8601String().replaceAll(':', '-').split('.').first;
    final archivePath = p.join(tempDir.path, '$_archivePrefix$stamp.zip');

    // Each archive is a full second copy of the library, so an old one is not
    // left lying in the cache once a new one is being made.
    await deleteOldArchives(tempDir);

    final encoder = ZipFileEncoder();
    encoder.create(archivePath);
    try {
      encoder.addArchiveFile(
        ArchiveFile.string(manifestFileName, jsonEncode(manifest)),
      );

      var done = 0;
      for (final entry in entries) {
        for (final relative in [entry.filePath, entry.thumbnailPath]) {
          if (relative == null) continue;
          final file = File(_store.resolve(relative));
          // A missing file is skipped rather than aborting the export: a
          // partial backup beats no backup, and the manifest still records
          // what the entry was.
          if (file.existsSync()) {
            // Stored, not deflated. HEVC, AAC and JPEG do not get smaller, so
            // compressing them again was a long wait for nothing.
            await encoder.addFile(file, relative, ZipFileEncoder.store);
          }
        }
        done++;
        onProgress?.call(BackupProgress(
          message: 'Adding media ($done of ${entries.length})',
          fraction: entries.isEmpty ? 1 : done / entries.length,
        ));
      }
    } finally {
      await encoder.close();
    }

    final size = await File(archivePath).length();
    await _db.setSetting(
        'lastExportAt', '${DateTime.now().millisecondsSinceEpoch}');

    return ExportResult(
      archivePath: archivePath,
      entryCount: entries.length,
      bytes: size,
    );
  }

  /// Removes earlier exports from [directory].
  ///
  /// With [olderThan] set, only those at least that old: an app the archive was
  /// shared to may still be reading a recent one.
  static Future<void> deleteOldArchives(
    Directory directory, {
    Duration? olderThan,
  }) async {
    if (!directory.existsSync()) return;
    final cutoff =
        olderThan == null ? null : DateTime.now().subtract(olderThan);
    for (final file in directory.listSync().whereType<File>()) {
      final name = p.basename(file.path);
      if (!name.startsWith(_archivePrefix) || !name.endsWith('.zip')) continue;
      if (cutoff != null && file.lastModifiedSync().isAfter(cutoff)) continue;
      await file.delete();
    }
  }

  /// Hands the archive to the OS share sheet so the user picks the destination.
  ///
  /// [origin] is where the share sheet points from. An iPad shows it as a
  /// popover and refuses to open one without it.
  Future<ShareResult> shareArchive(ExportResult result, {Rect? origin}) {
    return SharePlus.instance.share(
      ShareParams(
        files: [XFile(result.archivePath)],
        subject: 'Cairn backup',
        text: 'Cairn backup — ${result.entryCount} entries',
        sharePositionOrigin: origin,
      ),
    );
  }

  // ---------------------------------------------------------------- import

  /// Restores from an archive produced by [exportArchive].
  ///
  /// The archive is a file the user picked, so none of it is trusted: the whole
  /// manifest is checked, and every path in it, before anything is changed.
  Future<ImportResult> importArchive(
    String archivePath, {
    ImportMode mode = ImportMode.merge,
    void Function(BackupProgress)? onProgress,
  }) async {
    onProgress?.call(const BackupProgress(message: 'Reading the archive'));

    final input = InputFileStream(archivePath);
    try {
      final Archive archive;
      try {
        archive = ZipDecoder().decodeStream(input);
      } catch (e) {
        throw BackupException('That file is not a readable zip archive. ($e)');
      }
      return await _restore(archive, mode, onProgress);
    } finally {
      await input.close();
    }
  }

  Map<String, dynamic> _readManifest(Archive archive) {
    final manifestFile = archive.files.firstWhere(
      (f) => f.name == manifestFileName,
      orElse: () => throw BackupException(
        'No $manifestFileName inside — this does not look like a Cairn backup.',
      ),
    );

    final Map<String, dynamic> manifest;
    try {
      manifest = jsonDecode(utf8.decode(manifestFile.readBytes()!))
          as Map<String, dynamic>;
    } catch (e) {
      throw BackupException('The manifest could not be read. ($e)');
    }

    final version = manifest['manifestVersion'];
    if (version is! int) {
      throw BackupException('The manifest has no version.');
    }
    if (version > manifestVersion) {
      // Forward compatibility is not guessable. Refusing is honest; importing
      // half of a newer format and silently dropping the rest is not.
      throw BackupException(
        'This backup was made by a newer version of Cairn '
        '(format $version, this build reads $manifestVersion). '
        'Update the app and try again.',
      );
    }

    if (!_isWellFormed(manifest)) {
      throw BackupException(
        'This backup is damaged, so nothing was imported and nothing you have '
        'was changed.',
      );
    }
    return manifest;
  }

  /// Checks every field the restore casts or resolves.
  ///
  /// Done as a pass of its own because "replace" deletes the library first. A
  /// bad value found halfway through the restore would be found too late.
  static bool _isWellFormed(Map<String, dynamic> manifest) {
    bool rows(String key, bool Function(Map<String, dynamic>) valid) {
      final raw = manifest[key];
      if (raw == null) return true;
      return raw is List &&
          raw.every((row) => row is Map<String, dynamic> && valid(row));
    }

    bool optional<T>(Object? value) => value == null || value is T;

    return rows('entryTypes', (t) {
          final name = t['name'];
          return t['id'] is int &&
              name is String &&
              name.isNotEmpty &&
              name.length <= 60 &&
              optional<int>(t['maxDurationMs']) &&
              optional<bool>(t['isSystem']) &&
              optional<String>(t['iconKey']) &&
              optional<String>(t['colorKey']) &&
              optional<int>(t['sortOrder']);
        }) &&
        rows('tags', (t) {
          final name = t['name'];
          return t['id'] is int && name is String && name.trim().isNotEmpty;
        }) &&
        rows('entryTags', (t) => t['entryId'] is int && t['tagId'] is int) &&
        rows('markers', (_) => true) &&
        rows('entries', (e) {
          final media = e['filePath'];
          final thumb = e['thumbnailPath'];
          return e['id'] is int &&
              e['typeId'] is int &&
              media is String &&
              MediaStore.isPlainFileIn(MediaStore.mediaDirName, media) &&
              (thumb == null ||
                  thumb is String &&
                      MediaStore.isPlainFileIn(
                          MediaStore.thumbDirName, thumb)) &&
              optional<String>(e['title']) &&
              optional<String>(e['note']) &&
              optional<int>(e['durationMs']) &&
              optional<int>(e['originalSizeBytes']) &&
              optional<int>(e['width']) &&
              optional<int>(e['height']) &&
              optional<String>(e['codec']) &&
              optional<int>(e['bitrateKbps']) &&
              optional<num>(e['latitude']) &&
              optional<num>(e['longitude']) &&
              optional<bool>(e['isFavorite']) &&
              optional<bool>(e['isDeleted']);
        });
  }

  Future<ImportResult> _restore(
    Archive archive,
    ImportMode mode,
    void Function(BackupProgress)? onProgress,
  ) async {
    final manifest = _readManifest(archive);
    final entriesJson =
        (manifest['entries'] as List? ?? const []).cast<Map<String, dynamic>>();
    final files = {
      for (final f in archive.files)
        if (f.isFile) f.name: f,
    };

    // "Replace" unpacks everything beside the current library before touching
    // it, so running out of space or hitting a truncated archive leaves the user
    // with what they had. "Merge" only adds, so it unpacks straight into place.
    final staging = Directory(_store.resolve('restore'));
    if (staging.existsSync()) await staging.delete(recursive: true);
    try {
      if (mode == ImportMode.replace) {
        if (entriesJson.isNotEmpty &&
            !entriesJson.any((e) => files.containsKey(e['filePath']))) {
          throw BackupException(
            'None of the recordings in this backup are actually in the file, so '
            'nothing you have was replaced.',
          );
        }
        for (var i = 0; i < entriesJson.length; i++) {
          onProgress?.call(BackupProgress(
            message: 'Unpacking (${i + 1} of ${entriesJson.length})',
            fraction: (i + 1) / entriesJson.length,
          ));
          for (final path in [
            entriesJson[i]['filePath'] as String,
            entriesJson[i]['thumbnailPath'] as String?,
          ]) {
            if (path == null) continue;
            await _unpack(files[path], File(p.join(staging.path, path)));
          }
        }
        onProgress
            ?.call(const BackupProgress(message: 'Clearing current entries'));
        await _wipeEverything();
      }

      return await _writeRows(manifest, entriesJson, onProgress, (path) {
        final destination = File(_store.resolve(path));
        return mode == ImportMode.replace
            ? _moveIfPresent(File(p.join(staging.path, path)), destination)
            : _unpack(files[path], destination);
      });
    } finally {
      if (staging.existsSync()) await staging.delete(recursive: true);
    }
  }

  /// Writes the manifest into the database. [place] puts one media file where
  /// its row will point, and answers whether there was one.
  Future<ImportResult> _writeRows(
    Map<String, dynamic> manifest,
    List<Map<String, dynamic>> entriesJson,
    void Function(BackupProgress)? onProgress,
    Future<bool> Function(String relativePath) place,
  ) async {
    // --- types: match by name, so the fixed five are reused rather than
    // duplicated on every import.
    onProgress?.call(const BackupProgress(message: 'Restoring types'));
    final typeIdByOldId = <int, int>{};
    final existingTypes = {
      for (final t in await _db.allTypes()) t.name.toLowerCase(): t,
    };
    for (final raw in (manifest['entryTypes'] as List? ?? const [])) {
      final json = raw as Map<String, dynamic>;
      final name = json['name'] as String;
      final existing = existingTypes[name.toLowerCase()];
      if (existing != null) {
        typeIdByOldId[json['id'] as int] = existing.id;
        continue;
      }
      final id = await _db.into(_db.entryTypes).insert(
            EntryTypesCompanion.insert(
              name: name,
              allowedMedium:
                  _enumByName(AllowedMedium.values, json['allowedMedium']) ??
                      AllowedMedium.both,
              maxDurationMs: json['maxDurationMs'] as int? ?? 5 * 60 * 1000,
              encodingProfile:
                  _enumByName(ProfileKind.values, json['encodingProfile']) ??
                      ProfileKind.balanced,
              isSystem: Value(json['isSystem'] as bool? ?? false),
              iconKey: json['iconKey'] as String? ?? 'shapes',
              colorKey: json['colorKey'] as String? ?? 'slate',
              sortOrder: Value(json['sortOrder'] as int? ?? 0),
            ),
          );
      typeIdByOldId[json['id'] as int] = id;
    }

    // --- tags: ensureTag collapses case-variants, so importing "Guitar" when
    // "guitar" exists reuses the existing row.
    onProgress?.call(const BackupProgress(message: 'Restoring tags'));
    final tagIdByOldId = <int, int>{};
    for (final raw in (manifest['tags'] as List? ?? const [])) {
      final json = raw as Map<String, dynamic>;
      final tag = await _db.ensureTag(json['name'] as String);
      tagIdByOldId[json['id'] as int] = tag.id;
    }

    // --- entries
    final tagsByOldEntryId = <int, List<int>>{};
    for (final raw in (manifest['entryTags'] as List? ?? const [])) {
      final json = raw as Map<String, dynamic>;
      tagsByOldEntryId
          .putIfAbsent(json['entryId'] as int, () => [])
          .add(json['tagId'] as int);
    }

    // v1 archives have no `markers` key at all, so this is simply empty for
    // them -- an older backup restores as an entry with no markers rather than
    // failing to restore.
    final markersByOldEntryId = <int, List<int>>{};
    for (final raw in (manifest['markers'] as List? ?? const [])) {
      final json = raw as Map<String, dynamic>;
      final entryId = json['entryId'];
      final offset = json['offsetMs'];
      if (entryId is int && offset is int) {
        markersByOldEntryId.putIfAbsent(entryId, () => []).add(offset);
      }
    }

    // Existing media filenames, which is how "already imported" is detected.
    final existingKeys = {
      for (final e in await _db.allEntriesIncludingTrash())
        p.basename(e.filePath),
    };

    var imported = 0;
    var skipped = 0;
    var missingMedia = 0;

    for (var i = 0; i < entriesJson.length; i++) {
      final json = entriesJson[i];
      onProgress?.call(BackupProgress(
        message: 'Restoring entries (${i + 1} of ${entriesJson.length})',
        fraction: (i + 1) / entriesJson.length,
      ));

      final relativePath = json['filePath'] as String;
      final key = p.basename(relativePath);
      if (existingKeys.contains(key)) {
        skipped++;
        continue;
      }

      final typeId = typeIdByOldId[json['typeId'] as int];
      if (typeId == null) {
        // A row whose type is unresolvable cannot be displayed; better to skip
        // it than to attach it to an arbitrary type.
        skipped++;
        continue;
      }

      // Media goes down before the row, so a row never lands pointing at a file
      // that failed to extract (S9).
      if (!await place(relativePath)) {
        missingMedia++;
        continue;
      }
      final thumbPath = json['thumbnailPath'] as String?;
      final thumbWritten = thumbPath != null && await place(thumbPath);

      await _db.createEntry(
        EntriesCompanion.insert(
          title: Value(json['title'] as String?),
          note: Value(json['note'] as String?),
          medium: _enumByName(Medium.values, json['medium']) ?? Medium.video,
          typeId: typeId,
          filePath: relativePath,
          thumbnailPath: Value(thumbWritten ? thumbPath : null),
          durationMs: json['durationMs'] as int? ?? 0,
          fileSizeBytes: await _store.sizeOfRelative(relativePath),
          originalSizeBytes: Value(json['originalSizeBytes'] as int?),
          createdAt: _date(json['createdAt']) ?? DateTime.now(),
          updatedAt: _date(json['updatedAt']) ?? DateTime.now(),
          // S7: recordedAt may differ from createdAt for an import -- it is the
          // moment the recording happened, which is what the library sorts by.
          recordedAt: _date(json['recordedAt']) ?? DateTime.now(),
          width: Value(json['width'] as int?),
          height: Value(json['height'] as int?),
          codec: Value(json['codec'] as String?),
          bitrateKbps: Value(json['bitrateKbps'] as int?),
          latitude: Value((json['latitude'] as num?)?.toDouble()),
          longitude: Value((json['longitude'] as num?)?.toDouble()),
          isFavorite: Value(json['isFavorite'] as bool? ?? false),
          isDeleted: Value(json['isDeleted'] as bool? ?? false),
          deletedAt: Value(_date(json['deletedAt'])),
          amplitudeEnvelope: Value(_envelope(json['amplitudeEnvelope'])),
        ),
        tagIds: (tagsByOldEntryId[json['id'] as int] ?? const [])
            .map((oldId) => tagIdByOldId[oldId])
            .whereType<int>()
            .toList(),
        // Re-normalized against the duration the archive records for the
        // entry. The offsets were already clamped when they were written, but
        // re-checking costs nothing and an archive is an untrusted input like
        // any other file the user hands us -- a hand-edited manifest must not
        // be able to plant a marker past the end of the file.
        markerOffsetsMs: normalizeMarkers(
          markersByOldEntryId[json['id'] as int] ?? const [],
          durationMs: json['durationMs'] as int? ?? 0,
        ),
      );
      existingKeys.add(key);
      imported++;
    }

    // The FTS index is written per-entry by createEntry, but a full rebuild
    // after an import is cheap insurance against a partial index.
    onProgress?.call(const BackupProgress(message: 'Rebuilding search index'));
    await _db.rebuildSearchIndex();

    return ImportResult(
      imported: imported,
      skipped: skipped,
      missingMedia: missingMedia,
    );
  }

  /// Unpacks [source] to [destination], or answers false if there is none.
  ///
  /// Streamed to disk. Reading an entry into memory first is fine for a voice
  /// note and fatal for a ten-minute video, which runs to a few hundred MB.
  static Future<bool> _unpack(ArchiveFile? source, File destination) async {
    if (source == null) return false;
    await destination.parent.create(recursive: true);
    final output = OutputFileStream(destination.path);
    try {
      source.writeContent(output);
    } catch (_) {
      await output.close();
      if (destination.existsSync()) await destination.delete();
      rethrow;
    }
    await output.close();
    return true;
  }

  static Future<bool> _moveIfPresent(File from, File to) async {
    if (!from.existsSync()) return false;
    await to.parent.create(recursive: true);
    await from.rename(to.path);
    return true;
  }

  /// Used by [ImportMode.replace]. Deletes media files as well as rows —
  /// otherwise the replaced entries' files would linger as orphans.
  Future<void> _wipeEverything() async {
    final entries = await _db.allEntriesIncludingTrash();
    for (final entry in entries) {
      await _store.deleteRelative(entry.filePath);
      await _store.deleteRelative(entry.thumbnailPath);
      await _store.deleteOriginalOf(entry.filePath);
      await _db.purgeEntry(entry.id);
    }
    for (final tag in await _db.allTags()) {
      await _db.deleteTag(tag.id);
    }
  }

  // ---------------------------------------------------------------- mapping

  Map<String, dynamic> _entryToJson(EntryRow e) => {
        'id': e.id,
        'title': e.title,
        'note': e.note,
        'medium': e.medium.name,
        'typeId': e.typeId,
        // Relative, exactly as stored -- an absolute path would be meaningless
        // on the importing device (S9).
        'filePath': e.filePath,
        'thumbnailPath': e.thumbnailPath,
        'durationMs': e.durationMs,
        'fileSizeBytes': e.fileSizeBytes,
        'originalSizeBytes': e.originalSizeBytes,
        'createdAt': e.createdAt.toIso8601String(),
        'updatedAt': e.updatedAt.toIso8601String(),
        'recordedAt': e.recordedAt.toIso8601String(),
        'width': e.width,
        'height': e.height,
        'codec': e.codec,
        'bitrateKbps': e.bitrateKbps,
        'latitude': e.latitude,
        'longitude': e.longitude,
        'isFavorite': e.isFavorite,
        'isDeleted': e.isDeleted,
        'deletedAt': e.deletedAt?.toIso8601String(),
        // base64 because the manifest is JSON. Absent rather than null for the
        // common case (video, and pre-v2 audio), so a v2 archive of a library
        // with no waveforms is byte-for-byte as small as a v1 one was.
        if (e.amplitudeEnvelope != null)
          'amplitudeEnvelope': base64Encode(e.amplitudeEnvelope!),
      };

  Map<String, dynamic> _typeToJson(EntryTypeRow t) => {
        'id': t.id,
        'name': t.name,
        'allowedMedium': t.allowedMedium.name,
        'maxDurationMs': t.maxDurationMs,
        'encodingProfile': t.encodingProfile.name,
        'isSystem': t.isSystem,
        'iconKey': t.iconKey,
        'colorKey': t.colorKey,
        'sortOrder': t.sortOrder,
      };

  Map<String, dynamic> _tagToJson(TagRow t) => {
        'id': t.id,
        'name': t.name,
        'colorKey': t.colorKey,
      };

  /// Decodes a base64 envelope, tolerating anything that is not one.
  ///
  /// A corrupt envelope must not cost the user the entry: the waveform is a
  /// convenience, so a bad value degrades to the plain slider rather than
  /// failing the import.
  static Uint8List? _envelope(Object? raw) {
    if (raw is! String || raw.isEmpty) return null;
    try {
      final bytes = base64Decode(raw);
      return bytes.isEmpty ? null : bytes;
    } on FormatException {
      return null;
    }
  }

  static T? _enumByName<T extends Enum>(List<T> values, Object? name) {
    if (name is! String) return null;
    for (final value in values) {
      if (value.name == name) return value;
    }
    return null;
  }

  static DateTime? _date(Object? raw) =>
      raw is String ? DateTime.tryParse(raw) : null;
}

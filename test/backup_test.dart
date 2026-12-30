import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:cairn/backup/backup_service.dart';
import 'package:cairn/data/database.dart';
import 'package:cairn/data/library_queries.dart';
import 'package:cairn/domain/entry_filter.dart';
import 'package:cairn/media/media_store.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// Export/import is the app's only safety net (S11: "offline means *you* are the
/// only backup"), so it gets tested against a real filesystem and a real zip
/// rather than mocks. A silent bug here loses everything the user has.
void main() {
  // This suite deliberately runs two CairnDatabase instances at once to model a
  // source install and a destination install. They use separate in-memory
  // executors, so drift's shared-executor race warning does not apply here.
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory sourceRoot;
  late Directory destRoot;
  late Directory archiveDir;
  late CairnDatabase sourceDb;
  late MediaStore sourceStore;

  setUp(() {
    sourceRoot = Directory.systemTemp.createTempSync('cairn-src');
    destRoot = Directory.systemTemp.createTempSync('cairn-dst');
    archiveDir = Directory.systemTemp.createTempSync('cairn-zip');
    sourceDb = CairnDatabase.forTesting(NativeDatabase.memory());
    sourceStore = MediaStore.forTesting(sourceRoot);
  });

  tearDown(() async {
    await sourceDb.close();
    for (final dir in [sourceRoot, destRoot, archiveDir]) {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    }
  });

  /// Creates an entry with a real file behind it.
  Future<int> seedEntry(
    CairnDatabase db,
    MediaStore store, {
    required String title,
    String type = 'Diary',
    List<String> tags = const [],
    int bytes = 512,
    bool withThumbnail = false,
    Medium medium = Medium.video,
    DateTime? recordedAt,
    List<int> markerOffsetsMs = const [],
    Uint8List? envelope,
  }) async {
    final mediaPath = store.newMediaPath('mp4');
    File(mediaPath).writeAsBytesSync(List.filled(bytes, 3));
    final relative = store.relativize(mediaPath);

    String? thumbRelative;
    if (withThumbnail) {
      final thumbAbsolute =
          p.join(store.resolve(MediaStore.thumbDirName), 'thumb-$title.jpg');
      File(thumbAbsolute).writeAsBytesSync(List.filled(32, 9));
      thumbRelative = store.relativize(thumbAbsolute);
    }

    final types = {for (final t in await db.allTypes()) t.name: t};
    final tagIds = <int>[];
    for (final name in tags) {
      tagIds.add((await db.ensureTag(name)).id);
    }

    final at = recordedAt ?? DateTime(2026, 4, 1, 10, 30);
    return db.createEntry(
      EntriesCompanion.insert(
        title: Value(title),
        note: Value('note for $title'),
        medium: medium,
        typeId: types[type]!.id,
        filePath: relative,
        thumbnailPath: Value(thumbRelative),
        durationMs: 45000,
        fileSizeBytes: bytes,
        originalSizeBytes: Value(bytes * 10),
        createdAt: at,
        updatedAt: at,
        recordedAt: at,
        amplitudeEnvelope: Value(envelope),
      ),
      tagIds: tagIds,
      markerOffsetsMs: markerOffsetsMs,
    );
  }

  /// A fresh, empty install to import into.
  ({CairnDatabase db, MediaStore store}) freshInstall() => (
        db: CairnDatabase.forTesting(NativeDatabase.memory()),
        store: MediaStore.forTesting(destRoot),
      );

  group('export', () {
    test('writes a versioned manifest plus the media files', () async {
      await seedEntry(sourceDb, sourceStore,
          title: 'first', tags: ['guitar'], withThumbnail: true);

      final service = BackupService(sourceDb, sourceStore);
      final result =
          await service.exportArchive(outputDirectory: archiveDir);

      expect(result.entryCount, 1);
      expect(File(result.archivePath).existsSync(), isTrue);

      final archive =
          ZipDecoder().decodeStream(InputFileStream(result.archivePath));
      final names = archive.files.map((f) => f.name).toList();

      expect(names, contains(manifestFileName));
      // Media is stored under its relative path, so it lands back in the right
      // place on import without any path rewriting.
      expect(names.where((n) => n.startsWith('media/')), hasLength(1));
      expect(names.where((n) => n.startsWith('thumbs/')), hasLength(1));

      final manifest = jsonDecode(utf8.decode(
        archive.files.firstWhere((f) => f.name == manifestFileName).readBytes()!,
      )) as Map<String, dynamic>;

      expect(manifest['manifestVersion'], manifestVersion);
      expect(manifest['app'], 'cairn');
      expect(manifest['entries'], hasLength(1));
      expect(manifest['tags'], hasLength(1));
      // All five system types travel, so an import can resolve any typeId.
      expect(manifest['entryTypes'], hasLength(5));
    });

    test('an entry whose file has vanished does not abort the export',
        () async {
      final id = await seedEntry(sourceDb, sourceStore, title: 'ghost');
      final row = await sourceDb.entryById(id);
      // Simulate the orphan case from S9.
      await sourceStore.deleteRelative(row!.filePath);

      final result = await BackupService(sourceDb, sourceStore)
          .exportArchive(outputDirectory: archiveDir);

      // A partial backup beats no backup.
      expect(result.entryCount, 1);
      expect(File(result.archivePath).existsSync(), isTrue);
    });

    test('exports an empty library without error', () async {
      final result = await BackupService(sourceDb, sourceStore)
          .exportArchive(outputDirectory: archiveDir);
      expect(result.entryCount, 0);
      expect(File(result.archivePath).existsSync(), isTrue);
    });
  });

  group('import', () {
    test('round-trips entries, tags, notes and media bytes', () async {
      await seedEntry(sourceDb, sourceStore,
          title: 'practice', type: 'Practice', tags: ['guitar', 'scales'],
          bytes: 700, withThumbnail: true);
      await seedEntry(sourceDb, sourceStore,
          title: 'diary', medium: Medium.audio);

      final exported = await BackupService(sourceDb, sourceStore)
          .exportArchive(outputDirectory: archiveDir);

      final fresh = freshInstall();
      addTearDown(fresh.db.close);

      final result = await BackupService(fresh.db, fresh.store)
          .importArchive(exported.archivePath);

      expect(result.imported, 2);
      expect(result.skipped, 0);
      expect(result.missingMedia, 0);

      final items = await fresh.db.watchLibrary(EntryFilter.empty).first;
      expect(items.map((i) => i.entry.title), containsAll(['practice', 'diary']));

      final practice = items.firstWhere((i) => i.entry.title == 'practice');
      expect(practice.typeName, 'Practice');
      expect(practice.tagNames..sort(), ['guitar', 'scales']);
      expect(practice.entry.note, 'note for practice');
      expect(practice.entry.medium, Medium.video);
      // The media actually arrived, at the path the row points at.
      expect(fresh.store.existsRelative(practice.entry.filePath), isTrue);
      expect(await fresh.store.sizeOfRelative(practice.entry.filePath), 700);
      expect(practice.entry.thumbnailPath, isNotNull);
      expect(fresh.store.existsRelative(practice.entry.thumbnailPath!), isTrue);

      final diary = items.firstWhere((i) => i.entry.title == 'diary');
      expect(diary.entry.medium, Medium.audio);
    });

    test('recordedAt survives, so imported entries keep their place in time',
        () async {
      // S7: recordedAt may differ from createdAt for an import. If it were reset
      // to "now", a restored library would collapse into a single day.
      final when = DateTime(2025, 11, 3, 21, 15);
      await seedEntry(sourceDb, sourceStore, title: 'old', recordedAt: when);

      final exported = await BackupService(sourceDb, sourceStore)
          .exportArchive(outputDirectory: archiveDir);
      final fresh = freshInstall();
      addTearDown(fresh.db.close);
      await BackupService(fresh.db, fresh.store)
          .importArchive(exported.archivePath);

      final item = (await fresh.db.watchLibrary(EntryFilter.empty).first).single;
      expect(item.entry.recordedAt, when);
    });

    test('importing the same archive twice is a no-op', () async {
      // The media filename is a uuid, so it is a stable cross-device identity.
      // Without that, a second import would silently double the library.
      await seedEntry(sourceDb, sourceStore, title: 'once');
      final exported = await BackupService(sourceDb, sourceStore)
          .exportArchive(outputDirectory: archiveDir);

      final fresh = freshInstall();
      addTearDown(fresh.db.close);
      final service = BackupService(fresh.db, fresh.store);

      final first = await service.importArchive(exported.archivePath);
      final second = await service.importArchive(exported.archivePath);

      expect(first.imported, 1);
      expect(second.imported, 0);
      expect(second.skipped, 1);
      expect(await fresh.db.watchLibrary(EntryFilter.empty).first, hasLength(1));
    });

    test('merge keeps existing entries; replace clears them first', () async {
      await seedEntry(sourceDb, sourceStore, title: 'from backup');
      final exported = await BackupService(sourceDb, sourceStore)
          .exportArchive(outputDirectory: archiveDir);

      // --- merge
      final merging = freshInstall();
      addTearDown(merging.db.close);
      await seedEntry(merging.db, merging.store, title: 'already here');
      await BackupService(merging.db, merging.store)
          .importArchive(exported.archivePath, mode: ImportMode.merge);
      final merged = await merging.db.watchLibrary(EntryFilter.empty).first;
      expect(merged.map((i) => i.entry.title),
          containsAll(['already here', 'from backup']));

      // --- replace
      final replacing = (
        db: CairnDatabase.forTesting(NativeDatabase.memory()),
        store: MediaStore.forTesting(
          Directory.systemTemp.createTempSync('cairn-rep'),
        ),
      );
      addTearDown(replacing.db.close);
      await seedEntry(replacing.db, replacing.store, title: 'will be gone');
      await BackupService(replacing.db, replacing.store)
          .importArchive(exported.archivePath, mode: ImportMode.replace);
      final replaced = await replacing.db.watchLibrary(EntryFilter.empty).first;
      expect(replaced.map((i) => i.entry.title), ['from backup']);
    });

    test('imported entries are searchable', () async {
      // The FTS index lives outside the entries table, so an import that forgot
      // to index would restore invisible-to-search entries.
      await seedEntry(sourceDb, sourceStore,
          title: 'fingerpicking practice', tags: ['guitar']);
      final exported = await BackupService(sourceDb, sourceStore)
          .exportArchive(outputDirectory: archiveDir);

      final fresh = freshInstall();
      addTearDown(fresh.db.close);
      await BackupService(fresh.db, fresh.store)
          .importArchive(exported.archivePath);

      final byTitle = await fresh.db
          .watchLibrary(const EntryFilter(searchText: 'fingerpicking'))
          .first;
      expect(byTitle, hasLength(1));

      final byTag =
          await fresh.db.watchLibrary(const EntryFilter(searchText: 'guitar')).first;
      expect(byTag, hasLength(1));
    });

    test('system types are reused rather than duplicated', () async {
      await seedEntry(sourceDb, sourceStore, title: 'x');
      final exported = await BackupService(sourceDb, sourceStore)
          .exportArchive(outputDirectory: archiveDir);

      final fresh = freshInstall();
      addTearDown(fresh.db.close);
      await BackupService(fresh.db, fresh.store)
          .importArchive(exported.archivePath);

      // The fresh install already seeded the five; the import must match them by
      // name instead of creating a second "Diary".
      expect(await fresh.db.allTypes(), hasLength(5));
    });

    test('tags merge case-insensitively', () async {
      await seedEntry(sourceDb, sourceStore, title: 'a', tags: ['Guitar']);
      final exported = await BackupService(sourceDb, sourceStore)
          .exportArchive(outputDirectory: archiveDir);

      final fresh = freshInstall();
      addTearDown(fresh.db.close);
      await fresh.db.ensureTag('guitar'); // already present, lower-case
      await BackupService(fresh.db, fresh.store)
          .importArchive(exported.archivePath);

      expect(await fresh.db.allTags(), hasLength(1));
    });
  });

  group('markers and waveform envelopes', () {
    test('markers round-trip through an archive', () async {
      // Principle #3: offline means the user is the only backup, so anything
      // the app stores has to survive export/import -- markers included.
      await seedEntry(sourceDb, sourceStore,
          title: 'practice',
          type: 'Practice',
          markerOffsetsMs: [1000, 12000, 30000]);

      final exported = await BackupService(sourceDb, sourceStore)
          .exportArchive(outputDirectory: archiveDir);
      final fresh = freshInstall();
      addTearDown(fresh.db.close);
      await BackupService(fresh.db, fresh.store)
          .importArchive(exported.archivePath);

      final items = await fresh.db.watchLibrary(EntryFilter.empty).first;
      final restored = items.single.entry;
      final markers = await fresh.db.markersFor(restored.id);
      expect(markers.map((m) => m.offsetMs), [1000, 12000, 30000]);
    });

    test('markers follow their entry, not the old row id', () async {
      // The importing database assigns fresh ids, so a marker attached by the
      // *old* id would silently land on the wrong entry.
      await seedEntry(sourceDb, sourceStore,
          title: 'first', markerOffsetsMs: [5000]);
      await seedEntry(sourceDb, sourceStore,
          title: 'second', markerOffsetsMs: [9000, 20000]);

      final exported = await BackupService(sourceDb, sourceStore)
          .exportArchive(outputDirectory: archiveDir);
      final fresh = freshInstall();
      addTearDown(fresh.db.close);
      await BackupService(fresh.db, fresh.store)
          .importArchive(exported.archivePath);

      final items = await fresh.db.watchLibrary(EntryFilter.empty).first;
      final first = items.firstWhere((i) => i.entry.title == 'first').entry;
      final second = items.firstWhere((i) => i.entry.title == 'second').entry;

      expect((await fresh.db.markersFor(first.id)).map((m) => m.offsetMs),
          [5000]);
      expect((await fresh.db.markersFor(second.id)).map((m) => m.offsetMs),
          [9000, 20000]);
    });

    test('an envelope round-trips byte for byte', () async {
      final envelope = Uint8List.fromList([0, 7, 128, 255, 3]);
      await seedEntry(sourceDb, sourceStore,
          title: 'audio', medium: Medium.audio, envelope: envelope);

      final exported = await BackupService(sourceDb, sourceStore)
          .exportArchive(outputDirectory: archiveDir);
      final fresh = freshInstall();
      addTearDown(fresh.db.close);
      await BackupService(fresh.db, fresh.store)
          .importArchive(exported.archivePath);

      final items = await fresh.db.watchLibrary(EntryFilter.empty).first;
      expect(items.single.entry.amplitudeEnvelope, envelope);
    });

    test('an entry with no envelope stays without one', () async {
      await seedEntry(sourceDb, sourceStore, title: 'video');

      final exported = await BackupService(sourceDb, sourceStore)
          .exportArchive(outputDirectory: archiveDir);
      final fresh = freshInstall();
      addTearDown(fresh.db.close);
      await BackupService(fresh.db, fresh.store)
          .importArchive(exported.archivePath);

      final items = await fresh.db.watchLibrary(EntryFilter.empty).first;
      // Null, not an empty blob: the player treats those differently.
      expect(items.single.entry.amplitudeEnvelope, isNull);
    });

    test('a v1 archive still restores, without markers or envelopes', () async {
      // The whole point of versioning the manifest. A v1 archive has no
      // `markers` key and no `amplitudeEnvelope` field; restoring must produce
      // an entry with neither rather than throwing.
      await seedEntry(sourceDb, sourceStore, title: 'old', tags: ['guitar']);
      final exported = await BackupService(sourceDb, sourceStore)
          .exportArchive(outputDirectory: archiveDir);

      final downgraded = await _rewriteManifest(
        exported.archivePath,
        archiveDir,
        (manifest) {
          manifest['manifestVersion'] = 1;
          manifest.remove('markers');
          for (final entry in (manifest['entries'] as List)) {
            (entry as Map<String, dynamic>).remove('amplitudeEnvelope');
          }
          return manifest;
        },
      );

      final fresh = freshInstall();
      addTearDown(fresh.db.close);
      final result =
          await BackupService(fresh.db, fresh.store).importArchive(downgraded);

      expect(result.imported, 1);
      final items = await fresh.db.watchLibrary(EntryFilter.empty).first;
      expect(items.single.entry.title, 'old');
      expect(items.single.tagNames, ['guitar']);
      expect(items.single.entry.amplitudeEnvelope, isNull);
      expect(await fresh.db.markersFor(items.single.entry.id), isEmpty);
    });

    test('a corrupt envelope degrades instead of failing the import', () async {
      await seedEntry(sourceDb, sourceStore,
          title: 'audio',
          medium: Medium.audio,
          envelope: Uint8List.fromList([1, 2, 3]));
      final exported = await BackupService(sourceDb, sourceStore)
          .exportArchive(outputDirectory: archiveDir);

      final corrupted = await _rewriteManifest(
        exported.archivePath,
        archiveDir,
        (manifest) {
          for (final entry in (manifest['entries'] as List)) {
            (entry as Map<String, dynamic>)['amplitudeEnvelope'] =
                'not base64 !!';
          }
          return manifest;
        },
      );

      final fresh = freshInstall();
      addTearDown(fresh.db.close);
      final result =
          await BackupService(fresh.db, fresh.store).importArchive(corrupted);

      // The waveform is a convenience; losing it must not cost the recording.
      expect(result.imported, 1);
      final items = await fresh.db.watchLibrary(EntryFilter.empty).first;
      expect(items.single.entry.amplitudeEnvelope, isNull);
    });
  });

  group('rejects bad input', () {
    test('a file that is not a zip', () async {
      final junk = File(p.join(archiveDir.path, 'not-a-zip.zip'))
        ..writeAsStringSync('hello');
      final fresh = freshInstall();
      addTearDown(fresh.db.close);

      await expectLater(
        BackupService(fresh.db, fresh.store).importArchive(junk.path),
        throwsA(isA<BackupException>()),
      );
    });

    test('a zip with no manifest', () async {
      final path = p.join(archiveDir.path, 'empty.zip');
      final encoder = ZipFileEncoder()..create(path);
      encoder.addArchiveFile(ArchiveFile.string('readme.txt', 'nothing here'));
      await encoder.close();

      final fresh = freshInstall();
      addTearDown(fresh.db.close);
      await expectLater(
        BackupService(fresh.db, fresh.store).importArchive(path),
        throwsA(isA<BackupException>()),
      );
    });

    test('a manifest from a newer format is refused, not half-imported',
        () async {
      final path = p.join(archiveDir.path, 'future.zip');
      final encoder = ZipFileEncoder()..create(path);
      encoder.addArchiveFile(ArchiveFile.string(
        manifestFileName,
        jsonEncode({'manifestVersion': manifestVersion + 1, 'entries': []}),
      ));
      await encoder.close();

      final fresh = freshInstall();
      addTearDown(fresh.db.close);
      await expectLater(
        BackupService(fresh.db, fresh.store).importArchive(path),
        throwsA(predicate((e) =>
            e is BackupException && e.message.contains('newer version'))),
      );
    });

    test('an entry with no media in the archive is reported, not invented',
        () async {
      final path = p.join(archiveDir.path, 'headless.zip');
      final encoder = ZipFileEncoder()..create(path);
      encoder.addArchiveFile(ArchiveFile.string(
        manifestFileName,
        jsonEncode({
          'manifestVersion': manifestVersion,
          'entryTypes': [
            {
              'id': 1,
              'name': 'Diary',
              'allowedMedium': 'both',
              'maxDurationMs': 300000,
              'encodingProfile': 'balanced',
              'isSystem': true,
              'iconKey': 'book',
              'colorKey': 'indigo',
              'sortOrder': 1,
            }
          ],
          'tags': [],
          'entryTags': [],
          'entries': [
            {
              'id': 1,
              'title': 'no file',
              'medium': 'video',
              'typeId': 1,
              'filePath': 'media/absent.mp4',
              'durationMs': 1000,
              'fileSizeBytes': 10,
              'createdAt': '2026-01-01T00:00:00.000',
              'updatedAt': '2026-01-01T00:00:00.000',
              'recordedAt': '2026-01-01T00:00:00.000',
            }
          ],
        }),
      ));
      await encoder.close();

      final fresh = freshInstall();
      addTearDown(fresh.db.close);
      final result =
          await BackupService(fresh.db, fresh.store).importArchive(path);

      expect(result.imported, 0);
      expect(result.missingMedia, 1);
      // No row was written, so the library cannot show an entry with nothing
      // behind it.
      expect(await fresh.db.watchLibrary(EntryFilter.empty).first, isEmpty);
    });
  });

  group('a hostile or damaged archive', () {
    Future<String> forged(
      Map<String, dynamic> Function(Map<String, dynamic>) edit, {
      bool dropMedia = false,
    }) async {
      await seedEntry(sourceDb, sourceStore, title: 'theirs');
      final exported = await BackupService(sourceDb, sourceStore)
          .exportArchive(outputDirectory: archiveDir);
      return _rewriteManifest(exported.archivePath, archiveDir, edit,
          dropMedia: dropMedia);
    }

    for (final path in ['../escaped.mp4', '/tmp/escaped.mp4', 'cairn.sqlite']) {
      test('cannot write to $path', () async {
        final archive = await forged((m) {
          ((m['entries'] as List).single as Map<String, dynamic>)['filePath'] =
              path;
          return m;
        });
        final fresh = freshInstall();
        addTearDown(fresh.db.close);
        await expectLater(
          BackupService(fresh.db, fresh.store).importArchive(archive),
          throwsA(isA<BackupException>()),
        );
        expect(await fresh.db.allEntriesIncludingTrash(), isEmpty);
      });
    }

    // Replace deletes the library first, so each of these used to end with an
    // empty app and an error message.
    final broken = <String, Map<String, dynamic> Function(Map<String, dynamic>)>{
      'entries that are not a list': (m) => m..['entries'] = 'garbage',
      'a tag with no name': (m) => m
        ..['tags'] = [
          {'id': 1}
        ],
      'a duration that is text': (m) {
        ((m['entries'] as List).single as Map<String, dynamic>)['durationMs'] =
            'long';
        return m;
      },
    };
    for (final MapEntry(key: name, value: edit) in broken.entries) {
      test('replacing with $name keeps what was there', () async {
        final archive = await forged(edit);
        final fresh = freshInstall();
        addTearDown(fresh.db.close);
        await seedEntry(fresh.db, fresh.store, title: 'mine');

        await expectLater(
          BackupService(fresh.db, fresh.store)
              .importArchive(archive, mode: ImportMode.replace),
          throwsA(isA<BackupException>()),
        );
        final kept = (await fresh.db.allEntriesIncludingTrash()).single;
        expect(kept.title, 'mine');
        expect(fresh.store.existsRelative(kept.filePath), isTrue);
      });
    }

    test('replacing with a backup that holds no recordings is refused',
        () async {
      final archive = await forged((m) => m, dropMedia: true);
      final fresh = freshInstall();
      addTearDown(fresh.db.close);
      await seedEntry(fresh.db, fresh.store, title: 'mine');

      await expectLater(
        BackupService(fresh.db, fresh.store)
            .importArchive(archive, mode: ImportMode.replace),
        throwsA(isA<BackupException>()),
      );
      expect(await fresh.db.allEntriesIncludingTrash(), hasLength(1));
    });
  });

  test('replacing a library with its own backup restores it whole', () async {
    // The files on disk and the files in the archive share their names here, so
    // clearing and unpacking in the wrong order would delete what was restored.
    await seedEntry(sourceDb, sourceStore, title: 'same', withThumbnail: true);
    final service = BackupService(sourceDb, sourceStore);
    final exported = await service.exportArchive(outputDirectory: archiveDir);

    final result = await service.importArchive(exported.archivePath,
        mode: ImportMode.replace);

    expect(result.imported, 1);
    final entry = (await sourceDb.allEntriesIncludingTrash()).single;
    expect(sourceStore.existsRelative(entry.filePath), isTrue);
    expect(sourceStore.existsRelative(entry.thumbnailPath!), isTrue);
    expect(Directory(sourceStore.resolve('restore')).existsSync(), isFalse,
        reason: 'nothing left in the staging folder');
  });

  test('a new export clears the previous one, and nothing else', () async {
    final old = File(p.join(archiveDir.path, 'cairn-backup-old.zip'))
      ..writeAsStringSync('x');
    final unrelated = File(p.join(archiveDir.path, 'holiday.zip'))
      ..writeAsStringSync('x');
    await BackupService.deleteOldArchives(archiveDir,
        olderThan: const Duration(days: 1));
    expect(old.existsSync(), isTrue, reason: 'may still be being read');

    await BackupService(sourceDb, sourceStore)
        .exportArchive(outputDirectory: archiveDir);
    expect(old.existsSync(), isFalse);
    expect(unrelated.existsSync(), isTrue);
  });
}

/// Rewrites an archive's manifest, leaving its media files alone unless
/// [dropMedia] is set.
///
/// Used to forge an older or corrupt archive from a real one, which is the only
/// honest way to test backward compatibility: hand-writing a "v1 archive" would
/// test a fiction, while this starts from something the app genuinely produced.
Future<String> _rewriteManifest(
  String archivePath,
  Directory outputDir,
  Map<String, dynamic> Function(Map<String, dynamic>) edit, {
  bool dropMedia = false,
}) async {
  final original = ZipDecoder().decodeBytes(File(archivePath).readAsBytesSync());

  final out = Archive();
  for (final file in original.files) {
    if (!file.isFile) continue;
    if (file.name == 'manifest.json') {
      final manifest =
          jsonDecode(utf8.decode(file.readBytes()!)) as Map<String, dynamic>;
      final bytes = utf8.encode(jsonEncode(edit(manifest)));
      out.addFile(ArchiveFile.bytes('manifest.json', bytes));
    } else if (!dropMedia) {
      final bytes = file.readBytes()!;
      out.addFile(ArchiveFile.bytes(file.name, bytes));
    }
  }

  final path = p.join(outputDir.path, 'rewritten.zip');
  File(path).writeAsBytesSync(ZipEncoder().encode(out));
  return path;
}

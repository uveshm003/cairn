import 'package:cairn/data/database.dart';
import 'package:cairn/ui/widgets/formatting.dart';
import 'package:flutter/material.dart' show Brightness;
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('formatBytes', () {
    test('scales through the units', () {
      expect(formatBytes(512), '512 B');
      expect(formatBytes(1536), '1.5 KB');
      expect(formatBytes(7 * 1024 * 1024), '7.0 MB');
    });

    test('drops the decimal once the number is wide', () {
      expect(formatBytes(450 * 1024 * 1024), '450 MB');
    });
  });

  group('formatDuration', () {
    test('seconds below a minute, then minutes', () {
      expect(formatDuration(15500), '16s');
      expect(formatDuration(90000), '1m 30s');
      expect(formatDuration(600000), '10m');
    });

    test('hours for a long practice session', () {
      expect(formatDuration(3900000), '1h 5m');
    });

    test('rounding carries into the next unit', () {
      expect(formatDuration(59600), '1m');
      expect(formatDuration(119700), '2m');
      expect(formatDuration(3599600), '1h 0m');
      expect(formatDuration(7199000), '1h 59m');
    });
  });

  group('calendarDaysBetween', () {
    test('counts dates, not elapsed hours', () {
      expect(
        calendarDaysBetween(
            DateTime(2026, 5, 10, 23, 59), DateTime(2026, 5, 11, 0, 1)),
        1,
      );
      expect(
        calendarDaysBetween(DateTime(2026, 5, 10, 1), DateTime(2026, 5, 10, 23)),
        0,
      );
    });

    test('is not thrown off by any day of the year', () {
      // Local midnights are 23 hours apart on a spring clock change. Whether one
      // happens depends on the machine's time zone, so every day is checked.
      for (var d = 1; d <= 365; d++) {
        expect(
          calendarDaysBetween(DateTime(2026, 1, d), DateTime(2026, 1, d + 1)),
          1,
        );
      }
    });
  });

  group('formatClock', () {
    test('pads seconds so the width does not jump while recording', () {
      expect(formatClock(5000), '0:05');
      expect(formatClock(65000), '1:05');
      expect(formatClock(600000), '10:00');
    });
  });

  group('displayTitle', () {
    EntryRow entry({String? title}) => EntryRow(
          id: 1,
          title: title,
          medium: Medium.video,
          typeId: 1,
          filePath: 'media/x.mp4',
          durationMs: 1000,
          fileSizeBytes: 10,
          createdAt: DateTime(2026, 5, 10, 14, 30),
          updatedAt: DateTime(2026, 5, 10, 14, 30),
          recordedAt: DateTime(2026, 5, 10, 14, 30),
          isFavorite: false,
          isDeleted: false,
        );

    test('uses the title when there is one', () {
      expect(displayTitle(entry(title: 'Travis pattern'), 'Diary'),
          'Travis pattern');
    });

    test('falls back to the S6 auto-title when the title is empty', () {
      // Whitespace counts as empty: a title of spaces would otherwise render as
      // a blank row in the library.
      for (final blank in [null, '', '   ']) {
        final result = displayTitle(entry(title: blank), 'Diary');
        expect(result, contains('Diary'));
        expect(result, contains('2026'));
      }
    });
  });

  test('iconForKey and colorForKey never fail on an unknown key', () {
    // Keys come out of the database and could arrive from an imported archive
    // written by a different build, so an unknown one must degrade rather than
    // throw.
    expect(() => iconForKey('nonsense'), returnsNormally);
    expect(() => colorForKey('nonsense', Brightness.dark), returnsNormally);
  });
}

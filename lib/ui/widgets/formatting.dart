/// Display helpers shared across screens.
///
/// Centralised so a duration or a byte count reads the same everywhere — a
/// library tile and a detail screen disagreeing about whether 90 seconds is
/// "1m 30s" or "1.5 min" is the kind of small inconsistency that makes an app
/// feel unfinished.
library;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../data/database.dart';
import '../theme/tokens.dart';

String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB'];
  var value = bytes / 1024;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  // Drop the decimal once the number is wide enough not to need it.
  return '${value.toStringAsFixed(value >= 100 ? 0 : 1)} ${units[unit]}';
}

/// Clock-style duration, for players and recording indicators.
String formatClock(int ms) {
  final total = (ms / 1000).round();
  final minutes = total ~/ 60;
  final seconds = total % 60;
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}

/// Prose duration, for lists and metadata.
String formatDuration(int ms) {
  // Rounded once, up front. Rounding each part on its own carried nothing over,
  // so 59.6 seconds read "60s" and 1:59.7 read "1m 60s".
  final seconds = (ms / 1000).round();
  if (seconds < 60) return '${seconds}s';
  final minutes = seconds ~/ 60;
  if (minutes < 60) {
    final rest = seconds % 60;
    return rest == 0 ? '${minutes}m' : '${minutes}m ${rest}s';
  }
  return '${minutes ~/ 60}h ${minutes % 60}m';
}

/// Whole calendar days from [day] to [now].
///
/// Counted in UTC, where every day is 24 hours. Subtracting local midnights
/// gives 23 hours across a spring clock change, which truncates to zero days and
/// files yesterday's entries under "Today".
int calendarDaysBetween(DateTime day, DateTime now) =>
    DateTime.utc(now.year, now.month, now.day)
        .difference(DateTime.utc(day.year, day.month, day.day))
        .inDays;

/// Relative for recent entries, absolute once "3 days ago" stops being useful.
String formatWhen(DateTime when) {
  final now = DateTime.now();
  final dayDelta = calendarDaysBetween(when, now);

  final time = DateFormat.jm().format(when);
  if (dayDelta == 0) return 'Today, $time';
  if (dayDelta == 1) return 'Yesterday, $time';
  if (dayDelta > 0 && dayDelta < 7) {
    return '${DateFormat.EEEE().format(when)}, $time';
  }
  if (when.year == now.year) {
    return '${DateFormat.MMMd().format(when)}, $time';
  }
  return '${DateFormat.yMMMd().format(when)}, $time';
}

String formatDateOnly(DateTime when) => DateFormat.yMMMd().format(when);

/// Time alone. Used inside a day-grouped list, where repeating the date the
/// heading already states is noise.
String formatTimeOnly(DateTime when) => DateFormat.jm().format(when);

/// Day heading for the grouped library: "Today", "Yesterday", a weekday name
/// for the last week, then a date. Uppercased by the eyebrow style, so this
/// returns natural case.
String formatDayHeading(DateTime day) {
  final now = DateTime.now();
  final delta = calendarDaysBetween(day, now);

  if (delta == 0) return 'Today';
  if (delta == 1) return 'Yesterday';
  // Inside the last week a weekday is more use than a date -- "Tuesday" is how
  // people actually remember a recording.
  if (delta > 0 && delta < 7) return DateFormat.EEEE().format(day);
  if (day.year == now.year) return DateFormat.MMMMd().format(day);
  return DateFormat.yMMMMd().format(day);
}

/// The auto-title fallback from S6: `{Type} · {date} {time}`.
String autoTitle(String typeName, DateTime recordedAt) =>
    '$typeName · ${DateFormat.yMMMd().add_jm().format(recordedAt)}';

/// Resolves an entry's display title, falling back to the auto-title.
String displayTitle(EntryRow entry, String typeName) {
  final title = entry.title?.trim();
  if (title != null && title.isNotEmpty) return title;
  return autoTitle(typeName, entry.recordedAt);
}

/// Icon for a type's `iconKey`.
///
/// Keys rather than raw code points, so the icon survives being written to the
/// database and read back — and so an imported archive from a different build
/// cannot resolve to a garbage glyph.
IconData iconForKey(String key) => switch (key) {
      'bolt' => Icons.bolt_outlined,
      'book' => Icons.menu_book_outlined,
      'music' => Icons.music_note_outlined,
      'steps' => Icons.format_list_numbered,
      'shapes' => Icons.category_outlined,
      _ => Icons.circle_outlined,
    };

/// Accent colour for a type's `colorKey`.
///
/// Delegates to the palette so the type marks and the rest of the theme cannot
/// drift apart. Kept as a free function because call sites read better as
/// `colorForKey(item.colorKey, theme.brightness)` than a palette lookup.
Color colorForKey(String key, Brightness brightness) =>
    (brightness == Brightness.dark ? CairnPalette.dark : CairnPalette.light)
        .typeColor(key);

IconData iconForMedium(Medium medium) =>
    medium == Medium.audio ? Icons.mic_none : Icons.videocam_outlined;

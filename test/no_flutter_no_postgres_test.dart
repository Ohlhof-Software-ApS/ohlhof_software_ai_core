import 'dart:io';

import 'package:test/test.dart';

/// Core must stay usable from the Flutter Shaper, the shelf API and the
/// Gantry CLI alike: no Flutter, no dart:ui, no database driver.
void main() {
  test('lib/ imports neither flutter, postgres nor dart:ui', () {
    final forbidden = RegExp(r'''^\s*(?:import|export)\s+['"](package:flutter|package:postgres|dart:ui)''');
    final offenders = <String>[];

    final files = Directory('lib')
        .listSync(recursive: true, followLinks: false)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))
        .toList();
    expect(files, isNotEmpty);

    for (final file in files) {
      final lines = file.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (forbidden.hasMatch(lines[i])) offenders.add('${file.path}:${i + 1}: ${lines[i].trim()}');
      }
    }

    expect(offenders, isEmpty, reason: offenders.join('\n'));
  });
}

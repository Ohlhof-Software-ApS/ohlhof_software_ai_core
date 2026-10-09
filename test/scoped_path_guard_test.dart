import 'dart:io';

import 'package:ohlhof_software_ai_core/workspace.dart';
import 'package:test/test.dart';

void main() {
  const root = '/work/proj';
  final guard = ScopedPathGuard(
    root: root,
    writeScopes: const ['lib', 'test', 'pkg'],
    readOnlyFileNames: const {'pubspec.yaml', 'package.json'},
    allowedExtensions: const {'.dart', 'yaml', '.md'},
  );

  test('path inside a scope is allowed', () {
    final d = guard.inspect('lib/src/a.dart');
    expect(d.isAllowed, isTrue);
    expect(d.normalizedRelativePath, 'lib/src/a.dart');
    expect(d.matchingScope, 'lib');
  });

  test('leading ./ and backslashes are normalized', () {
    final d = guard.inspect('./lib\\a.dart');
    expect(d.isAllowed, isTrue);
    expect(d.normalizedRelativePath, 'lib/a.dart');
  });

  test('outside every scope is blocked', () {
    final d = guard.inspect('bin/main.dart');
    expect(d.isAllowed, isFalse);
    expect(d.reason, contains('outside the write scopes'));
  });

  test('".." and "." segments are blocked', () {
    expect(guard.inspect('lib/../secrets.dart').isAllowed, isFalse);
    expect(guard.inspect('lib/./a.dart').isAllowed, isFalse);
  });

  test('absolute inside root is accepted, outside is blocked', () {
    final inside = guard.inspect('$root/lib/a.dart');
    expect(inside.isAllowed, isTrue);
    expect(inside.normalizedRelativePath, 'lib/a.dart');
    expect(guard.inspect('/etc/passwd').isAllowed, isFalse);
    expect(guard.inspect(root).isAllowed, isFalse);
  });

  test('suspicious raw paths are blocked', () {
    expect(guard.inspect('https://evil.test/lib/a.dart').isAllowed, isFalse);
    expect(guard.inspect('~/lib/a.dart').isAllowed, isFalse);
    expect(guard.inspect('lib/a\u0000.dart').isAllowed, isFalse);
    expect(guard.inspect('lib//a.dart').isAllowed, isFalse);
    expect(guard.inspect('lib/').isAllowed, isFalse);
    expect(guard.inspect('lib/a?.dart').isAllowed, isFalse);
    expect(guard.inspect('   ').isAllowed, isFalse);
  });

  test('nested scope is blocked', () {
    final g = ScopedPathGuard(root: root, writeScopes: const ['bin', 'other']);
    final d = g.inspect('bin/other/x.dart');
    expect(d.isAllowed, isFalse);
    expect(d.reason, contains('nested'));
  });

  test('dot files are blocked', () {
    final d = guard.inspect('lib/.env');
    expect(d.isAllowed, isFalse);
    expect(d.reason, contains('Dot-named'));
  });

  test('manifest names are blocked (case-insensitive)', () {
    expect(guard.inspect('pkg/pubspec.yaml').isAllowed, isFalse);
    expect(guard.inspect('pkg/PUBSPEC.yaml').isAllowed, isFalse);
    expect(guard.inspect('pkg/analysis_options.yaml').isAllowed, isTrue);
  });

  test('extension outside the allowed set is blocked', () {
    expect(guard.inspect('lib/a.ts').isAllowed, isFalse);
    expect(guard.inspect('lib/Makefile').isAllowed, isFalse);
    expect(guard.inspect('lib/README.MD').isAllowed, isTrue);
  });

  test('null allowedExtensions accepts any extension', () {
    final g = ScopedPathGuard(root: root, writeScopes: const ['lib']);
    expect(g.inspect('lib/a.ts').isAllowed, isTrue);
  });

  test('absolute scopes inside root normalize; no scopes blocks everything', () {
    final g = ScopedPathGuard(root: root, writeScopes: const ['$root/lib']);
    expect(g.writeScopes, ['lib']);
    expect(g.inspect('lib/a.dart').isAllowed, isTrue);

    final none = ScopedPathGuard(root: root, writeScopes: const []);
    expect(none.inspect('lib/a.dart').isAllowed, isFalse);
    final rootOnly = ScopedPathGuard(root: root, writeScopes: const ['']);
    expect(rootOnly.inspect('lib/a.dart').isAllowed, isFalse);
  });

  group('write', () {
    late Directory tmp;

    setUp(() => tmp = Directory.systemTemp.createTempSync('scoped_guard_'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test('writes inside a scope', () async {
      final g = ScopedPathGuard(root: tmp.path, writeScopes: const ['lib']);
      final file = await g.write('lib/src/a.dart', 'void main() {}');
      expect(file.existsSync(), isTrue);
      expect(file.readAsStringSync(), 'void main() {}');
    });

    test('refuses to escape root or scope', () async {
      final g = ScopedPathGuard(root: tmp.path, writeScopes: const ['lib']);
      await expectLater(g.write('../escape.dart', 'x'), throwsStateError);
      await expectLater(g.write('lib/../../escape.dart', 'x'), throwsStateError);
      await expectLater(g.write('/tmp/escape.dart', 'x'), throwsStateError);
      await expectLater(g.write('bin/a.dart', 'x'), throwsStateError);
    });
  });
}

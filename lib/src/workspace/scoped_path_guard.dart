import 'dart:io';

/// The verdict of [ScopedPathGuard.inspect] for one raw output path.
class PathDecision {
  /// True when the path may be written.
  final bool isAllowed;

  /// Root-relative normalized path; empty when the raw path was unsafe.
  final String normalizedRelativePath;

  /// Human/AI-readable reason for the verdict.
  final String reason;

  /// The write scope the path lives in (null when blocked before matching).
  final String? matchingScope;

  /// Creates an allowed decision.
  const PathDecision.allowed({required this.normalizedRelativePath, required this.reason, this.matchingScope})
    : isAllowed = true;

  /// Creates a blocked decision.
  const PathDecision.blocked({required this.normalizedRelativePath, required this.reason, this.matchingScope})
    : isAllowed = false;

  @override
  String toString() => '${isAllowed ? 'ALLOWED' : 'BLOCKED'} "$normalizedRelativePath": $reason';
}

class _StrictRel {
  final String relativePath;
  final String? error;

  const _StrictRel.allowed(this.relativePath) : error = null;
  const _StrictRel.blocked(this.error) : relativePath = '';

  bool get isBlocked => error != null;
}

/// Fail-closed write gate for AI-provided output paths, ported from the
/// Shaper's PersistantFileHelper.inspectStrictInsideScopes:
/// - suspicious raw paths (URL, `~`, NUL, `.`/`..`/empty segments, repeated
///   slashes, unsupported characters) are blocked before anything else,
/// - absolute paths are accepted only inside [root],
/// - the path must begin with exactly one write scope, nested scopes are
///   blocked, there is no fallback and no rerouting,
/// - additionally: dot-named files, [readOnlyFileNames] (manifests) and
///   extensions outside [allowedExtensions] (when set) are blocked.
class ScopedPathGuard {
  /// Normalized root all relative paths are resolved against.
  final String root;

  /// Normalized root-relative write scopes, longest first (root scope dropped).
  final List<String> writeScopes;

  /// Lower-cased file names that are never writable (e.g. pubspec.yaml).
  final Set<String> readOnlyFileNames;

  /// Lower-cased extensions with leading dot; null = any extension.
  final Set<String>? allowedExtensions;

  /// Creates a guard. Scopes may be root-relative or absolute inside [root].
  ScopedPathGuard({
    required String root,
    required List<String> writeScopes,
    Set<String> readOnlyFileNames = const {},
    Set<String>? allowedExtensions,
  }) : root = _normalizePath(root),
       writeScopes = List.unmodifiable(
         _normalizeScopeRelPaths(projectRoot: root, scopeFolderPaths: writeScopes, keepProjectRootScope: false),
       ),
       readOnlyFileNames = Set.unmodifiable(
         readOnlyFileNames.map((n) => n.trim().toLowerCase()).where((n) => n.isNotEmpty),
       ),
       allowedExtensions = allowedExtensions == null ? null : Set.unmodifiable(_normalizeExtensions(allowedExtensions));

  /// Inspects [rawPath] and returns the fail-closed verdict.
  PathDecision inspect(String rawPath) {
    final raw = rawPath.trim();
    if (raw.isEmpty) {
      return const PathDecision.blocked(normalizedRelativePath: '', reason: 'Empty output file path.');
    }

    final strict = _strictNormalize(raw, root);
    if (strict.isBlocked) {
      return PathDecision.blocked(normalizedRelativePath: '', reason: strict.error ?? 'Output file path is unsafe.');
    }

    final rel = strict.relativePath;
    if (rel.isEmpty) {
      return const PathDecision.blocked(
        normalizedRelativePath: '',
        reason: 'Output file path could not be normalized to a safe root-relative path.',
      );
    }

    if (writeScopes.isEmpty) {
      return PathDecision.blocked(
        normalizedRelativePath: rel,
        reason: 'No write scopes were provided. Writes require explicit scopes.',
      );
    }

    final nested = _nestedScopeInsideAnother(relPath: rel, scopes: writeScopes);
    if (nested != null) {
      return PathDecision.blocked(
        normalizedRelativePath: rel,
        reason: 'Suspicious nested scope path. The path appears to nest scope "$nested" inside another scope.',
      );
    }

    final scope = _matchingScope(rel, writeScopes);
    if (scope == null) {
      return PathDecision.blocked(
        normalizedRelativePath: rel,
        reason: 'Output file path is outside the write scopes (${writeScopes.join(', ')}). '
            'The path must begin with exactly one write scope.',
      );
    }

    final base = _basename(rel);
    if (base.startsWith('.')) {
      return PathDecision.blocked(
        normalizedRelativePath: rel,
        matchingScope: scope,
        reason: 'Dot-named files are always read-only and never written.',
      );
    }

    if (readOnlyFileNames.contains(base.toLowerCase())) {
      return PathDecision.blocked(
        normalizedRelativePath: rel,
        matchingScope: scope,
        reason: '"$base" is a read-only file (manifests are edited by humans only).',
      );
    }

    final allowed = allowedExtensions;
    if (allowed != null) {
      final ext = _extensionOf(base);
      if (ext.isEmpty || !allowed.contains(ext)) {
        final list = allowed.toList()..sort();
        return PathDecision.blocked(
          normalizedRelativePath: rel,
          matchingScope: scope,
          reason: 'Extension "${ext.isEmpty ? '(none)' : ext}" is not allowed (allowed: ${list.join(', ')}).',
        );
      }
    }

    return PathDecision.allowed(
      normalizedRelativePath: rel,
      matchingScope: scope,
      reason: 'Output file path is inside write scope "$scope".',
    );
  }

  /// Writes [content] to [relPath] after a full [inspect]; throws StateError
  /// when the path is blocked or would resolve outside [root].
  Future<File> write(String relPath, String content) async {
    final decision = inspect(relPath);
    if (!decision.isAllowed) {
      throw StateError('Refusing to write "$relPath": ${decision.reason}');
    }

    final baseAbs = _normalizePath(Directory(root).absolute.path);
    final file = File('$baseAbs/${decision.normalizedRelativePath}').absolute;
    final fileAbs = _normalizePath(file.path);
    if (fileAbs == baseAbs || !fileAbs.startsWith('$baseAbs/')) {
      throw StateError('Refusing to write outside of root: ${file.path}');
    }

    await file.parent.create(recursive: true);
    await file.writeAsString(content);
    return file;
  }

  // ---------------------------------------------------------------------
  // Internals (ported from the Shaper)
  // ---------------------------------------------------------------------

  static _StrictRel _strictNormalize(String rawPath, String projectRoot) {
    final root = _normalizePath(projectRoot);
    var p = rawPath.trim().replaceAll('\\\\', '/').replaceAll('\\', '/');

    if (p.isEmpty) return const _StrictRel.blocked('Empty output file path.');
    if (p.contains('\u0000')) return const _StrictRel.blocked('Output file path contains a NUL byte.');
    if (RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*://').hasMatch(p)) {
      return const _StrictRel.blocked('Output file path must not be a URL.');
    }
    if (p.startsWith('~')) {
      return const _StrictRel.blocked('Output file path must not use home-directory shorthand.');
    }

    while (p.startsWith('./')) {
      p = p.substring(2);
    }

    if (_isAbsolute(p)) {
      if (root.isNotEmpty && p.startsWith('$root/')) {
        p = p.substring(root.length + 1);
      } else if (root.isNotEmpty && p == root) {
        return const _StrictRel.blocked('Output file path points to the root, not a file.');
      } else {
        return _StrictRel.blocked('Absolute output file path is outside the root: "$rawPath".');
      }
    } else if (root.isNotEmpty && p.startsWith('$root/')) {
      p = p.substring(root.length + 1);
    }

    if (p.startsWith('/')) {
      return const _StrictRel.blocked('Output file path must be root-relative or an absolute path inside the root.');
    }
    if (p.isEmpty) return const _StrictRel.blocked('Output file path resolved to an empty path.');
    if (p.endsWith('/')) {
      return _StrictRel.blocked('Output file path must point to a file, not a folder: "$rawPath".');
    }
    if (p.contains('//')) {
      return _StrictRel.blocked('Output file path contains repeated slash segments: "$rawPath".');
    }

    for (final part in p.split('/')) {
      if (part.trim().isEmpty) {
        return _StrictRel.blocked('Output file path contains an empty path segment: "$rawPath".');
      }
      if (part == '.' || part == '..') {
        return _StrictRel.blocked('Output file path must not contain "." or ".." segments: "$rawPath".');
      }
      if (_sanitizeFileName(part) != part) {
        return _StrictRel.blocked('Output file path contains unsupported characters in segment "$part".');
      }
    }

    final rel = _normalizeRelative(p);
    if (rel.isEmpty) return const _StrictRel.blocked('Output file path resolved to an empty path.');
    return _StrictRel.allowed(rel);
  }

  static String? _matchingScope(String relativePath, List<String> scopes) {
    final rel = _normalizeRelative(relativePath);
    final matches = scopes.map(_normalizeRelative).where((s) => _isInsideScope(rel, s)).toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    return matches.isEmpty ? null : matches.first;
  }

  static String? _nestedScopeInsideAnother({required String relPath, required List<String> scopes}) {
    final rel = _normalizeRelative(relPath);
    final normalized = scopes.map(_normalizeRelative).where((s) => s.isNotEmpty).toList();

    for (final outer in normalized) {
      if (!_isInsideScope(rel, outer)) continue;
      final tail = rel == outer ? '' : rel.substring(outer.length + 1);
      if (tail.isEmpty) continue;
      for (final inner in normalized) {
        if (inner == outer) continue;
        if (tail == inner || tail.startsWith('$inner/')) return inner;
      }
    }
    return null;
  }

  static List<String> _normalizeScopeRelPaths({
    required String projectRoot,
    required List<String>? scopeFolderPaths,
    bool keepProjectRootScope = true,
  }) {
    if (scopeFolderPaths == null || scopeFolderPaths.isEmpty) return const <String>[];

    final root = _normalizePath(projectRoot);
    final out = <String>[];
    final seen = <String>{};

    for (final raw in scopeFolderPaths) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;

      var scope = trimmed.replaceAll('\\\\', '/').replaceAll('\\', '/').trim();
      if (_isAbsolute(scope)) {
        scope = _toRootRelative(scope, root);
      } else {
        while (scope.startsWith('/')) {
          scope = scope.substring(1);
        }
      }

      scope = _normalizeRelative(_sanitizeRelativePath(scope));
      if (scope.isEmpty && !keepProjectRootScope) continue;
      if (seen.add(scope)) out.add(scope);
    }

    out.sort((a, b) => b.length.compareTo(a.length));
    return out;
  }

  static Set<String> _normalizeExtensions(Iterable<String> raw) {
    final out = <String>{};
    for (final r in raw) {
      var e = r.trim().toLowerCase();
      if (e.isEmpty) continue;
      if (!e.startsWith('.')) e = '.$e';
      out.add(e);
    }
    return out;
  }

  static String _sanitizeFileName(String name) {
    var n = name.trim();
    n = n.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    if (n.isEmpty || n == '.' || n == '..') return '';
    return n;
  }

  static String _sanitizeRelativePath(String path) {
    final norm = path.replaceAll('\\\\', '/').replaceAll('\\', '/');
    final cleaned = <String>[];
    for (final raw in norm.split('/')) {
      final part = _sanitizeFileName(raw);
      if (part.isEmpty) continue;
      cleaned.add(part);
    }
    return cleaned.join('/');
  }

  static bool _isAbsolute(String p) {
    if (p.startsWith('/')) return true;
    return RegExp(r'^[A-Za-z]:/').hasMatch(p);
  }

  static String _toRootRelative(String maybeAbsolutePath, String root) {
    final r = _normalizePath(root);
    final p = _normalizePath(maybeAbsolutePath);
    if (p == r) return '';
    if (p.startsWith('$r/')) return p.substring(r.length + 1);
    return p;
  }

  static bool _isInsideScope(String target, String scope) {
    final t = _normalizeRelative(target);
    final s = _normalizeRelative(scope);
    if (t.isEmpty) return false;
    if (s.isEmpty) return true;
    return t == s || t.startsWith('$s/');
  }

  static String _basename(String rel) {
    final idx = rel.lastIndexOf('/');
    return idx == -1 ? rel : rel.substring(idx + 1);
  }

  static String _extensionOf(String basename) {
    final dot = basename.lastIndexOf('.');
    if (dot <= 0) return '';
    return basename.substring(dot).toLowerCase();
  }

  static String _normalizeRelative(String value) {
    var v = value.replaceAll('\\\\', '/').replaceAll('\\', '/').trim();
    while (v.startsWith('/')) {
      v = v.substring(1);
    }
    while (v.endsWith('/') && v.length > 1) {
      v = v.substring(0, v.length - 1);
    }
    return v;
  }

  static String _normalizePath(String path) {
    var p = path.replaceAll('\\\\', '/').replaceAll('\\', '/').trim();
    while (p.endsWith('/') && p.length > 1) {
      p = p.substring(0, p.length - 1);
    }
    return p;
  }
}

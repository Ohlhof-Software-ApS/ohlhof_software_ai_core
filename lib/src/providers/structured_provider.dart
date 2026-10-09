import '../call/structured_call.dart';

/// A dumb, single-attempt structured-output executor for one AI provider.
///
/// Providers never retry: one call of [execute] is exactly one HTTP attempt.
/// Retries, backoff and routing live one level above (the StageRunner).
abstract class StructuredProvider {
  /// Stable provider id (claude, gemini, openai, or the configured compat id).
  String get id;

  /// Executes exactly ONE attempt of [r] and returns the decoded JSON object.
  Future<StructuredResult> execute(StructuredRequest r);
}

/// Maximum number of context images any provider attaches to one call.
const int kMaxContextImages = 20;

/// Integer of a number or numeric string, 0 for anything else.
int jsonInt(dynamic value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim()) ?? 0;
  return 0;
}

/// The data URL of base64 image data; existing data/http(s) URLs pass through.
String imageDataUrl(String base64Data, String mimeType) {
  final trimmed = base64Data.trim();
  if (trimmed.startsWith('data:') || trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
    return trimmed;
  }
  return 'data:$mimeType;base64,$trimmed';
}

/// [raw] trimmed and without trailing slashes.
String trimTrailingSlashes(String raw) {
  var value = raw.trim();
  while (value.endsWith('/')) {
    value = value.substring(0, value.length - 1);
  }
  return value;
}

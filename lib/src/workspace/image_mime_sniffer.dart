import 'dart:convert';

/// Detects the ACTUAL image mime type from the magic bytes of base64 data;
/// falls back to [declaredMimeType] when unrecognized or malformed.
///
/// Declared mime types are unreliable (Gemini returns JPEG bytes stored as
/// image/png); Anthropic validates media_type and rejects mismatches, so the
/// strict consumer sniffs. Only the first 24 base64 chars are decoded.
String sniffImageMimeType(String base64Data, {required String declaredMimeType}) {
  try {
    final trimmed = base64Data.trim();
    if (trimmed.length < 24) return declaredMimeType;

    final bytes = base64Decode(trimmed.substring(0, 24));
    if (bytes.length < 12) return declaredMimeType;

    // JPEG: FF D8 FF
    if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) {
      return 'image/jpeg';
    }
    // PNG: 89 50 4E 47
    if (bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) {
      return 'image/png';
    }
    // WEBP: "RIFF" .... "WEBP"
    if (bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return 'image/webp';
    }
    // GIF: "GIF8"
    if (bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x38) {
      return 'image/gif';
    }

    return declaredMimeType;
  } catch (_) {
    return declaredMimeType;
  }
}

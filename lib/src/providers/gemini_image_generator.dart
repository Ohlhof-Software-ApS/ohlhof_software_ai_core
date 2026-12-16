import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../call/context_image.dart';
import '../failures/ai_exceptions.dart';
import '../usage/call_usage.dart';
import '../workspace/image_mime_sniffer.dart';
import 'http_error_mapper.dart';
import 'structured_provider.dart';

/// Complete outcome of one Nano Banana / Gemini image generation call.
class GeminiImageResult {
  /// Decoded image bytes.
  final Uint8List bytes;

  /// Actual image MIME type reported by Gemini (or sniffed from magic bytes).
  final String mimeType;

  /// Aspect ratio requested.
  final String aspectRatio;

  /// Image resolution tier requested (`1K`, `2K`, `4K`, `8K`).
  final String imageSize;

  /// Token and wall-clock usage reported on the call.
  final CallUsage usage;

  /// Raw JSON response body.
  final String rawResponse;

  /// Creates an image result.
  const GeminiImageResult({
    required this.bytes,
    required this.mimeType,
    required this.aspectRatio,
    required this.imageSize,
    required this.usage,
    required this.rawResponse,
  });

  /// Base64-encoded image payload.
  String get base64 => base64Encode(bytes);
}

/// Single-attempt REST client for Gemini Nano Banana 3 (`gemini-nano-banana-3`)
/// image generation via `POST {baseUrl}/models/{model}:generateContent`.
///
/// Filters out `part['thought'] == true` intermediate images, reads the real
/// `inlineData.mimeType` (with magic-byte sniff fallback), supports all 14 Nano Banana 3
/// aspect ratios, `imageSize`, optional `background: "TRANSPARENT"`, and optional
/// `thinkingConfig.thinkingLevel` (`MINIMAL`, `MEDIUM`, `HIGH`).
class GeminiImageGenerator {
  /// Default Gemini API base URL.
  static const String defaultBaseUrl = 'https://generativelanguage.googleapis.com/v1beta';

  /// Default timeout for an image generation attempt.
  static const Duration defaultTimeout = Duration(seconds: 180);

  /// All 14 native aspect ratios supported by Gemini Nano Banana 3.
  static const Set<String> allowedAspectRatios = {
    '1:1',
    '9:16',
    '16:9',
    '3:4',
    '4:3',
    '2:3',
    '3:2',
    '4:5',
    '5:4',
    '1:4',
    '4:1',
    '1:8',
    '8:1',
    '21:9',
  };

  /// Valid Nano Banana 3 resolution tiers.
  static const Set<String> allowedImageSizes = {'1K', '2K', '4K', '8K'};

  /// Valid Nano Banana 3 `thinkingConfig.thinkingLevel` values.
  static const Set<String> allowedThinkingLevels = {'MINIMAL', 'MEDIUM', 'HIGH'};

  static const String _label = 'Gemini Image';
  static const String _prefix = 'GEMINI_IMAGE';

  /// Gemini API key.
  final String apiKey;

  /// API base without trailing slash.
  final String baseUrl;

  /// Timeout of a single generation attempt.
  final Duration timeout;

  final http.Client _http;

  /// Creates a Gemini Nano Banana image generator.
  GeminiImageGenerator({
    required this.apiKey,
    http.Client? httpClient,
    String? baseUrl,
    Duration? timeout,
  }) : _http = httpClient ?? http.Client(),
       baseUrl = trimTrailingSlashes(baseUrl ?? defaultBaseUrl),
       timeout = timeout ?? defaultTimeout;

  /// Generates one image and returns bytes, MIME type, and usage metadata.
  Future<GeminiImageResult> generateImage({
    required String model,
    required String prompt,
    String aspectRatio = '1:1',
    String imageSize = '1K',
    List<ContextImage> contextImages = const [],
    String? background,
    String? thinkingLevel,
    List<String> responseModalities = const ['IMAGE'],
  }) async {
    final normalizedRatio = normalizeAspectRatio(aspectRatio);
    final normalizedSize = normalizeImageSize(imageSize);
    final normalizedThinking = normalizeThinkingLevel(thinkingLevel);

    final sw = Stopwatch()..start();
    final payload = buildPayload(
      prompt: prompt,
      aspectRatio: normalizedRatio,
      imageSize: normalizedSize,
      contextImages: contextImages,
      background: background,
      thinkingLevel: normalizedThinking,
      responseModalities: responseModalities,
    );

    final res = await postWithTimeout(
      client: _http,
      uri: Uri.parse('$baseUrl/models/$model:generateContent'),
      headers: {'Content-Type': 'application/json', 'x-goog-api-key': apiKey},
      body: jsonEncode(payload),
      timeout: timeout,
      providerLabel: _label,
      detailsPrefix: _prefix,
    );
    throwOnHttpError(res.statusCode, res.body, providerLabel: _label, detailsPrefix: _prefix);
    final decoded = decodeJsonObject(
      res.body,
      statusCode: res.statusCode,
      providerLabel: _label,
      detailsPrefix: _prefix,
    );
    sw.stop();

    final promptFeedback = decoded['promptFeedback'];
    if (promptFeedback is Map && promptFeedback['blockReason'] != null) {
      throw ResponseParseException(
        '$_label prompt blocked: ${promptFeedback['blockReason']}',
        statusCode: res.statusCode,
        rawResponse: res.body,
        retryable: false,
        detailsCode: '${_prefix}_PROMPT_BLOCKED',
        finishReason: promptFeedback['blockReason'].toString(),
      );
    }

    final candidates = decoded['candidates'];
    if (candidates is! List || candidates.isEmpty) {
      throw ResponseParseException(
        '$_label returned no candidates.',
        statusCode: res.statusCode,
        rawResponse: res.body,
        retryable: true,
        detailsCode: '${_prefix}_NO_CANDIDATES',
      );
    }

    final first = candidates.first;
    final finishReason = first is Map ? first['finishReason']?.toString() : null;
    final content = first is Map ? first['content'] : null;
    final parts = content is Map ? content['parts'] : null;

    if (parts is! List) {
      throw ResponseParseException(
        '$_label returned no content parts (finishReason=${finishReason ?? 'none'}).',
        statusCode: res.statusCode,
        rawResponse: res.body,
        retryable: true,
        detailsCode: '${_prefix}_NO_PARTS',
        finishReason: finishReason,
      );
    }

    // Pick the final non-thought inlineData image (Nano Banana 3 may emit intermediate thought images).
    Map<String, dynamic>? chosenInline;
    for (final p in parts) {
      if (p is! Map) continue;
      if (p['thought'] == true) continue;
      final inline = p['inlineData'] ?? p['inline_data'];
      if (inline is Map && inline['data'] is String && (inline['data'] as String).isNotEmpty) {
        chosenInline = Map<String, dynamic>.from(inline);
      }
    }

    if (chosenInline == null) {
      throw ResponseParseException(
        '$_label returned no non-thought image inlineData (finishReason=${finishReason ?? 'none'}).',
        statusCode: res.statusCode,
        rawResponse: res.body,
        retryable: true,
        detailsCode: '${_prefix}_MISSING_IMAGE',
        finishReason: finishReason,
      );
    }

    final rawBase64 = chosenInline['data'] as String;
    final Uint8List bytes;
    try {
      bytes = base64Decode(rawBase64);
    } on FormatException catch (e) {
      throw ResponseParseException(
        '$_label returned invalid base64 image data: ${e.message}',
        statusCode: res.statusCode,
        rawResponse: res.body,
        retryable: true,
        detailsCode: '${_prefix}_INVALID_BASE64',
        finishReason: finishReason,
      );
    }

    final rawMime = (chosenInline['mimeType'] ?? chosenInline['mime_type'])?.toString().trim();
    final declared = (rawMime != null && rawMime.isNotEmpty) ? rawMime : 'image/png';
    final mimeType = sniffImageMimeType(rawBase64, declaredMimeType: declared);

    final rawUsage = decoded['usageMetadata'];
    final usage = CallUsage(
      provider: 'gemini',
      model: model,
      inputTokens: rawUsage is Map ? jsonInt(rawUsage['promptTokenCount']) : 0,
      outputTokens: rawUsage is Map ? jsonInt(rawUsage['candidatesTokenCount']) : 0,
      thoughtsTokens: rawUsage is Map ? jsonInt(rawUsage['thoughtsTokenCount']) : 0,
      cachedTokens: rawUsage is Map ? jsonInt(rawUsage['cachedContentTokenCount']) : 0,
      durationMs: sw.elapsedMilliseconds,
    );

    return GeminiImageResult(
      bytes: bytes,
      mimeType: mimeType,
      aspectRatio: normalizedRatio,
      imageSize: normalizedSize,
      usage: usage,
      rawResponse: res.body,
    );
  }

  /// Convenience wrapper returning raw PNG/WebP/JPEG bytes.
  Future<Uint8List> generateImageBytes({
    required String model,
    required String prompt,
    String aspectRatio = '1:1',
    String imageSize = '1K',
    List<ContextImage> contextImages = const [],
    String? background,
    String? thinkingLevel,
    List<String> responseModalities = const ['IMAGE'],
  }) async {
    final result = await generateImage(
      model: model,
      prompt: prompt,
      aspectRatio: aspectRatio,
      imageSize: imageSize,
      contextImages: contextImages,
      background: background,
      thinkingLevel: thinkingLevel,
      responseModalities: responseModalities,
    );
    return result.bytes;
  }

  /// Builds the `:generateContent` JSON body for image generation.
  Map<String, dynamic> buildPayload({
    required String prompt,
    required String aspectRatio,
    required String imageSize,
    List<ContextImage> contextImages = const [],
    String? background,
    String? thinkingLevel,
    List<String> responseModalities = const ['IMAGE'],
  }) {
    final parts = <Map<String, dynamic>>[];
    final limit = contextImages.length > kMaxContextImages ? kMaxContextImages : contextImages.length;
    for (var i = 0; i < limit; i++) {
      final img = contextImages[i];
      final b64 = img.base64.trim();
      if (b64.isEmpty) continue;
      if (img.description.trim().isNotEmpty) {
        parts.add({'text': '[Attached Image Context: ${img.description}]'});
      }
      parts.add({
        'inline_data': {'mime_type': img.mimeType, 'data': b64},
      });
    }
    parts.add({'text': prompt});

    final bg = background?.trim().toUpperCase();
    final imageConfig = <String, dynamic>{
      'aspectRatio': aspectRatio,
      'imageSize': imageSize,
      if (bg != null && bg.isNotEmpty) 'background': bg,
    };

    return <String, dynamic>{
      'contents': [
        {'role': 'user', 'parts': parts},
      ],
      'generationConfig': {
        'responseModalities': responseModalities,
        'imageConfig': imageConfig,
        if (thinkingLevel != null) 'thinkingConfig': {'thinkingLevel': thinkingLevel},
      },
    };
  }

  /// Normalizes [ratio] to a supported Nano Banana 3 aspect ratio, defaulting to `'1:1'`.
  static String normalizeAspectRatio(String ratio) {
    final trimmed = ratio.trim();
    return allowedAspectRatios.contains(trimmed) ? trimmed : '1:1';
  }

  /// Normalizes [size] to a supported Nano Banana 3 size tier, defaulting to `'1K'`.
  static String normalizeImageSize(String size) {
    final upper = size.trim().toUpperCase();
    return allowedImageSizes.contains(upper) ? upper : '1K';
  }

  /// Normalizes optional [thinkingLevel] (`MINIMAL | MEDIUM | HIGH`), or returns null.
  static String? normalizeThinkingLevel(String? thinkingLevel) {
    final trimmed = thinkingLevel?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    final upper = trimmed.toUpperCase();
    if (!allowedThinkingLevels.contains(upper)) {
      throw ArgumentError.value(
        thinkingLevel,
        'thinkingLevel',
        'Invalid Nano Banana 3 thinkingLevel (expected one of ${allowedThinkingLevels.join(', ')})',
      );
    }
    return upper;
  }
}

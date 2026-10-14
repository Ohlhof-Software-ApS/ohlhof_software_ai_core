import 'dart:convert';

import 'package:http/http.dart' as http;

import '../call/structured_call.dart';
import '../failures/ai_exceptions.dart';
import '../schema/json_property.dart';
import '../usage/call_usage.dart';
import 'http_error_mapper.dart';
import 'structured_provider.dart';

/// Gemini generateContent executor, wire format ported 1:1 from the API's
/// proven GeminiStructuredExecutor: system_instruction + responseJsonSchema,
/// fence stripping, usageMetadata incl. thoughtsTokenCount.
class GeminiProvider implements StructuredProvider {
  /// Default API base.
  static const String defaultBaseUrl = 'https://generativelanguage.googleapis.com/v1beta';

  /// Default request timeout.
  static const Duration defaultTimeout = Duration(minutes: 15);

  static const String _label = 'Gemini';
  static const String _prefix = 'GEMINI';

  /// Gemini API key.
  final String apiKey;

  /// API base without trailing slash.
  final String baseUrl;

  /// Timeout of the single attempt.
  final Duration timeout;

  final http.Client _http;

  /// Creates a Gemini provider.
  GeminiProvider({required this.apiKey, http.Client? httpClient, String? baseUrl, Duration? timeout})
    : _http = httpClient ?? http.Client(),
      baseUrl = trimTrailingSlashes(baseUrl ?? defaultBaseUrl),
      timeout = timeout ?? defaultTimeout;

  @override
  String get id => 'gemini';

  @override
  Future<StructuredResult> execute(StructuredRequest r) async {
    final stopwatch = Stopwatch()..start();
    final res = await postWithTimeout(
      client: _http,
      uri: Uri.parse('$baseUrl/models/${r.model}:generateContent'),
      headers: {'Content-Type': 'application/json', 'x-goog-api-key': apiKey},
      body: jsonEncode(buildPayload(r)),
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

    final finishReason = extractFinishReason(decoded);
    final capHit = finishReason == 'MAX_TOKENS';
    final cap = r.maxTokens > 0 ? '${r.maxTokens}' : 'provider default';
    ResponseParseException truncated(String what) => ResponseParseException(
      'Gemini output hit maxOutputTokens ($cap) — $what. Shrink the request or raise the cap.',
      statusCode: res.statusCode,
      rawResponse: res.body,
      retryable: false,
      detailsCode: 'OUTPUT_TRUNCATED',
      finishReason: finishReason,
      usage: _usageOrNull(decoded, r.model, stopwatch.elapsedMilliseconds),
    );

    final text = extractText(decoded);
    if (text == null || (capHit && text.trim().isEmpty)) {
      if (capHit) throw truncated('no text content');
      throw ResponseParseException(
        'Gemini response missing text content.',
        statusCode: res.statusCode,
        rawResponse: res.body,
        retryable: true,
        detailsCode: '${_prefix}_MISSING_TEXT',
      );
    }

    var clean = text.trim();
    if (clean.startsWith('```')) {
      clean = clean.replaceAll('```json', '').replaceAll('```', '').trim();
    }

    dynamic json;
    try {
      json = jsonDecode(clean);
    } on FormatException catch (e) {
      if (capHit) throw truncated('JSON truncated');
      throw ResponseParseException(
        'Failed to parse Gemini JSON: ${e.message}',
        statusCode: res.statusCode,
        rawResponse: res.body,
        retryable: true,
        detailsCode: '${_prefix}_INVALID_STRUCTURED_JSON',
      );
    }
    if (json is! Map) {
      if (capHit) throw truncated('structured output is not a JSON object');
      throw ResponseParseException(
        'Gemini structured output was not a JSON object.',
        statusCode: res.statusCode,
        rawResponse: res.body,
        retryable: true,
        detailsCode: '${_prefix}_NOT_AN_OBJECT',
      );
    }
    stopwatch.stop();

    final usage = decoded['usageMetadata'];
    return StructuredResult(
      json: Map<String, dynamic>.from(json),
      usage: CallUsage(
        provider: id,
        model: r.model,
        inputTokens: usage is Map ? jsonInt(usage['promptTokenCount']) : 0,
        outputTokens: usage is Map ? jsonInt(usage['candidatesTokenCount']) : 0,
        thoughtsTokens: usage is Map ? jsonInt(usage['thoughtsTokenCount']) : 0,
        durationMs: stopwatch.elapsedMilliseconds,
      ),
      rawResponse: res.body,
      providerId: id,
    );
  }

  /// The generateContent request body for [r].
  Map<String, dynamic> buildPayload(StructuredRequest r) {
    final parts = <Map<String, dynamic>>[];

    final limit = r.images.length > kMaxContextImages ? kMaxContextImages : r.images.length;
    for (var i = 0; i < limit; i++) {
      final img = r.images[i];
      final data = img.base64.trim();
      if (data.isEmpty) continue;
      parts.add({'text': '[Attached Image Context: ${img.description}]'});
      // Gemini sniffs on its side — the declared mime type travels as-is.
      parts.add({
        'inline_data': {'mime_type': img.mimeType, 'data': data},
      });
    }

    parts.add({'text': r.input});

    for (final file in r.files) {
      parts.add({'text': file.toMarkerText()});
    }
    for (final section in r.contextSections) {
      final text = section.trim();
      if (text.isEmpty) continue;
      parts.add({'text': text});
    }

    return {
      'system_instruction': {
        'parts': [
          {'text': r.part.systemInstructions},
        ],
      },
      'contents': [
        {'role': 'user', 'parts': parts},
      ],
      'generationConfig': {
        'responseMimeType': 'application/json',
        'responseJsonSchema': renderRootSchema(r.part.properties, SchemaDialect.gemini),
        if (r.maxTokens > 0) 'maxOutputTokens': r.maxTokens,
      },
    };
  }

  /// `candidates[0].content.parts[0].text`, or null when absent.
  static String? extractText(Map<String, dynamic> response) {
    final candidates = response['candidates'];
    if (candidates is! List || candidates.isEmpty) return null;
    final candidate = candidates.first;
    if (candidate is! Map) return null;
    final content = candidate['content'];
    if (content is! Map) return null;
    final parts = content['parts'];
    if (parts is! List || parts.isEmpty) return null;
    final part = parts.first;
    if (part is! Map) return null;
    final text = part['text'];
    return text is String ? text : null;
  }

  /// `candidates[0].finishReason`, or null when absent.
  static String? extractFinishReason(Map<String, dynamic> response) {
    final candidates = response['candidates'];
    if (candidates is! List || candidates.isEmpty) return null;
    final candidate = candidates.first;
    if (candidate is! Map) return null;
    final reason = candidate['finishReason'];
    if (reason == null) return null;
    final text = reason.toString();
    return text.isEmpty ? null : text;
  }

  CallUsage? _usageOrNull(Map<String, dynamic> decoded, String model, int durationMs) {
    final usage = decoded['usageMetadata'];
    if (usage is! Map) return null;
    return CallUsage(
      provider: id,
      model: model,
      inputTokens: jsonInt(usage['promptTokenCount']),
      outputTokens: jsonInt(usage['candidatesTokenCount']),
      thoughtsTokens: jsonInt(usage['thoughtsTokenCount']),
      durationMs: durationMs,
    );
  }
}

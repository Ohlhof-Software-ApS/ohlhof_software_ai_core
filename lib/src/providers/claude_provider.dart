import 'dart:convert';

import 'package:http/http.dart' as http;

import '../call/structured_call.dart';
import '../failures/ai_exceptions.dart';
import '../schema/json_property.dart';
import '../usage/call_usage.dart';
import '../workspace/image_mime_sniffer.dart';
import 'http_error_mapper.dart';
import 'structured_provider.dart';

/// Anthropic Messages executor, wire format ported 1:1 from the proven
/// Shaper/API Claude clients (do NOT modernize from memory):
/// POST {base}/messages, x-api-key + anthropic-version 2023-06-01,
/// structured output via output_config.format json_schema.
class ClaudeProvider implements StructuredProvider {
  /// Default API base.
  static const String defaultBaseUrl = 'https://api.anthropic.com/v1';

  /// Default request timeout (long mega calls run in production).
  static const Duration defaultTimeout = Duration(minutes: 60);

  /// max_tokens when the request does not set one.
  static const int defaultMaxTokens = 128000;

  static const String _label = 'Claude';
  static const String _prefix = 'CLAUDE';

  /// Anthropic API key.
  final String apiKey;

  /// API base without trailing slash.
  final String baseUrl;

  /// Timeout of the single attempt.
  final Duration timeout;

  final http.Client _http;

  /// Creates a Claude provider.
  ClaudeProvider({required this.apiKey, http.Client? httpClient, String? baseUrl, Duration? timeout})
    : _http = httpClient ?? http.Client(),
      baseUrl = trimTrailingSlashes(baseUrl ?? defaultBaseUrl),
      timeout = timeout ?? defaultTimeout;

  @override
  String get id => 'claude';

  @override
  Future<StructuredResult> execute(StructuredRequest r) async {
    final stopwatch = Stopwatch()..start();
    final payload = buildPayload(r);
    final res = await postWithTimeout(
      client: _http,
      uri: Uri.parse('$baseUrl/messages'),
      headers: {'x-api-key': apiKey, 'anthropic-version': '2023-06-01', 'content-type': 'application/json'},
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

    final json = extractFirstJson(decoded);
    if (json == null) {
      final stopReason = extractStopReason(decoded);
      if (stopReason == 'max_tokens') {
        throw ResponseParseException(
          'Claude output hit max_tokens (${payload['max_tokens']}) — JSON empty or truncated. '
          'Shrink the request or raise the cap.',
          statusCode: res.statusCode,
          rawResponse: res.body,
          retryable: false,
          detailsCode: 'OUTPUT_TRUNCATED',
          finishReason: stopReason,
          usage: _usageOrNull(decoded, r.model, stopwatch.elapsedMilliseconds),
        );
      }
      throw ResponseParseException(
        'Structured JSON not found in Claude response content.',
        statusCode: res.statusCode,
        rawResponse: res.body,
        retryable: true,
        detailsCode: '${_prefix}_MISSING_STRUCTURED_JSON',
      );
    }
    stopwatch.stop();

    final usage = decoded['usage'];
    return StructuredResult(
      json: json,
      usage: CallUsage(
        provider: id,
        model: r.model,
        inputTokens: usage is Map ? jsonInt(usage['input_tokens']) : 0,
        outputTokens: usage is Map ? jsonInt(usage['output_tokens']) : 0,
        durationMs: stopwatch.elapsedMilliseconds,
      ),
      rawResponse: res.body,
      providerId: id,
    );
  }

  /// The Messages API request body for [r].
  Map<String, dynamic> buildPayload(StructuredRequest r) {
    final parts = <Map<String, dynamic>>[];

    final limit = r.images.length > kMaxContextImages ? kMaxContextImages : r.images.length;
    for (var i = 0; i < limit; i++) {
      final img = r.images[i];
      final data = img.base64.trim();
      if (data.isEmpty) continue;
      parts.add({'type': 'text', 'text': 'Context image: ${img.description}'});
      parts.add({
        'type': 'image',
        'source': {
          'type': 'base64',
          // Claude validates media_type against the bytes — always sniff.
          'media_type': sniffImageMimeType(data, declaredMimeType: img.mimeType),
          'data': data,
        },
      });
    }

    final input = r.input.trim();
    parts.add({'type': 'text', 'text': input.isEmpty ? '(Empty prompt)' : input});

    for (final file in r.files) {
      parts.add({'type': 'text', 'text': file.toMarkerText()});
    }
    for (final section in r.contextSections) {
      final text = section.trim();
      if (text.isEmpty) continue;
      parts.add({'type': 'text', 'text': text});
    }

    return {
      'model': r.model,
      'max_tokens': r.maxTokens > 0 ? r.maxTokens : defaultMaxTokens,
      'system': r.part.systemInstructions,
      'messages': [
        {'role': 'user', 'content': parts},
      ],
      'output_config': {
        'format': {
          'type': 'json_schema',
          'schema': renderRootSchema(r.part.properties, SchemaDialect.claude),
        },
      },
    };
  }

  /// The first text block whose trimmed text is a JSON object, or null.
  static Map<String, dynamic>? extractFirstJson(Map<String, dynamic> response) {
    final content = response['content'];
    if (content is! List || content.isEmpty) return null;

    for (final block in content) {
      if (block is! Map || block['type'] != 'text') continue;
      final text = (block['text'] ?? '').toString().trim();
      if (!text.startsWith('{') || !text.endsWith('}')) continue;
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {
        // Not valid JSON — keep searching the remaining blocks.
      }
    }
    return null;
  }

  /// The top-level `stop_reason` of a Messages response, or null.
  static String? extractStopReason(Map<String, dynamic> response) {
    final reason = response['stop_reason'];
    if (reason == null) return null;
    final text = reason.toString();
    return text.isEmpty ? null : text;
  }

  CallUsage? _usageOrNull(Map<String, dynamic> decoded, String model, int durationMs) {
    final usage = decoded['usage'];
    if (usage is! Map) return null;
    return CallUsage(
      provider: id,
      model: model,
      inputTokens: jsonInt(usage['input_tokens']),
      outputTokens: jsonInt(usage['output_tokens']),
      durationMs: durationMs,
    );
  }
}

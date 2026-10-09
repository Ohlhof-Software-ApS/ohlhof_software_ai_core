import 'dart:convert';

import 'package:http/http.dart' as http;

import '../call/structured_call.dart';
import '../failures/ai_exceptions.dart';
import '../schema/json_property.dart';
import '../usage/call_usage.dart';
import 'http_error_mapper.dart';
import 'structured_provider.dart';

/// OpenAI Responses API executor, wire format ported 1:1 from the Shaper's
/// OpenAiRequestPayload: instructions + input_text items + strict
/// json_schema text format. No tools; reasoning only when requested.
class OpenAiResponsesProvider implements StructuredProvider {
  /// Default endpoint (the full Responses URL, not a base).
  static const String defaultBaseUrl = 'https://api.openai.com/v1/responses';

  /// Default request timeout.
  static const Duration defaultTimeout = Duration(minutes: 61);

  /// max_output_tokens when the request does not set one.
  static const int defaultMaxTokens = 128000;

  static const String _label = 'OpenAI';
  static const String _prefix = 'OPENAI';

  /// OpenAI API key.
  final String apiKey;

  /// The Responses endpoint URL.
  final String baseUrl;

  /// Timeout of the single attempt.
  final Duration timeout;

  final http.Client _http;

  /// Creates an OpenAI Responses provider.
  OpenAiResponsesProvider({required this.apiKey, http.Client? httpClient, String? baseUrl, Duration? timeout})
    : _http = httpClient ?? http.Client(),
      baseUrl = trimTrailingSlashes(baseUrl ?? defaultBaseUrl),
      timeout = timeout ?? defaultTimeout;

  @override
  String get id => 'openai';

  @override
  Future<StructuredResult> execute(StructuredRequest r) async {
    final stopwatch = Stopwatch()..start();
    final res = await postWithTimeout(
      client: _http,
      uri: Uri.parse(baseUrl),
      headers: {'Authorization': 'Bearer $apiKey', 'Content-Type': 'application/json'},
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

    final json = extractFirstJson(decoded);
    if (json == null) {
      throw ResponseParseException(
        'Structured JSON not found in OpenAI response.',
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

  /// The Responses API request body for [r].
  Map<String, dynamic> buildPayload(StructuredRequest r) {
    final content = <Map<String, dynamic>>[];

    if (r.input.isNotEmpty) {
      content.add({'type': 'input_text', 'text': r.input});
    }
    for (final file in r.files) {
      content.add({'type': 'input_text', 'text': file.toMarkerText()});
    }
    for (final section in r.contextSections) {
      final text = section.trim();
      if (text.isEmpty) continue;
      content.add({'type': 'input_text', 'text': text});
    }

    final limit = r.images.length > kMaxContextImages ? kMaxContextImages : r.images.length;
    for (var i = 0; i < limit; i++) {
      final img = r.images[i];
      if (img.base64.trim().isEmpty) continue;
      content.add({'type': 'input_image', 'image_url': imageDataUrl(img.base64, img.mimeType)});
    }

    final effort = (r.reasoningEffort ?? '').trim();

    return {
      'model': r.model,
      'instructions': r.part.systemInstructions,
      'input': [
        {'role': 'user', 'content': content},
      ],
      'max_output_tokens': r.maxTokens > 0 ? r.maxTokens : defaultMaxTokens,
      if (effort.isNotEmpty) 'reasoning': {'effort': effort},
      'text': {
        'verbosity': 'medium',
        'format': {
          'type': 'json_schema',
          'name': r.part.outputName,
          'description': r.part.outputDescription,
          'schema': renderRootSchema(r.part.properties, SchemaDialect.openaiStrict),
          'strict': true,
        },
      },
    };
  }

  /// The first `output[].content[]` part carrying a JSON object (`json` map
  /// or a `{...}` text), or null.
  static Map<String, dynamic>? extractFirstJson(Map<String, dynamic> response) {
    final output = response['output'];
    if (output is! List) return null;

    for (final item in output) {
      final content = item is Map ? item['content'] : null;
      if (content is! List) continue;
      for (final part in content) {
        if (part is! Map) continue;
        final jsonPart = part['json'];
        if (jsonPart is Map) return Map<String, dynamic>.from(jsonPart);
        final text = part['text'];
        if (text is! String) continue;
        final trimmed = text.trim();
        if (!trimmed.startsWith('{') || !trimmed.endsWith('}')) continue;
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is Map) return Map<String, dynamic>.from(decoded);
        } catch (_) {
          // Not valid JSON — keep searching.
        }
      }
    }
    return null;
  }
}

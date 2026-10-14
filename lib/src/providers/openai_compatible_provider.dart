import 'dart:convert';

import 'package:http/http.dart' as http;

import '../call/structured_call.dart';
import '../failures/ai_exceptions.dart';
import '../schema/json_property.dart';
import '../usage/call_usage.dart';
import 'chat_completions_stream.dart';
import 'http_error_mapper.dart';
import 'structured_provider.dart';

/// OpenAI-compatible `/chat/completions` executor (Lyceum, Kimi, DeepSeek,
/// ...), ported 1:1 from the Shaper's LyceumDataSource: system + user parts,
/// json_schema response_format, optional SSE streaming guarded by a
/// [StreamWatchdog], tolerant JSON extraction (code fences, leading text).
/// The request's extraBody is merged into the payload last, never overriding
/// [reservedExtraBodyKeys].
class OpenAiCompatibleProvider implements StructuredProvider {
  /// Default request timeout.
  static const Duration defaultTimeout = Duration(minutes: 60);

  /// max_tokens when the request does not set one.
  static const int defaultMaxTokens = 65536;

  /// Payload keys an extraBody entry can never set or override.
  static const Set<String> reservedExtraBodyKeys = {
    'model',
    'messages',
    'stream',
    'stream_options',
    'tools',
    'tool_choice',
    'response_format',
    'max_tokens',
  };

  /// The configured provider id (e.g. `lyceum`).
  final String providerId;

  /// Bearer API key.
  final String apiKey;

  /// API base without trailing slash and without `/chat/completions`.
  final String baseUrl;

  /// Timeout of the single attempt (total stream time when streaming).
  final Duration timeout;

  /// Whether the call streams via SSE.
  final bool streaming;

  /// Repetition watchdog of the streaming path; null runs the default `StreamWatchdog()`, `StreamWatchdog.disabled()` switches it off.
  final StreamWatchdog? watchdog;

  final http.Client _http;

  /// Creates an OpenAI-compatible provider; [watchdog] tunes or disables the stream loop guard.
  OpenAiCompatibleProvider({
    required this.providerId,
    required this.apiKey,
    required String baseUrl,
    http.Client? httpClient,
    Duration? timeout,
    this.streaming = true,
    this.watchdog,
  }) : _http = httpClient ?? http.Client(),
       baseUrl = _normalizeBaseUrl(baseUrl),
       timeout = timeout ?? defaultTimeout;

  @override
  String get id => providerId;

  /// The full chat-completions endpoint.
  Uri get chatCompletionsUri => Uri.parse('$baseUrl/chat/completions');

  String get _detailsPrefix {
    final prefix = providerId.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]+'), '_');
    return prefix.isEmpty ? 'COMPAT' : prefix;
  }

  Map<String, String> get _headers => {'Authorization': 'Bearer $apiKey', 'Content-Type': 'application/json'};

  @override
  Future<StructuredResult> execute(StructuredRequest r) async {
    final stopwatch = Stopwatch()..start();
    final payload = buildPayload(r);
    final prefix = _detailsPrefix;

    final Map<String, dynamic> resp;
    final String raw;
    if (streaming) {
      resp = await ChatCompletionsStream.post(
        client: _http,
        uri: chatCompletionsUri,
        headers: _headers,
        payload: payload,
        totalTimeout: timeout,
        providerLabel: '$providerId (${r.model})',
        detailsPrefix: prefix,
        onHttpError: (status, body) =>
            throwOnHttpError(status, body, providerLabel: providerId, detailsPrefix: prefix),
        watchdog: watchdog ?? const StreamWatchdog(),
      );
      raw = jsonEncode(resp);
    } else {
      final res = await postWithTimeout(
        client: _http,
        uri: chatCompletionsUri,
        headers: _headers,
        body: jsonEncode(payload),
        timeout: timeout,
        providerLabel: providerId,
        detailsPrefix: prefix,
      );
      throwOnHttpError(res.statusCode, res.body, providerLabel: providerId, detailsPrefix: prefix);
      resp = decodeJsonObject(res.body, statusCode: res.statusCode, providerLabel: providerId, detailsPrefix: prefix);
      raw = res.body;
    }

    final finishReason = _finishReason(resp);
    final capHit = finishReason == 'length';
    final maxTokens = payload['max_tokens'];

    final text = extractContentText(resp);
    if (text == null || text.trim().isEmpty) {
      if (capHit) {
        throw ResponseParseException(
          '$providerId output hit max_tokens ($maxTokens) with empty content — the output cap was exhausted '
          'before any answer was written. Shrink the request or raise the cap.',
          rawResponse: raw,
          retryable: false,
          detailsCode: 'OUTPUT_TRUNCATED',
          finishReason: finishReason,
          usage: _usageOrNull(resp, r.model, stopwatch.elapsedMilliseconds),
        );
      }
      throw ResponseParseException(
        'Empty assistant content in $providerId response.',
        rawResponse: raw,
        retryable: true,
        detailsCode: '${prefix}_MISSING_STRUCTURED_JSON',
      );
    }

    if (capHit) {
      throw ResponseParseException(
        '$providerId output hit max_tokens ($maxTokens) — JSON truncated. Shrink the request or raise the cap.',
        rawResponse: raw,
        retryable: false,
        detailsCode: 'OUTPUT_TRUNCATED',
        finishReason: finishReason,
        usage: _usageOrNull(resp, r.model, stopwatch.elapsedMilliseconds),
      );
    }

    final json = extractJsonObject(text);
    if (json == null) {
      throw ResponseParseException(
        'Structured JSON not found in $providerId response.',
        rawResponse: raw,
        retryable: true,
        detailsCode: '${prefix}_MISSING_STRUCTURED_JSON',
      );
    }
    stopwatch.stop();

    final usage = resp['usage'];
    return StructuredResult(
      json: json,
      usage: CallUsage(
        provider: id,
        model: r.model,
        inputTokens: usage is Map ? jsonInt(usage['prompt_tokens'] ?? usage['input_tokens']) : 0,
        outputTokens: usage is Map ? jsonInt(usage['completion_tokens'] ?? usage['output_tokens']) : 0,
        durationMs: stopwatch.elapsedMilliseconds,
      ),
      rawResponse: raw,
      providerId: id,
    );
  }

  /// The chat-completions request body for [r] (non-streaming shape), with the request's extraBody merged last.
  Map<String, dynamic> buildPayload(StructuredRequest r) {
    final parts = <Map<String, dynamic>>[];

    final input = r.input.trim();
    if (input.isNotEmpty) {
      parts.add({'type': 'text', 'text': input});
    }
    for (final file in r.files) {
      parts.add({'type': 'text', 'text': file.toMarkerText()});
    }
    for (final section in r.contextSections) {
      final text = section.trim();
      if (text.isEmpty) continue;
      parts.add({'type': 'text', 'text': text});
    }

    final limit = r.images.length > kMaxContextImages ? kMaxContextImages : r.images.length;
    for (var i = 0; i < limit; i++) {
      final img = r.images[i];
      if (img.base64.trim().isEmpty) continue;
      parts.add({'type': 'text', 'text': 'Context image: ${img.description}'});
      parts.add({
        'type': 'image_url',
        'image_url': {'url': imageDataUrl(img.base64, img.mimeType)},
      });
    }

    if (parts.isEmpty) {
      parts.add({'type': 'text', 'text': '(Empty prompt)'});
    }

    final payload = <String, dynamic>{
      'model': r.model,
      'messages': [
        {'role': 'system', 'content': r.part.systemInstructions},
        {'role': 'user', 'content': parts},
      ],
      'max_tokens': r.maxTokens > 0 ? r.maxTokens : defaultMaxTokens,
      'temperature': 0.2,
      'stream': false,
      'response_format': {
        'type': 'json_schema',
        'json_schema': {
          'name': r.part.outputName,
          'description': r.part.outputDescription,
          'schema': renderRootSchema(r.part.properties, SchemaDialect.compat),
        },
      },
    };

    final extra = r.extraBody;
    if (extra != null) {
      for (final entry in extra.entries) {
        // Reserved keys are skipped silently; the core has no call-log debug channel.
        if (reservedExtraBodyKeys.contains(entry.key)) continue;
        payload[entry.key] = entry.value;
      }
    }
    return payload;
  }

  /// `choices[0].message.content` as text (string or text-part list), or null.
  static String? extractContentText(Map<String, dynamic> resp) {
    final choices = resp['choices'];
    if (choices is! List || choices.isEmpty) return null;
    final first = choices.first;
    if (first is! Map) return null;
    final message = first['message'];
    if (message is! Map) return null;

    final content = message['content'];
    if (content is String) return content;
    if (content is List) {
      final sb = StringBuffer();
      for (final part in content) {
        if (part is String) {
          sb.write(part);
        } else if (part is Map && part['text'] is String) {
          sb.write(part['text']);
        }
      }
      return sb.toString();
    }
    return null;
  }

  /// The JSON object inside [text], tolerating code fences and leading text.
  static Map<String, dynamic>? extractJsonObject(String text) {
    var t = text.trim();

    final fence = RegExp(r'^```[A-Za-z0-9_-]*[ \t]*\r?\n?([\s\S]*?)\r?\n?```\s*$');
    final m = fence.firstMatch(t);
    if (m != null) t = (m.group(1) ?? '').trim();

    final start = t.indexOf('{');
    final end = t.lastIndexOf('}');
    if (start == -1 || end <= start) return null;

    try {
      final decoded = jsonDecode(t.substring(start, end + 1));
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {
      // Not a JSON object — reported as missing structured JSON by the caller.
    }
    return null;
  }

  CallUsage? _usageOrNull(Map<String, dynamic> resp, String model, int durationMs) {
    final usage = resp['usage'];
    if (usage is! Map) return null;
    return CallUsage(
      provider: id,
      model: model,
      inputTokens: jsonInt(usage['prompt_tokens'] ?? usage['input_tokens']),
      outputTokens: jsonInt(usage['completion_tokens'] ?? usage['output_tokens']),
      durationMs: durationMs,
    );
  }

  static String? _finishReason(Map<String, dynamic> resp) {
    final choices = resp['choices'];
    if (choices is! List || choices.isEmpty) return null;
    final first = choices.first;
    if (first is! Map) return null;
    return first['finish_reason']?.toString();
  }

  static String _normalizeBaseUrl(String raw) {
    var b = trimTrailingSlashes(raw);
    const suffix = '/chat/completions';
    if (b.toLowerCase().endsWith(suffix)) {
      b = trimTrailingSlashes(b.substring(0, b.length - suffix.length));
    }
    return b;
  }
}

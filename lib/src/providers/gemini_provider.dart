import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../call/structured_call.dart';
import '../failures/ai_exceptions.dart';
import '../schema/json_property.dart';
import '../usage/call_usage.dart';
import 'chat_completions_stream.dart';
import 'http_error_mapper.dart';
import 'structured_provider.dart';

/// Gemini 4 structured executor over SSE streaming (`:streamGenerateContent?alt=sse`)
/// with automatic Long Decode continuation (`finishReason == "CONTINUATION"` +
/// `continuationToken`), `thinkingConfig.thinkingLevel`, non-thought text assembly,
/// [StreamWatchdog] repetition protection, and cumulative token/cache usage tracking.
class GeminiProvider implements StructuredProvider {
  /// Default API base.
  static const String defaultBaseUrl = 'https://generativelanguage.googleapis.com/v1beta';

  /// Default total timeout across all continuation legs of a single attempt.
  static const Duration defaultTimeout = Duration(minutes: 30);

  /// Default per-chunk / connect idle timeout.
  static const Duration defaultIdleTimeout = Duration(seconds: 180);

  /// Default maximum number of `CONTINUATION` hops per call.
  static const int defaultMaxContinuations = 16;

  /// Valid Gemini 4 `thinkingConfig.thinkingLevel` values.
  static const Set<String> validThinkingLevels = {'LOW', 'MEDIUM', 'HIGH', 'XHIGH'};

  static const String _label = 'Gemini';
  static const String _prefix = 'GEMINI';

  static final RegExp _leadingFence = RegExp(r'^```(?:json)?\s*\r?\n?', caseSensitive: false);
  static final RegExp _trailingFence = RegExp(r'\r?\n?```$');

  /// Gemini API key.
  final String apiKey;

  /// API base without trailing slash.
  final String baseUrl;

  /// Total wall-clock timeout across all continuation legs of one attempt.
  final Duration timeout;

  /// Idle timeout waiting for response headers or the next SSE line.
  final Duration idleTimeout;

  /// Safety cap on `CONTINUATION` follow-up requests.
  final int maxContinuations;

  /// Optional default `thinkingLevel` (`LOW`, `MEDIUM`, `HIGH`, `XHIGH`) when the request omits one.
  final String? defaultThinkingLevel;

  /// Repetition-loop watchdog guarding both content and thought streams.
  final StreamWatchdog watchdog;

  final http.Client _http;

  /// Creates a Gemini 4 provider.
  GeminiProvider({
    required this.apiKey,
    http.Client? httpClient,
    String? baseUrl,
    Duration? timeout,
    Duration? idleTimeout,
    int? maxContinuations,
    String? defaultThinkingLevel,
    StreamWatchdog? watchdog,
  }) : _http = httpClient ?? http.Client(),
       baseUrl = trimTrailingSlashes(baseUrl ?? defaultBaseUrl),
       timeout = timeout ?? defaultTimeout,
       idleTimeout = idleTimeout ?? defaultIdleTimeout,
       maxContinuations = maxContinuations ?? defaultMaxContinuations,
       defaultThinkingLevel = normalizeThinkingLevel(defaultThinkingLevel),
       watchdog = watchdog ?? const StreamWatchdog();

  @override
  String get id => 'gemini';

  /// Normalizes a Gemini 4 thinking level to uppercase (`LOW|MEDIUM|HIGH|XHIGH`), or null when blank.
  static String? normalizeThinkingLevel(String? raw) {
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    final upper = trimmed.toUpperCase();
    if (!validThinkingLevels.contains(upper)) {
      throw ArgumentError.value(
        raw,
        'thinkingLevel',
        'Invalid Gemini 4 thinkingLevel (expected one of ${validThinkingLevels.join(', ')})',
      );
    }
    return upper;
  }

  @override
  Future<StructuredResult> execute(StructuredRequest r) async {
    final sw = Stopwatch()..start();
    final uri = Uri.parse('$baseUrl/models/${r.model}:streamGenerateContent?alt=sse');
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'text/event-stream',
      'x-goog-api-key': apiKey,
    };

    final basePayload = buildPayload(r);
    final contentBuf = StringBuffer();
    final thoughtBuf = StringBuffer();
    final contentWatch = watchdog.enabled ? StreamWatchdogChannel(watchdog, 'content') : null;
    final thoughtWatch = watchdog.enabled ? StreamWatchdogChannel(watchdog, 'reasoning') : null;

    var totalInputTokens = 0;
    var totalOutputTokens = 0;
    var totalThoughtsTokens = 0;
    var totalCachedTokens = 0;
    var sawUsage = false;
    var totalChunks = 0;
    var legs = 0;
    late String finishReason;
    String? continuationToken;
    String? modelVersion;

    while (true) {
      legs++;
      final payload = continuationToken == null
          ? basePayload
          : <String, dynamic>{...basePayload, 'continuationToken': continuationToken};

      final leg = await _runStreamLeg(
        uri: uri,
        headers: headers,
        payload: payload,
        sw: sw,
        contentBuf: contentBuf,
        thoughtBuf: thoughtBuf,
        contentWatch: contentWatch,
        thoughtWatch: thoughtWatch,
      );

      totalChunks += leg.chunks;
      if (leg.modelVersion != null && leg.modelVersion!.isNotEmpty) {
        modelVersion = leg.modelVersion;
      }
      final u = leg.usageMetadata;
      if (u != null) {
        sawUsage = true;
        totalInputTokens += jsonInt(u['promptTokenCount']);
        totalOutputTokens += jsonInt(u['candidatesTokenCount']);
        totalThoughtsTokens += jsonInt(u['thoughtsTokenCount']);
        totalCachedTokens += jsonInt(u['cachedContentTokenCount']);
      }
      finishReason = leg.finishReason;

      if (finishReason == 'CONTINUATION') {
        final nextToken = leg.continuationToken?.trim();
        if (nextToken == null || nextToken.isEmpty) {
          throw ResponseParseException(
            'Gemini stream ended with finishReason=CONTINUATION but omitted continuationToken.',
            statusCode: 200,
            rawResponse: contentBuf.toString(),
            retryable: true,
            phase: 'stream',
            detailsCode: '${_prefix}_MISSING_CONTINUATION_TOKEN',
            finishReason: finishReason,
          );
        }
        if (legs > maxContinuations) {
          throw ResponseParseException(
            'Gemini stream exceeded maxContinuations ($maxContinuations) without completing.',
            statusCode: 200,
            rawResponse: contentBuf.toString(),
            retryable: false,
            phase: 'stream',
            detailsCode: '${_prefix}_MAX_CONTINUATIONS',
            finishReason: finishReason,
            usage: CallUsage(
              provider: id,
              model: r.model,
              inputTokens: totalInputTokens,
              outputTokens: totalOutputTokens,
              thoughtsTokens: totalThoughtsTokens,
              cachedTokens: totalCachedTokens,
              durationMs: sw.elapsedMilliseconds,
            ),
          );
        }
        continuationToken = nextToken;
        continue;
      }

      break;
    }

    sw.stop();
    final totalUsage = CallUsage(
      provider: id,
      model: r.model,
      inputTokens: totalInputTokens,
      outputTokens: totalOutputTokens,
      thoughtsTokens: totalThoughtsTokens,
      cachedTokens: totalCachedTokens,
      durationMs: sw.elapsedMilliseconds,
    );

    final rawSummary = jsonEncode({
      'modelVersion': modelVersion ?? r.model,
      'finishReason': finishReason,
      'legs': legs,
      'chunks': totalChunks,
      'text': contentBuf.toString(),
      if (thoughtBuf.isNotEmpty) 'thoughtsChars': thoughtBuf.length,
      'usageMetadata': {
        'promptTokenCount': totalInputTokens,
        'candidatesTokenCount': totalOutputTokens,
        'thoughtsTokenCount': totalThoughtsTokens,
        'cachedContentTokenCount': totalCachedTokens,
      },
    });

    final capHit = finishReason == 'MAX_TOKENS';
    final cap = r.maxTokens > 0 ? '${r.maxTokens}' : 'provider default';
    ResponseParseException truncated(String what) => ResponseParseException(
      'Gemini output hit maxOutputTokens ($cap) — $what. Shrink the request or raise the cap.',
      statusCode: 200,
      rawResponse: rawSummary,
      retryable: false,
      detailsCode: 'OUTPUT_TRUNCATED',
      finishReason: finishReason,
      usage: sawUsage ? totalUsage : null,
    );

    final text = contentBuf.toString();
    if (text.trim().isEmpty) {
      if (capHit) throw truncated('no text content');
      throw ResponseParseException(
        'Gemini response missing text content (finishReason=$finishReason).',
        statusCode: 200,
        rawResponse: rawSummary,
        retryable: true,
        detailsCode: '${_prefix}_MISSING_TEXT',
        finishReason: finishReason,
        usage: sawUsage ? totalUsage : null,
      );
    }

    final clean = stripOuterMarkdownFence(text);

    dynamic json;
    try {
      json = jsonDecode(clean);
    } on FormatException catch (e) {
      if (capHit) throw truncated('JSON truncated');
      throw ResponseParseException(
        'Failed to parse Gemini JSON: ${e.message}',
        statusCode: 200,
        rawResponse: rawSummary,
        retryable: true,
        detailsCode: '${_prefix}_INVALID_STRUCTURED_JSON',
        finishReason: finishReason,
        usage: totalUsage,
      );
    }
    if (json is! Map) {
      if (capHit) throw truncated('structured output is not a JSON object');
      throw ResponseParseException(
        'Gemini structured output was not a JSON object.',
        statusCode: 200,
        rawResponse: rawSummary,
        retryable: true,
        detailsCode: '${_prefix}_NOT_AN_OBJECT',
        finishReason: finishReason,
        usage: totalUsage,
      );
    }

    return StructuredResult(
      json: Map<String, dynamic>.from(json),
      usage: totalUsage,
      rawResponse: rawSummary,
      providerId: id,
    );
  }

  Future<_GeminiStreamLeg> _runStreamLeg({
    required Uri uri,
    required Map<String, String> headers,
    required Map<String, dynamic> payload,
    required Stopwatch sw,
    required StringBuffer contentBuf,
    required StringBuffer thoughtBuf,
    required StreamWatchdogChannel? contentWatch,
    required StreamWatchdogChannel? thoughtWatch,
  }) async {
    final remaining = timeout - sw.elapsed;
    if (remaining <= Duration.zero) {
      throw _net(
        '$_label total timeout (${timeout.inSeconds}s) exceeded before starting stream leg.',
        408,
        'stream',
        '${_prefix}_STREAM_TIMEOUT',
      );
    }
    final connectBudget = remaining < idleTimeout ? remaining : idleTimeout;

    final req = http.Request('POST', uri)
      ..headers.addAll(headers)
      ..body = jsonEncode(payload);

    http.StreamedResponse res;
    try {
      res = await _http.send(req).timeout(connectBudget);
    } on TimeoutException {
      throw _net(
        'No response headers from $_label within ${connectBudget.inSeconds}s.',
        408,
        'request_start',
        '${_prefix}_STREAM_CONNECT_TIMEOUT',
      );
    } on SocketException catch (e) {
      throw _net(
        'Network error contacting $_label: ${e.message}',
        0,
        'request_start',
        '${_prefix}_SOCKET_EXCEPTION',
      );
    } on http.ClientException catch (e) {
      throw _net(
        'HTTP client error contacting $_label: ${e.message}',
        0,
        'request_start',
        '${_prefix}_CLIENT_EXCEPTION',
      );
    }

    if (res.statusCode < 200 || res.statusCode >= 300) {
      final errBody = await res.stream.bytesToString();
      throwOnHttpError(res.statusCode, errBody, providerLabel: _label, detailsPrefix: _prefix);
      throw UnexpectedResponseException(res.statusCode, errBody, rawResponse: errBody, phase: 'request');
    }

    var chunks = 0;
    String? finishReason;
    String? continuationToken;
    String? modelVersion;
    Map<String, dynamic>? usageMetadata;

    try {
      final lines = res.stream.transform(utf8.decoder).transform(const LineSplitter()).timeout(idleTimeout);

      await for (final raw in lines) {
        if (sw.elapsed > timeout) {
          throw TimeoutException('total stream time exceeded ${timeout.inSeconds}s');
        }

        final line = raw.trim();
        if (line.isEmpty || line.startsWith(':')) continue;
        if (!line.startsWith('data:')) continue;

        final data = line.substring(5).trim();
        if (data.isEmpty || data == '[DONE]') continue;

        Map<String, dynamic> chunk;
        try {
          final decoded = jsonDecode(data);
          if (decoded is! Map) continue;
          chunk = Map<String, dynamic>.from(decoded);
        } catch (_) {
          continue;
        }
        chunks++;

        final err = chunk['error'];
        if (err != null) {
          final msg = err is Map ? (err['message'] ?? err).toString() : err.toString();
          throw UnexpectedResponseException(
            502,
            '$_label stream error: $msg',
            rawResponse: data,
            failureCategory: AiFailureCategory.httpFailure,
            retryable: true,
            phase: 'stream',
            detailsCode: '${_prefix}_STREAM_ERROR',
          );
        }

        final mv = chunk['modelVersion']?.toString();
        if (mv != null && mv.isNotEmpty) modelVersion = mv;

        final u = chunk['usageMetadata'];
        if (u is Map) usageMetadata = Map<String, dynamic>.from(u);

        final topToken = chunk['continuationToken'] ?? chunk['continuation_token'];
        if (topToken is String && topToken.isNotEmpty) continuationToken = topToken;

        final promptFeedback = chunk['promptFeedback'];
        if (promptFeedback is Map && promptFeedback['blockReason'] != null) {
          throw ResponseParseException(
            '$_label blocked prompt: ${promptFeedback['blockReason']}',
            statusCode: 200,
            rawResponse: data,
            retryable: false,
            phase: 'stream',
            detailsCode: '${_prefix}_PROMPT_BLOCKED',
            finishReason: promptFeedback['blockReason'].toString(),
          );
        }

        final candidates = chunk['candidates'];
        if (candidates is! List || candidates.isEmpty) continue;
        final c0 = candidates.first;
        if (c0 is! Map) continue;

        final candToken = c0['continuationToken'] ?? c0['continuation_token'];
        if (candToken is String && candToken.isNotEmpty) continuationToken = candToken;

        final fr = c0['finishReason'];
        if (fr != null && fr.toString().isNotEmpty) finishReason = fr.toString();

        final content = c0['content'];
        if (content is! Map) continue;
        final parts = content['parts'];
        if (parts is! List) continue;
        for (final p in parts) {
          if (p is! Map) continue;
          final text = p['text'];
          if (text is! String || text.isEmpty) continue;
          if (p['thought'] == true) {
            thoughtBuf.write(text);
            thoughtWatch?.add(text, _label);
          } else {
            contentBuf.write(text);
            contentWatch?.add(text, _label);
          }
        }
      }
    } on TimeoutException catch (e) {
      throw _net(
        '$_label stream stalled/exceeded after ${sw.elapsed.inSeconds}s '
            '(${contentBuf.length} chars received): ${e.message}',
        408,
        'stream',
        '${_prefix}_STREAM_TIMEOUT',
      );
    } on SocketException catch (e) {
      throw _net(
        '$_label stream dropped after ${sw.elapsed.inSeconds}s: ${e.message}',
        0,
        'stream',
        '${_prefix}_STREAM_SOCKET',
      );
    } on http.ClientException catch (e) {
      throw _net(
        '$_label stream dropped after ${sw.elapsed.inSeconds}s: ${e.message}',
        0,
        'stream',
        '${_prefix}_STREAM_CLIENT',
      );
    } on HttpException catch (e) {
      throw _net(
        '$_label stream dropped after ${sw.elapsed.inSeconds}s: ${e.message}',
        0,
        'stream',
        '${_prefix}_STREAM_HTTP',
      );
    }

    if (finishReason == null) {
      throw _net(
        '$_label stream ended without finishReason after ${sw.elapsed.inSeconds}s '
            '($chunks chunks, ${contentBuf.length} chars).',
        504,
        'stream',
        '${_prefix}_STREAM_CUT',
      );
    }

    return _GeminiStreamLeg(
      chunks: chunks,
      finishReason: finishReason,
      continuationToken: continuationToken,
      modelVersion: modelVersion,
      usageMetadata: usageMetadata,
    );
  }

  /// The Gemini 4 generateContent/streamGenerateContent request body for [r].
  Map<String, dynamic> buildPayload(StructuredRequest r, {String? continuationToken}) {
    final parts = <Map<String, dynamic>>[];

    final limit = r.images.length > kMaxContextImages ? kMaxContextImages : r.images.length;
    for (var i = 0; i < limit; i++) {
      final img = r.images[i];
      final data = img.base64.trim();
      if (data.isEmpty) continue;
      parts.add({'text': '[Attached Image Context: ${img.description}]'});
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

    final extraThinking = r.extraBody?['thinkingLevel']?.toString();
    final thinkingLevel = normalizeThinkingLevel(r.reasoningEffort ?? extraThinking ?? defaultThinkingLevel);

    final generationConfig = <String, dynamic>{
      'responseMimeType': 'application/json',
      'responseJsonSchema': renderRootSchema(r.part.properties, SchemaDialect.gemini),
      if (r.maxTokens > 0) 'maxOutputTokens': r.maxTokens,
      if (thinkingLevel != null) 'thinkingConfig': {'thinkingLevel': thinkingLevel},
    };

    return <String, dynamic>{
      'system_instruction': {
        'parts': [
          {'text': r.part.systemInstructions},
        ],
      },
      'contents': [
        {'role': 'user', 'parts': parts},
      ],
      'generationConfig': generationConfig,
      if (continuationToken != null && continuationToken.isNotEmpty) 'continuationToken': continuationToken,
    };
  }

  /// Strips an outer markdown code fence (` ```json ... ``` `) without touching inner backticks.
  static String stripOuterMarkdownFence(String raw) {
    final trimmed = raw.trim();
    if (!trimmed.startsWith('```')) return trimmed;
    return trimmed.replaceFirst(_leadingFence, '').replaceFirst(_trailingFence, '').trim();
  }

  /// Concatenates all non-thought `text` parts of `candidates[0].content.parts`, or null when absent.
  static String? extractText(Map<String, dynamic> response) {
    final candidates = response['candidates'];
    if (candidates is! List || candidates.isEmpty) return null;
    final candidate = candidates.first;
    if (candidate is! Map) return null;
    final content = candidate['content'];
    if (content is! Map) return null;
    final parts = content['parts'];
    if (parts is! List || parts.isEmpty) return null;
    final sb = StringBuffer();
    for (final p in parts) {
      if (p is! Map) continue;
      if (p['thought'] == true) continue;
      final text = p['text'];
      if (text is String) sb.write(text);
    }
    return sb.isEmpty ? null : sb.toString();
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

  static NetworkException _net(String msg, int status, String phase, String code) =>
      NetworkException(msg, statusCode: status, retryable: true, phase: phase, detailsCode: code);
}

class _GeminiStreamLeg {
  final int chunks;
  final String finishReason;
  final String? continuationToken;
  final String? modelVersion;
  final Map<String, dynamic>? usageMetadata;

  const _GeminiStreamLeg({
    required this.chunks,
    required this.finishReason,
    this.continuationToken,
    this.modelVersion,
    this.usageMetadata,
  });
}

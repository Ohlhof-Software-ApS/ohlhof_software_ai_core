import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../failures/ai_exceptions.dart';

/// Streams an OpenAI-compatible `/chat/completions` call (SSE) and returns the
/// response in the NON-streaming shape (`choices[0].message.content`, `usage`,
/// `model`, `finish_reason`), so callers parse it exactly like before.
///
/// Ported verbatim from the Shaper. Failure mapping (all retryable):
/// - HTTP error before the stream starts -> [post]'s onHttpError (caller mapping)
/// - `data: {"error": …}` mid-stream -> UnexpectedResponseException (502, phase stream)
/// - no chunk for idleTimeout / total > totalTimeout -> NetworkException 408
/// - stream ended without `[DONE]` and without finish_reason -> NetworkException
///   (typically the server-side generation cap cutting the connection)
class ChatCompletionsStream {
  ChatCompletionsStream._();

  /// Runs one streaming call and folds the SSE chunks into one response map.
  static Future<Map<String, dynamic>> post({
    required http.Client client,
    required Uri uri,
    required Map<String, String> headers,
    required Map<String, dynamic> payload,
    required Duration totalTimeout,
    required String providerLabel,
    required String detailsPrefix,
    required void Function(int statusCode, String body) onHttpError,
    Duration idleTimeout = const Duration(seconds: 180),
    bool includeUsage = true,
    void Function(String delta)? onDelta,
  }) async {
    final body = Map<String, dynamic>.from(payload)..['stream'] = true;
    if (includeUsage) body['stream_options'] = {'include_usage': true};

    final req = http.Request('POST', uri)
      ..headers.addAll({...headers, 'Accept': 'text/event-stream'})
      ..body = jsonEncode(body);

    final sw = Stopwatch()..start();

    // --- connect (waits for headers; long prefill may happen here) ---------
    http.StreamedResponse res;
    try {
      res = await client.send(req).timeout(idleTimeout);
    } on TimeoutException {
      throw _net(
        'No response headers from $providerLabel within ${idleTimeout.inSeconds}s.',
        408,
        'request_start',
        '${detailsPrefix}_STREAM_CONNECT_TIMEOUT',
      );
    } on SocketException catch (e) {
      throw _net(
        'Network error contacting $providerLabel: ${e.message}',
        0,
        'request_start',
        '${detailsPrefix}_SOCKET_EXCEPTION',
      );
    } on http.ClientException catch (e) {
      throw _net(
        'HTTP client error contacting $providerLabel: ${e.message}',
        0,
        'request_start',
        '${detailsPrefix}_CLIENT_EXCEPTION',
      );
    }

    if (res.statusCode < 200 || res.statusCode >= 300) {
      final errBody = await res.stream.bytesToString();
      onHttpError(res.statusCode, errBody);
      // Fallback if the mapper did not throw:
      throw UnexpectedResponseException(res.statusCode, errBody, rawResponse: errBody, phase: 'request');
    }

    // --- read SSE ------------------------------------------------------------
    final content = StringBuffer();
    final reasoning = StringBuffer();
    String? id;
    String? model;
    String? finishReason;
    Map<String, dynamic>? usage;
    var sawDone = false;
    var chunks = 0;

    try {
      final lines = res.stream.transform(utf8.decoder).transform(const LineSplitter()).timeout(idleTimeout);

      await for (final raw in lines) {
        if (sw.elapsed > totalTimeout) {
          throw TimeoutException('total stream time exceeded ${totalTimeout.inSeconds}s');
        }

        final line = raw.trim();
        if (line.isEmpty || line.startsWith(':')) continue; // keep-alive comments
        if (!line.startsWith('data:')) continue; // event:/id:/retry: lines

        final data = line.substring(5).trim();
        if (data == '[DONE]') {
          sawDone = true;
          break;
        }

        Map<String, dynamic> chunk;
        try {
          final decoded = jsonDecode(data);
          if (decoded is! Map) continue;
          chunk = Map<String, dynamic>.from(decoded);
        } catch (_) {
          continue; // a malformed keep-alive must not kill the stream
        }
        chunks++;

        final err = chunk['error'];
        if (err != null) {
          final msg = err is Map ? (err['message'] ?? err).toString() : err.toString();
          throw UnexpectedResponseException(
            502,
            '$providerLabel stream error: $msg',
            rawResponse: data,
            failureCategory: AiFailureCategory.httpFailure,
            retryable: true,
            phase: 'stream',
            detailsCode: '${detailsPrefix}_STREAM_ERROR',
          );
        }

        id ??= chunk['id']?.toString();
        final m = chunk['model']?.toString();
        if (m != null && m.isNotEmpty) model = m;

        final u = chunk['usage'];
        if (u is Map) usage = Map<String, dynamic>.from(u);

        final choices = chunk['choices'];
        if (choices is! List || choices.isEmpty) continue; // usage-only final chunk
        final c0 = choices.first;
        if (c0 is! Map) continue;

        final fr = c0['finish_reason'];
        if (fr != null && fr.toString().isNotEmpty) finishReason = fr.toString();

        final delta = c0['delta'];
        if (delta is! Map) continue;

        final text = _text(delta['content']);
        if (text.isNotEmpty) {
          content.write(text);
          onDelta?.call(text);
        }
        final think = _text(delta['reasoning_content'] ?? delta['reasoning']);
        if (think.isNotEmpty) reasoning.write(think);
      }
    } on TimeoutException catch (e) {
      throw _net(
        '$providerLabel stream stalled/exceeded after ${sw.elapsed.inSeconds}s '
            '(${content.length} chars received): ${e.message}',
        408,
        'stream',
        '${detailsPrefix}_STREAM_TIMEOUT',
      );
    } on SocketException catch (e) {
      throw _net(
        '$providerLabel stream dropped after ${sw.elapsed.inSeconds}s: ${e.message}',
        0,
        'stream',
        '${detailsPrefix}_STREAM_SOCKET',
      );
    } on http.ClientException catch (e) {
      throw _net(
        '$providerLabel stream dropped after ${sw.elapsed.inSeconds}s: ${e.message}',
        0,
        'stream',
        '${detailsPrefix}_STREAM_CLIENT',
      );
    } on HttpException catch (e) {
      throw _net(
        '$providerLabel stream dropped after ${sw.elapsed.inSeconds}s: ${e.message}',
        0,
        'stream',
        '${detailsPrefix}_STREAM_HTTP',
      );
    }

    if (!sawDone && finishReason == null) {
      throw _net(
        '$providerLabel stream ended without [DONE]/finish_reason after ${sw.elapsed.inSeconds}s '
            '($chunks chunks, ${content.length} chars) — likely the server-side generation cap.',
        504,
        'stream',
        '${detailsPrefix}_STREAM_CUT',
      );
    }

    return <String, dynamic>{
      'id': id ?? '',
      'object': 'chat.completion',
      'model': model ?? '',
      'choices': [
        {
          'index': 0,
          'message': {
            'role': 'assistant',
            'content': content.toString(),
            if (reasoning.isNotEmpty) 'reasoning_content': reasoning.toString(),
          },
          'finish_reason': finishReason,
        },
      ],
      'usage': ?usage,
      'x_stream': {'chunks': chunks, 'durationMs': sw.elapsedMilliseconds, 'sawDone': sawDone},
    };
  }

  static String _text(dynamic v) {
    if (v is String) return v;
    if (v is List) {
      final sb = StringBuffer();
      for (final p in v) {
        if (p is String) sb.write(p);
        if (p is Map && p['text'] is String) sb.write(p['text']);
      }
      return sb.toString();
    }
    return '';
  }

  static NetworkException _net(String msg, int status, String phase, String code) =>
      NetworkException(msg, statusCode: status, retryable: true, phase: phase, detailsCode: code);
}

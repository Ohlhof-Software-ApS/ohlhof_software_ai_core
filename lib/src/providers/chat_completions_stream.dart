import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../failures/ai_exceptions.dart';

/// The machine-readable code of a stream aborted by the [StreamWatchdog].
const String kOutputDegenerateCode = 'OUTPUT_DEGENERATE';

/// A repetition loop found by [StreamWatchdog.detect].
class StreamRepetition {
  /// The repeated unit (the last [unitLength] chars of the checked window).
  final String unit;

  /// Length of the repeated unit in chars.
  final int unitLength;

  /// Number of complete consecutive repetitions in the checked window.
  final int repeats;

  /// Length of the checked window in chars.
  final int windowLength;

  /// Creates a repetition record.
  const StreamRepetition({
    required this.unit,
    required this.unitLength,
    required this.repeats,
    required this.windowLength,
  });
}

/// Configuration of the degenerate-repetition watchdog of a streamed call.
///
/// Content and reasoning deltas are tracked separately. Every
/// [checkEveryChars] new chars of a channel, its last [windowChars] chars are
/// checked: when the whole window consists of one unit of length
/// 1..[maxUnitLength] repeated at least [minRepeats] times consecutively, the
/// stream is cancelled with a retryable `OUTPUT_DEGENERATE`
/// ResponseParseException. [enabled] false disables the watchdog entirely.
/// Units longer than `windowChars / minRepeats` can never trigger.
class StreamWatchdog {
  /// Whether the watchdog runs at all.
  final bool enabled;

  /// New chars of a channel between two checks.
  final int checkEveryChars;

  /// Number of trailing chars of a channel that are checked.
  final int windowChars;

  /// Longest unit length that counts as a repetition loop.
  final int maxUnitLength;

  /// Minimum number of consecutive repetitions that counts as a loop.
  final int minRepeats;

  /// Creates a watchdog configuration (defaults: check every 2000 chars, window 4000, unit 1-256, 20 repeats).
  const StreamWatchdog({
    this.enabled = true,
    this.checkEveryChars = 2000,
    this.windowChars = 4000,
    this.maxUnitLength = 256,
    this.minRepeats = 20,
  }) : assert(checkEveryChars > 0),
       assert(windowChars > 0),
       assert(maxUnitLength > 0),
       assert(minRepeats > 1);

  /// A watchdog that never triggers.
  const StreamWatchdog.disabled() : this(enabled: false);

  /// The repetition [window] consists of, or null when it is not one short unit repeated often enough.
  StreamRepetition? detect(String window) {
    final n = window.length;
    if (n < 2 || n < minRepeats) return null;

    // Smallest period via the KMP failure function: period = n - border.
    final pi = List<int>.filled(n, 0);
    for (var i = 1; i < n; i++) {
      var k = pi[i - 1];
      final c = window.codeUnitAt(i);
      while (k > 0 && c != window.codeUnitAt(k)) {
        k = pi[k - 1];
      }
      if (c == window.codeUnitAt(k)) k++;
      pi[i] = k;
    }
    final period = n - pi[n - 1];
    if (period < 1 || period > maxUnitLength) return null;
    final repeats = n ~/ period;
    if (repeats < minRepeats) return null;
    return StreamRepetition(
      unit: window.substring(n - period),
      unitLength: period,
      repeats: repeats,
      windowLength: n,
    );
  }
}

/// Rolling tail of one delta channel (content or reasoning) under watch.
class StreamWatchdogChannel {
  /// Creates a channel tracker bound to [watchdog] and [name].
  StreamWatchdogChannel(this.watchdog, this.name);

  /// Active watchdog settings.
  final StreamWatchdog watchdog;

  /// Human-readable channel name (`content` or `reasoning`).
  final String name;
  String _tail = '';
  int _sinceCheck = 0;
  int _total = 0;

  /// Feeds [text] into the rolling tail and throws a retryable `OUTPUT_DEGENERATE`
  /// [ResponseParseException] when a repetition loop is detected.
  void add(String text, String providerLabel) {
    _total += text.length;
    _sinceCheck += text.length;
    _tail += text;
    if (_tail.length > watchdog.windowChars) {
      _tail = _tail.substring(_tail.length - watchdog.windowChars);
    }
    if (_sinceCheck < watchdog.checkEveryChars) return;
    _sinceCheck = 0;

    final rep = watchdog.detect(_tail);
    if (rep == null) return;
    final rawStart = _tail.length > 300 ? _tail.length - 300 : 0;
    throw ResponseParseException(
      '$providerLabel $name output degenerated into a repetition loop: a ${rep.unitLength}-char unit '
      'repeated ${rep.repeats} times in the last ${rep.windowLength} chars (after $_total chars) — '
      'stream aborted early.',
      rawResponse: _tail.substring(rawStart),
      retryable: true,
      phase: 'response_parse',
      detailsCode: kOutputDegenerateCode,
    );
  }
}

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
/// - content or reasoning stuck in a repetition loop -> ResponseParseException
///   `OUTPUT_DEGENERATE` (see [StreamWatchdog])
class ChatCompletionsStream {
  ChatCompletionsStream._();

  /// Runs one streaming call and folds the SSE chunks into one response map; [watchdog] guards against repetition loops.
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
    StreamWatchdog watchdog = const StreamWatchdog(),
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
    final contentWatch = watchdog.enabled ? StreamWatchdogChannel(watchdog, 'content') : null;
    final reasoningWatch = watchdog.enabled ? StreamWatchdogChannel(watchdog, 'reasoning') : null;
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
          contentWatch?.add(text, providerLabel);
        }
        final think = _text(delta['reasoning_content'] ?? delta['reasoning']);
        if (think.isNotEmpty) {
          reasoning.write(think);
          reasoningWatch?.add(think, providerLabel);
        }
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

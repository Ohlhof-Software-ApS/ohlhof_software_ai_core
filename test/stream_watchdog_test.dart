import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ohlhof_software_ai_core/failures.dart';
import 'package:ohlhof_software_ai_core/src/providers/chat_completions_stream.dart';
import 'package:test/test.dart';

/// A 60-char unit without a shorter inner period.
const _unit = '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWX';

String _sseBody(List<String> deltas, {String field = 'content'}) {
  final sb = StringBuffer();
  for (final d in deltas) {
    sb.write('data: ${jsonEncode({
      'id': 'w',
      'choices': [
        {
          'index': 0,
          'delta': {field: d},
        },
      ],
    })}\n\n');
  }
  sb.write('data: ${jsonEncode({
    'id': 'w',
    'choices': [
      {'index': 0, 'delta': <String, dynamic>{}, 'finish_reason': 'stop'},
    ],
  })}\n\n');
  sb.write('data: [DONE]\n\n');
  return sb.toString();
}

List<String> _chunks(String text, int size) {
  final out = <String>[];
  for (var i = 0; i < text.length; i += size) {
    out.add(text.substring(i, min(i + size, text.length)));
  }
  return out;
}

Future<Map<String, dynamic>> _post(
  String body, {
  StreamWatchdog watchdog = const StreamWatchdog(),
  void Function(String delta)? onDelta,
}) {
  return ChatCompletionsStream.post(
    client: MockClient(
      (_) async => http.Response(body, 200, headers: {'content-type': 'text/event-stream'}),
    ),
    uri: Uri.parse('https://example.test/v1/chat/completions'),
    headers: const {},
    payload: const {'model': 'm'},
    totalTimeout: const Duration(minutes: 1),
    providerLabel: 'test',
    detailsPrefix: 'TEST',
    onHttpError: (status, _) => throw StateError('unexpected HTTP $status'),
    onDelta: onDelta,
    watchdog: watchdog,
  );
}

String _content(Map<String, dynamic> resp) =>
    (((resp['choices'] as List).first as Map)['message'] as Map)['content'] as String;

String _prose(int length) {
  const words = [
    'the', 'model', 'writes', 'a', 'careful', 'answer', 'about', 'streams', 'and', 'loops', 'while',
    'reviewing', 'every', 'file', 'in', 'the', 'workspace', 'with', 'honest', 'citations', 'gates',
    'run', 'against', 'baseline', 'Frank', 'merges', 'branch', 'after', 'review', 'tests', 'pass',
  ];
  final r = Random(42);
  final sb = StringBuffer();
  while (sb.length < length) {
    sb.write(words[r.nextInt(words.length)]);
    sb.write(r.nextInt(12) == 0 ? '. ' : ' ');
  }
  return sb.toString();
}

String _json() => const JsonEncoder.withIndent('  ').convert({
  'items': List.generate(
    300,
    (i) => {
      'id': i,
      'name': 'item $i',
      'score': (i * 37) % 101,
      'tags': ['alpha', 'beta'],
    },
  ),
});

String _base64Like(int length) {
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  final r = Random(7);
  return String.fromCharCodes(List.generate(length, (_) => alphabet.codeUnitAt(r.nextInt(alphabet.length))));
}

String _markdownTable() {
  final sb = StringBuffer()..write(_prose(1500))..write('\n\n| a | b | c |\n');
  for (var i = 0; i < 10; i++) {
    sb.write('|---|---|---|\n');
  }
  for (var i = 0; i < 20; i++) {
    sb.write('| row $i | ${i * 3} | ${i * 7} |\n');
  }
  sb.write(_prose(4000));
  return sb.toString();
}

void main() {
  group('StreamWatchdog.detect', () {
    test('60-char unit repeated 30 times is detected with its length and count', () {
      final rep = const StreamWatchdog().detect(_unit * 30);
      expect(rep, isNotNull);
      expect(rep!.unitLength, 60);
      expect(rep.repeats, 30);
      expect(rep.unit, _unit);
    });

    test('20 repeats trigger, 19 do not', () {
      expect(const StreamWatchdog().detect(_unit * 20), isNotNull);
      expect(const StreamWatchdog().detect(_unit * 19), isNull);
    });

    test('unit longer than maxUnitLength does not trigger', () {
      final long = _unit * 5 + 'Z'; // 301 chars, no shorter period
      expect(const StreamWatchdog(windowChars: 20000).detect(long * 25), isNull);
    });

    test('10 identical markdown separator rows do not trigger', () {
      expect(const StreamWatchdog().detect('|---|---|---|\n' * 10), isNull);
    });

    test('custom minRepeats is respected', () {
      expect(const StreamWatchdog(minRepeats: 50).detect(_unit * 30), isNull);
    });
  });

  group('ChatCompletionsStream watchdog', () {
    test('repeating 60-char content unit aborts before 20000 chars as OUTPUT_DEGENERATE', () async {
      var received = 0;
      await expectLater(
        _post(_sseBody(List.filled(1000, _unit)), onDelta: (d) => received += d.length),
        throwsA(isA<ResponseParseException>()
            .having((e) => e.detailsCode, 'detailsCode', 'OUTPUT_DEGENERATE')
            .having((e) => e.retryable, 'retryable', isTrue)
            .having((e) => e.phase, 'phase', 'response_parse')
            .having((e) => e.message, 'message', allOf(contains('60-char'), contains('repeated')))
            .having((e) => e.rawResponse?.length, 'rawResponse.length', 300)),
      );
      expect(received, lessThan(20000));
    });

    test('repeating reasoning unit aborts as OUTPUT_DEGENERATE', () async {
      await expectLater(
        _post(_sseBody(List.filled(1000, _unit), field: 'reasoning_content')),
        throwsA(isA<ResponseParseException>()
            .having((e) => e.detailsCode, 'detailsCode', 'OUTPUT_DEGENERATE')
            .having((e) => e.message, 'message', contains('reasoning'))),
      );
    });

    test('loop after normal prose is still caught', () async {
      final text = _prose(3000) + _unit * 300;
      await expectLater(
        _post(_sseBody(_chunks(text, 41))),
        throwsA(isA<ResponseParseException>().having((e) => e.detailsCode, 'detailsCode', 'OUTPUT_DEGENERATE')),
      );
    });

    final cases = <String, String>{
      'normal prose': _prose(12000),
      'pretty JSON': _json(),
      'base64-like random text': _base64Like(12000),
      'markdown table with 10 identical separator rows': _markdownTable(),
    };
    cases.forEach((name, text) {
      test('$name does not trigger', () async {
        final resp = await _post(_sseBody(_chunks(text, 37)));
        expect(_content(resp), text);
      });
    });

    test('disabled watchdog never triggers', () async {
      final resp = await _post(
        _sseBody(List.filled(1000, _unit)),
        watchdog: const StreamWatchdog(enabled: false),
      );
      expect(_content(resp).length, 60000);

      final resp2 = await _post(_sseBody(List.filled(500, _unit)), watchdog: const StreamWatchdog.disabled());
      expect(_content(resp2).length, 30000);
    });
  });
}

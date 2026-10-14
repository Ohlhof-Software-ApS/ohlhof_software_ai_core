import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ohlhof_software_ai_core/ohlhof_software_ai_core.dart';
import 'package:test/test.dart';

class _Part implements StructuredCallPart {
  @override
  String get systemInstructions => 'Be precise.';

  @override
  List<JsonProperty> get properties => [StringProperty('summary')];

  @override
  String get outputName => 'out';

  @override
  String get outputDescription => 'Output.';
}

class _CapturingProvider implements StructuredProvider {
  StructuredRequest? lastRequest;

  @override
  String get id => 'fake';

  @override
  Future<StructuredResult> execute(StructuredRequest r) async {
    lastRequest = r;
    return StructuredResult(
      json: {'summary': 'ok'},
      usage: CallUsage(provider: 'fake', model: r.model, inputTokens: 1, outputTokens: 1, durationMs: 1),
      rawResponse: '{}',
      providerId: 'fake',
    );
  }
}

class _Resolver implements StageConfigResolver {
  final StageConfig config;
  _Resolver(this.config);

  @override
  Future<StageConfig> resolve(String stage) async => config;
}

OpenAiCompatibleProvider _provider({bool streaming = false, http.Client? client}) => OpenAiCompatibleProvider(
  providerId: 'lyceum',
  apiKey: 'k',
  baseUrl: 'https://example.test/v1',
  streaming: streaming,
  httpClient: client ?? MockClient((_) async => http.Response('{}', 200)),
);

StructuredRequest _request({Map<String, Object?>? extraBody}) => StructuredRequest(
  part: _Part(),
  input: 'Do the thing.',
  model: 'kimi',
  files: const [FileAttachment(path: 'lib/a.dart', content: 'void main() {}')],
  contextSections: const ['SECTION'],
  extraBody: extraBody,
);

String _sse(Map<String, dynamic> chunk) => 'data: ${jsonEncode(chunk)}\n\n';

void main() {
  group('OpenAiCompatibleProvider extraBody', () {
    test('absent extraBody leaves the payload unchanged', () {
      final p = _provider();
      final base = p.buildPayload(_request());
      expect(base.keys.toList(), ['model', 'messages', 'max_tokens', 'temperature', 'stream', 'response_format']);
      expect(base['temperature'], 0.2);
      expect(base['max_tokens'], OpenAiCompatibleProvider.defaultMaxTokens);
      expect(jsonEncode(p.buildPayload(_request(extraBody: const {}))), jsonEncode(base));
    });

    test('extraBody keys are merged into the payload', () {
      final p = _provider();
      final payload = p.buildPayload(
        _request(extraBody: const {'reasoning_effort': 'high', 'temperature': 0.7, 'presence_penalty': 0.5}),
      );
      expect(payload['reasoning_effort'], 'high');
      expect(payload['temperature'], 0.7);
      expect(payload['presence_penalty'], 0.5);
      expect(payload['model'], 'kimi');
    });

    test('reserved keys are never overridden', () {
      final p = _provider();
      final base = p.buildPayload(_request());
      final payload = p.buildPayload(
        _request(
          extraBody: const {
            'model': 'evil',
            'messages': <Object>[],
            'max_tokens': 1,
            'stream': true,
            'stream_options': {'include_usage': false},
            'response_format': {'type': 'text'},
            'tools': <Object>[],
            'tool_choice': 'auto',
          },
        ),
      );
      expect(jsonEncode(payload), jsonEncode(base));
      expect(payload.containsKey('tools'), isFalse);
      expect(payload.containsKey('tool_choice'), isFalse);
      expect(payload.containsKey('stream_options'), isFalse);
    });

    test('streaming request body carries extraBody while stream stays true', () async {
      late http.Request captured;
      final sse = StringBuffer()
        ..write(_sse({
          'id': 'c1',
          'choices': [
            {
              'index': 0,
              'delta': {'content': '{"summary":"ok"}'},
              'finish_reason': 'stop',
            },
          ],
        }))
        ..write('data: [DONE]\n\n');
      final p = _provider(
        streaming: true,
        client: MockClient((req) async {
          captured = req;
          return http.Response(sse.toString(), 200, headers: {'content-type': 'text/event-stream'});
        }),
      );
      final result = await p.execute(_request(extraBody: const {'reasoning_effort': 'low', 'stream': false}));
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['reasoning_effort'], 'low');
      expect(body['stream'], isTrue);
      expect(body['stream_options'], {'include_usage': true});
      expect(result.json, {'summary': 'ok'});
    });
  });

  group('StageConfig extraBody', () {
    test('toJson and toString unchanged without extraBody', () {
      const c = StageConfig(providerId: 'p', model: 'm', maxTokens: 5);
      expect(c.toJson(), {'providerId': 'p', 'model': 'm', 'maxTokens': 5});
      expect(c.toString(), 'StageConfig(p/m, maxTokens=5)');
    });

    test('toJson includes extraBody when set', () {
      const c = StageConfig(providerId: 'p', model: 'm', extraBody: {'temperature': 0.1});
      expect(c.toJson()['extraBody'], {'temperature': 0.1});
    });

    test('StageRunner carries extraBody from config into the request', () async {
      final provider = _CapturingProvider();
      final runner = StageRunner(
        resolver: _Resolver(
          const StageConfig(providerId: 'fake', model: 'm', extraBody: {'reasoning_effort': 'medium'}),
        ),
        providers: {'fake': provider},
      );
      await runner.execute(stage: 'implement', part: _Part(), input: 'x');
      expect(provider.lastRequest!.extraBody, {'reasoning_effort': 'medium'});
    });

    test('StageRunner leaves extraBody null when the config has none', () async {
      final provider = _CapturingProvider();
      final runner = StageRunner(
        resolver: _Resolver(const StageConfig(providerId: 'fake', model: 'm')),
        providers: {'fake': provider},
      );
      await runner.execute(stage: 'implement', part: _Part(), input: 'x');
      expect(provider.lastRequest!.extraBody, isNull);
    });
  });
}

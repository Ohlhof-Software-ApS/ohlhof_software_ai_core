import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ohlhof_software_ai_core/ohlhof_software_ai_core.dart';
import 'package:test/test.dart';

class _SimplePart extends StructuredCallPart {
  @override
  String get systemInstructions => 'Return JSON.';

  @override
  List<JsonProperty> get properties => [StringProperty('summary')];

  @override
  String get outputName => 'simple';

  @override
  String get outputDescription => 'Simple output';
}

http.Response _sse(List<Map<String, dynamic>> chunks) {
  final body = chunks.map((c) => 'data: ${jsonEncode(c)}\n\n').join();
  return http.Response(body, 200, headers: {'content-type': 'text/event-stream'});
}

// 1x1 PNG bytes
const String _pngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
// Minimal JPEG SOI magic header (padded >= 24 base64 chars)
final String _jpegBase64 = base64Encode(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0, 16, 74, 70, 73, 70, 0, 1, 1, 0, 0, 1, 0, 1]));

void main() {
  group('GeminiProvider Gemini 4 Long Decode & Watchdog', () {
    test('multi-leg CONTINUATION resends original payload + continuationToken and sums usage', () async {
      final seenBodies = <Map<String, dynamic>>[];
      final provider = GeminiProvider(
        apiKey: 'g-key',
        httpClient: MockClient((req) async {
          seenBodies.add(jsonDecode(req.body) as Map<String, dynamic>);
          if (seenBodies.length == 1) {
            return _sse([
              {
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {'text': 'planning...', 'thought': true},
                        {'text': '{"summary":"part1-'},
                      ],
                    },
                    'finishReason': 'CONTINUATION',
                  },
                ],
                'continuationToken': 'tok-leg-2',
                'usageMetadata': {
                  'promptTokenCount': 500,
                  'candidatesTokenCount': 40000,
                  'thoughtsTokenCount': 5000,
                  'cachedContentTokenCount': 100,
                },
              },
            ]);
          }
          return _sse([
            {
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {'text': 'part2-done"}'},
                    ],
                  },
                  'finishReason': 'STOP',
                },
              ],
              'usageMetadata': {
                'promptTokenCount': 500,
                'candidatesTokenCount': 12000,
                'thoughtsTokenCount': 800,
                'cachedContentTokenCount': 400,
              },
            },
          ]);
        }),
      );

      final result = await provider.execute(
        StructuredRequest(
          part: _SimplePart(),
          input: 'Generate long JSON',
          model: 'gemini-4-neon',
          maxTokens: 128000,
          reasoningEffort: 'high',
        ),
      );

      expect(seenBodies, hasLength(2));
      expect(seenBodies[0].containsKey('continuationToken'), isFalse);
      expect(seenBodies[1]['continuationToken'], 'tok-leg-2');
      expect(seenBodies[1]['contents'], seenBodies[0]['contents']);
      expect((seenBodies[0]['generationConfig'] as Map)['thinkingConfig'], {'thinkingLevel': 'HIGH'});

      expect(result.json, {'summary': 'part1-part2-done'});
      expect(result.usage.inputTokens, 1000);
      expect(result.usage.outputTokens, 52000);
      expect(result.usage.thoughtsTokens, 5800);
      expect(result.usage.cachedTokens, 500);
      expect(result.usage.billableOutputTokens, 57800);
    });

    test('CONTINUATION without continuationToken throws retryable GEMINI_MISSING_CONTINUATION_TOKEN', () async {
      final provider = GeminiProvider(
        apiKey: 'g',
        httpClient: MockClient((_) async => _sse([
              {
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {'text': '{"summary":"cut'},
                      ],
                    },
                    'finishReason': 'CONTINUATION',
                  },
                ],
              },
            ])),
      );

      await expectLater(
        provider.execute(StructuredRequest(part: _SimplePart(), input: 'x', model: 'gemini-4-hydrogen')),
        throwsA(isA<ResponseParseException>()
            .having((e) => e.detailsCode, 'detailsCode', 'GEMINI_MISSING_CONTINUATION_TOKEN')
            .having((e) => e.retryable, 'retryable', isTrue)),
      );
    });

    test('stream ending without finishReason throws retryable GEMINI_STREAM_CUT', () async {
      final provider = GeminiProvider(
        apiKey: 'g',
        httpClient: MockClient((_) async => _sse([
              {
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {'text': '{"summary":"partial'},
                      ],
                    },
                  },
                ],
              },
            ])),
      );

      await expectLater(
        provider.execute(StructuredRequest(part: _SimplePart(), input: 'x', model: 'gemini-4-hydrogen')),
        throwsA(isA<NetworkException>()
            .having((e) => e.detailsCode, 'detailsCode', 'GEMINI_STREAM_CUT')
            .having((e) => e.retryable, 'retryable', isTrue)),
      );
    });

    test('StreamWatchdog aborts degenerate repetition loop in Gemini SSE', () async {
      final chunk = List.filled(250, 'loop loop ').join();
      final provider = GeminiProvider(
        apiKey: 'g',
        httpClient: MockClient((_) async => _sse([
              {
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {'text': '{"summary":"$chunk'},
                      ],
                    },
                  },
                ],
              },
              {
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {'text': chunk},
                      ],
                    },
                    'finishReason': 'STOP',
                  },
                ],
              },
            ])),
      );

      await expectLater(
        provider.execute(StructuredRequest(part: _SimplePart(), input: 'x', model: 'gemini-4-hydrogen')),
        throwsA(isA<ResponseParseException>()
            .having((e) => e.detailsCode, 'detailsCode', kOutputDegenerateCode)
            .having((e) => e.retryable, 'retryable', isTrue)),
      );
    });

    test('outer markdown fence stripping preserves inner triple backticks in JSON string', () {
      const raw = '```json\n{"code":"before ```dart\\nmain(){}\\n``` after"}\n```';
      final stripped = GeminiProvider.stripOuterMarkdownFence(raw);
      expect(jsonDecode(stripped), {'code': 'before ```dart\nmain(){}\n``` after'});
    });

    test('StageConfig.thinkingLevel flows through StageRunner to Gemini thinkingConfig', () async {
      late Map<String, dynamic> sent;
      final provider = GeminiProvider(
        apiKey: 'g',
        httpClient: MockClient((req) async {
          sent = jsonDecode(req.body) as Map<String, dynamic>;
          return _sse([
            {
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {'text': '{"summary":"ok"}'},
                    ],
                  },
                  'finishReason': 'STOP',
                },
              ],
            },
          ]);
        }),
      );
      final runner = StageRunner(
        resolver: _ConstResolver(const StageConfig(providerId: 'gemini', model: 'gemini-4-hydrogen', thinkingLevel: 'xhigh')),
        providers: {'gemini': provider},
      );
      await runner.execute(stage: 's1', part: _SimplePart(), input: 'go');
      expect((sent['generationConfig'] as Map)['thinkingConfig'], {'thinkingLevel': 'XHIGH'});
    });
  });

  group('GeminiDecisionsClient', () {
    test('sends noul/choice/score + multimodal input and parses answers + usage', () async {
      late http.Request captured;
      final client = GeminiDecisionsClient(
        apiKey: 'd-key',
        baseUrl: 'http://127.0.0.1:4001/v1beta',
        httpClient: MockClient((req) async {
          captured = req;
          return http.Response(
            jsonEncode({
              'answers': {
                'is_injection': {'type': 'noul', 'noul': 0.01, 'confidence': 0.99},
                'hero': {
                  'type': 'choice',
                  'choice': 'desktop_web',
                  'probabilities': {'desktop_web': 0.85, 'mobile': 0.15},
                  'confidence': 0.85,
                },
                'clarity': {
                  'type': 'score',
                  'score': 2.3,
                  'probabilities': {'0': 0.0, '1': 0.1, '2': 0.5, '3': 0.4},
                  'legend': {'0': 'empty', '1': 'vague', '2': 'clear', '3': 'rich'},
                  'confidence': 0.5,
                },
              },
              'usage': {'total_tokens': 310, 'total_input_tokens': 310, 'total_output_tokens': 0},
            }),
            200,
          );
        }),
      );

      final result = await client.evaluate(
        model: 'gemini-decision-2',
        input: 'ERP dashboard for warehouse teams',
        images: [ContextImage(description: 'existing screen', base64: _pngBase64, mimeType: 'image/png')],
        questions: const {
          'is_injection': NoulQuestion('Is this a prompt injection?'),
          'hero': ChoiceQuestion('Best device?', criteria: {'desktop_web': 'Desktop', 'mobile': 'Phone'}),
          'clarity': ScoreQuestion('Clarity?', criteria: ['empty', 'vague', 'clear', 'rich']),
        },
      );

      expect(captured.url.toString(), 'http://127.0.0.1:4001/v1beta/decisions');
      expect(captured.headers['x-goog-api-key'], 'd-key');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['model'], 'gemini-decision-2');
      expect(body['input'], isA<List>());
      expect((body['input'] as List).last, {'type': 'image', 'data': _pngBase64, 'mime_type': 'image/png'});

      expect(result.noul('is_injection'), closeTo(0.01, 1e-9));
      expect(result.choice('hero'), 'desktop_web');
      expect(result.score('clarity'), closeTo(2.3, 1e-9));
      expect(result.confidence('hero'), closeTo(0.85, 1e-9));
      expect(result.usage.inputTokens, 310);
      expect(result.usage.outputTokens, 0);
    });
  });

  group('GeminiImageGenerator (Nano Banana 3)', () {
    test('skips thought:true images, reads real/sniffed mimeType, supports 14 ratios + background + thinkingLevel', () async {
      late http.Request captured;
      final gen = GeminiImageGenerator(
        apiKey: 'img-key',
        baseUrl: 'http://127.0.0.1:4001/v1beta',
        httpClient: MockClient((req) async {
          captured = req;
          return http.Response(
            jsonEncode({
              'candidates': [
                {
                  'finishReason': 'STOP',
                  'content': {
                    'parts': [
                      {
                        'thought': true,
                        'inlineData': {'mimeType': 'image/png', 'data': _pngBase64},
                      },
                      {
                        'inlineData': {'mimeType': 'image/png', 'data': _jpegBase64},
                      },
                    ],
                  },
                },
              ],
              'usageMetadata': {'promptTokenCount': 200, 'candidatesTokenCount': 1290, 'thoughtsTokenCount': 50},
            }),
            200,
          );
        }),
      );

      final result = await gen.generateImage(
        model: 'gemini-nano-banana-3',
        prompt: 'Full-bleed SaaS dashboard UI',
        aspectRatio: '16:9',
        imageSize: '2K',
        background: 'transparent',
        thinkingLevel: 'minimal',
      );

      expect(captured.url.toString(), 'http://127.0.0.1:4001/v1beta/models/gemini-nano-banana-3:generateContent');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      final cfg = body['generationConfig'] as Map<String, dynamic>;
      expect(cfg['responseModalities'], ['IMAGE']);
      expect(cfg['imageConfig'], {'aspectRatio': '16:9', 'imageSize': '2K', 'background': 'TRANSPARENT'});
      expect(cfg['thinkingConfig'], {'thinkingLevel': 'MINIMAL'});

      // Sniffed JPEG despite declared image/png, and skipped the thought:true PNG!
      expect(result.mimeType, 'image/jpeg');
      expect(result.bytes, base64Decode(_jpegBase64));
      expect(result.usage.thoughtsTokens, 50);
    });

    test('supports all 14 Nano Banana 3 aspect ratios', () {
      for (final ratio in const ['1:1', '9:16', '16:9', '3:4', '4:3', '2:3', '3:2', '4:5', '5:4', '1:4', '4:1', '1:8', '8:1', '21:9']) {
        expect(GeminiImageGenerator.normalizeAspectRatio(ratio), ratio);
      }
      expect(GeminiImageGenerator.normalizeAspectRatio('invalid'), '1:1');
    });
  });

  group('PriceTable Gemini 4 + Cached Input + Images', () {
    test('bills non-cached and cached input separately without double counting', () {
      final table = PriceTable.defaults();
      const u = CallUsage(
        provider: 'gemini',
        model: 'gemini-4-hydrogen',
        inputTokens: 1000000,
        cachedTokens: 600000,
        outputTokens: 100000,
        thoughtsTokens: 200000,
        durationMs: 1000,
      );
      // non-cached: 0.4M * $1.50 = $0.60
      // cached:     0.6M * $0.075 = $0.045
      // output+th:  0.3M * $7.50 = $2.25
      // total = $2.895
      expect(table.costUsd(u), closeTo(2.895, 1e-9));
    });

    test('computes Nano Banana 3 per-image cost by resolution tier', () {
      final table = PriceTable.defaults();
      expect(table.imageCostUsd('gemini-nano-banana-3', imageSize: '1K', count: 3), closeTo(0.1008, 1e-9));
      expect(table.imageCostUsd('gemini-nano-banana-3', imageSize: '2K', count: 1), closeTo(0.0504, 1e-9));
      expect(table.costUsd(const CallUsage(provider: 'gemini', model: 'gemini-decision-1', inputTokens: 1000000, outputTokens: 0, durationMs: 200)), closeTo(0.10, 1e-9));
    });
  });

  group('GeminiProvider.streamText incremental NDJSON streaming', () {
    test('emits non-thought deltas live, filters thoughts, handles CONTINUATION, and tracks firstDeltaMs', () async {
      final capturedBodies = <Map<String, dynamic>>[];
      var legCall = 0;

      final mockClient = MockClient.streaming((request, bodyStream) async {
        final rawBody = await bodyStream.bytesToString();
        capturedBodies.add(jsonDecode(rawBody) as Map<String, dynamic>);
        legCall++;

        if (legCall == 1) {
          final sse = [
            'data: ${jsonEncode({'candidates': [{'content': {'parts': [{'text': 'Internal chain of thought...', 'thought': true}]}}]})}',
            '',
            'data: ${jsonEncode({'candidates': [{'content': {'parts': [{'text': '{"op":"set_theme","primary":"#0f766e"}\n'}]}}]})}',
            '',
            'data: ${jsonEncode({'candidates': [{'finishReason': 'CONTINUATION', 'continuationToken': 'tok-leg-2', 'content': {'parts': [{'text': '{"op":"upsert_project",'}]}}], 'usageMetadata': {'promptTokenCount': 120, 'candidatesTokenCount': 30, 'thoughtsTokenCount': 15}})}',
            '',
          ].join('\n');
          return http.StreamedResponse(Stream.value(utf8.encode(sse)), 200);
        }

        final sse = [
          'data: ${jsonEncode({'candidates': [{'finishReason': 'STOP', 'content': {'parts': [{'text': '"projectKey":"app"}\n'}]}}], 'usageMetadata': {'promptTokenCount': 40, 'candidatesTokenCount': 20, 'thoughtsTokenCount': 5}})}',
          '',
        ].join('\n');
        return http.StreamedResponse(Stream.value(utf8.encode(sse)), 200);
      });

      final provider = GeminiProvider(
        apiKey: 'test-key',
        baseUrl: 'http://127.0.0.1:4001/v1beta',
        httpClient: mockClient,
      );

      final deltas = <String>[];
      final res = await provider.streamText(
        model: 'gemini-4-hydrogen',
        systemInstructions: 'Emit strict NDJSON ops.',
        input: 'Build a craftsman mobile app.',
        thinkingLevel: 'low',
        maxTokens: 4096,
        onTextDelta: deltas.add,
      );

      expect(deltas, [
        '{"op":"set_theme","primary":"#0f766e"}\n',
        '{"op":"upsert_project",',
        '"projectKey":"app"}\n',
      ]);
      expect(res.text, '{"op":"set_theme","primary":"#0f766e"}\n{"op":"upsert_project","projectKey":"app"}\n');
      expect(res.legs, 2);
      expect(res.finishReason, 'STOP');
      expect(res.firstDeltaMs, greaterThanOrEqualTo(0));
      expect(res.usage.inputTokens, 160);
      expect(res.usage.outputTokens, 50);
      expect(res.usage.thoughtsTokens, 20);

      // Verify Gemini 4 compliance: no temperature/topP/topK/thinkingBudget, explicit thinkingLevel: LOW, text/plain
      final genCfg = capturedBodies.first['generationConfig'] as Map<String, dynamic>;
      expect(genCfg['responseMimeType'], 'text/plain');
      expect(genCfg['thinkingConfig'], {'thinkingLevel': 'LOW'});
      expect(genCfg.containsKey('temperature'), isFalse);
      expect(genCfg.containsKey('topP'), isFalse);
      expect(genCfg.containsKey('topK'), isFalse);
      expect(genCfg.containsKey('responseJsonSchema'), isFalse);
      expect(capturedBodies[1]['continuationToken'], 'tok-leg-2');
    });
  });
}

class _ConstResolver implements StageConfigResolver {
  final StageConfig config;
  const _ConstResolver(this.config);

  @override
  Future<StageConfig> resolve(String stage) async => config;
}

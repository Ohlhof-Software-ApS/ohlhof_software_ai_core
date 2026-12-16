import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ohlhof_software_ai_core/ohlhof_software_ai_core.dart';
import 'package:test/test.dart';

class _TestPart implements StructuredCallPart {
  @override
  String get systemInstructions => 'Be precise.';

  @override
  List<JsonProperty> get properties => [StringProperty('summary')];

  @override
  String get outputName => 'test_output';

  @override
  String get outputDescription => 'A test output.';
}

/// PNG magic bytes, declared as jpeg in the request (Claude must sniff).
const _pngBase64 = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAAB';

StructuredRequest _request({String model = 'test-model', int maxTokens = 0, String? reasoningEffort}) {
  return StructuredRequest(
    part: _TestPart(),
    input: '  Do the thing.  ',
    model: model,
    maxTokens: maxTokens,
    images: [
      ContextImage(description: 'logo', base64: _pngBase64, mimeType: 'image/jpeg'),
      ContextImage(description: 'empty', base64: '   '),
    ],
    files: const [FileAttachment(path: 'lib/a.dart', content: 'void main() {}')],
    contextSections: const ['  SECTION ONE  ', '   '],
    reasoningEffort: reasoningEffort,
  );
}

http.Response _json(Object body, {int status = 200}) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

String _fileBlock() => FileMarkerAssembler.fileBlock('lib/a.dart', 'void main() {}');

Map<String, dynamic> _bodyOf(http.Request request) => jsonDecode(request.body) as Map<String, dynamic>;

String _sse(Map<String, dynamic> chunk) => 'data: ${jsonEncode(chunk)}\n\n';

/// An SSE stream whose content is `{"summary":"` + [unit] x [repeats] + `"}`, one delta chunk per unit.
String _loopSse({String unit = 'loop ', int repeats = 2000}) {
  final sb = StringBuffer()
    ..write(_sse({
      'id': 'd1',
      'choices': [
        {
          'index': 0,
          'delta': {'content': '{"summary":"'},
        },
      ],
    }));
  for (var i = 0; i < repeats; i++) {
    sb.write(_sse({
      'id': 'd1',
      'choices': [
        {
          'index': 0,
          'delta': {'content': unit},
        },
      ],
    }));
  }
  sb
    ..write(_sse({
      'id': 'd1',
      'choices': [
        {
          'index': 0,
          'delta': {'content': '"}'},
          'finish_reason': 'stop',
        },
      ],
    }))
    ..write(_sse({
      'id': 'd1',
      'choices': <Object>[],
      'usage': {'prompt_tokens': 20, 'completion_tokens': 4000},
    }))
    ..write('data: [DONE]\n\n');
  return sb.toString();
}

MockClient _sseClient(String body) => MockClient(
  (_) async => http.Response(body, 200, headers: {'content-type': 'text/event-stream'}),
);

TypeMatcher<ResponseParseException> _degenerate() => isA<ResponseParseException>()
    .having((e) => e.retryable, 'retryable', isTrue)
    .having((e) => e.detailsCode, 'detailsCode', 'OUTPUT_DEGENERATE');

TypeMatcher<ResponseParseException> _truncated(String finishReason, {int? outputTokens, bool usage = true}) {
  var m = isA<ResponseParseException>()
      .having((e) => e.retryable, 'retryable', isFalse)
      .having((e) => e.detailsCode, 'detailsCode', 'OUTPUT_TRUNCATED')
      .having((e) => e.phase, 'phase', 'response_parse')
      .having((e) => e.finishReason, 'finishReason', finishReason);
  if (usage) {
    m = m.having((e) => e.usage, 'usage', isNotNull);
    if (outputTokens != null) {
      m = m.having((e) => e.usage?.outputTokens, 'usage.outputTokens', outputTokens);
    }
  } else {
    m = m.having((e) => e.usage, 'usage', isNull);
  }
  return m;
}

void main() {
  group('AiApiException', () {
    test('toString unchanged without finishReason/usage', () {
      final e = ResponseParseException('boom', detailsCode: 'X');
      expect(e.toString(), 'AiApiException(HTTP 200 [X], phase=response_parse, retryable=true): boom');
      expect(e.finishReason, isNull);
      expect(e.usage, isNull);
    });

    test('toString appends finishReason and usage when present', () {
      final e = ResponseParseException(
        'cut',
        retryable: false,
        detailsCode: 'OUTPUT_TRUNCATED',
        finishReason: 'length',
        usage: const CallUsage(provider: 'p', model: 'm', inputTokens: 3, outputTokens: 7, durationMs: 1),
      );
      final s = e.toString();
      expect(s, startsWith('AiApiException(HTTP 200 [OUTPUT_TRUNCATED], phase=response_parse, retryable=false): cut'));
      expect(s, contains('finishReason=length'));
      expect(s, contains('usage=input 3/output 7/thoughts 0'));
    });
  });

  group('ClaudeProvider', () {
    test('request shape, part order, sniffed media type and usage', () async {
      late http.Request captured;
      final provider = ClaudeProvider(
        apiKey: 'sk-test',
        httpClient: MockClient((req) async {
          captured = req;
          return _json({
            'content': [
              {'type': 'text', 'text': '{"summary":"ok"}'},
            ],
            'usage': {'input_tokens': 10, 'output_tokens': 5},
          });
        }),
      );

      final result = await provider.execute(_request(model: 'claude-opus-5-5'));

      expect(captured.method, 'POST');
      expect(captured.url.toString(), 'https://api.anthropic.com/v1/messages');
      expect(captured.headers['x-api-key'], 'sk-test');
      expect(captured.headers['anthropic-version'], '2023-06-01');
      expect(captured.headers['content-type'], startsWith('application/json'));

      final body = _bodyOf(captured);
      expect(body['model'], 'claude-opus-5-5');
      expect(body['max_tokens'], 128000);
      expect(body['system'], 'Be precise.');
      final content = ((body['messages'] as List).single as Map)['content'] as List;
      expect(content, hasLength(5));
      expect(content[0], {'type': 'text', 'text': 'Context image: logo'});
      expect(content[1], {
        'type': 'image',
        'source': {'type': 'base64', 'media_type': 'image/png', 'data': _pngBase64},
      });
      expect(content[2], {'type': 'text', 'text': 'Do the thing.'});
      expect(content[3], {'type': 'text', 'text': _fileBlock()});
      expect(content[4], {'type': 'text', 'text': 'SECTION ONE'});
      expect(body['output_config'], {
        'format': {
          'type': 'json_schema',
          'schema': renderRootSchema([StringProperty('summary')], SchemaDialect.claude),
        },
      });

      expect(result.json, {'summary': 'ok'});
      expect(result.providerId, 'claude');
      expect(result.usage.inputTokens, 10);
      expect(result.usage.outputTokens, 5);
      expect(result.usage.model, 'claude-opus-5-5');
    });

    test('explicit maxTokens is used', () async {
      late http.Request captured;
      final provider = ClaudeProvider(
        apiKey: 'k',
        httpClient: MockClient((req) async {
          captured = req;
          return _json({
            'content': [
              {'type': 'text', 'text': '{"summary":"ok"}'},
            ],
          });
        }),
      );
      await provider.execute(_request(maxTokens: 2048));
      expect(_bodyOf(captured)['max_tokens'], 2048);
    });

    test('429 -> RateLimitException retryable', () async {
      final provider = ClaudeProvider(
        apiKey: 'k',
        httpClient: MockClient((_) async => _json({
              'error': {'message': 'slow down'},
            }, status: 429)),
      );
      await expectLater(
        provider.execute(_request()),
        throwsA(isA<RateLimitException>()
            .having((e) => e.retryable, 'retryable', isTrue)
            .having((e) => e.message, 'message', contains('slow down'))),
      );
    });

    test('401 -> UnauthorizedException, 503 -> retryable UnexpectedResponseException', () async {
      await expectLater(
        ClaudeProvider(apiKey: 'k', httpClient: MockClient((_) async => http.Response('nope', 401)))
            .execute(_request()),
        throwsA(isA<UnauthorizedException>()),
      );
      await expectLater(
        ClaudeProvider(apiKey: 'k', httpClient: MockClient((_) async => http.Response('down', 503)))
            .execute(_request()),
        throwsA(isA<UnexpectedResponseException>().having((e) => e.retryable, 'retryable', isTrue)),
      );
    });

    test('malformed body -> ResponseParseException', () async {
      final provider = ClaudeProvider(apiKey: 'k', httpClient: MockClient((_) async => http.Response('not json', 200)));
      await expectLater(
        provider.execute(_request()),
        throwsA(isA<ResponseParseException>().having((e) => e.retryable, 'retryable', isTrue)),
      );
    });

    test('missing JSON block -> ResponseParseException', () async {
      final provider = ClaudeProvider(
        apiKey: 'k',
        httpClient: MockClient((_) async => _json({
              'content': [
                {'type': 'text', 'text': 'just prose'},
              ],
            })),
      );
      await expectLater(provider.execute(_request()), throwsA(isA<ResponseParseException>()));
    });

    test('missing JSON with stop_reason end_turn stays retryable CLAUDE_MISSING_STRUCTURED_JSON', () async {
      final provider = ClaudeProvider(
        apiKey: 'k',
        httpClient: MockClient((_) async => _json({
              'content': [
                {'type': 'text', 'text': 'just prose'},
              ],
              'stop_reason': 'end_turn',
              'usage': {'input_tokens': 10, 'output_tokens': 5},
            })),
      );
      await expectLater(
        provider.execute(_request()),
        throwsA(isA<ResponseParseException>()
            .having((e) => e.retryable, 'retryable', isTrue)
            .having((e) => e.detailsCode, 'detailsCode', 'CLAUDE_MISSING_STRUCTURED_JSON')),
      );
    });

    test('stop_reason max_tokens + truncated JSON -> OUTPUT_TRUNCATED with finishReason and usage', () async {
      final provider = ClaudeProvider(
        apiKey: 'k',
        httpClient: MockClient((_) async => _json({
              'content': [
                {'type': 'text', 'text': '{"summary":"o'},
              ],
              'stop_reason': 'max_tokens',
              'usage': {'input_tokens': 10, 'output_tokens': 128000},
            })),
      );
      await expectLater(provider.execute(_request()), throwsA(_truncated('max_tokens', outputTokens: 128000)));
    });

    test('stop_reason max_tokens + empty content -> OUTPUT_TRUNCATED', () async {
      final provider = ClaudeProvider(
        apiKey: 'k',
        httpClient: MockClient((_) async => _json({
              'content': <Object>[],
              'stop_reason': 'max_tokens',
              'usage': {'input_tokens': 4, 'output_tokens': 2048},
            })),
      );
      await expectLater(
        provider.execute(_request(maxTokens: 2048)),
        throwsA(_truncated('max_tokens', outputTokens: 2048)),
      );
    });

    test('client exception -> NetworkException retryable', () async {
      final provider = ClaudeProvider(
        apiKey: 'k',
        httpClient: MockClient((_) async => throw http.ClientException('boom')),
      );
      await expectLater(
        provider.execute(_request()),
        throwsA(isA<NetworkException>().having((e) => e.retryable, 'retryable', isTrue)),
      );
    });
  });

  group('GeminiProvider', () {
    http.Response geminiSse(List<Map<String, dynamic>> chunks) {
      final body = chunks.map((c) => 'data: ${jsonEncode(c)}\n\n').join();
      return http.Response(body, 200, headers: {'content-type': 'text/event-stream'});
    }

    test('request shape, SSE stream, declared mime, fence stripping, thinkingLevel and thoughts usage', () async {
      late http.Request captured;
      final provider = GeminiProvider(
        apiKey: 'g-key',
        httpClient: MockClient((req) async {
          captured = req;
          return geminiSse([
            {
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {'text': 'internal chain of thought', 'thought': true},
                      {'text': '```json\n{"summary":'},
                    ],
                  },
                },
              ],
              'usageMetadata': {'promptTokenCount': 100, 'candidatesTokenCount': 10, 'thoughtsTokenCount': 7},
            },
            {
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {'text': '"ok"}\n```'},
                      {'text': '', 'thoughtSignature': 'abc'},
                    ],
                  },
                  'finishReason': 'STOP',
                },
              ],
              'usageMetadata': {
                'promptTokenCount': 100,
                'candidatesTokenCount': 20,
                'thoughtsTokenCount': 7,
                'cachedContentTokenCount': 40,
              },
            },
          ]);
        }),
      );

      final result = await provider.execute(_request(model: 'gemini-4-hydrogen', reasoningEffort: 'low'));

      expect(
        captured.url.toString(),
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-4-hydrogen:streamGenerateContent?alt=sse',
      );
      expect(captured.headers['x-goog-api-key'], 'g-key');
      expect(captured.headers['accept'], 'text/event-stream');

      final body = _bodyOf(captured);
      expect(body['system_instruction'], {
        'parts': [
          {'text': 'Be precise.'},
        ],
      });
      final content = (body['contents'] as List).single as Map;
      expect(content['role'], 'user');
      final parts = content['parts'] as List;
      expect(parts, hasLength(5));
      expect(parts[0], {'text': '[Attached Image Context: logo]'});
      expect(parts[1], {
        'inline_data': {'mime_type': 'image/jpeg', 'data': _pngBase64},
      });
      expect(parts[2], {'text': '  Do the thing.  '});
      expect(parts[3], {'text': _fileBlock()});
      expect(parts[4], {'text': 'SECTION ONE'});

      final config = body['generationConfig'] as Map;
      expect(config['responseMimeType'], 'application/json');
      expect(config['responseJsonSchema'], renderRootSchema([StringProperty('summary')], SchemaDialect.gemini));
      expect(config.containsKey('maxOutputTokens'), isFalse);
      expect(config['thinkingConfig'], {'thinkingLevel': 'LOW'});

      expect(result.json, {'summary': 'ok'});
      expect(result.usage.inputTokens, 100);
      expect(result.usage.outputTokens, 20);
      expect(result.usage.thoughtsTokens, 7);
      expect(result.usage.cachedTokens, 40);
      expect(result.usage.billableOutputTokens, 27);
      expect(result.providerId, 'gemini');
    });

    test('maxOutputTokens only when maxTokens > 0', () async {
      late http.Request captured;
      final provider = GeminiProvider(
        apiKey: 'g',
        httpClient: MockClient((req) async {
          captured = req;
          return geminiSse([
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
      await provider.execute(_request(maxTokens: 4096));
      expect((_bodyOf(captured)['generationConfig'] as Map)['maxOutputTokens'], 4096);
    });

    test('400 -> BadRequestException not retryable', () async {
      final provider = GeminiProvider(
        apiKey: 'g',
        httpClient: MockClient((_) async => _json({
              'error': {'message': 'bad schema'},
            }, status: 400)),
      );
      await expectLater(
        provider.execute(_request()),
        throwsA(isA<BadRequestException>()
            .having((e) => e.retryable, 'retryable', isFalse)
            .having((e) => e.message, 'message', contains('bad schema'))),
      );
    });

    test('non-JSON text -> ResponseParseException', () async {
      final provider = GeminiProvider(
        apiKey: 'g',
        httpClient: MockClient((_) async => geminiSse([
              {
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {'text': 'sorry, no json'},
                      ],
                    },
                    'finishReason': 'STOP',
                  },
                ],
              },
            ])),
      );
      await expectLater(provider.execute(_request()), throwsA(isA<ResponseParseException>()));
    });

    test('non-JSON text with finishReason STOP stays retryable INVALID_STRUCTURED_JSON', () async {
      final provider = GeminiProvider(
        apiKey: 'g',
        httpClient: MockClient((_) async => geminiSse([
              {
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {'text': 'sorry, no json'},
                      ],
                    },
                    'finishReason': 'STOP',
                  },
                ],
              },
            ])),
      );
      await expectLater(
        provider.execute(_request()),
        throwsA(isA<ResponseParseException>()
            .having((e) => e.retryable, 'retryable', isTrue)
            .having((e) => e.detailsCode, 'detailsCode', 'GEMINI_INVALID_STRUCTURED_JSON')),
      );
    });

    test('finishReason MAX_TOKENS + no parts -> OUTPUT_TRUNCATED with usage incl. thoughts', () async {
      final provider = GeminiProvider(
        apiKey: 'g',
        httpClient: MockClient((_) async => geminiSse([
              {
                'candidates': [
                  {
                    'content': {'role': 'model'},
                    'finishReason': 'MAX_TOKENS',
                  },
                ],
                'usageMetadata': {'promptTokenCount': 100, 'candidatesTokenCount': 0, 'thoughtsTokenCount': 8192},
              },
            ])),
      );
      await expectLater(
        provider.execute(_request(maxTokens: 8192)),
        throwsA(_truncated('MAX_TOKENS', outputTokens: 0)
            .having((e) => e.usage?.thoughtsTokens, 'usage.thoughtsTokens', 8192)
            .having((e) => e.usage?.inputTokens, 'usage.inputTokens', 100)),
      );
    });

    test('finishReason MAX_TOKENS + truncated JSON -> OUTPUT_TRUNCATED', () async {
      final provider = GeminiProvider(
        apiKey: 'g',
        httpClient: MockClient((_) async => geminiSse([
              {
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {'text': '{"summary":"o'},
                      ],
                    },
                    'finishReason': 'MAX_TOKENS',
                  },
                ],
              },
            ])),
      );
      await expectLater(provider.execute(_request()), throwsA(_truncated('MAX_TOKENS', usage: false)));
    });
  });

  group('OpenAiResponsesProvider', () {
    test('request shape, item order, no reasoning by default, usage', () async {
      late http.Request captured;
      final provider = OpenAiResponsesProvider(
        apiKey: 'sk-o',
        httpClient: MockClient((req) async {
          captured = req;
          return _json({
            'output': [
              {
                'content': [
                  {'type': 'output_text', 'text': '{"summary":"ok"}'},
                ],
              },
            ],
            'usage': {'input_tokens': 30, 'output_tokens': 9},
          });
        }),
      );

      final result = await provider.execute(_request(model: 'gpt-6-astra'));

      expect(captured.url.toString(), 'https://api.openai.com/v1/responses');
      expect(captured.headers['authorization'], 'Bearer sk-o');

      final body = _bodyOf(captured);
      expect(body['model'], 'gpt-6-astra');
      expect(body['instructions'], 'Be precise.');
      expect(body['max_output_tokens'], 128000);
      expect(body.containsKey('reasoning'), isFalse);
      expect(body.containsKey('tools'), isFalse);
      final content = ((body['input'] as List).single as Map)['content'] as List;
      expect(content, [
        {'type': 'input_text', 'text': '  Do the thing.  '},
        {'type': 'input_text', 'text': _fileBlock()},
        {'type': 'input_text', 'text': 'SECTION ONE'},
        {'type': 'input_image', 'image_url': 'data:image/jpeg;base64,$_pngBase64'},
      ]);
      expect(body['text'], {
        'verbosity': 'medium',
        'format': {
          'type': 'json_schema',
          'name': 'test_output',
          'description': 'A test output.',
          'schema': renderRootSchema([StringProperty('summary')], SchemaDialect.openaiStrict),
          'strict': true,
        },
      });

      expect(result.json, {'summary': 'ok'});
      expect(result.usage.inputTokens, 30);
      expect(result.usage.outputTokens, 9);
      expect(result.providerId, 'openai');
    });

    test('reasoning effort is sent when set', () async {
      late http.Request captured;
      final provider = OpenAiResponsesProvider(
        apiKey: 'sk-o',
        httpClient: MockClient((req) async {
          captured = req;
          return _json({
            'output': [
              {
                'content': [
                  {
                    'type': 'output_text',
                    'json': {'summary': 'ok'},
                  },
                ],
              },
            ],
          });
        }),
      );
      final result = await provider.execute(_request(reasoningEffort: 'high'));
      expect(_bodyOf(captured)['reasoning'], {'effort': 'high'});
      expect(result.json, {'summary': 'ok'});
    });
  });

  group('OpenAiCompatibleProvider', () {
    test('non-streaming request shape, tolerant extraction and usage', () async {
      late http.Request captured;
      final provider = OpenAiCompatibleProvider(
        providerId: 'lyceum',
        apiKey: 'ly-key',
        baseUrl: 'https://api.lyceum.technology/openai/v1/chat/completions/',
        streaming: false,
        httpClient: MockClient((req) async {
          captured = req;
          return _json({
            'model': 'moonshotai/kimi-k2.6',
            'choices': [
              {
                'message': {'role': 'assistant', 'content': 'Sure:\n```json\n{"summary":"ok"}\n```'},
                'finish_reason': 'stop',
              },
            ],
            'usage': {'prompt_tokens': 12, 'completion_tokens': 4},
          });
        }),
      );

      final result = await provider.execute(_request(model: 'moonshotai/kimi-k2.6'));

      expect(captured.url.toString(), 'https://api.lyceum.technology/openai/v1/chat/completions');
      expect(captured.headers['authorization'], 'Bearer ly-key');

      final body = _bodyOf(captured);
      expect(body['model'], 'moonshotai/kimi-k2.6');
      expect(body['max_tokens'], 65536);
      expect(body['temperature'], 0.2);
      expect(body['stream'], isFalse);
      final messages = body['messages'] as List;
      expect(messages[0], {'role': 'system', 'content': 'Be precise.'});
      expect((messages[1] as Map)['role'], 'user');
      expect((messages[1] as Map)['content'], [
        {'type': 'text', 'text': 'Do the thing.'},
        {'type': 'text', 'text': _fileBlock()},
        {'type': 'text', 'text': 'SECTION ONE'},
        {'type': 'text', 'text': 'Context image: logo'},
        {
          'type': 'image_url',
          'image_url': {'url': 'data:image/jpeg;base64,$_pngBase64'},
        },
      ]);
      expect(body['response_format'], {
        'type': 'json_schema',
        'json_schema': {
          'name': 'test_output',
          'description': 'A test output.',
          'schema': renderRootSchema([StringProperty('summary')], SchemaDialect.compat),
        },
      });

      expect(result.json, {'summary': 'ok'});
      expect(result.providerId, 'lyceum');
      expect(result.usage.inputTokens, 12);
      expect(result.usage.outputTokens, 4);
    });

    test('finish_reason length -> non-retryable OUTPUT_TRUNCATED', () async {
      final provider = OpenAiCompatibleProvider(
        providerId: 'lyceum',
        apiKey: 'k',
        baseUrl: 'https://example.test/v1',
        streaming: false,
        httpClient: MockClient((_) async => _json({
              'choices': [
                {
                  'message': {'content': '{"summary":"o'},
                  'finish_reason': 'length',
                },
              ],
            })),
      );
      await expectLater(
        provider.execute(_request()),
        throwsA(isA<ResponseParseException>()
            .having((e) => e.retryable, 'retryable', isFalse)
            .having((e) => e.detailsCode, 'detailsCode', 'OUTPUT_TRUNCATED')
            .having((e) => e.finishReason, 'finishReason', 'length')
            .having((e) => e.message, 'message', contains('JSON truncated'))),
      );
    });

    test('finish_reason length + empty content -> OUTPUT_TRUNCATED with finishReason and usage', () async {
      final provider = OpenAiCompatibleProvider(
        providerId: 'lyceum',
        apiKey: 'k',
        baseUrl: 'https://example.test/v1',
        streaming: false,
        httpClient: MockClient((_) async => _json({
              'choices': [
                {
                  'message': {'content': ''},
                  'finish_reason': 'length',
                },
              ],
              'usage': {'prompt_tokens': 900, 'completion_tokens': 65536},
            })),
      );
      await expectLater(
        provider.execute(_request()),
        throwsA(_truncated('length', outputTokens: 65536)
            .having((e) => e.usage?.inputTokens, 'usage.inputTokens', 900)),
      );
    });

    test('empty content with finish_reason stop stays retryable MISSING_STRUCTURED_JSON', () async {
      final provider = OpenAiCompatibleProvider(
        providerId: 'lyceum',
        apiKey: 'k',
        baseUrl: 'https://example.test/v1',
        streaming: false,
        httpClient: MockClient((_) async => _json({
              'choices': [
                {
                  'message': {'content': ''},
                  'finish_reason': 'stop',
                },
              ],
            })),
      );
      await expectLater(
        provider.execute(_request()),
        throwsA(isA<ResponseParseException>()
            .having((e) => e.retryable, 'retryable', isTrue)
            .having((e) => e.detailsCode, 'detailsCode', 'LYCEUM_MISSING_STRUCTURED_JSON')),
      );
    });

    test('streaming: two delta chunks + usage + [DONE]', () async {
      late http.Request captured;
      final sseBody = StringBuffer()
        ..write(': keep-alive\n\n')
        ..write(_sse({
          'id': 'c1',
          'model': 'moonshotai/kimi-k2.6',
          'choices': [
            {
              'index': 0,
              'delta': {'content': '{"summary":'},
            },
          ],
        }))
        ..write(_sse({
          'id': 'c1',
          'choices': [
            {
              'index': 0,
              'delta': {'content': '"ok"}'},
              'finish_reason': 'stop',
            },
          ],
        }))
        ..write(_sse({
          'id': 'c1',
          'choices': <Object>[],
          'usage': {'prompt_tokens': 50, 'completion_tokens': 6},
        }))
        ..write('data: [DONE]\n\n');

      final provider = OpenAiCompatibleProvider(
        providerId: 'lyceum',
        apiKey: 'k',
        baseUrl: 'https://example.test/v1',
        httpClient: MockClient((req) async {
          captured = req;
          return http.Response(sseBody.toString(), 200, headers: {'content-type': 'text/event-stream'});
        }),
      );

      final result = await provider.execute(_request(model: 'moonshotai/kimi-k2.6'));

      expect(captured.url.toString(), 'https://example.test/v1/chat/completions');
      expect(captured.headers['accept'], 'text/event-stream');
      final body = _bodyOf(captured);
      expect(body['stream'], isTrue);
      expect(body['stream_options'], {'include_usage': true});

      expect(result.json, {'summary': 'ok'});
      expect(result.usage.inputTokens, 50);
      expect(result.usage.outputTokens, 6);
      final raw = jsonDecode(result.rawResponse) as Map<String, dynamic>;
      expect(((raw['choices'] as List).first as Map)['finish_reason'], 'stop');
    });

    test('streaming: reasoning only, finish_reason length, empty content -> OUTPUT_TRUNCATED', () async {
      final sseBody = StringBuffer()
        ..write(_sse({
          'id': 'c2',
          'choices': [
            {
              'index': 0,
              'delta': {'reasoning_content': 'Let me think...'},
            },
          ],
        }))
        ..write(_sse({
          'id': 'c2',
          'choices': [
            {
              'index': 0,
              'delta': {'reasoning_content': ' still thinking'},
              'finish_reason': 'length',
            },
          ],
        }))
        ..write(_sse({
          'id': 'c2',
          'choices': <Object>[],
          'usage': {'prompt_tokens': 70, 'completion_tokens': 65536},
        }))
        ..write('data: [DONE]\n\n');

      final provider = OpenAiCompatibleProvider(
        providerId: 'lyceum',
        apiKey: 'k',
        baseUrl: 'https://example.test/v1',
        httpClient: MockClient(
          (_) async => http.Response(sseBody.toString(), 200, headers: {'content-type': 'text/event-stream'}),
        ),
      );

      await expectLater(provider.execute(_request()), throwsA(_truncated('length', outputTokens: 65536)));
    });

    test('streaming HTTP 429 -> RateLimitException', () async {
      final provider = OpenAiCompatibleProvider(
        providerId: 'lyceum',
        apiKey: 'k',
        baseUrl: 'https://example.test/v1',
        httpClient: MockClient((_) async => _json({'error': 'too many'}, status: 429)),
      );
      await expectLater(provider.execute(_request()), throwsA(isA<RateLimitException>()));
    });

    test('streaming repetition loop -> default watchdog aborts with retryable OUTPUT_DEGENERATE', () async {
      final provider = OpenAiCompatibleProvider(
        providerId: 'lyceum',
        apiKey: 'k',
        baseUrl: 'https://example.test/v1',
        httpClient: _sseClient(_loopSse()),
      );
      expect(provider.watchdog, isNull);
      await expectLater(provider.execute(_request()), throwsA(_degenerate()));
    });

    test('streaming repetition loop with StreamWatchdog.disabled() completes', () async {
      final provider = OpenAiCompatibleProvider(
        providerId: 'lyceum',
        apiKey: 'k',
        baseUrl: 'https://example.test/v1',
        httpClient: _sseClient(_loopSse()),
        watchdog: const StreamWatchdog.disabled(),
      );
      final result = await provider.execute(_request());
      expect(result.json['summary'], startsWith('loop loop '));
      expect((result.json['summary'] as String).length, 5 * 2000);
      expect(result.usage.outputTokens, 4000);
    });

    test('custom thresholds: minRepeats above what the window can hold does not abort', () async {
      final provider = OpenAiCompatibleProvider(
        providerId: 'lyceum',
        apiKey: 'k',
        baseUrl: 'https://example.test/v1',
        httpClient: _sseClient(_loopSse()),
        watchdog: const StreamWatchdog(minRepeats: 1000),
      );
      final result = await provider.execute(_request());
      expect(result.json['summary'], startsWith('loop loop '));
    });

    test('custom thresholds: a tighter watchdog aborts a short loop the default lets through', () async {
      final body = _loopSse(repeats: 60);

      final lenient = OpenAiCompatibleProvider(
        providerId: 'lyceum',
        apiKey: 'k',
        baseUrl: 'https://example.test/v1',
        httpClient: _sseClient(body),
      );
      final ok = await lenient.execute(_request());
      expect(ok.json['summary'], startsWith('loop '));

      final strict = OpenAiCompatibleProvider(
        providerId: 'lyceum',
        apiKey: 'k',
        baseUrl: 'https://example.test/v1',
        httpClient: _sseClient(body),
        watchdog: const StreamWatchdog(checkEveryChars: 100, windowChars: 200, minRepeats: 20),
      );
      await expectLater(strict.execute(_request()), throwsA(_degenerate()));
    });
  });

  group('createProvider', () {
    test('builds every known kind', () {
      expect(createProvider(id: 'x', kind: 'anthropic', apiKey: 'k'), isA<ClaudeProvider>());
      expect(createProvider(id: 'x', kind: 'gemini', apiKey: 'k'), isA<GeminiProvider>());
      expect(createProvider(id: 'x', kind: 'openai', apiKey: 'k'), isA<OpenAiResponsesProvider>());
      final compat = createProvider(
        id: 'lyceum',
        kind: 'openai_compatible',
        apiKey: 'k',
        baseUrl: 'https://example.test/v1',
        streaming: false,
      );
      expect(compat, isA<OpenAiCompatibleProvider>());
      expect(compat.id, 'lyceum');
      expect((compat as OpenAiCompatibleProvider).streaming, isFalse);
      expect(compat.watchdog, isNull);
    });

    test('unknown kind and missing compat baseUrl throw ArgumentError', () {
      expect(() => createProvider(id: 'x', kind: 'mistral', apiKey: 'k'), throwsArgumentError);
      expect(() => createProvider(id: 'x', kind: 'openai_compatible', apiKey: 'k'), throwsArgumentError);
    });

    test('default compat provider aborts a repetition loop with OUTPUT_DEGENERATE', () async {
      final provider = createProvider(
        id: 'lyceum',
        kind: 'openai_compatible',
        apiKey: 'k',
        baseUrl: 'https://example.test/v1',
        httpClient: _sseClient(_loopSse()),
      );
      await expectLater(provider.execute(_request()), throwsA(_degenerate()));
    });

    test('forwards the watchdog to the compat provider (disabled loop completes)', () async {
      final provider = createProvider(
        id: 'lyceum',
        kind: 'openai_compatible',
        apiKey: 'k',
        baseUrl: 'https://example.test/v1',
        httpClient: _sseClient(_loopSse()),
        watchdog: const StreamWatchdog.disabled(),
      );
      expect((provider as OpenAiCompatibleProvider).watchdog?.enabled, isFalse);
      final result = await provider.execute(_request());
      expect(result.json['summary'], startsWith('loop loop '));
    });

    test('forwards the watchdog to gemini and other kinds accept it cleanly', () {
      const wd = StreamWatchdog.disabled();
      expect(createProvider(id: 'x', kind: 'anthropic', apiKey: 'k', watchdog: wd), isA<ClaudeProvider>());
      final gem = createProvider(id: 'x', kind: 'gemini', apiKey: 'k', watchdog: wd);
      expect(gem, isA<GeminiProvider>());
      expect((gem as GeminiProvider).watchdog.enabled, isFalse);
      expect(createProvider(id: 'x', kind: 'openai', apiKey: 'k', watchdog: wd), isA<OpenAiResponsesProvider>());
    });
  });
}

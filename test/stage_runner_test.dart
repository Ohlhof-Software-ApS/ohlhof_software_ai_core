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

class _FlakyProvider implements StructuredProvider {
  int calls = 0;
  final int failures;
  final Object Function() error;
  StructuredRequest? lastRequest;

  _FlakyProvider({this.failures = 1, Object Function()? error}) : error = error ?? (() => RateLimitException('slow'));

  @override
  String get id => 'fake';

  @override
  Future<StructuredResult> execute(StructuredRequest r) async {
    calls++;
    lastRequest = r;
    if (calls <= failures) throw error();
    return StructuredResult(
      json: {'summary': 'ok'},
      usage: CallUsage(provider: 'fake', model: r.model, inputTokens: 1, outputTokens: 2, durationMs: 1),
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

class _RecordingSink extends CallLogSink {
  final started = <String>[];
  final retries = <int>[];
  final finished = <CallRecord>[];
  final failed = <(Object, int)>[];

  @override
  void onStarted(String stage, StageConfig c, Map<String, Object?> tags) => started.add(stage);

  @override
  void onRetry(String stage, int attempt, Object error, Duration wait, Map<String, Object?> tags) =>
      retries.add(attempt);

  @override
  void onFinished(CallRecord r) => finished.add(r);

  @override
  void onFailed(String stage, StageConfig? c, Object error, int attempts, Map<String, Object?> tags) =>
      failed.add((error, attempts));
}

Future<void> _fakeSleep(Duration d) => Future<void>.delayed(const Duration(milliseconds: 60));

void main() {
  test('retries once, sink sees onRetry + onFinished(attempts=2), duration includes sleep', () async {
    final provider = _FlakyProvider();
    final sink = _RecordingSink();
    final runner = StageRunner(
      resolver: _Resolver(const StageConfig(providerId: 'fake', model: 'm-1', maxTokens: 1000)),
      providers: {'fake': provider},
      sink: sink,
      sleep: _fakeSleep,
    );

    final result = await runner.execute(
      stage: 'implement',
      part: _Part(),
      input: 'do it',
      tags: const {'runId': 'r1'},
    );

    expect(result.json, {'summary': 'ok'});
    expect(provider.calls, 2);
    expect(provider.lastRequest!.model, 'm-1');
    expect(provider.lastRequest!.maxTokens, 1000);
    expect(sink.started, ['implement']);
    expect(sink.retries, [1]);
    expect(sink.finished, hasLength(1));
    expect(sink.finished.single.attempts, 2);
    expect(sink.finished.single.tags['runId'], 'r1');
    expect(sink.failed, isEmpty);
    expect(result.usage.durationMs, greaterThanOrEqualTo(60));
    expect(sink.finished.single.result.usage.durationMs, result.usage.durationMs);
  });

  test('unknown provider -> StateError naming stage and provider, onFailed fires', () async {
    final sink = _RecordingSink();
    final runner = StageRunner(
      resolver: _Resolver(const StageConfig(providerId: 'nope', model: 'm', maxTokens: 0)),
      providers: {'fake': _FlakyProvider(failures: 0)},
      sink: sink,
      sleep: _fakeSleep,
    );

    await expectLater(
      runner.execute(stage: 'review', part: _Part(), input: 'x'),
      throwsA(isA<StateError>().having((e) => e.message, 'message', allOf(contains('review'), contains('nope')))),
    );
    expect(sink.failed, hasLength(1));
    expect(sink.failed.single.$2, 0);
    expect(sink.finished, isEmpty);
  });

  test('non-retryable failure fails at once with attempts=1', () async {
    final sink = _RecordingSink();
    final runner = StageRunner(
      resolver: _Resolver(const StageConfig(providerId: 'fake', model: 'm')),
      providers: {'fake': _FlakyProvider(failures: 5, error: () => BadRequestException('bad'))},
      sink: sink,
      sleep: _fakeSleep,
    );

    await expectLater(runner.execute(stage: 'triage', part: _Part(), input: 'x'), throwsA(isA<BadRequestException>()));
    expect(sink.retries, isEmpty);
    expect(sink.failed.single.$2, 1);
  });

  test('a throwing sink never breaks the call', () async {
    final runner = StageRunner(
      resolver: _Resolver(const StageConfig(providerId: 'fake', model: 'm')),
      providers: {'fake': _FlakyProvider(failures: 0)},
      sink: _ThrowingSink(),
    );
    final result = await runner.execute(stage: 'report', part: _Part(), input: 'x');
    expect(result.json['summary'], 'ok');
  });
}

class _ThrowingSink extends CallLogSink {
  @override
  void onStarted(String stage, StageConfig c, Map<String, Object?> tags) => throw StateError('boom');

  @override
  void onFinished(CallRecord r) => throw StateError('boom');
}

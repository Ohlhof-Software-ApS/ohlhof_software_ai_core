import '../call/context_image.dart';
import '../call/structured_call.dart';
import '../providers/structured_provider.dart';
import '../retry/structured_call_retry.dart';
import 'stage_config.dart';

/// The single entry point for structured stage work: resolves the stage's
/// config fresh per call, dispatches to the matching provider through the
/// proven retry semantics and reports to the [CallLogSink].
///
/// Providers stay dumb single-attempt executors; retries, backoff, routing
/// and logging live here.
class StageRunner {
  /// Resolves stage name -> provider/model/maxTokens.
  final StageConfigResolver resolver;

  /// Registered providers keyed by provider id.
  final Map<String, StructuredProvider> providers;

  /// The call-log observer.
  final CallLogSink sink;

  /// Maximum provider attempts per call.
  final int attempts;

  /// Waits between attempts.
  final List<Duration> backoffs;

  final Future<void> Function(Duration)? _sleep;

  /// Creates a stage runner. [_sleep] replaces Future.delayed (tests).
  StageRunner({
    required this.resolver,
    required Map<String, StructuredProvider> providers,
    CallLogSink? sink,
    this.attempts = 3,
    this.backoffs = StructuredCallRetry.defaultBackoffs,
    this._sleep,
  }) : providers = Map.unmodifiable(providers),
       sink = sink ?? const NoOpCallLogSink();

  /// Runs [part] for [stage] and returns the result; the returned
  /// usage.durationMs is the total wall time including backoffs.
  ///
  /// The resolved config's extraBody travels into the request unchanged.
  /// An unknown provider id is a StateError naming stage and provider. On
  /// failure the sink sees onFailed and the error is rethrown.
  Future<StructuredResult> execute({
    required String stage,
    required StructuredCallPart part,
    required String input,
    List<ContextImage> images = const [],
    List<FileAttachment> files = const [],
    List<String> contextSections = const [],
    String? reasoningEffort,
    Map<String, Object?> tags = const {},
  }) async {
    final total = Stopwatch()..start();
    StageConfig? config;
    var tries = 0;

    try {
      config = await resolver.resolve(stage);
      final resolved = config;
      final provider = providers[resolved.providerId];
      if (provider == null) {
        final known = providers.keys.toList()..sort();
        throw StateError(
          'Stage "$stage" is configured for provider "${resolved.providerId}", but no provider is '
          'registered under that id (registered: ${known.isEmpty ? '(none)' : known.join(', ')}). '
          'Is the provider API key set?',
        );
      }

      _notify(() => sink.onStarted(stage, resolved, tags));

      final request = StructuredRequest(
        part: part,
        input: input,
        model: resolved.model,
        maxTokens: resolved.maxTokens,
        images: images,
        files: files,
        contextSections: contextSections,
        reasoningEffort: reasoningEffort ?? resolved.thinkingLevel,
        extraBody: resolved.extraBody,
      );

      final result = await StructuredCallRetry.run<StructuredResult>(
        () {
          tries++;
          return provider.execute(request);
        },
        attempts: attempts,
        backoffs: backoffs,
        onRetry: (attempt, error, wait) => _notify(() => sink.onRetry(stage, attempt, error, wait, tags)),
        sleep: _sleep,
      );
      total.stop();

      final finalResult = StructuredResult(
        json: result.json,
        usage: result.usage.copyWith(durationMs: total.elapsedMilliseconds),
        rawResponse: result.rawResponse,
        providerId: result.providerId,
      );

      final record = CallRecord(
        stage: stage,
        config: resolved,
        request: request,
        result: finalResult,
        attempts: tries,
        tags: tags,
      );
      _notify(() => sink.onFinished(record));
      return finalResult;
    } catch (error) {
      final failedConfig = config;
      _notify(() => sink.onFailed(stage, failedConfig, error, tries, tags));
      rethrow;
    }
  }

  void _notify(void Function() call) {
    try {
      call();
    } catch (_) {
      // Logging must never break a call.
    }
  }
}

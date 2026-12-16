import '../call/structured_call.dart';

/// The provider/model/budget a stage runs on, resolved fresh per call.
class StageConfig {
  /// Id of the provider that executes the stage (key of StageRunner.providers).
  final String providerId;

  /// Provider model id.
  final String model;

  /// Output token budget; 0 = provider default.
  final int maxTokens;

  /// Optional provider thinking/reasoning level (e.g. Gemini 4 `low|medium|high|xhigh`).
  final String? thinkingLevel;

  /// Extra provider request parameters (e.g. `reasoning_effort`, `temperature`,
  /// penalties) merged into the payload by providers that support it; null = none.
  ///
  /// Reserved payload keys are never overridden; see StructuredRequest.extraBody.
  final Map<String, Object?>? extraBody;

  /// Creates a stage config.
  const StageConfig({
    required this.providerId,
    required this.model,
    this.maxTokens = 0,
    this.thinkingLevel,
    this.extraBody,
  });

  /// JSON representation (for logs and call records); optional fields only appear when set.
  Map<String, dynamic> toJson() {
    final extra = extraBody;
    final thinking = thinkingLevel?.trim();
    return {
      'providerId': providerId,
      'model': model,
      'maxTokens': maxTokens,
      if (thinking != null && thinking.isNotEmpty) 'thinkingLevel': thinking,
      if (extra != null && extra.isNotEmpty) 'extraBody': Map<String, Object?>.from(extra),
    };
  }

  @override
  String toString() {
    final extra = extraBody;
    final thinking = thinkingLevel?.trim();
    final buf = StringBuffer('StageConfig($providerId/$model, maxTokens=$maxTokens');
    if (thinking != null && thinking.isNotEmpty) buf.write(', thinkingLevel=$thinking');
    if (extra != null && extra.isNotEmpty) buf.write(', extraBody=${extra.keys.join(',')}');
    buf.write(')');
    return buf.toString();
  }
}

/// Resolves the [StageConfig] of a stage name (DB row, YAML file, constant).
abstract class StageConfigResolver {
  /// The config for [stage]; implementations throw when the stage is unknown.
  Future<StageConfig> resolve(String stage);
}

/// Everything known about one successful stage call, handed to the sink.
class CallRecord {
  /// The stage name.
  final String stage;

  /// The config the call ran on.
  final StageConfig config;

  /// The request as sent to the provider.
  final StructuredRequest request;

  /// The result (usage.durationMs is the total incl. backoffs).
  final StructuredResult result;

  /// Number of provider attempts (1 = no retry).
  final int attempts;

  /// Caller-provided tags (run id, WP index, prototype id, ...).
  final Map<String, Object?> tags;

  /// Creates a call record.
  const CallRecord({
    required this.stage,
    required this.config,
    required this.request,
    required this.result,
    required this.attempts,
    this.tags = const {},
  });
}

/// Observer seam for stage calls (cost log, events.jsonl, ai_call_log).
///
/// All hooks except [onFinished] default to no-ops. Sinks must never throw;
/// the StageRunner swallows sink errors anyway so logging can never break a
/// call.
abstract class CallLogSink {
  /// Const constructor for subclasses.
  const CallLogSink();

  /// Fires after the config was resolved, before the first attempt.
  void onStarted(String stage, StageConfig c, Map<String, Object?> tags) {}

  /// Fires before each backoff wait of a retryable failure.
  void onRetry(String stage, int attempt, Object error, Duration wait, Map<String, Object?> tags) {}

  /// Fires once when the call succeeded.
  void onFinished(CallRecord r);

  /// Fires once when the call finally failed ([c] is null when resolving failed).
  void onFailed(String stage, StageConfig? c, Object error, int attempts, Map<String, Object?> tags) {}
}

/// A sink that records nothing.
class NoOpCallLogSink extends CallLogSink {
  /// Creates a no-op sink.
  const NoOpCallLogSink();

  @override
  void onFinished(CallRecord r) {}
}

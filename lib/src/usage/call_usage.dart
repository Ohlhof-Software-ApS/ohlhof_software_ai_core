/// Token/duration accounting for one structured AI call. Field names match
/// the draft API's AiCallUsage so its call log keeps working after a rename.
class CallUsage {
  /// Provider key (gemini, claude, openai, ...).
  final String provider;

  /// Model id the call ran on.
  final String model;

  /// Prompt/input tokens (on Gemini, includes [cachedTokens]).
  final int inputTokens;

  /// Visible output tokens (Gemini: candidatesTokenCount only).
  final int outputTokens;

  /// Reasoning/thinking tokens, billed as output.
  final int thoughtsTokens;

  /// Cached input tokens billed at the discounted cache rate (subset of [inputTokens]).
  final int cachedTokens;

  /// Wall time of the call in milliseconds.
  final int durationMs;

  /// Creates a usage record.
  const CallUsage({
    required this.provider,
    required this.model,
    required this.inputTokens,
    required this.outputTokens,
    this.thoughtsTokens = 0,
    this.cachedTokens = 0,
    required this.durationMs,
  });

  /// Output tokens that are billed: visible output plus thoughts.
  int get billableOutputTokens => outputTokens + thoughtsTokens;

  /// Non-cached input tokens billed at the standard input rate.
  int get nonCachedInputTokens => (inputTokens - cachedTokens).clamp(0, inputTokens);

  /// Returns a combined usage record summing token counts and duration with [other].
  CallUsage add(CallUsage other) => CallUsage(
        provider: provider,
        model: model,
        inputTokens: inputTokens + other.inputTokens,
        outputTokens: outputTokens + other.outputTokens,
        thoughtsTokens: thoughtsTokens + other.thoughtsTokens,
        cachedTokens: cachedTokens + other.cachedTokens,
        durationMs: durationMs + other.durationMs,
      );

  /// JSON representation.
  Map<String, dynamic> toJson() => {
        'provider': provider,
        'model': model,
        'inputTokens': inputTokens,
        'outputTokens': outputTokens,
        'thoughtsTokens': thoughtsTokens,
        'cachedTokens': cachedTokens,
        'durationMs': durationMs,
      };

  /// Returns a copy with the given fields replaced.
  CallUsage copyWith({
    String? provider,
    String? model,
    int? inputTokens,
    int? outputTokens,
    int? thoughtsTokens,
    int? cachedTokens,
    int? durationMs,
  }) {
    return CallUsage(
      provider: provider ?? this.provider,
      model: model ?? this.model,
      inputTokens: inputTokens ?? this.inputTokens,
      outputTokens: outputTokens ?? this.outputTokens,
      thoughtsTokens: thoughtsTokens ?? this.thoughtsTokens,
      cachedTokens: cachedTokens ?? this.cachedTokens,
      durationMs: durationMs ?? this.durationMs,
    );
  }
}

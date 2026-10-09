/// Token/duration accounting for one structured AI call. Field names match
/// the draft API's AiCallUsage so its call log keeps working after a rename.
class CallUsage {
  /// Provider key (gemini, claude, openai, ...).
  final String provider;

  /// Model id the call ran on.
  final String model;

  /// Prompt/input tokens.
  final int inputTokens;

  /// Visible output tokens (Gemini: candidatesTokenCount only).
  final int outputTokens;

  /// Reasoning/thinking tokens, billed as output.
  final int thoughtsTokens;

  /// Wall time of the call in milliseconds.
  final int durationMs;

  /// Creates a usage record.
  const CallUsage({
    required this.provider,
    required this.model,
    required this.inputTokens,
    required this.outputTokens,
    this.thoughtsTokens = 0,
    required this.durationMs,
  });

  /// Output tokens that are billed: visible output plus thoughts.
  int get billableOutputTokens => outputTokens + thoughtsTokens;

  /// JSON representation.
  Map<String, dynamic> toJson() => {
        'provider': provider,
        'model': model,
        'inputTokens': inputTokens,
        'outputTokens': outputTokens,
        'thoughtsTokens': thoughtsTokens,
        'durationMs': durationMs,
      };

  /// Returns a copy with the given fields replaced.
  CallUsage copyWith({
    String? provider,
    String? model,
    int? inputTokens,
    int? outputTokens,
    int? thoughtsTokens,
    int? durationMs,
  }) {
    return CallUsage(
      provider: provider ?? this.provider,
      model: model ?? this.model,
      inputTokens: inputTokens ?? this.inputTokens,
      outputTokens: outputTokens ?? this.outputTokens,
      thoughtsTokens: thoughtsTokens ?? this.thoughtsTokens,
      durationMs: durationMs ?? this.durationMs,
    );
  }
}

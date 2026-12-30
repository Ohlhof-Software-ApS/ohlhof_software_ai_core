import 'call_usage.dart';

/// $ per million tokens (and optional per-image prices) for one model or family prefix.
class TokenPrice {
  /// Input price per million tokens.
  final double inPerMTok;

  /// Output price per million tokens (includes thinking tokens).
  final double outPerMTok;

  /// Optional cached-input price per million tokens; null falls back to [inPerMTok].
  final double? cachedInPerMTok;

  /// Optional per-image USD price keyed by uppercase size (`'1K'`, `'2K'`, `'4K'`, `'8K'`).
  final Map<String, double> imagePerSize;

  /// Creates a model price entry.
  const TokenPrice(
    this.inPerMTok,
    this.outPerMTok, {
    this.cachedInPerMTok,
    this.imagePerSize = const {},
  });
}

/// Prefix-matched model price list (longest prefix wins, case-insensitive).
class PriceTable {
  /// Model prefix -> price.
  final Map<String, TokenPrice> prices;

  /// Creates a price table from [prices].
  PriceTable(Map<String, TokenPrice> prices) : prices = Map.unmodifiable(prices);

  /// The price of the longest key that [model] starts with, or null.
  TokenPrice? priceFor(String model) {
    final m = model.trim().toLowerCase();
    if (m.isEmpty) return null;
    String? bestKey;
    for (final key in prices.keys) {
      final k = key.toLowerCase();
      if (m.startsWith(k) && (bestKey == null || k.length > bestKey.length)) {
        bestKey = key;
      }
    }
    return bestKey == null ? null : prices[bestKey];
  }

  /// Estimated cost of [usage] in USD (output includes thoughts, cached input uses
  /// [TokenPrice.cachedInPerMTok] when set); null when the model or token counts are unknown.
  double? costUsd(CallUsage usage) {
    if (usage.inputTokens <= 0 && usage.billableOutputTokens <= 0) return null;
    final price = priceFor(usage.model);
    if (price == null) return null;
    final cachedRate = price.cachedInPerMTok;
    final inputCost = cachedRate != null && usage.cachedTokens > 0
        ? usage.nonCachedInputTokens / 1e6 * price.inPerMTok + usage.cachedTokens / 1e6 * cachedRate
        : usage.inputTokens / 1e6 * price.inPerMTok;
    return inputCost + usage.billableOutputTokens / 1e6 * price.outPerMTok;
  }

  /// Estimated USD cost of generating [count] images on [model] at [imageSize]; null when unknown.
  double? imageCostUsd(String model, {String imageSize = '1K', int count = 1}) {
    if (count <= 0) return null;
    final price = priceFor(model);
    if (price == null || price.imagePerSize.isEmpty) return null;
    final perImage = price.imagePerSize[imageSize.trim().toUpperCase()];
    if (perImage == null) return null;
    return perImage * count;
  }

  /// A new table with [overrides] added/replacing existing keys.
  PriceTable merge(Map<String, TokenPrice> overrides) => PriceTable({...prices, ...overrides});

  /// The built-in text, decision, and image prices.
  static PriceTable defaults() => PriceTable(const {
    // Gemini 4 (Helium replaces Hydrogen as default fast executor; Neon/Carbon/Argon for deep reasoning)
    'gemini-4-helium': TokenPrice(1.50, 7.50, cachedInPerMTok: 0.075),
    'gemini-helium': TokenPrice(1.50, 7.50, cachedInPerMTok: 0.075),
    'gemini-4-hydrogen': TokenPrice(1.50, 7.50, cachedInPerMTok: 0.075),
    'gemini-4-neon': TokenPrice(3.00, 15.00, cachedInPerMTok: 0.15),
    'gemini-4-carbon': TokenPrice(4.00, 20.00, cachedInPerMTok: 0.20),
    'gemini-4-argon': TokenPrice(4.00, 20.00, cachedInPerMTok: 0.20),
    // Gemini Decisions
    'gemini-decision-2': TokenPrice(0.10, 0.00),
    'gemini-decision-1': TokenPrice(0.10, 0.00),
    // Gemini Image (Nano Banana 3 & 2.1)
    'gemini-nano-banana-3': TokenPrice(
      0.0,
      0.0,
      imagePerSize: {'1K': 0.0336, '2K': 0.0504, '4K': 0.113, '8K': 0.34},
    ),
    'gemini-nano-banana-2.1': TokenPrice(
      0.0,
      0.0,
      imagePerSize: {'1K': 0.025, '2K': 0.04, '4K': 0.09},
    ),
    // Legacy Gemini 3 (kept for historical call logs)
    'gemini-3.8-flash': TokenPrice(0.75, 3.75),
    'gemini-3.5-flash-lite': TokenPrice(0.30, 2.50),
    'gemini-3.1-pro': TokenPrice(2.00, 12.00),
    'gemini': TokenPrice(1.50, 7.50, cachedInPerMTok: 0.075),
    // Anthropic
    'claude-fable-5-1': TokenPrice(10.00, 50.00),
    'claude-opus-5-5': TokenPrice(4.0, 20.0),
    'claude': TokenPrice(3.00, 15.00),
    // OpenAI
    'gpt-6-astra': TokenPrice(10.00, 50.00),
    'gpt': TokenPrice(2.00, 8.00),
    // Lyceum / open-weight models
    'deepseek/deepseek-v4-pro-0813': TokenPrice(2.0, 4.0),
    'deepseek/deepseek-v4-pro': TokenPrice(2.0, 4.0),
    'deepseek/deepseek-v4-flash-0731': TokenPrice(0.25, 0.30),
    'deepseek/deepseek-v4-flash': TokenPrice(0.15, 0.30),
    'deepseek/deepseek-v4.1-flash': TokenPrice(0.5, 1.5),
    'deepseek': TokenPrice(1.75, 3.50),
    'moonshotai/kimi-k3': TokenPrice(3.00, 15.00),
    'moonshotai/kimi-k2.7': TokenPrice(1.25, 4.50),
    'moonshotai/kimi-k2.6': TokenPrice(1.00, 4.00),
    'kimi': TokenPrice(1.00, 4.00),
    'z-ai/glm-5.3-flash': TokenPrice(0.20, 0.50),
    'z-ai/glm-5.3': TokenPrice(1.4, 4.40),
    'z-ai/glm-5.2': TokenPrice(1.50, 4.50),
    'glm': TokenPrice(1.50, 4.50),
    'qwen/qwen3.5': TokenPrice(0.40, 2.40),
    'qwen/qwen3.8-2.4t-a95b': TokenPrice(2.5, 6.0),
    'qwen': TokenPrice(0.40, 2.40),
    'minimax': TokenPrice(0.40, 2.00),
    'lyceum': TokenPrice(1.00, 3.00),
  });

  /// `<$0.01` below half a cent, else `$1.23`.
  static String formatUsd(double v) {
    if (v < 0.005) return '<\$0.01';
    return '\$${v.toStringAsFixed(2)}';
  }
}

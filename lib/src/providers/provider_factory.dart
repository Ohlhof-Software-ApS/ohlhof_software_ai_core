import 'package:http/http.dart' as http;

import 'chat_completions_stream.dart';
import 'claude_provider.dart';
import 'gemini_provider.dart';
import 'openai_compatible_provider.dart';
import 'openai_responses_provider.dart';
import 'structured_provider.dart';

/// The provider kinds [createProvider] knows.
const List<String> kProviderKinds = ['anthropic', 'gemini', 'openai', 'openai_compatible'];

/// Builds the provider for a configured [kind]
/// (anthropic | gemini | openai | openai_compatible).
///
/// [id] names the provider for openai_compatible (the others keep their fixed
/// ids claude/gemini/openai). openai_compatible requires [baseUrl].
/// [watchdog] configures the stream repetition watchdog for streaming
/// providers (`gemini` and `openai_compatible`; null = the default
/// `StreamWatchdog()`, `StreamWatchdog.disabled()` switches it off).
/// Unknown kinds throw ArgumentError.
StructuredProvider createProvider({
  required String id,
  required String kind,
  required String apiKey,
  String? baseUrl,
  bool streaming = true,
  http.Client? httpClient,
  Duration? timeout,
  StreamWatchdog? watchdog,
}) {
  switch (kind.trim().toLowerCase()) {
    case 'anthropic':
      return ClaudeProvider(apiKey: apiKey, httpClient: httpClient, baseUrl: baseUrl, timeout: timeout);
    case 'gemini':
      return GeminiProvider(
        apiKey: apiKey,
        httpClient: httpClient,
        baseUrl: baseUrl,
        timeout: timeout,
        watchdog: watchdog,
      );
    case 'openai':
      return OpenAiResponsesProvider(apiKey: apiKey, httpClient: httpClient, baseUrl: baseUrl, timeout: timeout);
    case 'openai_compatible':
      final base = (baseUrl ?? '').trim();
      if (base.isEmpty) {
        throw ArgumentError.value(baseUrl, 'baseUrl', 'is required for openai_compatible provider "$id"');
      }
      return OpenAiCompatibleProvider(
        providerId: id,
        apiKey: apiKey,
        baseUrl: base,
        httpClient: httpClient,
        timeout: timeout,
        streaming: streaming,
        watchdog: watchdog,
      );
    default:
      throw ArgumentError.value(kind, 'kind', 'unknown provider kind (expected one of ${kProviderKinds.join(', ')})');
  }
}

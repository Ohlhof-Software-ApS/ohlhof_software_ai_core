import 'dart:async';

import '../failures/ai_exceptions.dart';

/// The proven retry semantics of the API executors and Shaper: 3 attempts,
/// 5 s / 30 s backoff, retry ONLY failures flagged retryable (429, 5xx, 408,
/// network, parse) or a TimeoutException. 400/401 fail at once.
class StructuredCallRetry {
  StructuredCallRetry._();

  /// Default waits between attempts.
  static const List<Duration> defaultBackoffs = [Duration(seconds: 5), Duration(seconds: 30)];

  /// Runs [call] up to [attempts] times. [onRetry] fires before each wait;
  /// [sleep] replaces Future.delayed (tests inject a fake). The last error
  /// is rethrown.
  static Future<T> run<T>(
    Future<T> Function() call, {
    int attempts = 3,
    List<Duration> backoffs = defaultBackoffs,
    void Function(int attempt, Object error, Duration wait)? onRetry,
    Future<void> Function(Duration)? sleep,
  }) async {
    final doSleep = sleep ?? _defaultSleep;
    Object? last;
    for (var attempt = 1; attempt <= attempts; attempt++) {
      try {
        return await call();
      } catch (e) {
        last = e;
        final retryable = e is AiApiException ? e.retryable : (e is TimeoutException);
        if (!retryable || attempt == attempts) rethrow;
        final wait = backoffs.isEmpty ? Duration.zero : backoffs[(attempt - 1).clamp(0, backoffs.length - 1)];
        onRetry?.call(attempt, e, wait);
        await doSleep(wait);
      }
    }
    throw last ?? StateError('retry loop ended without result');
  }

  static Future<void> _defaultSleep(Duration d) => Future<void>.delayed(d);
}

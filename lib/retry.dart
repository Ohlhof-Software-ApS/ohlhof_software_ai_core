/// Retry orchestration for structured calls (3 attempts, 5 s / 30 s backoff,
/// retryable failures only).
library;

export 'src/retry/structured_call_retry.dart';

## 0.1.6

- update/add prices for deepseek-v4-flash-0731 and deepseek/deepseek-v4-pro-0813,

## 0.1.5
- Output cap hits with empty or unparsable output are reported as `OUTPUT_TRUNCATED` (retryable false) with `finishReason` and `usage` for openai-compatible, Claude and Gemini providers.
- Stream watchdog aborts repetition loops early as `OUTPUT_DEGENERATE` (retryable); thresholds configurable via the provider and `createProvider`, disable-able.
- `extraBody` on `StageConfig` passes extra provider parameters to openai-compatible providers; reserved keys are protected and an absent value leaves the payload unchanged.

## 0.1.4

- hygiene

## 0.1.3

- hygiene

## 0.1.2

- update price table

## 0.1.1

- Shellrunner drain fix

## 0.1.0

- First tagged release of the shared AI core.
- Schema: `JsonProperty` family with per-provider `SchemaDialect` rendering (gemini, claude, openaiStrict, compat).
- Call model: `StructuredCallPart`, `StructuredRequest`, `StructuredResult`, `FileAttachment`, `ContextImage`.
- Typed failures (`AiApiException` family) and `StructuredCallRetry` (3 attempts, 5 s / 30 s backoff).
- Usage: `CallUsage` (Gemini thoughts tracked separately) and prefix-matched `PriceTable`.
- Providers ported 1:1 from working code: Claude, Gemini, OpenAI Responses, OpenAI-compatible (incl. SSE streaming), plus `createProvider`.
- Routing: `StageRunner` with `StageConfigResolver` and `CallLogSink` seams.
- Workspace: fail-closed `ScopedPathGuard`, `ShellRunner` with explicit environment, timeout, cancel and `killProcessTree` (no setsid), file-marker snapshot format, image mime sniffing.

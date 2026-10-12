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

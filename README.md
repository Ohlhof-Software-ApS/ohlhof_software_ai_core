# ohlhof_software_ai_core

**Shared, provider-agnostic structured AI core (pure Dart, single runtime dependency `http`, 123 passing unit tests).**

Zero Flutter, zero UI, zero database dependencies (enforced by `test/no_flutter_no_postgres_test.dart`). Used in production by Ohlhof Software's live backend API and by **Gantry** (our Gen-2 contract-driven AI build engine); originally extracted and hardened from **`ai_project_shaper`** (Gen 1).

Key production primitives included:
- **4 structured LLM providers** (`ClaudeProvider`, `GeminiProvider` with incremental SSE `streamText` + thought-filtering + `CONTINUATION` loop, `OpenAiResponsesProvider`, and `OpenAiCompatibleProvider` for EU-hosted open-weight APIs such as Lyceum: DeepSeek, Kimi, Qwen, GLM)
- **4-dialect JSON Schema compiler** (`gemini`, `claude`, `openaiStrict`, `compat`)
- **O(n) KMP `StreamWatchdog`** detecting degenerate token-repetition spirals on both content and reasoning streams
- **Workspace safety**: fail-closed `ScopedPathGuard` (blocks path traversal, symlinks, out-of-scope writes, protected manifests) and `ShellRunner` (does **not** inherit parent env/secrets by default + recursive `killProcessTree`)

This README doubles as the binding contract for both human engineers and coding agents working against `ai_core`.

## What it does

- **Structured calls**: a `StructuredCallPart` (instructions + output schema) plus a `StructuredRequest` goes to a `StructuredProvider`, which performs exactly ONE HTTP attempt and returns a decoded JSON object (`StructuredResult`) with `CallUsage`.
- **Typed failures**: every provider error is an `AiApiException` subclass carrying `retryable`, `phase`, `detailsCode`.
- **Retry**: `StructuredCallRetry` - 3 attempts, 5 s / 30 s backoff, only retryable failures (429, 5xx, 408, network, parse) or `TimeoutException`.
- **Routing**: `StageRunner` resolves a stage name to provider/model/maxTokens via a `StageConfigResolver` (DB row, YAML, constant), runs the provider through the retry, and reports to a `CallLogSink`. The returned `usage.durationMs` is the total wall time including backoffs.
- **Usage**: `CallUsage` (Gemini thoughts tracked separately in `thoughtsTokens`) and a prefix-matched `PriceTable`.
- **Workspace safety**: `ScopedPathGuard` (fail-closed write gate for AI output paths) and `ShellRunner` (explicit environment, timeout, cancel, process-tree kill via `killProcessTree`).

## Narrow libraries

Import the narrow library you need; the barrel `package:ohlhof_software_ai_core/ohlhof_software_ai_core.dart` exports all of them. Consumers that own clashing names (the draft API has its own `ShellRunner`) must use narrow imports.

| Library | Contents |
|---|---|
| `schema.dart` | `JsonProperty` family (`StringProperty`, `NumberProperty`, `BooleanProperty`, `ArrayProperty`, `ObjectProperty`), `JsonPropertyType`, `SchemaDialect`, `renderRootSchema` |
| `call.dart` | `StructuredCallPart`, `StructuredRequest`, `StructuredResult`, `FileAttachment`, `ContextImage` |
| `failures.dart` | `AiApiException`, `UnauthorizedException`, `RateLimitException`, `BadRequestException`, `NetworkException`, `ResponseParseException`, `UnexpectedResponseException`, `AiFailureCategory` |
| `retry.dart` | `StructuredCallRetry` |
| `usage.dart` | `CallUsage`, `PriceTable`, `TokenPrice` |
| `providers.dart` | `ClaudeProvider`, `GeminiProvider`, `OpenAiResponsesProvider`, `OpenAiCompatibleProvider`, `ChatCompletionsStream`, `createProvider`, HTTP error mapping |
| `routing.dart` | `StageConfig`, `StageConfigResolver`, `CallRecord`, `CallLogSink`, `NoOpCallLogSink`, `StageRunner` |
| `workspace.dart` | `FileMarkerAssembler`, `sniffImageMimeType`, `ScopedPathGuard`, `PathDecision`, `ShellRunner`, `ShellResult`, `CancelSignal`, `killProcessTree` |

## The wire-format rule

**Provider payloads are ported 1:1 from proven, working code (Shaper datasources, API executors). Verify against that code, never against model memory.** AI training data about provider APIs is frequently outdated; "modernizing" a payload from memory has broken production before. Every provider file names its port source. If a provider changes its API, change it here deliberately, with a test, after checking the working reference.

| Provider | `createProvider` kind | Endpoint | Structured output |
|---|---|---|---|
| `ClaudeProvider` (id `claude`) | `anthropic` | `POST {base}/messages`, `x-api-key`, `anthropic-version: 2023-06-01` | `output_config.format` json_schema; image `media_type` is always sniffed |
| `GeminiProvider` (id `gemini`) | `gemini` | `POST {base}/models/{model}:generateContent`, `x-goog-api-key` | `responseMimeType` + `responseJsonSchema`; fence stripping |
| `OpenAiResponsesProvider` (id `openai`) | `openai` | `POST /v1/responses`, Bearer | strict json_schema `text.format`; no tools; reasoning only when requested |
| `OpenAiCompatibleProvider` (configured id) | `openai_compatible` | `POST {base}/chat/completions`, Bearer, optional SSE | `response_format` json_schema; tolerant JSON extraction |

## Schema dialects

| Dialect | Used by | Type names | `additionalProperties: false` | `minimum`/`maximum` |
|---|---|---|---|---|
| `gemini` | Gemini | UPPERCASE | no | no |
| `claude` | Claude | lowercase | yes | no |
| `openaiStrict` | OpenAI Responses | lowercase | yes | yes |
| `compat` | OpenAI-compatible (Lyceum, Kimi, ...) | lowercase | yes | no |

Root schemas always list every property as required. `toJson(isGemini:)` keeps the draft API's old helper signature.

## Routing in one example

```dart
final runner = StageRunner(
  resolver: myResolver, // StageConfigResolver
  providers: {'claude': ClaudeProvider(apiKey: key)},
  sink: myCallLog, // CallLogSink; must never throw (errors are swallowed anyway)
);
final result = await runner.execute(stage: 'implement', part: myPart, input: prompt, tags: {'runId': id});
```

An unknown provider id is a `StateError` naming stage and provider. Failures call `sink.onFailed` and are rethrown unchanged (a final `AiApiException` stays an `AiApiException`; consumers that need the old `StateError` shape convert it themselves).

## Workspace safety

- `ScopedPathGuard.inspect(rawPath)` blocks URLs, `~`, NUL, `.`/`..`/empty segments, repeated slashes, unsupported characters, absolute paths outside the root, nested scopes, paths outside the write scopes, dot-named files, `readOnlyFileNames` (manifests like `pubspec.yaml`) and extensions outside `allowedExtensions`. No fallback, no rerouting. `write` refuses anything `inspect` blocks.
- `ShellRunner.run` uses `/bin/sh -c`; `runProcess` runs without a shell. The parent environment is NOT inherited unless `includeParentEnvironment: true`. Output is interleaved stdout+stderr, ANSI stripped, CRLF normalized; collection is best-effort with a 3 s drain timeout. Timeout/cancel return exit code -1 and kill the whole process tree.
- `killProcessTree(pid)` collects descendants recursively with `pgrep -P`, sends SIGTERM deepest-first then to the root, and SIGKILL to survivors after a 5 s grace. Works on Linux and macOS; no `setsid`, no FFI. The Gantry server supervisor uses it for run processes it spawned.
- Never write API keys, tokens or passwords into logs or results.

## How consumers depend on it

Git dependency pinned to a tag on `main` - never a path dependency in a committed `pubspec.yaml`:

```yaml
dependencies:
  ohlhof_software_ai_core:
    git:
      url: https://github.com/Ohlhof-Software-ApS/ohlhof_software_ai_core.git
      ref: v0.1.0
```

For local development next to a checkout, add a gitignored `pubspec_overrides.yaml` in the consumer:

```yaml
dependency_overrides:
  ohlhof_software_ai_core:
    path: ../ohlhof_software_ai_core
```

The draft API keeps its class names (`JsonProperty`, `ContextImage`, ...) because core uses the same names; it imports narrow libraries to avoid its own `ShellRunner` clashing.

## Quality gate

```
fvm dart analyze --fatal-infos && fvm dart test
```

Every public symbol carries a one-line `///` doc comment. `test/no_flutter_no_postgres_test.dart` keeps `lib/` free of Flutter, `dart:ui` and Postgres.

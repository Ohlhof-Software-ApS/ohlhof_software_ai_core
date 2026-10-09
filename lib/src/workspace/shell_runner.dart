import 'dart:async';
import 'dart:convert';
import 'dart:io';

final RegExp _ansi = RegExp(r'\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\))');

String _clean(String raw) => raw.replaceAll(_ansi, '').replaceAll('\r\n', '\n').replaceAll('\r', '\n');

/// Cooperative cancellation for a running [ShellRunner] command.
class CancelSignal {
  final Completer<void> _completer = Completer<void>();

  /// True once [cancel] was called.
  bool get isCancelled => _completer.isCompleted;

  /// Completes when [cancel] is called.
  Future<void> get whenCancelled => _completer.future;

  /// Requests cancellation (idempotent).
  void cancel() {
    if (!_completer.isCompleted) _completer.complete();
  }
}

/// The outcome of one command. Failures are data, never exceptions.
class ShellResult {
  /// Process exit code; -1 on timeout, cancel or start failure.
  final int exitCode;

  /// stdout+stderr interleaved as received, ANSI stripped, CRLF normalized.
  final String output;

  /// True when the command exceeded its timeout and was killed.
  final bool timedOut;

  /// True when the command was cancelled and killed.
  final bool cancelled;

  /// Wall time in milliseconds.
  final int durationMs;

  /// Creates a result.
  const ShellResult({
    required this.exitCode,
    required this.output,
    required this.timedOut,
    required this.cancelled,
    required this.durationMs,
  });

  /// True for exit code 0.
  bool get isSuccess => exitCode == 0;

  /// The last [lines] lines / [chars] chars of [output], trimmed.
  String tail({int lines = 120, int chars = 12000}) {
    final all = output.split('\n');
    final start = all.length > lines ? all.length - lines : 0;
    var t = all.sublist(start).join('\n').trim();
    if (t.length > chars) t = t.substring(t.length - chars);
    return t;
  }
}

enum _Stop { exited, timeout, cancel }

/// Runs commands with an explicit environment, a timeout and cancellation;
/// on timeout/cancel the whole process TREE is killed (see [killProcessTree]).
///
/// The parent environment is NOT inherited unless asked, so API keys of the
/// runner never leak into child processes by accident.
class ShellRunner {
  /// Default per-command timeout.
  static const Duration defaultTimeout = Duration(minutes: 20);

  /// Grace between SIGTERM and SIGKILL.
  final Duration killGrace;

  /// Upper bound for collecting remaining output after the process ended
  /// (only reached when a surviving grandchild holds the pipes open).
  final Duration drainTimeout;

  /// Creates a runner.
  const ShellRunner({
    this.killGrace = const Duration(seconds: 5),
    this.drainTimeout = const Duration(seconds: 3),
  });

  /// Runs [command] through `/bin/sh -c` in [workingDirectory].
  Future<ShellResult> run(
    String command, {
    required String workingDirectory,
    Map<String, String> environment = const {},
    bool includeParentEnvironment = false,
    Duration timeout = defaultTimeout,
    CancelSignal? cancel,
    void Function(String chunk)? onOutput,
  }) {
    return _execute(
      '/bin/sh',
      ['-c', command],
      label: '`$command`',
      workingDirectory: workingDirectory,
      environment: environment,
      includeParentEnvironment: includeParentEnvironment,
      timeout: timeout,
      cancel: cancel,
      onOutput: onOutput,
    );
  }

  /// Runs [executable] with [args] directly, without a shell.
  Future<ShellResult> runProcess(
    String executable,
    List<String> args, {
    required String workingDirectory,
    Map<String, String> environment = const {},
    bool includeParentEnvironment = false,
    Duration timeout = defaultTimeout,
    CancelSignal? cancel,
    void Function(String chunk)? onOutput,
  }) {
    return _execute(
      executable,
      args,
      label: '`${[executable, ...args].join(' ')}`',
      workingDirectory: workingDirectory,
      environment: environment,
      includeParentEnvironment: includeParentEnvironment,
      timeout: timeout,
      cancel: cancel,
      onOutput: onOutput,
    );
  }

  Future<ShellResult> _execute(
    String executable,
    List<String> args, {
    required String label,
    required String workingDirectory,
    required Map<String, String> environment,
    required bool includeParentEnvironment,
    required Duration timeout,
    required CancelSignal? cancel,
    required void Function(String chunk)? onOutput,
  }) async {
    final sw = Stopwatch()..start();

    if (cancel != null && cancel.isCancelled) {
      return ShellResult(
        exitCode: -1,
        output: '[shell] $label was cancelled before it started.',
        timedOut: false,
        cancelled: true,
        durationMs: 0,
      );
    }

    Process process;
    try {
      process = await Process.start(
        executable,
        args,
        workingDirectory: workingDirectory,
        environment: environment,
        includeParentEnvironment: includeParentEnvironment,
      );
    } catch (e) {
      sw.stop();
      return ShellResult(
        exitCode: -1,
        output: '[shell] failed to start $label in $workingDirectory: $e',
        timedOut: false,
        cancelled: false,
        durationMs: sw.elapsedMilliseconds,
      );
    }

    final buf = StringBuffer();
    void take(String chunk) {
      buf.write(chunk);
      if (onOutput != null) {
        try {
          onOutput(chunk);
        } catch (_) {
          // A listener must never break the run.
        }
      }
    }

    // The done signals are captured AT LISTEN TIME. Calling asFuture() on the
    // subscription after the process exited races the done event: when the
    // stream already finished, the late handler never fires and every call
    // waited the full drainTimeout.
    final outDone = Completer<void>();
    final errDone = Completer<void>();
    void markDone(Completer<void> c) {
      if (!c.isCompleted) c.complete();
    }

    const decoder = Utf8Decoder(allowMalformed: true);
    final outSub = process.stdout
        .transform(decoder)
        .listen(take, onError: (_) {}, onDone: () => markDone(outDone));
    final errSub = process.stderr
        .transform(decoder)
        .listen(take, onError: (_) {}, onDone: () => markDone(errDone));

    final stop = Completer<_Stop>();
    void finish(_Stop s) {
      if (!stop.isCompleted) stop.complete(s);
    }

    final timer = Timer(timeout, () => finish(_Stop.timeout));
    unawaited(process.exitCode.then((_) => finish(_Stop.exited)));
    if (cancel != null) {
      unawaited(cancel.whenCancelled.then((_) => finish(_Stop.cancel)));
    }

    final reason = await stop.future;
    timer.cancel();

    var exitCode = -1;
    if (reason == _Stop.exited) {
      exitCode = await process.exitCode;
    } else {
      await killProcessTree(process.pid, grace: killGrace);
      try {
        await process.exitCode.timeout(const Duration(seconds: 3));
      } catch (_) {
        // Reported below; the result is -1 either way.
      }
    }

    try {
      await Future.wait<void>([
        outDone.future,
        errDone.future,
      ]).timeout(drainTimeout, onTimeout: () => const <void>[]);
    } catch (_) {
      // Output collection is best-effort; the exit code is what counts.
    } finally {
      await outSub.cancel();
      await errSub.cancel();
    }
    sw.stop();

    var output = _clean(buf.toString());
    if (reason == _Stop.timeout) {
      final note = '[shell] $label timed out after ${timeout.inSeconds}s; the process tree was terminated.';
      output = output.trim().isEmpty ? note : '${output.trimRight()}\n$note';
    } else if (reason == _Stop.cancel) {
      final note = '[shell] $label was cancelled; the process tree was terminated.';
      output = output.trim().isEmpty ? note : '${output.trimRight()}\n$note';
    }

    return ShellResult(
      exitCode: exitCode,
      output: output,
      timedOut: reason == _Stop.timeout,
      cancelled: reason == _Stop.cancel,
      durationMs: sw.elapsedMilliseconds,
    );
  }
}

/// Kills [pid] and all its descendants: descendants are collected recursively
/// via `pgrep -P` (through /bin/sh), SIGTERM goes deepest-first, then to the
/// root; survivors of the [grace] period get SIGKILL. Works on Linux and
/// macOS without setsid or process groups. Never throws.
Future<void> killProcessTree(int pid, {Duration grace = const Duration(seconds: 5)}) async {
  final descendants = await _descendantsDeepestFirst(pid, <int>{}, 0);
  final targets = <int>[...descendants, pid];

  for (final p in targets) {
    _signal(p, ProcessSignal.sigterm);
  }

  final deadline = DateTime.now().add(grace);
  var survivors = await _aliveOf(targets);
  while (survivors.isNotEmpty && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    survivors = await _aliveOf(survivors);
  }
  if (survivors.isEmpty) return;

  final late = survivors.contains(pid) ? await _descendantsDeepestFirst(pid, <int>{}, 0) : const <int>[];
  final finalTargets = <int>{...late, ...survivors};
  for (final p in finalTargets) {
    _signal(p, ProcessSignal.sigkill);
  }
}

void _signal(int pid, ProcessSignal signal) {
  try {
    Process.killPid(pid, signal);
  } catch (_) {
    // Already gone.
  }
}

Future<List<int>> _descendantsDeepestFirst(int pid, Set<int> visited, int depth) async {
  if (depth > 64 || !visited.add(pid)) return const <int>[];
  final out = <int>[];
  for (final child in await _childrenOf(pid)) {
    if (visited.contains(child)) continue;
    out.addAll(await _descendantsDeepestFirst(child, visited, depth + 1));
    out.add(child);
  }
  return out;
}

Future<List<int>> _childrenOf(int pid) async {
  try {
    final result = await Process.run('/bin/sh', ['-c', 'pgrep -P $pid']);
    if (result.exitCode != 0) return const <int>[];
    return result.stdout.toString().split('\n').map((l) => int.tryParse(l.trim())).whereType<int>().toList();
  } catch (_) {
    return const <int>[];
  }
}

/// Pids of [pids] that still run; zombies count as dead.
Future<List<int>> _aliveOf(List<int> pids) async {
  final out = <int>[];
  for (final p in pids) {
    try {
      final result = await Process.run('/bin/sh', ['-c', 'ps -o stat= -p $p']);
      final stat = result.stdout.toString().trim();
      if (result.exitCode == 0 && stat.isNotEmpty && !stat.startsWith('Z')) out.add(p);
    } catch (_) {
      // Cannot tell — treat as dead rather than looping forever.
    }
  }
  return out;
}

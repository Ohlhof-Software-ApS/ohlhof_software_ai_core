@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:io';

import 'package:ohlhof_software_ai_core/workspace.dart';
import 'package:test/test.dart';

const _path = {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin'};

Future<List<int>> _children(int pid) async {
  final r = await Process.run('/bin/sh', ['-c', 'pgrep -P $pid']);
  return r.stdout.toString().split('\n').map((l) => int.tryParse(l.trim())).whereType<int>().toList();
}

Future<bool> _isAlive(int pid) async {
  final r = await Process.run('/bin/sh', ['-c', 'ps -o stat= -p $pid']);
  final stat = r.stdout.toString().trim();
  return r.exitCode == 0 && stat.isNotEmpty && !stat.startsWith('Z');
}

void main() {
  final cwd = Directory.systemTemp.path;
  const runner = ShellRunner();

  test('a fast command returns without waiting for the drain timeout', () async {
    final sw = Stopwatch()..start();
    final r = await runner.run('echo fast', workingDirectory: cwd, environment: _path);
    sw.stop();
    expect(r.output.trim(), 'fast');
    expect(
      sw.elapsed,
      lessThan(const Duration(seconds: 2)),
      reason: 'output drain must not stall after exit',
    );

    final sw2 = Stopwatch()..start();
    final p = await runner.runProcess(
      '/bin/echo',
      const ['direct'],
      workingDirectory: cwd,
      environment: _path,
    );
    sw2.stop();
    expect(p.output.trim(), 'direct');
    expect(sw2.elapsed, lessThan(const Duration(seconds: 2)));
  });

  test('exit code and interleaved output', () async {
    final r = await runner.run(
      'echo hello; echo oops 1>&2; exit 3',
      workingDirectory: cwd,
      environment: _path,
    );
    expect(r.exitCode, 3);
    expect(r.isSuccess, isFalse);
    expect(r.output, contains('hello'));
    expect(r.output, contains('oops'));
    expect(r.timedOut, isFalse);
    expect(r.cancelled, isFalse);
  });

  test('onOutput receives chunks, ANSI and CRLF are cleaned', () async {
    final chunks = <String>[];
    final r = await runner.run(
      r"printf '\033[31mred\033[0m\r\nnext\n'",
      workingDirectory: cwd,
      environment: _path,
      onOutput: chunks.add,
    );
    expect(r.exitCode, 0);
    expect(chunks.join(), contains('red'));
    expect(r.output, 'red\nnext\n');
  });

  test('environment is explicit; parent env only when asked', () async {
    final isolated = await runner.runProcess(
      '/usr/bin/env',
      const [],
      workingDirectory: cwd,
      environment: const {'GANTRY_TEST_VAR': 'x'},
    );
    final lines = isolated.output.split('\n').where((l) => l.trim().isNotEmpty).toList();
    expect(lines, contains('GANTRY_TEST_VAR=x'));
    expect(lines.any((l) => l.startsWith('PATH=')), isFalse);

    if (Platform.environment.containsKey('PATH')) {
      final inherited = await runner.runProcess(
        '/usr/bin/env',
        const [],
        workingDirectory: cwd,
        environment: const {'GANTRY_TEST_VAR': 'x'},
        includeParentEnvironment: true,
      );
      final all = inherited.output.split('\n');
      expect(all, contains('GANTRY_TEST_VAR=x'));
      expect(all.any((l) => l.startsWith('PATH=')), isTrue);
    }

    final shell = await runner.run(
      'echo "v=\$FOO"',
      workingDirectory: cwd,
      environment: const {'FOO': 'bar', ..._path},
    );
    expect(shell.output.trim(), 'v=bar');
  });

  test('timeout kills the process tree quickly', () async {
    final sw = Stopwatch()..start();
    final r = await runner.run(
      'sleep 30 & sleep 30; wait',
      workingDirectory: cwd,
      environment: _path,
      timeout: const Duration(seconds: 1),
    );
    sw.stop();
    expect(r.timedOut, isTrue);
    expect(r.exitCode, -1);
    expect(r.output, contains('timed out'));
    expect(sw.elapsed, lessThan(const Duration(seconds: 7)));
  });

  test('cancel works', () async {
    final signal = CancelSignal();
    Timer(const Duration(milliseconds: 300), signal.cancel);
    final sw = Stopwatch()..start();
    final r = await runner.run(
      'sleep 30 & sleep 30; wait',
      workingDirectory: cwd,
      environment: _path,
      cancel: signal,
    );
    sw.stop();
    expect(signal.isCancelled, isTrue);
    expect(r.cancelled, isTrue);
    expect(r.exitCode, -1);
    expect(sw.elapsed, lessThan(const Duration(seconds: 7)));
  });

  test('already-cancelled signal never starts the process', () async {
    final signal = CancelSignal()..cancel();
    final r = await runner.run('echo never', workingDirectory: cwd, environment: _path, cancel: signal);
    expect(r.cancelled, isTrue);
    expect(r.output, isNot(contains('never\n')));
  });

  test('killProcessTree leaves no sleep child alive', () async {
    final p = await Process.start('/bin/sh', ['-c', 'sleep 30 & sleep 30; wait']);
    var kids = <int>[];
    for (var i = 0; i < 20 && kids.length < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      kids = await _children(p.pid);
    }
    expect(kids, isNotEmpty);

    await killProcessTree(p.pid);
    await p.exitCode.timeout(const Duration(seconds: 3));

    for (final kid in kids) {
      expect(await _isAlive(kid), isFalse, reason: 'child $kid survived');
    }
    expect(await _children(p.pid), isEmpty);
  });

  test('start failure is data, not an exception', () async {
    final r = await runner.run('echo hi', workingDirectory: '/definitely/not/here/xyz', environment: _path);
    expect(r.exitCode, -1);
    expect(r.output, contains('failed to start'));
  });

  test('tail caps lines and chars', () {
    final r = ShellResult(
      exitCode: 0,
      output: List.generate(300, (i) => 'line $i').join('\n'),
      timedOut: false,
      cancelled: false,
      durationMs: 1,
    );
    final t = r.tail(lines: 10);
    expect(t.split('\n'), hasLength(10));
    expect(t, endsWith('line 299'));
    expect(r.tail(chars: 20).length, 20);
  });
}

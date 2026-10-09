import 'dart:async';

import 'package:ohlhof_software_ai_core/failures.dart';
import 'package:ohlhof_software_ai_core/retry.dart';
import 'package:test/test.dart';

void main() {
  late List<Duration> sleeps;
  Future<void> fakeSleep(Duration d) async => sleeps.add(d);

  setUp(() => sleeps = <Duration>[]);

  test('retryable error is retried with onRetry and backoffs', () async {
    var calls = 0;
    final retries = <int>[];
    final result = await StructuredCallRetry.run<String>(
      () async {
        calls++;
        if (calls < 3) throw RateLimitException('slow down');
        return 'ok';
      },
      onRetry: (attempt, error, wait) => retries.add(attempt),
      sleep: fakeSleep,
    );
    expect(result, 'ok');
    expect(calls, 3);
    expect(retries, [1, 2]);
    expect(sleeps, [const Duration(seconds: 5), const Duration(seconds: 30)]);
  });

  test('BadRequestException is not retried', () async {
    var calls = 0;
    await expectLater(
      StructuredCallRetry.run<String>(() async {
        calls++;
        throw BadRequestException('bad');
      }, sleep: fakeSleep),
      throwsA(isA<BadRequestException>()),
    );
    expect(calls, 1);
    expect(sleeps, isEmpty);
  });

  test('TimeoutException is retried', () async {
    var calls = 0;
    final result = await StructuredCallRetry.run<int>(() async {
      calls++;
      if (calls == 1) throw TimeoutException('too slow');
      return 42;
    }, sleep: fakeSleep);
    expect(result, 42);
    expect(calls, 2);
    expect(sleeps, [const Duration(seconds: 5)]);
  });

  test('gives up after 3 attempts and rethrows', () async {
    var calls = 0;
    await expectLater(
      StructuredCallRetry.run<String>(() async {
        calls++;
        throw NetworkException('down');
      }, sleep: fakeSleep),
      throwsA(isA<NetworkException>()),
    );
    expect(calls, 3);
    expect(sleeps, hasLength(2));
  });
}

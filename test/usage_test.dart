import 'package:ohlhof_software_ai_core/usage.dart';
import 'package:test/test.dart';

CallUsage usage(String model, {int input = 0, int output = 0, int thoughts = 0}) => CallUsage(
      provider: 'test',
      model: model,
      inputTokens: input,
      outputTokens: output,
      thoughtsTokens: thoughts,
      durationMs: 1,
    );

void main() {
  final table = PriceTable.defaults();

  test('longest prefix wins, case-insensitive', () {
    final pro = table.priceFor('gemini-3.1-pro-preview')!;
    expect(pro.inPerMTok, 2.00);
    expect(pro.outPerMTok, 12.00);
    expect(table.priceFor('gemini-2.0-flash')!.inPerMTok, 1.5);
    expect(table.priceFor('Claude-Opus-5-5')!.outPerMTok, 20.0);
  });

  test('merge overrides without mutating the original', () {
    final merged = table.merge({'gemini-3.1-pro': const TokenPrice(1, 1)});
    expect(merged.priceFor('gemini-3.1-pro')!.inPerMTok, 1);
    expect(table.priceFor('gemini-3.1-pro')!.inPerMTok, 2.00);
  });

  test('unknown model or tokens give null', () {
    expect(table.costUsd(usage('mistral-large', input: 1000, output: 1000)), isNull);
    expect(table.costUsd(usage('claude')), isNull);
  });

  test('thoughts tokens are billed as output', () {
    final u = usage('claude', input: 1000000, thoughts: 1000000);
    expect(u.billableOutputTokens, 1000000);
    expect(table.costUsd(u), closeTo(18.0, 1e-9));
  });

  test('formatUsd', () {
    expect(PriceTable.formatUsd(0.001), '<\$0.01');
    expect(PriceTable.formatUsd(1.234), '\$1.23');
  });
}

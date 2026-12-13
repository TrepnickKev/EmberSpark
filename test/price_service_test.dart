import 'package:flutter_test/flutter_test.dart';
import 'package:ember_spark/services/price_service.dart';

void main() {
  group('btcHistKey', () {
    test('same UTC calendar day maps to the same key', () {
      final a = DateTime.utc(2025, 3, 4, 1, 0);
      final b = DateTime.utc(2025, 3, 4, 23, 59);
      expect(btcHistKey('EUR', a), btcHistKey('EUR', b));
    });

    test('different days map to different keys', () {
      final a = DateTime.utc(2025, 3, 4, 12);
      final b = DateTime.utc(2025, 3, 5, 12);
      expect(btcHistKey('EUR', a), isNot(btcHistKey('EUR', b)));
    });

    test('currency is part of the key', () {
      final t = DateTime.utc(2025, 3, 4, 12);
      expect(btcHistKey('EUR', t), isNot(btcHistKey('USD', t)));
    });
  });

  group('formatFiat', () {
    test('round values show exactly two decimals', () {
      expect(formatFiat(1.0, 'EUR'), '1.00 EUR');
      expect(formatFiat(0, 'EUR'), '0.00 EUR');
      expect(formatFiat(1234.5, 'USD'), '1,234.50 USD');
    });

    test('values just below a whole unit carry instead of showing 100 cents', () {
      expect(formatFiat(0.999999, 'EUR'), '1.00 EUR');
      expect(formatFiat(0.995, 'EUR'), '1.00 EUR');
      expect(formatFiat(9.996, 'EUR'), '10.00 EUR');
      expect(formatFiat(999.999, 'EUR'), '1,000.00 EUR');
    });

    test('rounds down below half a cent', () {
      expect(formatFiat(0.994, 'EUR'), '0.99 EUR');
    });

    test('sub-cent values render as < 0.01', () {
      expect(formatFiat(0.004, 'EUR'), '< 0.01 EUR');
    });

    test('negative values keep their sign', () {
      expect(formatFiat(-1.5, 'EUR'), '-1.50 EUR');
    });

    test('formatFiatApprox adds the approximation marker', () {
      expect(formatFiatApprox(1.0, 'EUR'), '≈ 1.00 EUR');
      expect(formatFiatApprox(0.004, 'EUR'), '< 0.01 EUR');
    });
  });
}

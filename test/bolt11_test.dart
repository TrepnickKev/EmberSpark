import 'dart:convert';
import 'package:bech32/bech32.dart';
import 'package:ember_spark/services/bech32_util.dart';
import 'package:ember_spark/services/bolt11.dart';
import 'package:flutter_test/flutter_test.dart';

/// Builds a syntactically valid BOLT11 invoice with a zeroed signature (the
/// decoder does not verify it).
String buildInvoice({
  String amount = '',
  required int timestamp,
  int? expiry,
  String description = 'coffee',
}) {
  List<int> groups(int value, int count) => [
        for (var i = count - 1; i >= 0; i--) (value >> (5 * i)) & 31,
      ];
  List<int> field(int type, List<int> data) =>
      [type, ...groups(data.length, 2), ...data];
  final data = <int>[
    ...groups(timestamp, 7),
    ...field(1, convertBits(List.filled(32, 0xab), 8, 5, true)),
    ...field(13, convertBits(utf8.encode(description), 8, 5, true)),
    if (expiry != null) ...field(6, groups(expiry, 2)),
    ...List.filled(104, 0),
  ];
  return const Bech32Codec().encode(Bech32('lnbc$amount', data), 2048);
}

void main() {
  const created = 1700000000;

  test('decodes amount, description, payment hash and timestamp', () {
    final d = decodeBolt11(buildInvoice(amount: '25u', timestamp: created))!;
    expect(d.amountSats, 2500);
    expect(d.amountMsat, 2500000);
    expect(d.description, 'coffee');
    expect(d.paymentHash, 'ab' * 32);
    expect(d.timestamp, created);
  });

  test('an invoice without an amount decodes to zero', () {
    final d = decodeBolt11(buildInvoice(timestamp: created))!;
    expect(d.amountMsat, 0);
    expect(d.amountSats, 0);
  });

  test('expiry defaults to one hour', () {
    final d = decodeBolt11(buildInvoice(amount: '1m', timestamp: created))!;
    expect(d.expirySeconds, 3600);
    expect(
      d.expiresAt,
      DateTime.fromMillisecondsSinceEpoch((created + 3600) * 1000, isUtc: true),
    );
  });

  test('isExpired follows the x tag', () {
    final d = decodeBolt11(
      buildInvoice(amount: '1m', timestamp: created, expiry: 600),
    )!;
    expect(d.expirySeconds, 600);
    DateTime at(int offset) =>
        DateTime.fromMillisecondsSinceEpoch((created + offset) * 1000);
    expect(d.isExpired(at(599)), isFalse);
    expect(d.isExpired(at(600)), isTrue);
    expect(d.isExpired(at(601)), isTrue);
  });

  test('garbage decodes to null', () {
    expect(decodeBolt11('lnbc'), isNull);
    expect(decodeBolt11('not an invoice'), isNull);
  });
}

import 'package:ember_spark/services/lightning_router.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('classifyLightningCode', () {
    test('BOLT11, with and without the lightning: wrapper', () {
      expect(
        classifyLightningCode('LNBC25U1ABC'),
        (kind: LightningCodeKind.bolt11, code: 'lnbc25u1abc'),
      );
      expect(
        classifyLightningCode(' lightning:lnbc25u1abc '),
        (kind: LightningCodeKind.bolt11, code: 'lnbc25u1abc'),
      );
    });

    test('BOLT12 offers and invoices', () {
      expect(classifyLightningCode('lno1abc').kind, LightningCodeKind.bolt12);
      expect(classifyLightningCode('LNI1ABC').kind, LightningCodeKind.bolt12);
    });

    test('bech32 LNURL and Lightning address are lowercased', () {
      expect(
        classifyLightningCode('LNURL1DP68GURN'),
        (kind: LightningCodeKind.lnurl, code: 'lnurl1dp68gurn'),
      );
      expect(
        classifyLightningCode('Alice@Example.com'),
        (kind: LightningCodeKind.lnurl, code: 'alice@example.com'),
      );
    });

    test('LUD-17 scheme URLs keep their case', () {
      expect(
        classifyLightningCode('lnurlw://card.example.com/x?p=A1b2&c=C3d4'),
        (
          kind: LightningCodeKind.lud17,
          code: 'lnurlw://card.example.com/x?p=A1b2&c=C3d4',
        ),
      );
      expect(
        classifyLightningCode('keyauth://host.tld/a?tag=login&k1=ab').kind,
        LightningCodeKind.lud17,
      );
    });

    test('lnurlc:// keeps its case too', () {
      expect(
        classifyLightningCode('lnurlc://host.tld/Channel/AbC'),
        (kind: LightningCodeKind.lud17, code: 'lnurlc://host.tld/Channel/AbC'),
      );
    });

    test('a plain web URL is a candidate LNURL endpoint', () {
      expect(
        classifyLightningCode('https://host.tld/withdraw/AbC'),
        (kind: LightningCodeKind.webUrl, code: 'https://host.tld/withdraw/AbC'),
      );
    });

    test('a web URL with a lightning parameter yields its payload', () {
      expect(
        classifyLightningCode('https://host.tld/?lightning=LNURL1ABC'),
        (kind: LightningCodeKind.lnurl, code: 'lnurl1abc'),
      );
    });

    test('unified BIP21 QR yields its Lightning invoice', () {
      expect(
        classifyLightningCode(
          'bitcoin:bc1qexampleaddress?amount=0.00025&lightning=LNBC250U1ABC',
        ),
        (kind: LightningCodeKind.bolt11, code: 'lnbc250u1abc'),
      );
      expect(
        classifyLightningCode('BITCOIN:BC1QEXAMPLE?LIGHTNING=LNBC250U1ABC'),
        (kind: LightningCodeKind.bolt11, code: 'lnbc250u1abc'),
      );
    });

    test('BIP21 with only an offer yields the offer', () {
      expect(
        classifyLightningCode('bitcoin:?lno=lno1abc'),
        (kind: LightningCodeKind.bolt12, code: 'lno1abc'),
      );
    });

    test('BIP21 without a Lightning payload is on-chain only', () {
      expect(
        classifyLightningCode('bitcoin:bc1qexampleaddress?amount=0.001').kind,
        LightningCodeKind.onchain,
      );
      expect(
        classifyLightningCode('bitcoin:bc1qexampleaddress').kind,
        LightningCodeKind.onchain,
      );
    });

    test('anything else is unknown', () {
      expect(classifyLightningCode('hello').kind, LightningCodeKind.unknown);
      expect(classifyLightningCode('').kind, LightningCodeKind.unknown);
    });
  });
}

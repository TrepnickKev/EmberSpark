import 'dart:convert';
import 'dart:typed_data';
import 'package:ember_spark/services/lnurl.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';

void main() {
  group('parseSuccessAction', () {
    test('absent, unknown or malformed actions are ignored', () {
      expect(parseSuccessAction(null), isNull);
      expect(parseSuccessAction('nope'), isNull);
      expect(parseSuccessAction({'tag': 'other'}), isNull);
      expect(parseSuccessAction({'tag': 'message'}), isNull);
      expect(parseSuccessAction({'tag': 'aes', 'iv': 'x'}), isNull);
    });

    test('message', () {
      final a = parseSuccessAction({'tag': 'message', 'message': 'Thanks!'})!;
      expect(a.resolve(), 'Thanks!');
      expect(a.url, isNull);
    });

    test('url on the callback host keeps its link', () {
      final a = parseSuccessAction(
        {
          'tag': 'url',
          'description': 'Your ticket',
          'url': 'https://shop.example.com/t/1',
        },
        callbackHost: 'shop.example.com',
      )!;
      expect(a.resolve(), 'Your ticket\n\nhttps://shop.example.com/t/1');
      expect(a.url, 'https://shop.example.com/t/1');
    });

    test('url on another host loses its link', () {
      final a = parseSuccessAction(
        {
          'tag': 'url',
          'description': 'Your ticket',
          'url': 'https://evil.example.net/t/1',
        },
        callbackHost: 'shop.example.com',
      )!;
      expect(a.url, isNull);
      expect(a.resolve(), 'Your ticket');
      expect(
        parseSuccessAction(
          {'tag': 'url', 'url': 'https://evil.example.net/'},
          callbackHost: 'shop.example.com',
        ),
        isNull,
      );
    });

    test('aes decrypts with the payment preimage', () {
      final key = Uint8List.fromList(List.generate(32, (i) => i));
      final iv = Uint8List.fromList(List.generate(16, (i) => 100 + i));
      final cipher = PaddedBlockCipher('AES/CBC/PKCS7')
        ..init(
          true,
          PaddedBlockCipherParameters<CipherParameters, CipherParameters>(
            ParametersWithIV(KeyParameter(key), iv),
            null,
          ),
        );
      final ciphertext = cipher.process(utf8.encode('voucher-1234'));
      final a = parseSuccessAction({
        'tag': 'aes',
        'description': 'Your code',
        'ciphertext': base64.encode(ciphertext),
        'iv': base64.encode(iv),
      })!;
      final preimage =
          key.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      expect(a.resolve(preimageHex: preimage), 'Your code\n\nvoucher-1234');
      expect(a.resolve(), isNull);
      expect(a.resolve(preimageHex: 'ff' * 32), isNull);
    });
  });

  group('lightningParamOrSelf with BIP21', () {
    test('prefers lightning over lno', () {
      expect(
        lightningParamOrSelf('bitcoin:bc1qx?lno=lno1abc&lightning=lnbc1abc'),
        'lnbc1abc',
      );
    });

    test('on-chain only URI is returned unchanged', () {
      const uri = 'bitcoin:bc1qx?amount=0.1';
      expect(lightningParamOrSelf(uri), uri);
      expect(isOnchainOnlyUri(uri), isTrue);
      expect(isOnchainOnlyUri('bitcoin:bc1qx?lightning=lnbc1abc'), isFalse);
      expect(isOnchainOnlyUri('lnbc1abc'), isFalse);
    });
  });
}

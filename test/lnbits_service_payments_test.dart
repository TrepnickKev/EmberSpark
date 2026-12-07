import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ember_spark/services/lnbits_service.dart';

const _payment =
    '{"amount":21000,"fee":0,"memo":"Coffee","time":1790000000,'
    '"pending":false,"payment_hash":"aa11"}';

void main() {
  late List<http.Request> requests;

  LNbitsService service(String responseBody, {int status = 200}) {
    requests = [];
    return LNbitsService(
      baseUrl: 'https://lnbits.example',
      adminKey: 'admin',
      client: MockClient((req) async {
        requests.add(req);
        return http.Response(responseBody, status);
      }),
    );
  }

  test('asks for the first page of 100 by default', () async {
    await service('[]').listPayments();
    final url = requests.single.url;
    expect(url.path, '/api/v1/payments');
    expect(url.queryParameters, {'limit': '100', 'offset': '0'});
    expect(paymentsPageSize, 100);
  });

  test('passes the offset of an older page through', () async {
    await service('[]').listPayments(offset: 200);
    expect(requests.single.url.queryParameters, {
      'limit': '100',
      'offset': '200',
    });
  });

  test('parses a plain list and a paginated {data: [...]} response', () async {
    final plain = await service('[$_payment]').listPayments();
    expect(plain.single.amountSats, 21);
    expect(plain.single.paymentHash, 'aa11');

    final paged = await service('{"data":[$_payment],"total":1}').listPayments();
    expect(paged.single.memo, 'Coffee');
  });

  test('throws on a server error', () async {
    await expectLater(
      service('nope', status: 500).listPayments(),
      throwsException,
    );
  });
}

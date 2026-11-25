import 'package:flutter_test/flutter_test.dart';
import 'package:publicos_core/src/core/extensions/publicos_ssp.dart';

int _double(int x) => x * 2;

String _boom(String s) => throw StateError('boom $s');

void main() {
  test('the crypto worker answers many calls on one isolate, by id', () async {
    final answers = await Future.wait(
        [for (var i = 0; i < 20; i++) PublicOSSsp.runInWorker(_double, i)]);
    expect(answers, [for (var i = 0; i < 20; i++) i * 2]);
  });

  test('a throw in the worker reaches the caller and the worker lives on',
      () async {
    await expectLater(
        PublicOSSsp.runInWorker(_boom, 'x'), throwsA(isA<Exception>()));
    expect(await PublicOSSsp.runInWorker(_double, 21), 42);
  });
}

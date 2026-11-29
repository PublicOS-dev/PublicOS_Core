import 'package:flutter_test/flutter_test.dart';
import 'package:publicos_core/publicos_core.dart';

/// The app PIN rules (PublicOSAuth, app PIN section): six digits, ten wrong
/// tries lock it for good, a right PIN clears the count, and no second PIN
/// can be set over an existing one.
void main() {
  late Map<String, String> store;

  setUp(() {
    store = {};
    PublicOSAuth.pinStoreRead = (k) async => store[k];
    PublicOSAuth.pinStoreWrite = (k, v) async => store[k] = v;
    PublicOSAuth.pinStoreDelete = (k) async => store.remove(k);
    PublicOSAuth.deviceLockProbe = null;
    PublicOS.isInitialized = true;
    PublicOS.isAuthenticated = false;
  });

  test('only six digits are a PIN', () async {
    expect(await PublicOSAuth.setPin('12345'), isFalse);
    expect(await PublicOSAuth.setPin('1234567'), isFalse);
    expect(await PublicOSAuth.setPin('12a456'), isFalse);
    expect(await PublicOSAuth.hasPin(), isFalse);
    expect(await PublicOSAuth.setPin('123456'), isTrue);
    expect(await PublicOSAuth.hasPin(), isTrue);
    expect(PublicOS.isAuthenticated, isTrue);
  });

  test('the PIN itself is not stored', () async {
    await PublicOSAuth.setPin('123456');
    expect(store.values.any((v) => v.contains('123456')), isFalse);
  });

  test('a second PIN cannot be set over the first', () async {
    await PublicOSAuth.setPin('123456');
    expect(await PublicOSAuth.setPin('654321'), isFalse);
    PublicOS.isAuthenticated = false;
    expect(await PublicOSAuth.verifyPin('654321'), PinCheck.wrong);
    expect(await PublicOSAuth.verifyPin('123456'), PinCheck.ok);
  });

  test('a right PIN unlocks and clears the count', () async {
    await PublicOSAuth.setPin('123456');
    PublicOS.isAuthenticated = false;
    expect(await PublicOSAuth.verifyPin('000000'), PinCheck.wrong);
    expect(await PublicOSAuth.verifyPin('000000'), PinCheck.wrong);
    expect(PublicOS.isAuthenticated, isFalse);
    expect(await PublicOSAuth.pinAttemptsLeft(), 8);
    expect(await PublicOSAuth.verifyPin('123456'), PinCheck.ok);
    expect(PublicOS.isAuthenticated, isTrue);
    expect(await PublicOSAuth.pinAttemptsLeft(), 10);
  });

  test('the PIN cannot be turned off while the device has no lock', () async {
    await PublicOSAuth.setPin('123456');
    PublicOSAuth.deviceLockProbe = () async => false;
    expect(await PublicOSAuth.removePin('123456'), PinRemoval.noDeviceLock);
    expect(await PublicOSAuth.hasPin(), isTrue);
    expect(await PublicOSAuth.pinAttemptsLeft(), 10);
    PublicOSAuth.deviceLockProbe = () async => throw Exception('no answer');
    expect(await PublicOSAuth.removePin('123456'), PinRemoval.noDeviceLock);
  });

  test('turning the PIN off needs the PIN, and a wrong one counts', () async {
    await PublicOSAuth.setPin('123456');
    PublicOSAuth.deviceLockProbe = () async => true;
    expect(await PublicOSAuth.removePin('000000'), PinRemoval.wrong);
    expect(await PublicOSAuth.pinAttemptsLeft(), 9);
    expect(await PublicOSAuth.hasPin(), isTrue);
    expect(await PublicOSAuth.removePin('123456'), PinRemoval.removed);
    expect(await PublicOSAuth.hasPin(), isFalse);
    expect(store, isEmpty);
    // With no PIN a new one can be set again (the lock was removed later).
    expect(await PublicOSAuth.setPin('654321'), isTrue);
  });

  test('ten wrong tries lock it, and the right PIN no longer opens it',
      () async {
    await PublicOSAuth.setPin('123456');
    PublicOS.isAuthenticated = false;
    for (var i = 0; i < 9; i++) {
      expect(await PublicOSAuth.verifyPin('000000'), PinCheck.wrong);
    }
    expect(await PublicOSAuth.authGate(), AuthGate.appPin);
    expect(await PublicOSAuth.verifyPin('000000'), PinCheck.locked);
    expect(await PublicOSAuth.authGate(), AuthGate.appPinLocked);
    expect(await PublicOSAuth.verifyPin('123456'), PinCheck.locked);
    expect(PublicOS.isAuthenticated, isFalse);
  });
}

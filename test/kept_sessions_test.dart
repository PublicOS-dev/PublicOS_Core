/// The keys of an account kept on a device (`stored_session_<session>_*`).
///
/// A device used to hold one key per account, in the `account_<account>_*`
/// slots, and a second key of the same account wrote over the first. These
/// tests pin the rules of the copy that replaced that: it never changes the
/// account's slots on its own, it files a key under the address the key
/// itself gives, it can be repeated, and choosing a key never loses one.
library;

import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:publicos_core/publicos_core.dart';
import 'package:wallet/wallet.dart';

// Written the way the apps name the slots: the checksummed address.
final account = EthereumAddress.fromHex(
        '0x00000000000000000000000000000000000000a1')
    .eip55With0x;
final other = EthereumAddress.fromHex(
        '0x00000000000000000000000000000000000000b2')
    .eip55With0x;

({String phrase, String priv, String session}) newKey() {
  final words = generateMnemonic();
  final info = PublicOSKeychain.deriveKeyFromMnemonic(words);
  return (
    phrase: words.join(' '),
    priv: base64Encode(utf8.encode(info['privateKeyHex'] as String)),
    session: info['address'] as String,
  );
}

Map<String, String> slots(String acct, ({String phrase, String priv, String session}) k,
        {String? phrase, bool noPhrase = false}) =>
    {
      'account_${acct}_private_key': k.priv,
      'account_${acct}_encryption_key': base64Encode(List.filled(32, 7)),
      if (!noPhrase) 'account_${acct}_mnemonic': phrase ?? k.phrase,
      'account_${acct}_displayName': 'ana',
      'account_${acct}_sessionAddress': k.session,
    };

Future<Map<String, String>> all() => PublicOS.secureStorage.readAll();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final acct = EthereumAddress.fromHex(account);

  setUp(() {
    PublicOS.secureStorage = const FlutterSecureStorage();
    PublicOS.isAuthenticated = true;
    PublicOS.myPublicosAddress = null;
    PublicOS.database = AppDatabase(NativeDatabase.memory());
  });
  tearDown(() async => PublicOS.database.close());

  test('the first look copies the key and leaves the account slots as they were',
      () async {
    final a = newKey();
    final before = slots(account, a);
    FlutterSecureStorage.setMockInitialValues(Map.of(before));

    final list = await PublicOSAccounts.getStoredSessions(acct);
    expect(list.length, 1);
    expect(list.single.session.toLowerCase(), a.session.toLowerCase());
    expect(list.single.active, isTrue);
    expect(list.single.hasPhrase, isTrue);

    final now = await all();
    for (final e in before.entries) {
      expect(now[e.key], e.value, reason: '${e.key} must be untouched');
    }
    final s = a.session.toLowerCase();
    expect(now['stored_session_${s}_private_key'], a.priv);
    expect(now['stored_session_${s}_mnemonic'], a.phrase);
    expect(now['stored_session_${s}_account'], account);
  });

  test('repeating it changes nothing', () async {
    final a = newKey();
    FlutterSecureStorage.setMockInitialValues(slots(account, a));
    await PublicOSAccounts.getStoredSessions(acct);
    final once = await all();
    await PublicOSAccounts.getStoredSessions(acct);
    await PublicOSAccounts.getStoredSessions(acct);
    expect(await all(), once);
  });

  test('a copy cut short is finished by the next look', () async {
    final a = newKey();
    final s = a.session.toLowerCase();
    FlutterSecureStorage.setMockInitialValues({
      ...slots(account, a),
      // The private key landed, nothing after it did.
      'stored_session_${s}_private_key': a.priv,
    });
    final list = await PublicOSAccounts.getStoredSessions(acct);
    expect(list.single.active, isTrue);
    expect((await all())['stored_session_${s}_account'], account);
  });

  test('the key is filed under the address it gives, not the stored label',
      () async {
    final a = newKey();
    final b = newKey();
    FlutterSecureStorage.setMockInitialValues({
      ...slots(account, a),
      'account_${account}_sessionAddress': b.session, // a wrong label
    });
    final list = await PublicOSAccounts.getStoredSessions(acct);
    expect(list.single.session.toLowerCase(), a.session.toLowerCase());
  });

  test('a phrase that does not give the key is not filed as its phrase, and is not dropped',
      () async {
    final a = newKey();
    final b = newKey();
    // The state an old overwrite by a raw key left: B's key beside A's phrase.
    FlutterSecureStorage.setMockInitialValues(
        slots(account, b, phrase: a.phrase));
    final list = await PublicOSAccounts.getStoredSessions(acct);
    expect(list.single.hasPhrase, isFalse);
    final now = await all();
    final s = b.session.toLowerCase();
    expect(now.containsKey('stored_session_${s}_mnemonic'), isFalse);
    expect(now['stored_session_${s}_phrase_unmatched'], a.phrase);
    expect(now['account_${account}_mnemonic'], a.phrase,
        reason: 'the account slot is not edited by a look');
  });

  test('an unreadable key is not copied and nothing is written', () async {
    final before = {
      'account_${account}_private_key': 'not a key',
      'account_${account}_encryption_key': base64Encode(List.filled(32, 7)),
      'account_${account}_displayName': 'ana',
      'account_${account}_sessionAddress': other,
    };
    FlutterSecureStorage.setMockInitialValues(Map.of(before));
    expect(await PublicOSAccounts.getStoredSessions(acct), isEmpty);
    expect(await all(), before);
  });

  test('two keys side by side: choosing one keeps the other, and back again',
      () async {
    final a = newKey();
    final b = newKey();
    FlutterSecureStorage.setMockInitialValues(slots(account, a));
    await PublicOSAccounts.getStoredSessions(acct);
    // The device once held B in the slots as well: put it there and look.
    for (final e in slots(account, b, noPhrase: true).entries) {
      await PublicOS.secureStorage.write(key: e.key, value: e.value);
    }
    await PublicOS.secureStorage.delete(key: 'account_${account}_mnemonic');
    var list = await PublicOSAccounts.getStoredSessions(acct);
    expect(list.length, 2);
    expect(list.first.session.toLowerCase(), b.session.toLowerCase());
    expect(list.first.active, isTrue);

    // Choose A.
    expect(
        await PublicOSAccounts.selectStoredSession(
            acct, EthereumAddress.fromHex(a.session)),
        isTrue);
    var now = await all();
    expect(now['account_${account}_private_key'], a.priv);
    expect(now['account_${account}_mnemonic'], a.phrase);
    expect(now['account_${account}_sessionAddress']!.toLowerCase(),
        a.session.toLowerCase());
    expect(
        now['selected_publicos_SessionAddress_$account']!.toLowerCase(),
        a.session.toLowerCase());
    expect(now['stored_session_${b.session.toLowerCase()}_private_key'], b.priv,
        reason: 'B is still kept');

    // And back to B, which has no phrase: A's phrase must leave the slot.
    expect(
        await PublicOSAccounts.selectStoredSession(
            acct, EthereumAddress.fromHex(b.session)),
        isTrue);
    now = await all();
    expect(now['account_${account}_private_key'], b.priv);
    expect(now.containsKey('account_${account}_mnemonic'), isFalse);
    expect(now['stored_session_${a.session.toLowerCase()}_mnemonic'], a.phrase,
        reason: "A's phrase is still kept with A");
    list = await PublicOSAccounts.getStoredSessions(acct);
    expect(list.length, 2);
  });

  test('a key of another account cannot be chosen', () async {
    final a = newKey();
    final b = newKey();
    FlutterSecureStorage.setMockInitialValues({
      ...slots(account, a),
      ...slots(other, b),
    });
    await PublicOSAccounts.getStoredSessions(acct);
    await PublicOSAccounts.getStoredSessions(EthereumAddress.fromHex(other));
    final before = await all();
    expect(
        await PublicOSAccounts.selectStoredSession(
            acct, EthereumAddress.fromHex(b.session)),
        isFalse);
    expect(await all(), before);
    expect((await PublicOSAccounts.getStoredSessions(acct)).length, 1);
  });

  test('the key of the open account cannot be changed', () async {
    final a = newKey();
    FlutterSecureStorage.setMockInitialValues(slots(account, a));
    await PublicOSAccounts.getStoredSessions(acct);
    PublicOS.myPublicosAddress = account;
    expect(
        () => PublicOSAccounts.selectStoredSession(
            acct, EthereumAddress.fromHex(a.session)),
        throwsException);
  });

  test('removing a key: never the one in use; the other one stays whole',
      () async {
    final a = newKey();
    final b = newKey();
    FlutterSecureStorage.setMockInitialValues(slots(account, b, noPhrase: true));
    await PublicOSAccounts.getStoredSessions(acct);
    for (final e in slots(account, a).entries) {
      await PublicOS.secureStorage.write(key: e.key, value: e.value);
    }
    await PublicOSAccounts.getStoredSessions(acct); // A in use, B kept
    await PublicOS.secureStorage.write(
        key: 'active_ssp_${b.session}', value: 'https://example.invalid');

    expect(
        () => PublicOSAccounts.deleteStoredSession(
            acct, EthereumAddress.fromHex(a.session)),
        throwsException);

    expect(
        await PublicOSAccounts.deleteStoredSession(
            acct, EthereumAddress.fromHex(b.session)),
        isTrue);
    final now = await all();
    expect(
        now.keys.where(
            (k) => k.toLowerCase().contains(b.session.toLowerCase())),
        isEmpty);
    expect(now['account_${account}_private_key'], a.priv);
    expect(now['stored_session_${a.session.toLowerCase()}_private_key'], a.priv);
    expect((await PublicOSAccounts.getStoredSessions(acct)).length, 1);
  });

  test('removing the account removes every key of it, and no other account',
      () async {
    final a = newKey();
    final b = newKey();
    final c = newKey();
    FlutterSecureStorage.setMockInitialValues({
      ...slots(account, b, noPhrase: true),
      ...slots(other, c),
    });
    await PublicOSAccounts.getStoredSessions(acct);
    for (final e in slots(account, a).entries) {
      await PublicOS.secureStorage.write(key: e.key, value: e.value);
    }
    await PublicOSAccounts.getStoredSessions(acct);
    await PublicOSAccounts.getStoredSessions(EthereumAddress.fromHex(other));

    expect(await PublicOSAccounts.deleteStoredAccounts(acct), isTrue);
    final now = await all();
    for (final gone in [account, a.session, b.session]) {
      expect(now.keys.where((k) => k.toLowerCase().contains(gone.toLowerCase())),
          isEmpty,
          reason: gone);
    }
    expect(now['account_${other}_private_key'], c.priv);
    expect(now['stored_session_${c.session.toLowerCase()}_private_key'], c.priv);
  });
}

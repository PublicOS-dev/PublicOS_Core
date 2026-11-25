import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:publicos_core/src/utils/chat_backup_codec.dart';

Uint8List _bytes(int n, int seed) =>
    Uint8List.fromList(List<int>.generate(n, (i) => (i * 31 + seed) & 0xff));

void main() {
  final keychainKey = _bytes(32, 7);
  final otherKey = _bytes(32, 8);
  final dbKey = _bytes(32, 99);
  final bundle = _bytes(5000, 3);
  const inbox =
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  const keyAddr = '0x1111111111111111111111111111111111111111';

  Uint8List pack() => ChatBackupCodec.pack(
        keychainKey: keychainKey,
        inboxId: inbox,
        keyAddress: keyAddr,
        dbKey: dbKey,
        bundle: bundle,
      );

  test('round trip: the same keychain key opens it', () {
    final out = ChatBackupCodec.unpack(pack(), keychainKey);
    expect(out.dbKey, dbKey);
    expect(out.bundle, bundle);
    expect(out.inboxId, inbox);
    expect(out.keyAddress, keyAddr);
  });

  test('the database key is not in the file in the clear', () {
    final file = pack();
    final hay = base64Encode(file);
    expect(hay.contains(base64Encode(dbKey)), isFalse);
    var found = false;
    for (var i = 0; i + 32 <= file.length - bundle.length; i++) {
      var same = true;
      for (var j = 0; j < 32; j++) {
        if (file[i + j] != dbKey[j]) {
          same = false;
          break;
        }
      }
      if (same) found = true;
    }
    expect(found, isFalse);
  });

  test('another keychain key does not open it', () {
    expect(() => ChatBackupCodec.unpack(pack(), otherKey),
        throwsA(isA<ChatBackupKeyException>()));
  });

  test('a header edited to name another inbox does not open', () {
    final file = pack();
    final headerLen = ByteData.sublistView(file, 4, 8).getUint32(0);
    final header = jsonDecode(utf8.decode(file.sublist(8, 8 + headerLen)))
        as Map<String, dynamic>;
    header['key_address'] = '0x2222222222222222222222222222222222222222';
    final newHeader = utf8.encode(jsonEncode(header));
    final forged = BytesBuilder()
      ..add(file.sublist(0, 4))
      ..add((ByteData(4)..setUint32(0, newHeader.length)).buffer.asUint8List())
      ..add(newHeader)
      ..add(file.sublist(8 + headerLen));
    expect(() => ChatBackupCodec.unpack(forged.toBytes(), keychainKey),
        throwsA(isA<ChatBackupKeyException>()));
  });

  test('bytes that are not a backup are refused as such', () {
    expect(() => ChatBackupCodec.unpack(_bytes(100, 1), keychainKey),
        throwsA(isA<FormatException>()));
    expect(() => ChatBackupCodec.unpack(Uint8List(3), keychainKey),
        throwsA(isA<FormatException>()));
  });

  test('the wrap key is pinned (changing the derivation breaks old backups)',
      () {
    final k = ChatBackupCodec.deriveWrapKey(keychainKey, inbox);
    expect(k.length, 32);
    expect(ChatBackupCodec.deriveWrapKey(keychainKey, inbox.toUpperCase()), k);
    expect(ChatBackupCodec.deriveWrapKey(otherKey, inbox), isNot(k));
    // Golden value, checked against Python's `cryptography` HKDF (SHA-256,
    // salt = the inbox id, info = the label). If this fails, the derivation
    // changed and every stored backup is unreadable.
    expect(
        k.map((b) => b.toRadixString(16).padLeft(2, '0')).join(), _golden);
  });
}

const _golden =
    '21a59ea30dbf0aab2c9656f75331100d58bf65e4f6bd0a65c5c4e642f370c126';

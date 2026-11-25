import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// The file format of a chat backup held on the user's SSP
/// (my_rss_server, a private file of kind `chat_backup`).
///
/// The XMTP database bundle is already encrypted with the 32-byte database
/// key. This file carries that key wrapped (AES-256-GCM) with a key derived
/// from the keychain key that owns the inbox, so the same keychain key on
/// another device opens it and nothing else does. The server only holds
/// ciphertext.
///
/// Layout: `PCB1` | u32 big-endian header length | header JSON (UTF-8) | bundle.
/// Header: `{v, inbox_id, key_address, nonce, wrapped_key}` (the last two base64).
/// The inbox id and the key address are bound into the wrap as associated
/// data: a header edited to name another inbox no longer opens.
class ChatBackupCodec {
  static const List<int> magic = [0x50, 0x43, 0x42, 0x31]; // "PCB1"
  static const int version = 1;

  /// The label that separates this use of the keychain key from any other.
  /// NEVER change it: every existing backup would stop opening.
  static const String wrapInfo = 'publicos/chat-backup/v1';

  /// The key that wraps the database key: HKDF-SHA256 over the keychain
  /// key's 32 secret bytes, salted with the inbox id.
  static Uint8List deriveWrapKey(Uint8List keychainKey, String inboxId) {
    final hkdf = HKDFKeyDerivator(SHA256Digest())
      ..init(HkdfParameters(
        keychainKey,
        32,
        Uint8List.fromList(utf8.encode(inboxId.toLowerCase())),
        Uint8List.fromList(utf8.encode(wrapInfo)),
      ));
    final out = Uint8List(32);
    hkdf.deriveKey(null, 0, out, 0);
    return out;
  }

  static Uint8List _aad(String inboxId, String keyAddress) => Uint8List.fromList(
      utf8.encode('${inboxId.toLowerCase()}|${keyAddress.toLowerCase()}'));

  /// Builds the backup file from the exported database [bundle] and its
  /// 32-byte [dbKey].
  static Uint8List pack({
    required Uint8List keychainKey,
    required String inboxId,
    required String keyAddress,
    required Uint8List dbKey,
    required Uint8List bundle,
  }) {
    if (dbKey.length != 32) {
      throw ArgumentError('database key must be 32 bytes');
    }
    final rng = Random.secure();
    final nonce =
        Uint8List.fromList(List<int>.generate(12, (_) => rng.nextInt(256)));
    final gcm = GCMBlockCipher(AESEngine())
      ..init(
          true,
          AEADParameters(KeyParameter(deriveWrapKey(keychainKey, inboxId)), 128,
              nonce, _aad(inboxId, keyAddress)));
    final wrapped = gcm.process(dbKey);

    final header = utf8.encode(jsonEncode({
      'v': version,
      'inbox_id': inboxId.toLowerCase(),
      'key_address': keyAddress.toLowerCase(),
      'nonce': base64Encode(nonce),
      'wrapped_key': base64Encode(wrapped),
    }));
    final out = BytesBuilder(copy: false)
      ..add(magic)
      ..add((ByteData(4)..setUint32(0, header.length)).buffer.asUint8List())
      ..add(header)
      ..add(bundle);
    return out.takeBytes();
  }

  /// Opens a backup file with the keychain key. Throws [FormatException] when
  /// the bytes are not a backup file, and [ChatBackupKeyException] when this
  /// keychain key is not the one that made it (or the header was altered).
  static ChatBackupContents unpack(Uint8List file, Uint8List keychainKey) {
    if (file.length < 8 ||
        file[0] != magic[0] ||
        file[1] != magic[1] ||
        file[2] != magic[2] ||
        file[3] != magic[3]) {
      throw const FormatException('not a chat backup file');
    }
    final headerLen =
        ByteData.sublistView(file, 4, 8).getUint32(0);
    if (headerLen <= 0 || headerLen > 4096 || 8 + headerLen > file.length) {
      throw const FormatException('chat backup: bad header length');
    }
    final Map<String, dynamic> header;
    try {
      header = jsonDecode(utf8.decode(file.sublist(8, 8 + headerLen)))
          as Map<String, dynamic>;
    } catch (_) {
      throw const FormatException('chat backup: unreadable header');
    }
    if (header['v'] != version) {
      throw FormatException('chat backup: unknown version ${header['v']}');
    }
    final inboxId = (header['inbox_id'] ?? '').toString();
    final keyAddress = (header['key_address'] ?? '').toString();
    final Uint8List nonce;
    final Uint8List wrapped;
    try {
      nonce = base64Decode(header['nonce'] as String);
      wrapped = base64Decode(header['wrapped_key'] as String);
    } catch (_) {
      throw const FormatException('chat backup: unreadable header fields');
    }

    final Uint8List dbKey;
    try {
      final gcm = GCMBlockCipher(AESEngine())
        ..init(
            false,
            AEADParameters(KeyParameter(deriveWrapKey(keychainKey, inboxId)),
                128, nonce, _aad(inboxId, keyAddress)));
      dbKey = gcm.process(wrapped);
    } catch (_) {
      throw ChatBackupKeyException();
    }
    if (dbKey.length != 32) throw ChatBackupKeyException();

    return ChatBackupContents(
      inboxId: inboxId,
      keyAddress: keyAddress,
      dbKey: dbKey,
      bundle: Uint8List.sublistView(file, 8 + headerLen),
    );
  }
}

/// What a chat backup file holds once opened.
class ChatBackupContents {
  final String inboxId;
  final String keyAddress;
  final Uint8List dbKey;
  final Uint8List bundle;
  ChatBackupContents({
    required this.inboxId,
    required this.keyAddress,
    required this.dbKey,
    required this.bundle,
  });
}

/// The keychain key at hand is not the one that made this backup.
class ChatBackupKeyException implements Exception {
  @override
  String toString() =>
      'ChatBackupKeyException: this key does not open this chat backup';
}

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:pointycastle/export.dart';
import 'package:web3dart/web3dart.dart' show bytesToHex, publicKeyToAddress;

import 'pedia_crypto.dart';

/// The file format of the account's settings file held on the user's SSP
/// (my_rss_server, a private file of kind `settings`): the user's reading
/// lists, bookmarks and starred contacts, synced between their devices.
///
/// One 32-byte settings key encrypts the content once (AES-256-GCM). The
/// header carries one copy of that key per device, each sealed (ECIES, the
/// scheme of [PediaCrypto]) to that device's session public key, so every
/// device of the account opens the file and the server only holds ciphertext.
///
/// Layout: `PSF1` | u32 big-endian header length | header JSON (UTF-8) | body.
/// Header: `{v, account, epoch, nonce, keys: [{session, pub, sealed}],
///           requests: [{session, pub}]}` (nonce, pub, sealed in base64).
///
/// - `epoch` counts settings keys: it goes up by one each time the key is
///   replaced (a device was removed).
/// - `requests` is how a device with no sealed copy asks for one: it uploads
///   the file unchanged with its public key added there, and the next device
///   that holds the key seals a copy for it. A device needs no key to do
///   that, which is why `keys` and `requests` are NOT bound into the
///   encryption: only `account` and `epoch` are (associated data).
/// - A sealed copy proves nothing by itself; what proves it is that the key
///   it opens to decrypts the body.
class SettingsFileCodec {
  static const List<int> magic = [0x50, 0x53, 0x46, 0x31]; // "PSF1"
  static const int version = 1;

  /// The label bound into the encryption with the account and the epoch.
  /// NEVER change it: every existing settings file would stop opening.
  static const String aadLabel = 'publicos/settings/v1';

  static Uint8List _aad(String account, int epoch) => Uint8List.fromList(
      utf8.encode('$aadLabel|${account.toLowerCase()}|$epoch'));

  static Uint8List _random(int n) {
    final r = Random.secure();
    return Uint8List.fromList(List<int>.generate(n, (_) => r.nextInt(256)));
  }

  /// A new settings key.
  static Uint8List newKey() => _random(32);

  /// The uncompressed public key (65 bytes, 0x04 first) of a 32-byte private key.
  static Uint8List publicKeyOf(Uint8List privKey) {
    var d = BigInt.zero;
    for (final byte in privKey) {
      d = (d << 8) | BigInt.from(byte);
    }
    return (ECCurve_secp256k1().G * d)!.getEncoded(false); // 0x04 | X | Y
  }

  /// The address (0x + 40 hex, lower case) an uncompressed public key belongs to.
  static String addressOf(Uint8List pubKey65) {
    if (pubKey65.length != 65 || pubKey65[0] != 0x04) {
      throw const FormatException('settings file: not an uncompressed public key');
    }
    return '0x${bytesToHex(publicKeyToAddress(pubKey65.sublist(1)))}'
        .toLowerCase();
  }

  /// One copy of [key] that only the holder of [pubKey65]'s private key opens.
  static SettingsKeyEntry seal(Uint8List key, Uint8List pubKey65) =>
      SettingsKeyEntry(
        session: addressOf(pubKey65),
        pubKey: pubKey65,
        sealed: PediaCrypto.encrypt(key, pubKey65),
      );

  /// Encrypts [body] and returns the whole file.
  static Uint8List pack({
    required String account,
    required int epoch,
    required Uint8List key,
    required List<SettingsKeyEntry> keys,
    List<SettingsKeyRequest> requests = const [],
    required Uint8List body,
  }) {
    if (key.length != 32) throw ArgumentError('settings key must be 32 bytes');
    final nonce = _random(12);
    final gcm = GCMBlockCipher(AESEngine())
      ..init(true,
          AEADParameters(KeyParameter(key), 128, nonce, _aad(account, epoch)));
    return build(
      SettingsFileHeader(
        account: account.toLowerCase(),
        epoch: epoch,
        nonce: nonce,
        keys: keys,
        requests: requests,
      ),
      gcm.process(body),
    );
  }

  /// Writes a file from a header and an already encrypted body. This is what
  /// a device does when it only changes `keys` or `requests`.
  static Uint8List build(SettingsFileHeader header, Uint8List ciphertext) {
    final h = utf8.encode(jsonEncode(header.toJson()));
    final out = BytesBuilder(copy: false)
      ..add(magic)
      ..add((ByteData(4)..setUint32(0, h.length)).buffer.asUint8List())
      ..add(h)
      ..add(ciphertext);
    return out.takeBytes();
  }

  /// Reads the header and the encrypted body. Needs no key. Throws
  /// [FormatException] when the bytes are not a settings file.
  static SettingsFile parse(Uint8List file) {
    if (file.length < 8 ||
        file[0] != magic[0] ||
        file[1] != magic[1] ||
        file[2] != magic[2] ||
        file[3] != magic[3]) {
      throw const FormatException('not a settings file');
    }
    final headerLen = ByteData.sublistView(file, 4, 8).getUint32(0);
    if (headerLen <= 0 || headerLen > 1 << 20 || 8 + headerLen > file.length) {
      throw const FormatException('settings file: bad header length');
    }
    final SettingsFileHeader header;
    try {
      header = SettingsFileHeader.fromJson(
          jsonDecode(utf8.decode(file.sublist(8, 8 + headerLen)))
              as Map<String, dynamic>);
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('settings file: unreadable header');
    }
    return SettingsFile(header, Uint8List.sublistView(file, 8 + headerLen));
  }

  /// The settings key, from this device's sealed copy; null when the file has
  /// no copy for this device, or the copy does not open.
  static Uint8List? unsealKey(SettingsFile file, Uint8List privKey) {
    final me = addressOf(publicKeyOf(privKey));
    for (final k in file.header.keys) {
      if (k.session != me) continue;
      try {
        final key = PediaCrypto.decrypt(k.sealed, privKey);
        if (key.length == 32) return key;
      } catch (_) {}
    }
    return null;
  }

  /// The decrypted body. Throws [SettingsKeyException] when [key] is not the
  /// key of this file (or the account or epoch in the header was altered).
  static Uint8List open(SettingsFile file, Uint8List key) {
    try {
      final gcm = GCMBlockCipher(AESEngine())
        ..init(
            false,
            AEADParameters(KeyParameter(key), 128, file.header.nonce,
                _aad(file.header.account, file.header.epoch)));
      return gcm.process(file.ciphertext);
    } catch (_) {
      throw SettingsKeyException();
    }
  }

  /// SHA-256 of a JSON value written in one fixed way (keys sorted), as hex.
  /// Two devices holding the same value get the same hash.
  static String hashOf(Object? value) =>
      crypto.sha256.convert(utf8.encode(canonicalJson(value))).toString();

  /// JSON with every map's keys in order, so equal values give equal text.
  static String canonicalJson(Object? value) {
    Object? sorted(Object? v) {
      if (v is Map) {
        final keys = v.keys.map((k) => k.toString()).toList()..sort();
        return {for (final k in keys) k: sorted(v[k])};
      }
      if (v is List) return v.map(sorted).toList();
      return v;
    }

    return jsonEncode(sorted(value));
  }
}

/// A settings file as read: its header and its still encrypted body.
class SettingsFile {
  final SettingsFileHeader header;
  final Uint8List ciphertext;
  SettingsFile(this.header, this.ciphertext);
}

class SettingsFileHeader {
  final String account;
  final int epoch;
  final Uint8List nonce;
  final List<SettingsKeyEntry> keys;
  final List<SettingsKeyRequest> requests;

  SettingsFileHeader({
    required this.account,
    required this.epoch,
    required this.nonce,
    required this.keys,
    this.requests = const [],
  });

  SettingsFileHeader copyWith({
    List<SettingsKeyEntry>? keys,
    List<SettingsKeyRequest>? requests,
  }) =>
      SettingsFileHeader(
        account: account,
        epoch: epoch,
        nonce: nonce,
        keys: keys ?? this.keys,
        requests: requests ?? this.requests,
      );

  Map<String, dynamic> toJson() => {
        'v': SettingsFileCodec.version,
        'account': account,
        'epoch': epoch,
        'nonce': base64Encode(nonce),
        'keys': [for (final k in keys) k.toJson()],
        'requests': [for (final r in requests) r.toJson()],
      };

  factory SettingsFileHeader.fromJson(Map<String, dynamic> j) {
    if (j['v'] != SettingsFileCodec.version) {
      throw FormatException('settings file: unknown version ${j['v']}');
    }
    try {
      return SettingsFileHeader(
        account: (j['account'] as String).toLowerCase(),
        epoch: j['epoch'] as int,
        nonce: base64Decode(j['nonce'] as String),
        keys: [
          for (final k in (j['keys'] as List? ?? const []))
            SettingsKeyEntry.fromJson(k as Map<String, dynamic>)
        ],
        requests: [
          for (final r in (j['requests'] as List? ?? const []))
            SettingsKeyRequest.fromJson(r as Map<String, dynamic>)
        ],
      );
    } catch (_) {
      throw const FormatException('settings file: unreadable header fields');
    }
  }
}

/// One device's sealed copy of the settings key.
class SettingsKeyEntry {
  /// The device's session address, 0x + 40 hex in lower case.
  final String session;
  final Uint8List pubKey;
  final Uint8List sealed;
  SettingsKeyEntry(
      {required this.session, required this.pubKey, required this.sealed});

  Map<String, dynamic> toJson() => {
        'session': session,
        'pub': base64Encode(pubKey),
        'sealed': base64Encode(sealed),
      };

  factory SettingsKeyEntry.fromJson(Map<String, dynamic> j) {
    final pub = base64Decode(j['pub'] as String);
    final session = (j['session'] as String).toLowerCase();
    // The address must be the public key's own: an entry can not name one
    // device and carry another's key.
    if (SettingsFileCodec.addressOf(pub) != session) {
      throw const FormatException('settings file: key entry address mismatch');
    }
    return SettingsKeyEntry(
        session: session,
        pubKey: pub,
        sealed: base64Decode(j['sealed'] as String));
  }
}

/// A device asking for a sealed copy of the settings key.
class SettingsKeyRequest {
  final String session;
  final Uint8List pubKey;
  SettingsKeyRequest({required this.session, required this.pubKey});

  factory SettingsKeyRequest.of(Uint8List pubKey65) => SettingsKeyRequest(
      session: SettingsFileCodec.addressOf(pubKey65), pubKey: pubKey65);

  Map<String, dynamic> toJson() =>
      {'session': session, 'pub': base64Encode(pubKey)};

  factory SettingsKeyRequest.fromJson(Map<String, dynamic> j) {
    final pub = base64Decode(j['pub'] as String);
    final session = (j['session'] as String).toLowerCase();
    if (SettingsFileCodec.addressOf(pub) != session) {
      throw const FormatException('settings file: request address mismatch');
    }
    return SettingsKeyRequest(session: session, pubKey: pub);
  }
}

/// The key at hand is not the key of this settings file.
class SettingsKeyException implements Exception {
  @override
  String toString() =>
      'SettingsKeyException: this key does not open this settings file';
}

/// The merge the sync does, on plain maps. No database, no network.
///
/// The settings are a flat map `item key -> value` (a JSON map). A device
/// keeps [base]: for every item of the last file it is known to share with
/// the server, the hash of its value. Its unsent changes are the difference
/// between that and what it holds now ([changesSince]); they are applied on
/// top of the server's current content ([apply]), so a change made on another
/// device to another item is never lost and, for one item, the change that
/// reaches the server last decides. Model-checked.
class SettingsMerge {
  /// The separator between a list's key and an item inside it:
  /// `rl:<id>` is a list, `rl:<id>|f:<url>` an item of it.
  static const String childSep = '|';

  /// The hash of an item's value as the sync compares it. An item may carry
  /// fields that change by themselves on each device (a bookmark's stored
  /// copy is refreshed locally): those are listed under `_volatile` and left
  /// out of the hash, so refreshing one is not a change to send.
  static String hashItem(Map<String, dynamic> value) {
    final skip = (value['_volatile'] as List?)?.cast<String>() ?? const [];
    if (skip.isEmpty) return SettingsFileCodec.hashOf(value);
    return SettingsFileCodec.hashOf({
      for (final e in value.entries)
        if (!skip.contains(e.key)) e.key: e.value
    });
  }

  static Map<String, String> hashes(Map<String, Map<String, dynamic>> items) =>
      {for (final e in items.entries) e.key: hashItem(e.value)};

  /// What changed on this device since [base]: `key -> value` for an item
  /// added or changed, `key -> null` for one removed.
  static Map<String, Map<String, dynamic>?> changesSince(
      Map<String, String> base, Map<String, Map<String, dynamic>> local) {
    final out = <String, Map<String, dynamic>?>{};
    for (final e in local.entries) {
      if (base[e.key] != hashItem(e.value)) out[e.key] = e.value;
    }
    for (final k in base.keys) {
      if (!local.containsKey(k)) out[k] = null;
    }
    return out;
  }

  /// [changes] applied on top of [server]. An item inside a list that does
  /// not exist in the result is dropped (the list was removed elsewhere).
  static Map<String, Map<String, dynamic>> apply(
      Map<String, Map<String, dynamic>?> changes,
      Map<String, Map<String, dynamic>> server) {
    final out = Map<String, Map<String, dynamic>>.from(server);
    for (final e in changes.entries) {
      if (e.value == null) {
        out.remove(e.key);
      } else {
        out[e.key] = e.value!;
      }
    }
    // Removing a list removes what was in it.
    final orphans = [
      for (final k in out.keys)
        if (k.indexOf(childSep) > 0 &&
            !out.containsKey(k.substring(0, k.indexOf(childSep))))
          k
    ];
    orphans.forEach(out.remove);
    return out;
  }
}

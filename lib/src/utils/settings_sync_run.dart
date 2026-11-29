import 'dart:convert';
import 'dart:typed_data';

import '../database/database.dart';
import '../database/settings_snapshot.dart';
import 'settings_file_codec.dart';

/// What the settings sync needs from the outside: the account's settings file
/// on its SSP, and the chain's list of the account's devices. The real one is
/// in `PublicOSSettings`; tests pass one that keeps the file in memory.
abstract class SettingsSyncPort {
  /// The id of the account's settings file, or null when it has none.
  Future<String?> currentFileId();

  Future<Uint8List> download(String id);

  /// Uploads [file], built on the file [replaces] (null = there was none).
  /// Returns the new file's id. Throws [SettingsStaleException] when the
  /// server holds another file than [replaces].
  Future<String> upload(Uint8List file, String? replaces);

  /// The session addresses (lower case) the chain lists for the account
  /// today, or null when the chain could not be read.
  Future<Set<String>?> validSessions();
}

/// The server holds another settings file than the one an upload was built on.
class SettingsStaleException implements Exception {
  final String current;
  SettingsStaleException(this.current);
  @override
  String toString() => 'SettingsStaleException(current: $current)';
}

enum SettingsSyncOutcome {
  /// Local and server are the same now; something moved in this run.
  synced,

  /// Nothing to send, nothing to take.
  upToDate,

  /// This device has no copy of the settings key yet: it asked for one, and
  /// another device of the account will seal it the next time it syncs.
  waitingForKey,
}

/// One device's memory between runs. See [SettingsSyncStates].
class SettingsSyncMemory {
  bool enabled;

  /// The id of the settings file this device last matched.
  String? held;

  /// The hash of every item of that file (`SettingsMerge.hashes`).
  Map<String, String> base;

  /// This device's change counter: the number of its last upload.
  int n;

  /// An upload sent whose answer has not been seen: its number and the hashes
  /// of what it carried.
  int? pendingN;
  Map<String, String>? pendingHashes;

  int? lastOk;

  SettingsSyncMemory({
    this.enabled = false,
    this.held,
    Map<String, String>? base,
    this.n = 0,
    this.pendingN,
    this.pendingHashes,
    this.lastOk,
  }) : base = base ?? {};

  String encode() => jsonEncode({
        'enabled': enabled,
        'held': held,
        'base': base,
        'n': n,
        'pending_n': pendingN,
        'pending': pendingHashes,
        'last_ok': lastOk,
      });

  factory SettingsSyncMemory.decode(String? s) {
    if (s == null) return SettingsSyncMemory();
    try {
      final j = jsonDecode(s) as Map<String, dynamic>;
      return SettingsSyncMemory(
        enabled: j['enabled'] == true,
        held: j['held'] as String?,
        base: (j['base'] as Map?)?.cast<String, String>(),
        n: (j['n'] as int?) ?? 0,
        pendingN: j['pending_n'] as int?,
        pendingHashes: (j['pending'] as Map?)?.cast<String, String>(),
        lastOk: j['last_ok'] as int?,
      );
    } catch (_) {
      return SettingsSyncMemory();
    }
  }

  static Future<SettingsSyncMemory> load(AppDatabase db, String session) async =>
      SettingsSyncMemory.decode(await db.getSettingsSyncState(session));

  Future<void> save(AppDatabase db, String session) =>
      db.putSettingsSyncState(session, encode());
}

/// One run of the settings sync for one device. The rules (model-checked):
///
/// 1. The device's unsent changes are the difference between what it holds
///    and the last file it matched ([SettingsSyncMemory.base]).
/// 2. A run downloads the server's current file and applies those changes on
///    top of it; the result becomes the local state.
/// 3. With nothing to send, the run ends there.
/// 4. Otherwise it uploads the result, naming the file it was built on.
/// 5. Accepted: the result is the new base.
/// 6. Refused (another device uploaded first): back to 2.
/// 7. A change to an item of a list that is gone is dropped.
/// 8. Every upload has a number, counted per device, and the file records
///    each device's last number. An upload whose answer was lost is
///    recognised that way and not applied a second time.
///
/// The key: the file's body is encrypted with one settings key; the header
/// holds a copy sealed to each device. A device without a copy adds a request
/// to the header; a device with one seals copies for the requests of devices
/// the chain lists, and makes a new key when a device in the header is no
/// longer on the chain.
class SettingsSyncRun {
  final AppDatabase db;
  final String session; // as the database stores it
  final String account;
  final Uint8List privKey; // the session key's 32 bytes
  final SettingsSyncPort port;

  /// Called with the accounts a run starred that this device does not hold as
  /// a contact yet.
  final Future<void> Function(List<String> accounts)? onMissingContacts;

  SettingsSyncRun({
    required this.db,
    required this.session,
    required this.account,
    required this.privKey,
    required this.port,
    this.onMissingContacts,
  });

  static const int _maxAttempts = 6;

  String get _me => SettingsFileCodec.addressOf(_myPub);
  Uint8List get _myPub => SettingsFileCodec.publicKeyOf(privKey);

  /// True when the last run changed local rows (lists, bookmarks, stars).
  bool localChanged = false;

  /// What changed locally in the last run (for the log): `kind: count`, then
  /// the first few keys, `+` written and `-` removed.
  String localChangeSummary = '';

  /// Items of the file the last run could not store on this device.
  List<String> notStored = const [];

  Future<SettingsSyncOutcome> run() async {
    for (var attempt = 0; attempt < _maxAttempts; attempt++) {
      try {
        return await _once();
      } on SettingsStaleException {
        continue; // rule 6
      }
    }
    throw Exception('settings sync: the file kept changing, gave up for now');
  }

  Future<SettingsSyncOutcome> _once() async {
    final state = await SettingsSyncMemory.load(db, session);
    var local = await db.readSettingsSnapshot(session);
    final currentId = await port.currentFileId();

    // ---- No file yet: this device makes the first one.
    if (currentId == null) {
      final key = SettingsFileCodec.newKey();
      final n = state.n + 1;
      state
        ..n = n
        ..pendingN = n
        ..pendingHashes = SettingsMerge.hashes(local);
      await state.save(db, session);
      final id = await port.upload(
        SettingsFileCodec.pack(
          account: account,
          epoch: 1,
          key: key,
          keys: [SettingsFileCodec.seal(key, _myPub)],
          body: _body(local, {_me: n}),
        ),
        null,
      );
      await _accepted(state, id, local);
      return SettingsSyncOutcome.synced;
    }

    // ---- There is a file.
    final file = SettingsFileCodec.parse(await port.download(currentId));
    var key = SettingsFileCodec.unsealKey(file, privKey);
    if (key == null) {
      if (!file.header.requests.any((r) => r.session == _me)) {
        await port.upload(
          SettingsFileCodec.build(
            file.header.copyWith(requests: [
              ...file.header.requests,
              SettingsKeyRequest.of(_myPub),
            ]),
            file.ciphertext,
          ),
          currentId,
        );
      }
      return SettingsSyncOutcome.waitingForKey;
    }
    final body = jsonDecode(utf8.decode(SettingsFileCodec.open(file, key)))
        as Map<String, dynamic>;
    final server = <String, Map<String, dynamic>>{
      for (final e in (body['items'] as Map<String, dynamic>).entries)
        e.key: (e.value as Map).cast<String, dynamic>()
    };
    final done = (body['done'] as Map?)?.cast<String, dynamic>() ?? {};

    // Rule 8: was an upload of mine accepted without my hearing of it?
    if (state.pendingN != null) {
      final mine = (done[_me] as int?) ?? 0;
      if (mine >= state.pendingN! && state.pendingHashes != null) {
        state.base = state.pendingHashes!;
      }
      state
        ..pendingN = null
        ..pendingHashes = null;
    }

    // First sync of this device: lists every device makes by itself
    // ("Following", the default bookmark list) become one list.
    if (state.held == null) {
      await db.adoptSettingsListIds(session, server);
      local = await db.readSettingsSnapshot(session);
    }

    final changes = SettingsMerge.changesSince(state.base, local);
    final merged = SettingsMerge.apply(changes, server);

    // The devices: drop the ones the chain no longer lists, seal for the ones
    // that asked.
    final valid = await port.validSessions();
    var keys = file.header.keys;
    var rotate = false;
    var sealed = false;
    if (valid != null) {
      if (!valid.contains(_me)) {
        throw Exception('settings sync: this device is no longer on the account');
      }
      final kept = keys.where((k) => valid.contains(k.session)).toList();
      rotate = kept.length != keys.length;
      keys = kept;
      final asking = file.header.requests.where((r) =>
          valid.contains(r.session) && !keys.any((k) => k.session == r.session));
      if (rotate) {
        // A device left: a new key, sealed for the ones that remain.
        key = SettingsFileCodec.newKey();
        keys = [
          for (final k in keys) SettingsFileCodec.seal(key, k.pubKey),
          for (final r in asking) SettingsFileCodec.seal(key, r.pubKey),
        ];
        sealed = true;
      } else if (asking.isNotEmpty) {
        keys = [
          ...keys,
          for (final r in asking) SettingsFileCodec.seal(key, r.pubKey),
        ];
        sealed = true;
      }
    }

    // Take the server's side: local rows and the base move together, in one
    // transaction, so a stop between the two can not make the server's items
    // look like changes of this device.
    final serverMoved = currentId != state.held;
    late final List<String> missing;
    // Items this device could not write (a starred account it does not hold
    // as a contact yet). They stay out of the base, so their absence here is
    // not read as "this device removed them"; the next run tries again.
    var unapplied = <String>{};
    Map<String, String> known(Map<String, Map<String, dynamic>> items) =>
        SettingsMerge.hashes(items)..removeWhere((k, _) => unapplied.contains(k));
    await db.transaction(() async {
      missing = await db.writeSettingsSnapshot(session, from: local, to: merged);
      unapplied = {for (final m in missing) 'st:${m.toLowerCase()}'};
      state
        ..held = currentId
        ..base = known(server);
      await state.save(db, session);
    });
    // What this run wrote. An item it could not write (see [unapplied]) is
    // not a change: counting it made every run report one, and the screens
    // reload on each report.
    final written = SettingsMerge.changesSince(SettingsMerge.hashes(local), {
      for (final e in merged.entries)
        if (!unapplied.contains(e.key)) e.key: e.value
    });
    if (written.isNotEmpty) {
      localChanged = true;
      final kinds = <String, int>{};
      for (final k in written.keys) {
        final kind = k.contains(SettingsMerge.childSep)
            ? '${k.split(':').first}|${k.split(SettingsMerge.childSep)[1].split(':').first}'
            : k.split(':').first;
        kinds[kind] = (kinds[kind] ?? 0) + 1;
      }
      String short(String k) => k.length > 70 ? '${k.substring(0, 70)}...' : k;
      localChangeSummary =
          '${kinds.entries.map((e) => '${e.key}: ${e.value}').join(', ')}'
          ' | ${written.entries.take(6).map((e) => '${e.value == null ? '-' : '+'}${short(e.key)}').join(' ')}';
    }
    notStored = unapplied.toList();
    if (missing.isNotEmpty) await onMissingContacts?.call(missing);

    if (changes.isEmpty && !sealed) {
      state.lastOk = DateTime.now().millisecondsSinceEpoch;
      await state.save(db, session);
      return serverMoved
          ? SettingsSyncOutcome.synced
          : SettingsSyncOutcome.upToDate;
    }

    // Send.
    final n = state.n + 1;
    state
      ..n = n
      ..pendingN = n
      ..pendingHashes = known(merged);
    await state.save(db, session);
    final newDone = <String, dynamic>{
      for (final e in done.entries)
        if (valid == null || valid.contains(e.key)) e.key: e.value,
      _me: n,
    };
    final id = await port.upload(
      SettingsFileCodec.pack(
        account: account,
        epoch: file.header.epoch + (rotate ? 1 : 0),
        key: key,
        keys: keys,
        body: _body(merged, newDone),
      ),
      currentId,
    );
    await _accepted(state, id, merged);
    state.base = known(merged);
    await state.save(db, session);
    return SettingsSyncOutcome.synced;
  }

  Uint8List _body(Map<String, Map<String, dynamic>> items,
          Map<String, dynamic> done) =>
      Uint8List.fromList(utf8.encode(jsonEncode({'items': items, 'done': done})));

  Future<void> _accepted(SettingsSyncMemory state, String id,
      Map<String, Map<String, dynamic>> items) async {
    state
      ..held = id
      ..base = SettingsMerge.hashes(items)
      ..pendingN = null
      ..pendingHashes = null
      ..lastOk = DateTime.now().millisecondsSinceEpoch;
    await state.save(db, session);
  }
}

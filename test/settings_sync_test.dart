/// The settings sync, end to end between devices, with the server and the
/// chain replaced by one in-memory object: the file format, the keys, the
/// merge rules, and the cases the model check found.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:publicos_core/src/database/database.dart';
import 'package:publicos_core/src/database/settings_snapshot.dart';
import 'package:publicos_core/src/utils/settings_file_codec.dart';
import 'package:publicos_core/src/utils/settings_sync_run.dart';

const _account = '0x00000000000000000000000000000000000000aa';
const _feed = 'https://s.test/a/feed/json';

/// The server (one settings file, "only an upload built on the current file")
/// and the chain's list of devices.
class _Server {
  String? id;
  Uint8List? bytes;
  int _next = 0;
  int uploads = 0;
  Set<String> valid = {};
}

class _Port implements SettingsSyncPort {
  final _Server s;

  /// The next accepted upload's answer is lost (no signal, app closed).
  bool loseNextAnswer = false;
  _Port(this.s);

  @override
  Future<String?> currentFileId() async => s.id;
  @override
  Future<Uint8List> download(String id) async {
    if (id != s.id) throw Exception('gone');
    return s.bytes!;
  }

  @override
  Future<String> upload(Uint8List file, String? replaces) async {
    if (replaces != s.id) throw SettingsStaleException(s.id ?? '');
    s.id = 'v${++s._next}';
    s.bytes = file;
    s.uploads++;
    if (loseNextAnswer) {
      loseNextAnswer = false;
      throw Exception('answer lost');
    }
    return s.id!;
  }

  @override
  Future<Set<String>?> validSessions() async => s.valid;
}

class _Device {
  final AppDatabase db = AppDatabase(NativeDatabase.memory());
  final Uint8List key;
  final _Port port;
  final List<String> missing = [];
  late final String session = SettingsFileCodec.addressOf(
      SettingsFileCodec.publicKeyOf(key));

  _Device(int seed, _Server s)
      : key = Uint8List.fromList(List.generate(32, (i) => (i * 7 + seed) & 0xff)),
        port = _Port(s) {
    s.valid.add(session);
  }

  Future<SettingsSyncOutcome> sync() => SettingsSyncRun(
        db: db,
        session: session,
        account: _account,
        privKey: key,
        port: port,
        onMissingContacts: (a) async => missing.addAll(a),
      ).run();

  Future<int> list(String name) async {
    final all = await db.getListsForSession(session);
    final found = all.where((l) => l.name == name);
    if (found.isNotEmpty) return found.first.id;
    return db.insertList(FeedListsCompanion.insert(
        name: name, sessionAddress: session, createdAt: 1, updatedAt: 1));
  }

  Future<void> addFeed(String listName, String url) async {
    final id = await list(listName);
    await db.insertListFeed(
        ListFeedsCompanion.insert(listId: id, feedUrl: url, addedAt: 1));
  }

  Future<void> removeFeed(String listName, String url) async =>
      db.deleteListFeedByUrl(await list(listName), url);

  Future<Set<String>> feeds(String listName) async {
    final all = await db.getListsForSession(session);
    final found = all.where((l) => l.name == listName);
    if (found.isEmpty) return {};
    return (await db.getFeedsForList(found.first.id))
        .map((f) => f.feedUrl)
        .toSet();
  }

  Future<void> bookmark(String uid, String listName) async {
    final lists = await db.getBookmarkLists(session);
    final l = lists.where((x) => x.name == listName).firstOrNull ??
        await db.insertBookmarkList(sessionAddr: session, name: listName);
    await db.setBookmarkLists(
        BookmarkedPostsCompanion.insert(
          postUid: uid,
          title: 't',
          feedUrl: const Value(_feed),
          postJson: '{"id":"$uid"}',
          sessionAddress: session,
          bookmarkedAt: 5,
          updatedAt: 5,
        ),
        {l.id},
        session);
  }

  Future<Map<String, Set<String>>> bookmarks() async {
    final out = <String, Set<String>>{};
    for (final l in await db.getBookmarkLists(session)) {
      out[l.name] = (await db.getBookmarkedPostsInList(l.id))
          .map((b) => b.postUid)
          .toSet();
    }
    return out;
  }
}

void main() {
  group('file format', () {
    final k1 = Uint8List.fromList(List.generate(32, (i) => i + 1));
    final k2 = Uint8List.fromList(List.generate(32, (i) => i + 50));
    final pub1 = SettingsFileCodec.publicKeyOf(k1);
    final pub2 = SettingsFileCodec.publicKeyOf(k2);

    test('each sealed device opens it; a stranger and a changed header do not',
        () {
      final key = SettingsFileCodec.newKey();
      final body = Uint8List.fromList(utf8.encode('{"items":{}}'));
      final bytes = SettingsFileCodec.pack(
          account: _account,
          epoch: 3,
          key: key,
          keys: [SettingsFileCodec.seal(key, pub1)],
          body: body);
      final f = SettingsFileCodec.parse(bytes);
      expect(f.header.epoch, 3);
      expect(SettingsFileCodec.open(f, SettingsFileCodec.unsealKey(f, k1)!),
          body);
      expect(SettingsFileCodec.unsealKey(f, k2), isNull);
      expect(() => SettingsFileCodec.open(f, SettingsFileCodec.newKey()),
          throwsA(isA<SettingsKeyException>()));

      // A keyless device adds its request without touching the body.
      final asked = SettingsFileCodec.parse(SettingsFileCodec.build(
          f.header.copyWith(requests: [SettingsKeyRequest.of(pub2)]),
          f.ciphertext));
      expect(SettingsFileCodec.open(asked, key), body);
      expect(asked.header.requests.single.session,
          SettingsFileCodec.addressOf(pub2));

      // The account and the epoch are bound into the encryption.
      final h = jsonDecode(utf8.decode(bytes.sublist(8, 8 + ByteData.sublistView(bytes, 4, 8).getUint32(0))))
          as Map<String, dynamic>;
      h['epoch'] = 4;
      final forged = SettingsFileCodec.build(
          SettingsFileHeader.fromJson(h), f.ciphertext);
      expect(() => SettingsFileCodec.open(SettingsFileCodec.parse(forged), key),
          throwsA(isA<SettingsKeyException>()));
      expect(() => SettingsFileCodec.parse(Uint8List.fromList([1, 2, 3])),
          throwsFormatException);
    });

    test('an entry can not name one device and carry another key', () {
      final e = SettingsFileCodec.seal(SettingsFileCodec.newKey(), pub1).toJson();
      e['session'] = SettingsFileCodec.addressOf(pub2);
      expect(() => SettingsKeyEntry.fromJson(e), throwsFormatException);
    });
  });

  group('two devices', () {
    late _Server server;
    late _Device a, b;

    setUp(() {
      server = _Server();
      a = _Device(1, server);
      b = _Device(2, server);
    });
    tearDown(() async {
      await a.db.close();
      await b.db.close();
    });

    /// A has a file with one list; B joins and is given the key.
    Future<void> paired() async {
      await a.addFeed('Following', 'https://x.test/1');
      expect(await a.sync(), SettingsSyncOutcome.synced);
      expect(await b.sync(), SettingsSyncOutcome.waitingForKey);
      expect(await b.sync(), SettingsSyncOutcome.waitingForKey,
          reason: 'asking twice changes nothing');
      final before = server.uploads;
      expect(await a.sync(), SettingsSyncOutcome.synced,
          reason: 'A seals a copy for B');
      expect(server.uploads, before + 1);
      expect(await b.sync(), SettingsSyncOutcome.synced);
      await a.sync(); // takes what B brought, if anything
      expect(await a.sync(), SettingsSyncOutcome.upToDate);
      expect(await b.sync(), SettingsSyncOutcome.upToDate);
    }

    test('a second device asks for the key, gets it, and receives everything',
        () async {
      await a.bookmark('p1', 'Saved');
      await paired();
      expect(await b.feeds('Following'), {'https://x.test/1'});
      expect(await b.bookmarks(), {
        'Saved': {'p1'}
      });
      final copy = await b.db.getBookmarkedPost('p1', _feed, b.session);
      expect(copy!.postJson, '{"id":"p1"}', reason: 'the full copy travels');
    });

    test('lists both devices made on their own become one list', () async {
      await b.addFeed('Following', 'https://x.test/b');
      await b.bookmark('pb', 'Saved');
      await a.bookmark('pa', 'Saved');
      await paired();
      expect((await b.db.getListsForSession(b.session)).length, 1);
      expect((await b.db.getBookmarkLists(b.session)).length, 1);
      expect(await b.feeds('Following'),
          {'https://x.test/1', 'https://x.test/b'});
      await a.sync();
      expect(await a.feeds('Following'),
          {'https://x.test/1', 'https://x.test/b'});
      expect(await a.bookmarks(), {
        'Saved': {'pa', 'pb'}
      });
      expect((await a.db.getListsForSession(a.session)).length, 1);
    });

    test('changes made offline on both devices all survive', () async {
      await paired();
      await a.addFeed('Following', 'https://x.test/a2');
      await a.removeFeed('Following', 'https://x.test/1');
      await b.addFeed('Following', 'https://x.test/b2');
      await b.addFeed('News', 'https://x.test/n');
      await b.bookmark('pb', 'Work');
      await a.sync();
      await b.sync();
      await a.sync();
      for (final d in [a, b]) {
        expect(await d.feeds('Following'),
            {'https://x.test/a2', 'https://x.test/b2'});
        expect(await d.feeds('News'), {'https://x.test/n'});
        expect((await d.bookmarks())['Work'], {'pb'});
      }
      expect(await a.sync(), SettingsSyncOutcome.upToDate);
      expect(await b.sync(), SettingsSyncOutcome.upToDate);
    });

    test('for one item, the change that reaches the server last decides',
        () async {
      await paired();
      await a.removeFeed('Following', 'https://x.test/1');
      await a.sync();
      // B has not synced: it still holds the feed, and changes another item.
      await b.addFeed('Following', 'https://x.test/other');
      await b.sync();
      expect(await b.feeds('Following'), {'https://x.test/other'},
          reason: "B did not touch the feed A removed, so A's removal holds");
      // B puts it back on purpose: that is a later change, and it wins.
      await b.addFeed('Following', 'https://x.test/1');
      await b.sync();
      await a.sync();
      expect(await a.feeds('Following'),
          {'https://x.test/other', 'https://x.test/1'});
    });

    test('a lost answer does not bring back what another device removed since',
        () async {
      await paired();
      // The model's break: A adds X, the server takes it, A never hears.
      await a.addFeed('Following', 'https://x.test/X');
      a.port.loseNextAnswer = true;
      await expectLater(a.sync(), throwsA(anything));
      // B receives X, removes it, uploads.
      await b.sync();
      expect(await b.feeds('Following'), contains('https://x.test/X'));
      await b.removeFeed('Following', 'https://x.test/X');
      await b.sync();
      // A syncs again: X must stay removed, on the server and on A.
      await a.sync();
      expect(await a.feeds('Following'), {'https://x.test/1'});
      await b.sync();
      expect(await b.feeds('Following'), {'https://x.test/1'});
      expect(await a.sync(), SettingsSyncOutcome.upToDate);
    });

    test('a lost answer for an upload the server never took is sent again',
        () async {
      await paired();
      await a.addFeed('Following', 'https://x.test/X');
      // B uploads first, so A's upload is refused once and retried in the run.
      await b.addFeed('Following', 'https://x.test/Y');
      await b.sync();
      await a.sync();
      await b.sync();
      for (final d in [a, b]) {
        expect(await d.feeds('Following'),
            {'https://x.test/1', 'https://x.test/X', 'https://x.test/Y'});
      }
    });

    test('an item added to a list another device deleted is dropped',
        () async {
      await paired();
      await a.addFeed('News', 'https://x.test/n1');
      await a.sync();
      await b.sync();
      final newsOnA = await a.list('News');
      await a.db.deleteList(newsOnA);
      await a.sync();
      await b.addFeed('News', 'https://x.test/n2');
      await b.sync();
      expect(await b.feeds('News'), isEmpty);
      expect(
          (await b.db.getListsForSession(b.session)).map((l) => l.name),
          ['Following']);
      final snap = await b.db.readSettingsSnapshot(b.session);
      expect(snap.keys.where((k) => k.contains('n2')), isEmpty);
    });

    test('a bookmark copy refreshed on one device is not a change to send',
        () async {
      await a.bookmark('p1', 'Saved');
      await paired();
      await b.db.updateBookmarkedPostRefresh(
          postUid: 'p1',
          feedUrl: _feed,
          sessionAddr: b.session,
          postJson: '{"id":"p1","edited":true}',
          updatedAt: 99,
          unavailable: false);
      final before = server.uploads;
      expect(await b.sync(), SettingsSyncOutcome.upToDate);
      expect(server.uploads, before);
      // And removing the bookmark still travels.
      await b.db.deleteBookmarkedPost('p1', _feed, b.session);
      await b.sync();
      await a.sync();
      expect((await a.bookmarks())['Saved'], isEmpty);
    });

    // An item of the file no device can store: a place in a bookmark list
    // whose bookmark is gone. A removes the bookmark while B, offline, moves
    // it to another list, so the file ends with the place and no bookmark.
    // Each device reads its own missing row as a removal and takes the place
    // out of the file. That removes nothing a user holds.
    test('a place in a list whose bookmark is gone leaves the file and takes '
        'nothing else with it', () async {
      await a.bookmark('p1', 'Saved');
      await a.bookmark('p2', 'Saved');
      await paired();
      await a.db.deleteBookmarkedPost('p1', _feed, a.session);
      await b.bookmark('p1', 'Work');
      await a.sync();
      await b.sync();
      Future<Map<String, dynamic>> items() async {
        final file = SettingsFileCodec.parse(server.bytes!);
        final key = SettingsFileCodec.unsealKey(file, a.key)!;
        return (jsonDecode(utf8.decode(SettingsFileCodec.open(file, key)))
            as Map<String, dynamic>)['items'] as Map<String, dynamic>;
      }

      bool orphan(String k) => k.contains('|b:p1');
      expect((await items()).keys.where(orphan), isNotEmpty,
          reason: 'the file holds the place without its bookmark');
      expect((await items()).keys.any((k) => k.startsWith('bm:p1')), isFalse);

      // A few rounds: both settle, and the uploads stop.
      for (var i = 0; i < 3; i++) {
        await a.sync();
        await b.sync();
      }
      final before = server.uploads;
      expect(await a.sync(), SettingsSyncOutcome.upToDate);
      expect(await b.sync(), SettingsSyncOutcome.upToDate);
      expect(server.uploads, before);
      expect((await items()).keys.where(orphan), isEmpty);

      // What the users hold is all there: the other bookmark, both lists.
      for (final d in [a, b]) {
        final held = await d.bookmarks();
        expect(held['Saved'], {'p2'});
        expect(held['Work'], isEmpty);
      }
      expect((await items()).keys.any((k) => k.startsWith('bm:p2')), isTrue);
    });

    test('a removed device gets a new key it can not open', () async {
      await paired();
      final oldKey = SettingsFileCodec.unsealKey(
          SettingsFileCodec.parse(server.bytes!), b.key)!;
      server.valid.remove(b.session);
      await a.addFeed('Following', 'https://x.test/after');
      await a.sync();
      final f = SettingsFileCodec.parse(server.bytes!);
      expect(f.header.epoch, 2);
      expect(f.header.keys.map((k) => k.session), [a.session]);
      expect(SettingsFileCodec.unsealKey(f, b.key), isNull);
      expect(() => SettingsFileCodec.open(f, oldKey),
          throwsA(isA<SettingsKeyException>()));
      expect(SettingsFileCodec.unsealKey(f, a.key), isNotNull);
      // B asks again; A does not seal for a device the chain does not list.
      expect(await b.sync(), SettingsSyncOutcome.waitingForKey);
      await a.sync();
      expect(await b.sync(), SettingsSyncOutcome.waitingForKey);
    });

    test('a starred contact this device does not hold is handed to the caller',
        () async {
      const star = '0x00000000000000000000000000000000000000bb';
      await a.db.into(a.db.contacts).insert(ContactsCompanion.insert(
          displayName: 'bb',
          updatedAt: 1,
          sessionAddress: a.session,
          publicosAddress: const Value(star),
          bookmarked: const Value(true)));
      await paired();
      // B is told on every run until it holds the contact.
      expect(b.missing.toSet(), {star});
      // And B not holding it is not a removal: A keeps its star, the file too.
      await b.addFeed('Following', 'https://x.test/b');
      await b.sync();
      await a.sync();
      final onA = await a.db.readSettingsSnapshot(a.session);
      expect(onA.containsKey('st:$star'), isTrue);
      // Once B holds the contact, the star lands.
      await b.db.into(b.db.contacts).insert(ContactsCompanion.insert(
          displayName: 'bb',
          updatedAt: 1,
          sessionAddress: b.session,
          publicosAddress: const Value(star)));
      await b.sync();
      final onB = await b.db.readSettingsSnapshot(b.session);
      expect(onB.containsKey('st:$star'), isTrue);
      // Un-starring on B then travels to A.
      await b.db.setContactStarred(b.session, star, false);
      await b.sync();
      await a.sync();
      expect(
          (await a.db.readSettingsSnapshot(a.session)).containsKey('st:$star'),
          isFalse);
    });
  });
}

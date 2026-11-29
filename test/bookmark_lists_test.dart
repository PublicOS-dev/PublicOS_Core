/// Bookmark lists (v37) and the list id across devices.
///
/// Two halves:
/// 1. The upgrade: a real v36 file written with raw SQL, opened through
///    AppDatabase so the ladder runs as on a device. Reading lists get their
///    `sync_id`, the two new tables exist, and the bookmarks already stored
///    are kept and join the default list on first use.
/// 2. The rules on a fresh database: a bookmark can be in several lists, it is
///    deleted when it leaves its last one, deleting a list keeps the bookmarks
///    that are also elsewhere.
library;

import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:publicos_core/src/database/database.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

const _session = '0xEA6ac90E1010FEfB9EDb11E60B750D4A9350d95a';
const _other = '0x1111111111111111111111111111111111111111';

BookmarkedPostsCompanion _post(String uid, {String session = _session}) =>
    BookmarkedPostsCompanion.insert(
      postUid: uid,
      title: 'title $uid',
      feedUrl: const Value('https://s.test/a/feed/json'),
      postJson: '{"id":"$uid"}',
      sessionAddress: session,
      bookmarkedAt: 1000,
      updatedAt: 1000,
    );

void main() {
  group('upgrade from v36', () {
    late Directory dir;
    late File file;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('bml_');
      file = File('${dir.path}${Platform.pathSeparator}app.db');
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('lists get sync ids, old bookmarks are kept and join the default list',
        () async {
      final raw = sql.sqlite3.open(file.path);
      raw.execute('''
        CREATE TABLE feed_lists (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          icon TEXT,
          session_address TEXT NOT NULL,
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL,
          is_single INTEGER NOT NULL DEFAULT 0
        )''');
      raw.execute('''
        CREATE TABLE bookmarked_posts (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          post_uid TEXT NOT NULL,
          title TEXT NOT NULL,
          feed_url TEXT,
          post_json TEXT NOT NULL,
          session_address TEXT NOT NULL,
          bookmarked_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL,
          unavailable INTEGER NOT NULL DEFAULT 0,
          etag TEXT,
          UNIQUE (post_uid, feed_url, session_address)
        )''');
      for (final name in ['Following', 'News']) {
        raw.execute(
            "INSERT INTO feed_lists (name, session_address, created_at, updated_at) VALUES ('$name', '$_session', 1, 1)");
      }
      for (final uid in ['p1', 'p2']) {
        raw.execute(
            "INSERT INTO bookmarked_posts (post_uid, title, feed_url, post_json, session_address, bookmarked_at, updated_at) VALUES ('$uid', 't', 'https://s.test/a/feed/json', '{}', '$_session', 5, 5)");
      }
      raw.execute(
          "INSERT INTO bookmarked_posts (post_uid, title, feed_url, post_json, session_address, bookmarked_at, updated_at) VALUES ('p9', 't', NULL, '{}', '$_other', 5, 5)");
      raw.execute('PRAGMA user_version = 36');
      raw.dispose();

      final db = AppDatabase(NativeDatabase(file));
      addTearDown(db.close);

      final lists = await db.getListsForSession(_session);
      expect(lists, hasLength(2));
      final ids = lists.map((l) => l.syncId).toSet();
      expect(ids, hasLength(2), reason: 'each list has its own id');
      expect(ids.every((i) => i != null && RegExp(r'^[0-9a-f]{32}$').hasMatch(i)),
          isTrue);

      // A list made after the upgrade gets one too, whoever inserts it.
      final newId = await db.insertList(FeedListsCompanion.insert(
          name: 'Later', sessionAddress: _session, createdAt: 2, updatedAt: 2));
      final later = (await db.getListsForSession(_session))
          .firstWhere((l) => l.id == newId);
      expect(later.syncId, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(ids.contains(later.syncId), isFalse);

      // Nothing was dropped; before the first use there is no bookmark list.
      expect(await db.getBookmarkedPosts(_session), hasLength(2));
      expect(await db.getBookmarkLists(_session), isEmpty);

      final saved = await db.ensureDefaultBookmarkList(_session,
          name: 'Saved', icon: '\u{1F516}');
      expect(saved.name, 'Saved');
      expect(await db.getBookmarkedPostsInList(saved.id), hasLength(2));
      // The other session's bookmark was not pulled into this session's list.
      expect(await db.getBookmarkLists(_other), isEmpty);
      // Asking again makes no second list and no second membership.
      final again =
          await db.ensureDefaultBookmarkList(_session, name: 'X', icon: null);
      expect(again.id, saved.id);
      expect(again.name, 'Saved');
      expect(await db.getBookmarkListCounts(_session), {saved.id: 2});

      final version = await db
          .customSelect('PRAGMA user_version')
          .getSingle()
          .then((r) => r.read<int>('user_version'));
      expect(version, db.schemaVersion);
    });
  });

  group('rules', () {
    late AppDatabase db;
    setUp(() => db = AppDatabase(NativeDatabase.memory()));
    tearDown(() => db.close());

    test('a bookmark lives in several lists and dies with its last one',
        () async {
      final saved = await db.ensureDefaultBookmarkList(_session, name: 'Saved');
      final work = await db.insertBookmarkList(
          sessionAddr: _session, name: 'Work', icon: 'W');
      expect(saved.syncId, isNot(work.syncId));

      await db.setBookmarkLists(_post('p1'), {saved.id, work.id}, _session);
      await db.setBookmarkLists(_post('p2'), {work.id}, _session);
      expect(await db.getBookmarkedPosts(_session), hasLength(2));
      expect(await db.getBookmarkListCounts(_session),
          {saved.id: 1, work.id: 2});

      final p1 = (await db.getBookmarkedPost(
          'p1', 'https://s.test/a/feed/json', _session))!;
      expect(await db.getListIdsForBookmark(p1.id), {saved.id, work.id});

      // Saving again does not rewrite the stored copy.
      await db.updateBookmarkedPostRefresh(
          postUid: 'p1',
          feedUrl: 'https://s.test/a/feed/json',
          sessionAddr: _session,
          postJson: '{"refreshed":true}',
          updatedAt: 2000,
          unavailable: false);
      await db.setBookmarkLists(_post('p1'), {saved.id}, _session);
      final kept = (await db.getBookmarkedPost(
          'p1', 'https://s.test/a/feed/json', _session))!;
      expect(kept.id, p1.id);
      expect(kept.postJson, '{"refreshed":true}');
      expect(await db.getListIdsForBookmark(p1.id), {saved.id});

      // Out of its last list: the bookmark is gone.
      expect(await db.removeBookmarkFromList(p1.id, saved.id), isTrue);
      expect(
          await db.isPostBookmarked(
              'p1', 'https://s.test/a/feed/json', _session),
          isFalse);

      // An empty set removes the bookmark and its memberships.
      await db.setBookmarkLists(_post('p2'), {}, _session);
      expect(await db.getBookmarkedPosts(_session), isEmpty);
      expect(await db.getBookmarkListCounts(_session), isEmpty);
    });

    test('deleting a list keeps the bookmarks that are also elsewhere',
        () async {
      final saved = await db.ensureDefaultBookmarkList(_session, name: 'Saved');
      final work =
          await db.insertBookmarkList(sessionAddr: _session, name: 'Work');
      await db.setBookmarkLists(_post('both'), {saved.id, work.id}, _session);
      await db.setBookmarkLists(_post('only'), {work.id}, _session);

      await db.updateBookmarkList(work.id, name: 'Office');
      final renamed = (await db.getBookmarkLists(_session))
          .firstWhere((l) => l.id == work.id);
      expect(renamed.name, 'Office');
      expect(renamed.syncId, work.syncId, reason: 'a rename keeps the id');

      expect(await db.deleteBookmarkList(work.id), 1);
      final left = await db.getBookmarkedPosts(_session);
      expect(left.map((b) => b.postUid), ['both']);
      expect(await db.getBookmarkListCounts(_session), {saved.id: 1});
    });

    test('un-bookmarking the old way clears the memberships too', () async {
      final saved = await db.ensureDefaultBookmarkList(_session, name: 'Saved');
      await db.setBookmarkLists(_post('p1'), {saved.id}, _session);
      expect(
          await db.deleteBookmarkedPost(
              'p1', 'https://s.test/a/feed/json', _session),
          1);
      expect(await db.getBookmarkListCounts(_session), isEmpty);

      // A bookmark saved by a caller that knows no lists joins the default
      // list the next time the lists are asked for.
      await db.upsertBookmarkedPost(_post('legacy'));
      await db.ensureDefaultBookmarkList(_session, name: 'Saved');
      expect(await db.getBookmarkListCounts(_session), {saved.id: 1});
    });
  });
}

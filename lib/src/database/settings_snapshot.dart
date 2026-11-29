import 'package:drift/drift.dart';

import '../utils/settings_file_codec.dart';
import 'database.dart';

/// The synced settings of one session as a flat map, and back.
///
/// This is the only place that knows how a reading list, a bookmark or a
/// starred contact is written in the settings file (`SettingsFileCodec`,
/// `SettingsMerge`). Item keys:
///
/// | Key | Value |
/// |---|---|
/// | `rl:<list sync id>` | a reading list: name, icon, single |
/// | `rl:<id>|f:<feed url>` | a feed stored in it |
/// | `rl:<id>|a:<account>` | an account followed in it |
/// | `rl:<id>|m:<account>:<record key>` | a channel muted in it |
/// | `bl:<list sync id>` | a bookmark list: name, icon |
/// | `bl:<id>|b:<post uid> <feed url>` | a bookmark's place in it |
/// | `bm:<post uid> <feed url>` | a bookmark: the stored copy of the post |
/// | `st:<account>` | a starred contact |
///
/// Every id inside a key is percent-encoded, so `|` only ever separates a
/// list from an item inside it.
extension SettingsSnapshot on AppDatabase {
  static String _e(String s) => Uri.encodeComponent(s);
  static String _bmId(String postUid, String? feedUrl) =>
      '${_e(postUid)} ${_e(feedUrl ?? '')}';

  /// Everything of [session] that syncs, as `key -> value`.
  Future<Map<String, Map<String, dynamic>>> readSettingsSnapshot(
      String session) async {
    final out = <String, Map<String, dynamic>>{};

    // Reading lists. A list with no sync id yet (made by a caller that went
    // around `insertList`) gets one now.
    await customStatement(
        'UPDATE feed_lists SET sync_id = lower(hex(randomblob(16))) '
        'WHERE sync_id IS NULL AND session_address = ?',
        [session]);
    for (final l in await getListsForSession(session)) {
      final k = 'rl:${l.syncId}';
      out[k] = {
        'name': l.name,
        'icon': l.icon,
        'single': l.isSingle,
        'created': l.createdAt,
        '_volatile': ['created'],
      };
      for (final f in await getFeedsForList(l.id)) {
        out['$k|f:${_e(f.feedUrl)}'] = {
          'url': f.feedUrl,
          'title': f.feedTitle,
          'description': f.feedDescription,
          'found_at': f.feedFoundAtAccountAddress,
          'record_key': f.feedRecordKey,
          'added': f.addedAt,
        };
      }
      for (final a in await listFollowedAccounts(session: session, listId: l.id)) {
        out['$k|a:${a.accountAddress.toLowerCase()}'] = {
          'account': a.accountAddress,
          // Each device stamps its own time when it writes the row.
          'at': a.followedAt,
          '_volatile': ['at'],
        };
      }
      final muted = await (select(mutedChannels)
            ..where((r) =>
                r.sessionAddress.equals(session) & r.listId.equals(l.id)))
          .get();
      for (final m in muted) {
        out['$k|m:${m.accountAddress.toLowerCase()}:${_e(m.recordKey)}'] = {
          'account': m.accountAddress,
          'record_key': m.recordKey,
          'at': m.mutedAt,
          '_volatile': ['at'],
        };
      }
    }

    // Bookmarks and their lists.
    final bookmarks = await getBookmarkedPosts(session);
    final bmKeyById = <int, String>{};
    for (final b in bookmarks) {
      final id = _bmId(b.postUid, b.feedUrl);
      bmKeyById[b.id] = id;
      out['bm:$id'] = {
        'uid': b.postUid,
        'feed_url': b.feedUrl,
        'title': b.title,
        'at': b.bookmarkedAt,
        // The stored copy. Each device refreshes its own, so it is not part
        // of what makes two devices' bookmarks equal (SettingsMerge.hashItem).
        'post': b.postJson,
        // `at` too: a device that already holds the bookmark keeps its own
        // time, so two devices that bookmarked the same post would never
        // agree on it.
        '_volatile': ['post', 'title', 'at'],
      };
    }
    for (final l in await getBookmarkLists(session)) {
      final k = 'bl:${l.syncId}';
      out[k] = {
        'name': l.name,
        'icon': l.icon,
        'created': l.createdAt,
        '_volatile': ['created'],
      };
      final items = await (select(bookmarkListItems)
            ..where((i) => i.listId.equals(l.id)))
          .get();
      for (final i in items) {
        final id = bmKeyById[i.bookmarkId];
        if (id != null) {
          out['$k|b:$id'] = {
            'at': i.addedAt,
            '_volatile': ['at'],
          };
        }
      }
    }

    // Starred contacts.
    final starred = await customSelect(
      'SELECT publicos_address AS a FROM contacts '
      'WHERE session_address = ? AND bookmarked = 1 AND publicos_address IS NOT NULL',
      variables: [Variable.withString(session)],
      readsFrom: {contacts},
    ).get();
    for (final r in starred) {
      final a = r.read<String>('a');
      out['st:${a.toLowerCase()}'] = {'account': a};
    }
    return out;
  }

  /// A device syncing for the first time holds lists the other devices also
  /// made on their own ("Following", the default bookmark list). So that they
  /// become one list and not two, a local list takes the sync id of the
  /// server's list of the same kind and name, when no local list has that id.
  Future<void> adoptSettingsListIds(
      String session, Map<String, Map<String, dynamic>> server) async {
    Future<void> adopt(String prefix, String table) async {
      final local = await customSelect(
        'SELECT id, sync_id, name FROM $table WHERE session_address = ?',
        variables: [Variable.withString(session)],
      ).get();
      final localIds = local.map((r) => r.read<String?>('sync_id')).toSet();
      final taken = <String>{};
      for (final e in server.entries) {
        if (!e.key.startsWith(prefix) ||
            e.key.contains(SettingsMerge.childSep)) {
          continue;
        }
        final sid = e.key.substring(prefix.length);
        if (localIds.contains(sid)) continue;
        final name = e.value['name'];
        for (final r in local) {
          final lid = r.read<int>('id');
          if (r.read<String>('name') != name || taken.contains('$lid')) continue;
          await customStatement(
              'UPDATE $table SET sync_id = ? WHERE id = ?', [sid, lid]);
          taken.add('$lid');
          break;
        }
      }
    }

    await transaction(() async {
      await adopt('rl:', 'feed_lists');
      await adopt('bl:', 'bookmark_lists');
    });
  }

  /// Changes the local rows of [session] from [from] to [to]: only the items
  /// whose value differs between the two are touched, so a change the user
  /// made after [from] was read is left alone. One transaction.
  ///
  /// Returns the accounts in [to] that are starred but not stored as a
  /// contact on this device: the caller fetches them and stars them.
  Future<List<String>> writeSettingsSnapshot(
    String session, {
    required Map<String, Map<String, dynamic>> from,
    required Map<String, Map<String, dynamic>> to,
  }) async {
    final fromH = SettingsMerge.hashes(from);
    final toH = SettingsMerge.hashes(to);
    final removed = from.keys.where((k) => !to.containsKey(k)).toList();
    final upserts = to.keys.where((k) => fromH[k] != toH[k]).toList();
    final missingContacts = <String>[];
    if (removed.isEmpty && upserts.isEmpty) return missingContacts;

    bool isChild(String k) => k.contains(SettingsMerge.childSep);
    String parentOf(String k) =>
        k.substring(0, k.indexOf(SettingsMerge.childSep));
    String childOf(String k) =>
        k.substring(k.indexOf(SettingsMerge.childSep) + 1);

    await transaction(() async {
      Future<int?> listId(String table, String sid) async {
        final r = await customSelect(
          'SELECT id FROM $table WHERE session_address = ? AND sync_id = ?',
          variables: [Variable.withString(session), Variable.withString(sid)],
        ).getSingleOrNull();
        return r?.read<int>('id');
      }

      Future<int?> bookmarkId(String bmId) async {
        final parts = bmId.split(' ');
        final uid = Uri.decodeComponent(parts[0]);
        final url = parts.length > 1 ? Uri.decodeComponent(parts[1]) : '';
        final row =
            await getBookmarkedPost(uid, url.isEmpty ? null : url, session);
        return row?.id;
      }

      // --- removals: items inside lists first, then bookmarks, lists, stars
      for (final k in removed.where(isChild)) {
        final p = parentOf(k), c = childOf(k), v = from[k]!;
        if (p.startsWith('rl:')) {
          final id = await listId('feed_lists', p.substring(3));
          if (id == null) continue;
          if (c.startsWith('f:')) {
            await deleteListFeedByUrl(id, v['url'] as String);
          } else if (c.startsWith('a:')) {
            await unfollowAccount(
                session: session, account: v['account'] as String, listId: id);
          } else if (c.startsWith('m:')) {
            await unmuteChannel(
                session: session,
                account: v['account'] as String,
                listId: id,
                recordKey: v['record_key'] as String);
          }
        } else if (p.startsWith('bl:') && c.startsWith('b:')) {
          final id = await listId('bookmark_lists', p.substring(3));
          final bid = await bookmarkId(c.substring(2));
          if (id == null || bid == null) continue;
          await (delete(bookmarkListItems)
                ..where((i) => i.listId.equals(id) & i.bookmarkId.equals(bid)))
              .go();
        }
      }
      for (final k in removed.where((k) => !isChild(k))) {
        if (k.startsWith('bm:')) {
          final bid = await bookmarkId(k.substring(3));
          if (bid == null) continue;
          await (delete(bookmarkListItems)
                ..where((i) => i.bookmarkId.equals(bid)))
              .go();
          await (delete(bookmarkedPosts)..where((b) => b.id.equals(bid))).go();
        } else if (k.startsWith('rl:')) {
          final id = await listId('feed_lists', k.substring(3));
          if (id != null) await deleteList(id);
        } else if (k.startsWith('bl:')) {
          final id = await listId('bookmark_lists', k.substring(3));
          if (id == null) continue;
          // Only the list and its places: a bookmark leaves through its own key.
          await (delete(bookmarkListItems)..where((i) => i.listId.equals(id)))
              .go();
          await (delete(bookmarkLists)..where((l) => l.id.equals(id))).go();
        } else if (k.startsWith('st:')) {
          await setContactStarred(session, from[k]!['account'] as String, false);
        }
      }

      // --- additions and changes: lists and bookmarks first, then what is in them
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final k in upserts.where((k) => !isChild(k))) {
        final v = to[k]!;
        if (k.startsWith('rl:')) {
          final sid = k.substring(3);
          final id = await listId('feed_lists', sid);
          if (id == null) {
            await insertList(FeedListsCompanion.insert(
              name: v['name'] as String,
              icon: Value(v['icon'] as String?),
              sessionAddress: session,
              createdAt: (v['created'] as int?) ?? now,
              updatedAt: now,
              isSingle: Value(v['single'] == true),
              syncId: Value(sid),
            ));
          } else {
            await (update(feedLists)..where((l) => l.id.equals(id))).write(
                FeedListsCompanion(
                    name: Value(v['name'] as String),
                    icon: Value(v['icon'] as String?),
                    isSingle: Value(v['single'] == true),
                    updatedAt: Value(now)));
          }
        } else if (k.startsWith('bl:')) {
          final sid = k.substring(3);
          final id = await listId('bookmark_lists', sid);
          if (id == null) {
            await into(bookmarkLists).insert(BookmarkListsCompanion.insert(
              syncId: sid,
              name: v['name'] as String,
              icon: Value(v['icon'] as String?),
              sessionAddress: session,
              createdAt: (v['created'] as int?) ?? now,
              updatedAt: now,
            ));
          } else {
            await (update(bookmarkLists)..where((l) => l.id.equals(id))).write(
                BookmarkListsCompanion(
                    name: Value(v['name'] as String),
                    icon: Value(v['icon'] as String?),
                    updatedAt: Value(now)));
          }
        } else if (k.startsWith('bm:')) {
          final uid = v['uid'] as String;
          final url = v['feed_url'] as String?;
          // A copy this device already holds is kept: it is refreshed here.
          if (await getBookmarkedPost(uid, url, session) != null) continue;
          final at = (v['at'] as int?) ?? now;
          await into(bookmarkedPosts).insert(BookmarkedPostsCompanion.insert(
            postUid: uid,
            title: (v['title'] as String?) ?? '',
            feedUrl: Value(url),
            postJson: (v['post'] as String?) ?? '{}',
            sessionAddress: session,
            bookmarkedAt: at,
            updatedAt: at,
          ));
        } else if (k.startsWith('st:')) {
          final account = v['account'] as String;
          if (await setContactStarred(session, account, true) == 0) {
            missingContacts.add(account);
          }
        }
      }
      for (final k in upserts.where(isChild)) {
        final p = parentOf(k), c = childOf(k), v = to[k]!;
        if (p.startsWith('rl:')) {
          final id = await listId('feed_lists', p.substring(3));
          if (id == null) continue;
          if (c.startsWith('f:')) {
            final url = v['url'] as String;
            await deleteListFeedByUrl(id, url);
            await insertListFeed(ListFeedsCompanion.insert(
              listId: id,
              feedUrl: url,
              feedTitle: Value(v['title'] as String?),
              feedDescription: Value(v['description'] as String?),
              feedFoundAtAccountAddress: Value(v['found_at'] as String?),
              feedRecordKey: Value(v['record_key'] as String?),
              addedAt: (v['added'] as int?) ?? now,
            ));
          } else if (c.startsWith('a:')) {
            await followAccount(
                session: session, account: v['account'] as String, listId: id);
          } else if (c.startsWith('m:')) {
            await muteChannel(
                session: session,
                account: v['account'] as String,
                listId: id,
                recordKey: v['record_key'] as String);
          }
        } else if (p.startsWith('bl:') && c.startsWith('b:')) {
          final id = await listId('bookmark_lists', p.substring(3));
          final bid = await bookmarkId(c.substring(2));
          if (id != null && bid != null) await addBookmarkToList(bid, id);
        }
      }
    });
    return missingContacts;
  }
}

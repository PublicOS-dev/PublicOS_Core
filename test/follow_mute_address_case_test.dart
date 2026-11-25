/// An address is the same address whatever its capitals. The follow and mute rows hold the account as the caller passed
/// it, so every match on them compares in lower case: a follow written
/// checksummed is found, muted and removed by the lower-case spelling, and a
/// second spelling never makes a second row.
library;

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:publicos_core/src/database/database.dart';

void main() {
  late AppDatabase db;
  const session = '0x1111111111111111111111111111111111111111';

  late int list;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    list = await db.insertList(FeedListsCompanion.insert(
        name: 'Following', sessionAddress: session, createdAt: 1, updatedAt: 1));
  });
  tearDown(() async => db.close());

  const sum = '0x1D4Dd7b5b6bB4cD8A8B268d52142B6D757f34abA';
  final lower = sum.toLowerCase();

  test('a follow is found in any capitals and is one row', () async {
    await db.followAccount(session: session, account: sum, listId: list);
    await db.followAccount(session: session, account: lower, listId: list);

    expect(await db.isFollowingAccount(session: session, account: lower), isTrue);
    expect(await db.isFollowingAccount(session: session, account: sum), isTrue);
    expect(await db.listsContainingAccount(session: session, account: lower), {list});
    expect((await db.listFollowedAccounts(session: session, listId: list)).length, 1);
  });

  test('a mute is one row, keyed in lower case, and removed by either spelling', () async {
    await db.followAccount(session: session, account: sum, listId: list);
    await db.muteChannel(session: session, account: sum, listId: list, recordKey: 'channel.backstage');
    await db.muteChannel(session: session, account: lower, listId: list, recordKey: 'channel.backstage');

    final mutes = await db.allMutedKeys(session: session, listId: list);
    expect(mutes.keys, [lower]);
    expect(mutes[lower], {'channel.backstage'});

    expect(
        await db.unmuteChannel(session: session, account: lower, listId: list, recordKey: 'channel.backstage'),
        1);
    expect(await db.allMutedKeys(session: session, listId: list), isEmpty);
  });

  test('an unfollow in another spelling removes the follow and its mutes', () async {
    await db.followAccount(session: session, account: sum, listId: list);
    await db.muteChannel(session: session, account: sum, listId: list, recordKey: 'channel.x');

    await db.unfollowAccount(session: session, account: lower, listId: list);

    expect(await db.isFollowingAccount(session: session, account: sum), isFalse);
    expect(await db.allMutedKeys(session: session, listId: list), isEmpty);
  });
}

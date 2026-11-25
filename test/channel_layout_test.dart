// The channel layout (feed | forum) is the owner's choice, sent as
// `channel.layout` in the PublicOS Feed v1 document. It decides the forum
// look; who may post (`channel.posting`) never does. No layout sent = feed.

import 'package:flutter_test/flutter_test.dart';
import 'package:publicos_core/publicos_core.dart';
import 'package:publicos_core/src/utils/rss_parser.dart';

Map<String, dynamic> _doc({String? posting, String? layout}) => {
      'version': 'https://publicos.dev/feed/1',
      'channel': {
        'owner': '0x1111111111111111111111111111111111111111',
        'slug': 'news',
        'title': 'News',
        if (posting != null) 'posting': posting,
        if (layout != null) 'layout': layout,
        'access': <String, dynamic>{},
      },
      'items': [
        {'id': 'a', 'content_text': 'hi', 'date_published': '2026-11-23T10:00:00Z'},
      ],
    };

ParsedFeed _parse(Map<String, dynamic> doc) =>
    RssParser.parseFeedV1(doc, link: 'https://feeds.example/api/0x1111111111111111111111111111111111111111/channels/news');

void main() {
  test('channelLayoutOf: forum only when the owner said so, else feed', () {
    expect(channelLayoutOf('forum'), 'forum');
    expect(channelLayoutOf('feed'), 'feed');
    expect(channelLayoutOf(null), 'feed');
    expect(channelLayoutOf(''), 'feed');
    expect(channelLayoutOf('gallery'), 'feed');
  });

  test('approved posting drawn as a feed: no forum flag (the Newsletter)', () {
    final f = _parse(_doc(posting: 'approved', layout: 'feed'));
    expect(f.layout, 'feed');
    expect(f.postingPolicy, 'approved');
    expect(f.posts.single.isForumChannel, isFalse);
    expect(f.channel!.isForumLayout, isFalse);
    expect(f.channel!.isApproved, isTrue);
  });

  test('owner posting drawn as a forum', () {
    final f = _parse(_doc(posting: 'owner', layout: 'forum'));
    expect(f.posts.single.isForumChannel, isTrue);
    expect(f.channel!.isForumLayout, isTrue);
  });

  test('no layout sent is a feed, whoever may post', () {
    expect(_parse(_doc(posting: 'approved')).posts.single.isForumChannel, isFalse);
    expect(_parse(_doc(posting: 'open')).posts.single.isForumChannel, isFalse);
    expect(_parse(_doc(posting: 'owner')).posts.single.isForumChannel, isFalse);
    expect(_parse(_doc()).posts.single.isForumChannel, isNull);
  });

  test('Channel.fromJson reads layout and round-trips it', () {
    final c = Channel.fromJson({
      'id': 1, 'account_id': 1, 'name': 'n', 'description': '', 'slug': 's',
      'posting_policy': 'approved', 'layout': 'feed',
      'created_at': '', 'updated_at': '',
    });
    expect(c.layout, 'feed');
    expect(c.isForumLayout, isFalse);
    expect(c.toJson()['layout'], 'feed');
    expect(c.copyWith(layout: 'forum').isForumLayout, isTrue);
  });
}

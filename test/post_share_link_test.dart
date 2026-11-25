import 'package:flutter_test/flutter_test.dart';
import 'package:publicos_core/publicos_core.dart';

/// Post share links: the two shapes, written by
/// [postShareLink] and read back by [parse], and the feed match rule.
void main() {
  const addr = '0xA4C6507b22e7005f4f739DaEF8Cdde682b901F6d';
  const owner = '0xcdac50Be80cAB95Ab6C989CF80f69D1C5F04d039';
  const channel = 'https://feeds.publicos.dev/api/$owner/channels/publicos';
  const permalink = '$channel/posts/ef10d49f-7167-461f-a022-91d9a83b510f';
  const article = 'https://example.com/news/a-story?id=7&x=a b';
  const outsideFeed = 'https://example.com/feed.xml?lang=en';

  group('our post', () {
    test('no tab: /post?url=, no feed written', () {
      final url = postShareLink(postUrl: permalink, feedUrl: '$channel/json');
      expect(url, startsWith('https://publicos.dev/post?url=https%3A%2F%2F'));
      expect(url, isNot(contains('feed=')));
      final link = parse(url)!;
      expect(link.kind, DeepLinkKind.post);
      expect(link.identifier, permalink);
      expect(link.post, permalink);
      expect(link.feed, isNull);
    });

    test('with a tab: the tab link carries the post', () {
      final url = postShareLink(
          postUrl: permalink, foundAtAddress: addr, tabKey: 'my feed');
      final link = parse(url)!;
      expect(link.kind, DeepLinkKind.publicosAddress);
      expect(link.identifier, addr);
      expect(link.type, DeepLinkTarget.tab);
      expect(link.key, 'my feed');
      expect(link.post, permalink);
      expect(link.feed, isNull);
    });

    test('half a tab is no tab', () {
      final url = postShareLink(postUrl: permalink, foundAtAddress: addr);
      expect(parse(url)!.kind, DeepLinkKind.post);
    });
  });

  group('outside post', () {
    test('no tab: the feed rides along, both survive the round trip', () {
      final link =
          parse(postShareLink(postUrl: article, feedUrl: outsideFeed))!;
      expect(link.kind, DeepLinkKind.post);
      expect(link.post, article);
      expect(link.feed, outsideFeed);
    });

    test('with a tab: post and feed on the tab link', () {
      final link = parse(postShareLink(
          postUrl: article,
          feedUrl: outsideFeed,
          foundAtAddress: addr,
          tabKey: 'news'))!;
      expect(link.type, DeepLinkTarget.tab);
      expect(link.key, 'news');
      expect(link.post, article);
      expect(link.feed, outsideFeed);
    });
  });

  group('refused', () {
    test('/post without a usable url', () {
      expect(parse('https://publicos.dev/post'), isNull);
      expect(parse('https://publicos.dev/post?url='), isNull);
      expect(parse('https://publicos.dev/post?url=javascript%3Aalert(1)'),
          isNull);
      expect(parse('https://publicos.dev/post?url=file%3A%2F%2F%2Fetc'),
          isNull);
      expect(parse('https://publicos.dev/post/extra?url=$permalink'), isNull);
    });

    test('a post on a link that is not a keyed tab is dropped', () {
      final profile = parse(
          'https://publicos.dev/publicosAddress/$addr?post=${Uri.encodeQueryComponent(permalink)}')!;
      expect(profile.post, isNull);
      final chat = parse(
          'https://publicos.dev/publicosAddress/$addr/chat/support?post=${Uri.encodeQueryComponent(permalink)}')!;
      expect(chat.post, isNull);
    });

    test('a tab link with a bad post is still a tab link', () {
      final link = parse(
          'https://publicos.dev/publicosAddress/$addr/tab/k?post=notaurl')!;
      expect(link.type, DeepLinkTarget.tab);
      expect(link.post, isNull);
    });

    test('a plain tab link is unchanged', () {
      final link = parse('https://publicos.dev/publicosAddress/$addr/tab/k')!;
      expect(link.post, isNull);
      expect(link.feed, isNull);
    });
  });

  group('sameChannel', () {
    test('the three feed formats and a post are one channel', () {
      expect(sameChannel('$channel/json', permalink), isTrue);
      expect(sameChannel('$channel/rss', permalink), isTrue);
      expect(sameChannel('$channel/atom', '$channel/json'), isTrue);
      expect(sameChannel(channel, permalink), isTrue);
    });

    test('the owner in other capitals is the same channel', () {
      expect(
          sameChannel(
              'https://feeds.publicos.dev/api/${owner.toLowerCase()}/channels/publicos/json',
              permalink),
          isTrue);
      expect(
          sameChannel(
              'https://feeds.publicos.dev/api/0x${owner.substring(2).toUpperCase()}/channels/publicos/json',
              permalink),
          isTrue);
      expect(feedUrlKey('https://feeds.publicos.dev/api/$owner/channels/publicos/json'),
          'https://feeds.publicos.dev/api/${owner.toLowerCase()}/channels/publicos/json');
      expect(feedUrlKey('https://example.com/Feed.xml'), 'https://example.com/Feed.xml');
      // the wire spelling is not touched
      expect(channelBaseOf('https://feeds.publicos.dev/api/$owner/channels/publicos/json'),
          'https://feeds.publicos.dev/api/$owner/channels/publicos');
    });

    test('another server or slug is another channel', () {
      expect(
          sameChannel(
              'https://other.example/api/$owner/channels/publicos/json',
              permalink),
          isFalse);
      expect(
          sameChannel(
              'https://feeds.publicos.dev/api/$owner/channels/nuevas/json',
              permalink),
          isFalse);
    });

    test('outside feeds match only as the same string', () {
      expect(sameChannel(outsideFeed, outsideFeed), isTrue);
      expect(sameChannel(outsideFeed, 'https://example.com/feed.xml'), isFalse);
      expect(sameChannel(outsideFeed, permalink), isFalse);
    });
  });
}

// A quote, a repost and the pointer at a post (Feed v1, spec § Quotes and
// reposts). Pure model tests: no network, no server.
import 'package:flutter_test/flutter_test.dart';
import 'package:publicos_core/src/models/post.dart';
import 'package:publicos_core/src/utils/content_hash.dart';

const _url = 'https://feeds.example/api/0xabc/channels/main/posts/p1';
const _target = PostPointer(url: 'https://other.example/api/0xdef/channels/x/posts/p9', hash: 'aa');

Post _post({String title = '', String? text, PostPointer? quote, String? so, String? sig}) =>
    Post(
      uid: 'p1',
      title: title,
      contentText: text,
      url: _url,
      quote: quote,
      signedObject: so,
      signature: sig,
      createdAt: DateTime.utc(2026, 12, 4),
    );

void main() {
  test('the pointer at a post found on a tab is its share link', () {
    const at = '0x814f894Eb8F1B36b615baeCB7c4a35eBACa739bD';
    final p = PostPointer.of(_post(text: 'hi').copyWith(
        feedFoundAtAccountAddress: at, feedRecordKey: 'rss.newsletter'))!;
    expect(p.url,
        'https://publicos.dev/publicosAddress/$at/tab/rss.newsletter?post=${Uri.encodeQueryComponent(_url)}');
    expect(p.postUrl, _url);
    expect(p.foundAt, (address: at, key: 'rss.newsletter'));
  });

  test('a pointer with a bare address has no found-at', () {
    final p = PostPointer.of(_post(text: 'hi'))!;
    expect(p.url, _url);
    expect(p.postUrl, _url);
    expect(p.foundAt, isNull);
    const link = PostPointer(url: 'https://publicos.dev/post?url=https%3A%2F%2Fa.example%2Fapi%2F0xabc%2Fchannels%2Fm%2Fposts%2Fp1');
    expect(link.postUrl, 'https://a.example/api/0xabc/channels/m/posts/p1');
    expect(link.foundAt, isNull);
  });

  test('a post with a quote and no content is a repost', () {
    final p = _post(quote: _target);
    expect(p.isRepost, isTrue);
    expect(p.isQuote, isFalse);
  });

  test('a post with a quote and words is a quote', () {
    final p = _post(text: 'look at this', quote: _target);
    expect(p.isQuote, isTrue);
    expect(p.isRepost, isFalse);
  });

  test('a plain post is neither', () {
    final p = _post(text: 'hello');
    expect(p.isQuote, isFalse);
    expect(p.isRepost, isFalse);
  });

  test('the pointer at a signed post carries the hash of its signed object', () {
    final p = _post(text: 'hello', so: '{"text":"hello"}', sig: '0x01');
    final ptr = PostPointer.of(p)!;
    expect(ptr.url, _url);
    expect(ptr.hash, targetHashOf('{"text":"hello"}'));
  });

  test('the pointer at an unsigned post has no hash', () {
    expect(PostPointer.of(_post(text: 'hello'))!.hash, isNull);
  });

  test('the pointer at a repost is the post it reposts', () {
    final ptr = PostPointer.of(_post(quote: _target))!;
    expect(ptr.url, _target.url);
    expect(ptr.hash, 'aa');
  });
}

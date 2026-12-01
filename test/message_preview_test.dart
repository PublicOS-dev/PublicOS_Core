import 'package:flutter_test/flutter_test.dart';
import 'package:publicos_core/src/core/extensions/publicos_conversations.dart';

/// The text preview of a notification: about 100 characters, never cut
/// inside a link (Android builds its "Open link" button from this text).
void main() {
  String preview(String text) =>
      PublicOSConversations.formatMessagePreview(text, text);

  const link =
      'https://publicos.dev/publicosAddress/0x13230DE114CBaBe920613c5D2C2482FC69482853/app/monsters?table=6ee6a8';

  test('a short text is untouched', () {
    expect(preview('hello'), 'hello');
  });

  test('a long text with no link is cut at 100', () {
    final text = 'a' * 150;
    expect(preview(text), '${'a' * 100}...');
  });

  test('a link crossing the cut is kept whole (the Monsters ping)', () {
    final text = 'Monsters: your turn at table 6ee6a8 (move).\n$link';
    expect(text.length, greaterThan(100));
    expect(preview(text), text);
  });

  test('text after a kept link is dropped, dots kept out of the link', () {
    final text = 'Monsters: your turn at table 6ee6a8 (move).\n$link and more';
    expect(preview(text),
        'Monsters: your turn at table 6ee6a8 (move).\n$link ...');
  });

  test('a very long link is left out, never halved', () {
    final text = 'look at this ${'x' * 60} https://example.com/${'p' * 400}';
    final out = preview(text);
    expect(out.contains('https://'), isFalse);
    expect(out.endsWith('...'), isTrue);
  });

  test('a link wholly before the cut does not move it', () {
    final text = 'https://a.io/x ${'b' * 150}';
    expect(preview(text), '${text.substring(0, 100)}...');
  });

  test('a link-only message keeps its own label', () {
    expect(preview(link), 'shared a link 🔗');
  });
}

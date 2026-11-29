import 'dart:convert';

import 'package:publicos_core/src/core/publicos_core.dart';
import 'package:publicos_core/src/core/extensions/publicos_channels.dart';
import 'package:publicos_core/src/core/extensions/publicos_ssp.dart';
import 'package:publicos_core/src/utils/channel_url.dart' show postRefOf;
import 'package:publicos_core/src/utils/log.dart';
import 'package:wallet/wallet.dart' show EthereumAddress;

/// What the user still has to sign on their server, signed once after the app
/// connects (2026-11). One isolated block on purpose:
///
///  * **Channels (stays):** the owner's claim on each of their channels, when
///    the server holds none or one older than 30 days. This is how a claim is
///    renewed, so this half is permanent.
///  * **Posts (temporary):** a post signed before a signature named the post's
///    own address gets its signature replaced in place: the same post, id
///    and address, never an edit, so nothing reads as edited. When comments,
///    votes or reactions are tied to the old signed text, the new one lists
///    that text's hash so they keep matching. Delete this half, [_signPosts]
///    and `PublicOSChannels.resignPostInPlace` once the server's list comes
///    back empty for everyone.
///
/// The server says what is missing (`POST /api/<me>/signature_backlog`), so
/// the client looks for nothing itself. Every failure is logged and skipped:
/// this never blocks the app, and whatever is left is listed again next time.
extension PublicOSSignatureBacklog on PublicOS {
  static const _tag = 'SigBacklog';

  /// At most this many rounds of posts per run (the server lists 50 at a
  /// time).
  static const _maxRounds = 12;

  static bool _running = false;

  /// Signs what the server lists for the current account. Returns what was
  /// done; `(0, 0, 0)` when there was nothing, no account, or no server.
  static Future<({int channels, int posts, int failed})> run(
      {String? serverAddress}) async {
    const none = (channels: 0, posts: 0, failed: 0);
    // Every way this can end says so in the log (tag `PublicOS.SigBacklog`,
    // also in the in-app log), so "nothing left" is never confused with
    // "did not run".
    if (_running) {
      Log.i(_tag, 'skipped: a run is already going');
      return none;
    }
    if (!PublicOS.isAuthenticated ||
        PublicOS.myPublicosAddress == null ||
        PublicOS.currentBlockchainPrivateKey == null) {
      Log.i(_tag, 'skipped: no account or no key loaded yet');
      return none;
    }
    _running = true;
    var channels = 0, posts = 0, failed = 0;
    try {
      final base = await PublicOSSsp.resolveBaseUrl(serverAddress);
      if (base.isEmpty) {
        Log.i(_tag, 'skipped: no server for this account');
        return none;
      }
      final me = PublicOS.myPublicosAddress!;
      final who = me.length > 10 ? '${me.substring(0, 8)}…' : me;
      Log.i(_tag, 'asking $base what $who still has to sign');

      var list = await _list(me, base);
      if (list == null) {
        Log.i(_tag,
            'the server gave no list (a build from before it, or an error above): nothing done');
        return none;
      }
      if (list.channels.isEmpty && list.posts.isEmpty) {
        Log.i(_tag, 'nothing left to sign for $who: every channel has its claim and every post names its address');
        return none;
      }
      Log.i(_tag,
          'to sign: ${list.channels.length} channel claim(s), ${list.posts.length} post(s) in the first page');

      for (final slug in list.channels) {
        try {
          final r = await PublicOSSsp.signedRequest(
            method: 'PUT',
            endpoint: '/api/$me/channels/$slug',
            action: 'update_channel',
            data: PublicOSChannels.signChannelClaim(
                owner: me, slug: slug, baseUrl: base),
            serverAddress: base,
          );
          if (r.statusCode == 200) {
            channels++;
            Log.i(_tag, 'claim signed and stored: $slug');
          } else {
            failed++;
            Log.w(_tag, 'claim $slug refused: ${r.statusCode} ${r.body}');
          }
        } catch (e) {
          failed++;
          Log.w(_tag, 'claim $slug failed: $e');
        }
      }

      var stuck = 0;
      for (var round = 0; round < _maxRounds && list != null; round++) {
        if (list.posts.isEmpty) break;
        final done = await _signPosts(list.posts, base);
        posts += done.signed;
        failed += done.failed;
        // The next list starts after the posts this run could not sign.
        stuck += done.failed;
        list = await _list(me, base, offset: stuck);
      }
      Log.i(_tag,
          'done: $channels channel claim(s) and $posts post(s) signed, $failed could not be (listed again at the next start)');
    } catch (e) {
      Log.w(_tag, 'run failed: $e');
    } finally {
      _running = false;
    }
    return (channels: channels, posts: posts, failed: failed);
  }

  static Future<
      ({
        List<String> channels,
        List<({String url, String? object})> posts
      })?> _list(String me, String base, {int offset = 0}) async {
    try {
      final r = await PublicOSSsp.signedRequest(
        method: 'POST',
        endpoint: '/api/$me/signature_backlog',
        action: 'signature_backlog',
        // `offset` pages past posts this run could not sign, so they do not
        // hold up the ones behind them.
        data: {if (offset > 0) 'offset': offset},
        serverAddress: base,
      );
      // A server from before the change has no such route: nothing to do.
      if (r.statusCode != 200) {
        Log.w(_tag, 'the list answered ${r.statusCode}');
        return null;
      }
      final body = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
      return (
        channels: [
          for (final c in (body['channels'] as List? ?? const []))
            if (c is Map && c['slug'] is String) c['slug'] as String,
        ],
        posts: [
          for (final p in (body['posts'] as List? ?? const []))
            if (p is Map && p['url'] is String)
              (
                url: p['url'] as String,
                object: p['object'] is String ? p['object'] as String : null,
              ),
        ],
      );
    } catch (e) {
      Log.w(_tag, 'list failed: $e');
      return null;
    }
  }

  /// TEMPORARY (see the class comment): sign again, as an edit that changes
  /// nothing, each listed post whose signature does not name its address.
  static Future<({int signed, int failed})> _signPosts(
      List<({String url, String? object})> posts, String base) async {
    var signed = 0, failed = 0;
    for (final entry in posts) {
      final url = entry.url;
      try {
        var object = entry.object;
        if (object == null || object.isEmpty) {
          // A server from before the list carried the signed text: read the
          // post for it. The owner in a path is matched exactly as written.
          final ref = postRefOf(url);
          final readUrl = ref == null
              ? url
              : '${ref.server}/api/${EthereumAddress.fromHex(ref.owner).eip55With0x}'
                  '/channels/${ref.slug}/posts/${ref.uid}';
          object =
              (await PublicOSChannels.getPostByUrl(readUrl)).data?.signedObject;
        }
        // The same post, the same id and address: its signature replaced in
        // place. Never an edit, so nothing reads as edited.
        var r = await PublicOSChannels.resignPostInPlace(
            url: url, signedObject: object, serverAddress: base);
        if (r.data == null && r.error?['code'] == 'HAS_INTERACTIONS') {
          // Comments, votes or reactions are tied to the old signed text:
          // list its hash so they keep matching.
          r = await PublicOSChannels.resignPostInPlace(
              url: url,
              signedObject: object,
              serverAddress: base,
              keepTies: true);
        }
        if (r.data != null || r.error?['code'] == 'ALREADY_SIGNED') {
          signed++;
          Log.i(_tag, 'post signed in place: $url');
        } else {
          failed++;
          Log.w(_tag, 'post $url refused: ${r.error}');
        }
      } catch (e) {
        failed++;
        Log.w(_tag, 'post $url failed: $e');
      }
    }
    return (signed: signed, failed: failed);
  }
}

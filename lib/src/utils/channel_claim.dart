import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:publicos_core/src/core/extensions/publicos_ssp.dart';
import 'package:publicos_core/src/utils/channel_url.dart';
import 'package:publicos_core/src/utils/post_signature_verifier.dart';

/// What a channel's claim says to a reader (2026-11).
enum ChannelClaimState {
  /// The channel carries no claim: nothing is said about who hosts it.
  none,

  /// A good claim that names the address the channel was read from: the
  /// owner's own word that they created it there.
  good,

  /// A good claim that names another address: this is a copy (an archive, a
  /// mirror). Information, not a fault.
  copy,

  /// The signature does not hold, or the key is not the owner's.
  bad,

  /// It could not be checked (the channel or the chain could not be read):
  /// a reader says nothing. Not the same as [none], which is a fact: the
  /// channel carries no owner's signature.
  unknown,
}

class ChannelClaimVerdict {
  final ChannelClaimState state;

  /// The owner the claim names (lowercase), when there is a claim.
  final String? owner;

  /// For [ChannelClaimState.copy]: the address the claim names.
  final String? original;

  /// When the claim was signed.
  final DateTime? signedAt;

  const ChannelClaimVerdict(this.state,
      {this.owner, this.original, this.signedAt});

  static const none = ChannelClaimVerdict(ChannelClaimState.none);
  static const unknown = ChannelClaimVerdict(ChannelClaimState.unknown);

  /// The owner has not renewed the claim for a long time. Information only:
  /// it means they have not opened their app, or the channel moved.
  bool get isOld =>
      signedAt != null &&
      DateTime.now().toUtc().difference(signedAt!.toUtc()) >
          ChannelClaims.oldAfter;
}

/// Reads and checks the owner's claim on a channel: "I created this channel
/// at this address", a signed object the server keeps and sends with the
/// channel (`claim: {object, value, signer}`). The same three steps as a
/// post's signature: recover the key, ask the chain whose key it is, compare
/// what was signed with what is served. One answer per channel, kept while
/// the app runs.
class ChannelClaims {
  /// A reader calls a claim old after this long. Owners' clients renew at 30
  /// days, but only when the owner opens the app.
  static const Duration oldAfter = Duration(days: 90);

  static final Map<String, Future<ChannelClaimVerdict>> _byChannel = {};

  /// Forget every answer (a session switch, a test).
  static void clear() => _byChannel.clear();

  /// Replaceable for tests: the channel object as the server serves it at
  /// its own address, or null when it could not be read.
  static Future<Map<String, dynamic>?> Function(String channelUrl) fetcher =
      _fetch;

  /// The channel's address as compared: no query or fragment, no trailing
  /// slash, lower case.
  static String key(String url) {
    var s = url.split('#').first.split('?').first.trim();
    while (s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s.toLowerCase();
  }

  /// The verdict for the channel a post or a feed address belongs to, read
  /// from the channel's own address. Null when the address is not one of
  /// ours (an outside feed has no owner and no claim).
  static Future<ChannelClaimVerdict>? verdictForUrl(String postOrFeedUrl) {
    final base = channelBaseOf(postOrFeedUrl);
    if (base == null) return null;
    return _byChannel[key(base)] ??= _read(base);
  }

  /// The account PROVED to own the channel [postOrFeedUrl] belongs to: the
  /// owner a good claim names, read at the address the claim names. Null when
  /// the address is not one of ours, the channel carries no claim, the claim
  /// fails, names another address (a copy), or could not be checked.
  ///
  /// The owner part of a channel's address is only what the address says, and
  /// whoever serves that address wrote it. Anything that pays, reports or
  /// shows a person as the owner asks here instead.
  static Future<String?> provenOwner(String? postOrFeedUrl) async {
    if (postOrFeedUrl == null || postOrFeedUrl.isEmpty) return null;
    final pending = verdictForUrl(postOrFeedUrl);
    if (pending == null) return null;
    final verdict = await pending;
    return verdict.state == ChannelClaimState.good ? verdict.owner : null;
  }

  /// A claim that arrived with the channel (a feed document's `channel`, a
  /// post's `channel` block): checked here, with no trip to the server.
  static Future<ChannelClaimVerdict> remember(
      String channelUrl, Map<String, dynamic>? claim) {
    final f = check(channelUrl, claim);
    _byChannel[key(channelUrl)] = f;
    return f;
  }

  static Future<ChannelClaimVerdict> _read(String base) async {
    try {
      final body = await fetcher(base);
      if (body == null) {
        // The channel did not answer (private, gone, offline): not a fact
        // about its claim.
        _byChannel.remove(key(base));
        return ChannelClaimVerdict.unknown;
      }
      final ch = body['channel'];
      final claim = ch is Map ? ch['claim'] : null;
      return await check(base, claim is Map<String, dynamic> ? claim : null);
    } catch (_) {
      // Could not be read: say nothing, and ask again next time.
      _byChannel.remove(key(base));
      return ChannelClaimVerdict.unknown;
    }
  }

  /// The check itself. [channelUrl] is the address the channel was read at.
  static Future<ChannelClaimVerdict> check(
      String channelUrl, Map<String, dynamic>? claim) async {
    final object = claim?['object'];
    final value = claim?['value'];
    if (object is! String || object.isEmpty || value is! String || value.isEmpty) {
      return ChannelClaimVerdict.none;
    }
    const bad = ChannelClaimVerdict(ChannelClaimState.bad);
    final signer = PublicOSSsp.recoverEip191Signer(object, value)?.toLowerCase();
    if (signer == null) return bad;
    Map<String, dynamic> so;
    try {
      final raw = jsonDecode(object);
      if (raw is! Map<String, dynamic>) return bad;
      so = raw;
    } catch (_) {
      return bad;
    }
    final author = so['author'];
    final url = so['url'];
    if (so['type'] != 'channel' || author is! String || url is! String) {
      return bad;
    }
    final owner = author.toLowerCase();
    // The claim must be about the owner in its own address, and the address
    // read must name that same owner: a claim cannot vouch for someone else's
    // path.
    final readRef = RegExp(r'/api/(0x[0-9a-fA-F]{40})/channels/')
        .firstMatch(channelUrl)
        ?.group(1)
        ?.toLowerCase();
    final claimRef = RegExp(r'/api/(0x[0-9a-fA-F]{40})/channels/')
        .firstMatch(url)
        ?.group(1)
        ?.toLowerCase();
    if (claimRef != owner || (readRef != null && readRef != owner)) return bad;
    final String? account;
    try {
      account = await PostSignatureVerifier.sessionAccountResolver(signer);
    } catch (_) {
      // The chain could not be asked: say nothing rather than accuse.
      return ChannelClaimVerdict.unknown;
    }
    if (account == null || account.toLowerCase() != owner) {
      return ChannelClaimVerdict(ChannelClaimState.bad, owner: owner);
    }
    final signedAt = DateTime.tryParse(so['date_signed'] is String
        ? so['date_signed'] as String
        : '');
    if (key(url) != key(channelUrl)) {
      return ChannelClaimVerdict(ChannelClaimState.copy,
          owner: owner, original: url, signedAt: signedAt);
    }
    return ChannelClaimVerdict(ChannelClaimState.good,
        owner: owner, signedAt: signedAt);
  }

  static Future<Map<String, dynamic>?> _fetch(String channelUrl) async {
    final r = await http
        .get(Uri.parse(channelUrl))
        .timeout(const Duration(seconds: 10));
    if (r.statusCode != 200) return null;
    final body = jsonDecode(utf8.decode(r.bodyBytes));
    return body is Map<String, dynamic> ? body : null;
  }
}

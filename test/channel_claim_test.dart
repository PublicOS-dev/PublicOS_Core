import 'package:flutter_test/flutter_test.dart';
import 'package:publicos_core/src/core/extensions/publicos_channels.dart';
import 'package:publicos_core/src/core/publicos_core.dart';
import 'package:publicos_core/src/utils/channel_claim.dart';
import 'package:publicos_core/src/utils/post_signature_verifier.dart';
import 'package:web3dart/web3dart.dart';

// The owner's claim on a channel, as a reader checks it. Each test signs a real claim with a throwaway key through
// the builder the app uses, and reads it back as the server would send it.

const _privateKey =
    '0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80';
const _signer = '0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266';
const _owner = '0x5a1e9c3d4b7f8e2a6c0d1b3f5e7a9c2d4f6b8e0a';
const _other = '0x7c3b2a1f9e8d7c6b5a4f3e2d1c0b9a8f7e6d5c4b';
const _server = 'https://ssp.test';
const _slug = 'fieldnotes';
const _channel = '$_server/api/$_owner/channels/$_slug';

Map<String, dynamic> _claim(
    {String owner = _owner, String server = _server, DateTime? at}) {
  final w = PublicOSChannels.signChannelClaim(
      owner: owner, slug: _slug, baseUrl: server, at: at);
  return {
    'object': w['claim_object'],
    'value': w['claim_signature'],
    'signer': _signer,
  };
}

void main() {
  setUpAll(() {
    PublicOS.currentBlockchainPrivateKey = EthPrivateKey.fromHex(_privateKey);
  });
  setUp(() {
    ChannelClaims.clear();
    PostSignatureVerifier.sessionAccountResolver = (_) async => _owner;
  });
  tearDown(() {
    PostSignatureVerifier.sessionAccountResolver =
        (_) async => throw StateError('no chain in tests');
  });

  test('no claim says nothing', () async {
    expect((await ChannelClaims.check(_channel, null)).state,
        ChannelClaimState.none);
    expect((await ChannelClaims.check(_channel, {'object': '', 'value': ''})).state,
        ChannelClaimState.none);
  });

  test('good: signed by a key of the owner, for the address it was read at', () async {
    final v = await ChannelClaims.check(_channel, _claim());
    expect(v.state, ChannelClaimState.good);
    expect(v.owner, _owner);
    expect(v.isOld, isFalse);
  });

  test('the owner in capitals and a trailing slash are the same address', () async {
    final read =
        '$_server/api/${_owner.toUpperCase().replaceFirst('0X', '0x')}/channels/$_slug/';
    expect((await ChannelClaims.check(read, _claim())).state,
        ChannelClaimState.good);
  });

  test('a copy: a good claim that names another server is information, not a fault', () async {
    final v = await ChannelClaims.check(
        'https://archive.test/api/$_owner/channels/$_slug', _claim());
    expect(v.state, ChannelClaimState.copy);
    expect(v.original, _channel);
    expect(v.owner, _owner);
  });

  test('bad: the key that signed belongs to someone else', () async {
    PostSignatureVerifier.sessionAccountResolver = (_) async => _other;
    expect((await ChannelClaims.check(_channel, _claim())).state,
        ChannelClaimState.bad);
  });

  test('bad: the key belongs to no account', () async {
    PostSignatureVerifier.sessionAccountResolver = (_) async => null;
    expect((await ChannelClaims.check(_channel, _claim())).state,
        ChannelClaimState.bad);
  });

  test('bad: the signed text was altered after signing', () async {
    final c = _claim();
    c['object'] = (c['object'] as String).replaceFirst(_slug, 'another');
    // The altered text recovers to a stranger's key, which is not the owner's.
    PostSignatureVerifier.sessionAccountResolver =
        (k) async => k == _signer ? _owner : null;
    expect((await ChannelClaims.check(_channel, c)).state,
        ChannelClaimState.bad);
  });

  test('bad: a claim cannot vouch for a channel under another account\'s address', () async {
    final v = await ChannelClaims.check(
        '$_server/api/$_other/channels/$_slug', _claim());
    expect(v.state, ChannelClaimState.bad);
  });

  test('the chain could not be asked: nothing is said, nobody is accused', () async {
    PostSignatureVerifier.sessionAccountResolver =
        (_) async => throw Exception('rpc down');
    expect((await ChannelClaims.check(_channel, _claim())).state,
        ChannelClaimState.unknown);
  });

  test('old: a good claim signed long ago is still good, and says so', () async {
    final v = await ChannelClaims.check(
        _channel, _claim(at: DateTime.now().subtract(const Duration(days: 200))));
    expect(v.state, ChannelClaimState.good);
    expect(v.isOld, isTrue);
  });

  test('read from the channel\'s own address, once per channel', () async {
    var reads = 0;
    ChannelClaims.fetcher = (url) async {
      reads++;
      expect(url, _channel);
      return {
        'channel': {'slug': _slug, 'claim': _claim()}
      };
    };
    final post = '$_channel/posts/3d5e51cb-d673-4f24-9856-844d427f016e';
    expect((await ChannelClaims.verdictForUrl(post)!).state,
        ChannelClaimState.good);
    expect((await ChannelClaims.verdictForUrl('$_channel/feed')!).state,
        ChannelClaimState.good);
    expect(reads, 1);
    expect(ChannelClaims.verdictForUrl('https://www.theverge.com/rss/index.xml'),
        isNull);
  });

  test('the proved owner: only a good claim names one', () async {
    final post = '$_channel/posts/3d5e51cb-d673-4f24-9856-844d427f016e';
    // A good claim, read at the address it names: the owner is proved.
    ChannelClaims.fetcher = (_) async => {
          'channel': {'slug': _slug, 'claim': _claim()}
        };
    expect(await ChannelClaims.provenOwner(post), _owner);

    // No claim: the address names an owner, and nothing proves it.
    ChannelClaims.clear();
    ChannelClaims.fetcher = (_) async => {
          'channel': {'slug': _slug}
        };
    expect(await ChannelClaims.provenOwner(post), isNull);

    // A claim signed by somebody else's key.
    ChannelClaims.clear();
    PostSignatureVerifier.sessionAccountResolver = (_) async => _other;
    ChannelClaims.fetcher = (_) async => {
          'channel': {'slug': _slug, 'claim': _claim()}
        };
    expect(await ChannelClaims.provenOwner(post), isNull);
    PostSignatureVerifier.sessionAccountResolver = (_) async => _owner;

    // A copy: a good claim that names another server proves nothing HERE.
    ChannelClaims.clear();
    ChannelClaims.fetcher = (_) async => {
          'channel': {'slug': _slug, 'claim': _claim(server: 'https://elsewhere.test')}
        };
    expect(await ChannelClaims.provenOwner(post), isNull);

    // Not one of ours, or nothing to ask about.
    expect(await ChannelClaims.provenOwner('https://www.theverge.com/rss/index.xml'), isNull);
    expect(await ChannelClaims.provenOwner(null), isNull);
    expect(await ChannelClaims.provenOwner(''), isNull);
  });

  test('a channel that cannot be read says nothing, and is asked again', () async {
    var reads = 0;
    ChannelClaims.fetcher = (_) async {
      reads++;
      return null;
    };
    expect((await ChannelClaims.verdictForUrl(_channel)!).state,
        ChannelClaimState.unknown);
    ChannelClaims.fetcher = (_) async {
      reads++;
      throw Exception('offline');
    };
    ChannelClaims.clear();
    expect((await ChannelClaims.verdictForUrl(_channel)!).state,
        ChannelClaimState.unknown);
    await ChannelClaims.verdictForUrl(_channel);
    expect(reads, 3);
  });
}

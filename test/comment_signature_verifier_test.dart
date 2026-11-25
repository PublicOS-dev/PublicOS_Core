import 'package:flutter_test/flutter_test.dart';
import 'package:publicos_core/src/core/extensions/publicos_ssp.dart';
import 'package:publicos_core/src/core/publicos_core.dart';
import 'package:publicos_core/src/models/comment.dart';
import 'package:publicos_core/src/models/post.dart';
import 'package:publicos_core/src/utils/comment_signature_verifier.dart';
import 'package:publicos_core/src/utils/content_hash.dart';
import 'package:web3dart/web3dart.dart';

// The binding half of CommentSignatureVerifier: how a signed comment is tied
// to its post. Each test signs a real comment object with a throwaway key.
// Written for the gap the model check found: a comment signed
// while the post was unsigned carries no hash, and must not read as broken
// once the post's author signs the post with an edit.

const _privateKey =
    '0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80';
const _signer = '0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266';
const _account = '0x5a1e9c3d4b7f8e2a6c0d1b3f5e7a9c2d4f6b8e0a';
const _postUrl =
    'https://ssp.test/api/$_account/channels/fieldnotes/posts/3d5e51cb';
final _when = DateTime.parse('2026-11-23T16:02:11Z');

String _postBlob(String text, {List<String>? prevHashes}) =>
    PublicOSSsp.canonicalJson({
      'author': _account,
      'text': text,
      'type': 'post',
      if (prevHashes != null) 'prev_hashes': prevHashes,
    });

Post _post(String? blob) => Post(
      title: 'a post',
      signedObject: blob,
      createdAt: _when,
    );

Comment _comment({String? targetHash}) {
  const content = 'nice one';
  final blob = PublicOSSsp.canonicalJson({
    'author': _account,
    'content': content,
    if (targetHash != null) 'target_hash': targetHash,
    'target_url': _postUrl,
    'type': 'comment',
  });
  return Comment(
    uid: 'c1',
    accountAddress: _account,
    content: content,
    targetUrl: _postUrl,
    signedObject: blob,
    contentSignature: PublicOSSsp.signMessage(blob),
    signerAddress: _signer,
    createdAt: _when,
  );
}

void main() {
  setUpAll(() {
    PublicOS.currentBlockchainPrivateKey = EthPrivateKey.fromHex(_privateKey);
  });

  test('signed comment on an unsigned post: checked, unbound', () {
    final r = CommentSignatureVerifier.verify(_comment(), _post(null));
    expect(r.signature, CommentSignatureState.checked);
    expect(r.binding, CommentBindingState.unbound);
    expect(r.isBad, isFalse);
  });

  test('the post is signed later: the comment with no hash is unbound, not bad',
      () {
    // Written while the post was unsigned (no hash owed), then the author
    // signs the post with an edit.
    final r =
        CommentSignatureVerifier.verify(_comment(), _post(_postBlob('v2')));
    expect(r.signature, CommentSignatureState.checked);
    expect(r.binding, CommentBindingState.unbound);
    expect(r.isBad, isFalse);
  });

  test('hash of the current signed text: bound', () {
    final blob = _postBlob('v1');
    final r = CommentSignatureVerifier.verify(
        _comment(targetHash: targetHashOf(blob)), _post(blob));
    expect(r.binding, CommentBindingState.bound);
    expect(r.isBad, isFalse);
  });

  test('hash of an earlier version the post lists: boundEarlier', () {
    final v1 = _postBlob('v1');
    final v2 = _postBlob('v2', prevHashes: [targetHashOf(v1)]);
    final r = CommentSignatureVerifier.verify(
        _comment(targetHash: targetHashOf(v1)), _post(v2));
    expect(r.binding, CommentBindingState.boundEarlier);
    expect(r.isBad, isFalse);
  });

  test('a hash the post does not list is still broken', () {
    final r = CommentSignatureVerifier.verify(
        _comment(targetHash: targetHashOf(_postBlob('something else'))),
        _post(_postBlob('v2')));
    expect(r.binding, CommentBindingState.broken);
    expect(r.isBad, isTrue);
  });
}

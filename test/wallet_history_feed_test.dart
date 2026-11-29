/// The notification sync feeds the stored wallet history
/// (`PublicOSWallets.feedTransferHistory`).
///
/// The rule under test: a window of blocks someone else read may be added to a
/// wallet's stored history only when the wallet was filled once on this device
/// and the window starts at or before the wallet's marker. Otherwise a block
/// between the two would be skipped for good, and the Wallet tab would show a
/// history with a hole in it.
library;

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:publicos_core/src/core/extensions/publicos_bsp.dart';
import 'package:publicos_core/src/core/extensions/publicos_settings.dart';
import 'package:publicos_core/src/core/extensions/publicos_wallets.dart';
import 'package:publicos_core/src/core/publicos_core.dart';
import 'package:publicos_core/src/database/database.dart';
import 'package:publicos_core/src/models/record_model.dart';
import 'package:wallet/wallet.dart';

void main() {
  const session = '0xEA6ac90E1010FEfB9EDb11E60B750D4A9350d95a';
  final chainId = PublicOS.CHAIN_ID;
  final token =
      EthereumAddress.fromHex('0x00000000000000000000000000000000000000aa');
  final mine =
      EthereumAddress.fromHex('0x1111111111111111111111111111111111111111');
  final mine2 =
      EthereumAddress.fromHex('0x3333333333333333333333333333333333333333');
  final other =
      EthereumAddress.fromHex('0x2222222222222222222222222222222222222222');

  setUp(() {
    PublicOS.database = AppDatabase(NativeDatabase.memory());
    PublicOS.isAuthenticated = true;
    PublicOS.sessionBlockchainAddress = session;
    PublicOSBsp.publicOSTokenAddress = token;
  });
  tearDown(() async => PublicOS.database.close());

  TokenTransfer transfer(EthereumAddress from, EthereumAddress to, int block,
          {int logIndex = 0}) =>
      TokenTransfer(
        from: from,
        to: to,
        rawAmount: BigInt.from(5),
        blockNumber: block,
        timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000 + block),
        txHash: '0x${block.toRadixString(16).padLeft(64, '0')}',
        logIndex: logIndex,
      );

  Future<void> setMarker(EthereumAddress wallet, int block) async {
    final key = PublicOSWallets.transferHistoryCursorKey(chainId, wallet);
    await PublicOSSettings.setSetting(
      key,
      Record.asSettings(key: key, value: '$block', isSystem: true),
    );
  }

  Future<int> marker(EthereumAddress wallet) async {
    final rec = await PublicOSSettings.getSetting(
        PublicOSWallets.transferHistoryCursorKey(chainId, wallet));
    return int.tryParse(rec?.value ?? '') ?? 0;
  }

  Future<List<TokenTransfer>> stored(EthereumAddress wallet) =>
      PublicOSWallets.getTransferHistory(wallet, chainId: chainId);

  Future<void> feed(List<TokenTransfer> transfers, int lo, int hi,
          {List<EthereumAddress>? wallets}) =>
      PublicOSWallets.feedTransferHistory(
        chainId: chainId,
        wallets: wallets ?? [mine],
        transfers: transfers,
        fromBlock: lo,
        toBlock: hi,
        reachesHead: true,
      );

  test('the joining rule', () {
    bool joins(int marker, int lo, int hi) =>
        PublicOSWallets.historyWindowJoins(marker: marker, lo: lo, hi: hi);
    expect(joins(0, 0, 10), isFalse, reason: 'never filled');
    expect(joins(100, 100, 110), isTrue, reason: 'starts at the marker');
    expect(joins(105, 100, 110), isTrue, reason: 'overlaps the marker');
    expect(joins(111, 100, 110), isTrue, reason: 'already through the window');
    expect(joins(100, 101, 110), isFalse, reason: 'block 100 would be skipped');
    expect(joins(200, 100, 110), isFalse, reason: 'the wallet is ahead');
  });

  test('a filled wallet gets the window and its marker moves past it',
      () async {
    await setMarker(mine, 100);
    await feed([
      transfer(other, mine, 103),
      transfer(mine, other, 108),
    ], 100, 110);

    final rows = await stored(mine);
    expect(rows.map((t) => t.blockNumber), [108, 103]); // newest first
    expect(await marker(mine), 111);
  });

  test('an empty window still moves the marker', () async {
    await setMarker(mine, 100);
    await feed(const [], 100, 110);
    expect(await stored(mine), isEmpty);
    expect(await marker(mine), 111);
  });

  test('a wallet never filled is left alone', () async {
    await feed([transfer(other, mine, 103)], 100, 110);
    expect(await stored(mine), isEmpty);
    expect(await marker(mine), 0);
  });

  test('a window that starts past the marker is NOT stored: no hole',
      () async {
    await setMarker(mine, 100);
    await feed([transfer(other, mine, 107)], 105, 110);
    expect(await stored(mine), isEmpty);
    expect(await marker(mine), 100);
  });

  test('a wallet ahead of the window keeps its marker', () async {
    await setMarker(mine, 200);
    await feed([transfer(other, mine, 107)], 100, 110);
    expect(await marker(mine), 200);
  });

  test('the same window twice stores each transfer once', () async {
    await setMarker(mine, 100);
    final window = [transfer(other, mine, 103)];
    await feed(window, 100, 110);
    await feed(window, 100, 110);
    expect(await stored(mine), hasLength(1));
  });

  test('a move between two of my wallets lands in both histories', () async {
    await setMarker(mine, 100);
    await setMarker(mine2, 100);
    await feed([transfer(mine, mine2, 104)], 100, 110, wallets: [mine, mine2]);
    expect(await stored(mine), hasLength(1));
    expect(await stored(mine2), hasLength(1));
  });

  test('only the transfers of that wallet are stored under it', () async {
    await setMarker(mine, 100);
    await setMarker(mine2, 100);
    await feed([
      transfer(other, mine, 103),
      transfer(other, mine2, 104),
    ], 100, 110, wallets: [mine, mine2]);
    expect((await stored(mine)).single.blockNumber, 103);
    expect((await stored(mine2)).single.blockNumber, 104);
  });
}

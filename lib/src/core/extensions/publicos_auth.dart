import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute, kIsWeb, visibleForTesting;
import 'package:local_auth/local_auth.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pointycastle/export.dart'
    show HMac, PBKDF2KeyDerivator, Pbkdf2Parameters, SHA256Digest;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:publicos_core/src/core/core.dart';
import 'package:publicos_core/src/utils/log.dart';

/// Authentication extension for PublicOS.
/// Handles biometric authentication.
extension PublicOSAuth on PublicOS {
  /// Authenticate user with biometrics
  /// On web, biometric auth is not supported, so we skip and return true.
  static Future<bool> authenticate() async {
    if (!PublicOS.isInitialized) {
      throw Exception('Core not initialized');
    }

    // Skip biometric auth on web - not supported
    if (kIsWeb) {
      Log.d('Auth', 'Web platform detected, skipping biometric auth');
      PublicOS.isAuthenticated = true;
      return true;
    }

    try {
      PublicOS.isAuthenticated = await PublicOS.localAuth.authenticate(
        localizedReason: 'Authenticate to access PublicOS',
        biometricOnly: false,
        persistAcrossBackgrounding: true, // local_auth 3: was stickyAuth
      );

      return PublicOS.isAuthenticated || PublicOS.debugNoAuthNeeded;
    } catch (e) {
      PublicOS.lastError = e.toString();
      Log.e('Auth', 'Authentication error: $e');
      PublicOS.isAuthenticated = false;
      return false;
    }
  }

  ///*********************************************
  /// APP PIN: the gate for a device with no lock of its own
  ///*********************************************
  ///
  /// A device with no screen lock (no PIN, pattern, password or biometric)
  /// cannot pass [authenticate]: the platform refuses before any prompt.
  /// Such a device is told to set a lock, and if the person will not, they
  /// set a six-digit app PIN instead. Rules:
  ///  - six digits, no shorter;
  ///  - ten wrong tries in a row lock the app for good;
  ///  - a forgotten or locked PIN has one way out, [wipeLocalData].
  ///
  /// The PIN is a screen in front of the app, exactly like [authenticate]:
  /// it does not encrypt the stored keys.
  ///
  /// Once a PIN exists it stays the gate at boot, even if the device later
  /// gets a lock. Otherwise whoever holds an unlocked phone could set a
  /// screen lock of their own and walk in through [authenticate]. The only
  /// way to drop it is [removePin], from inside the app.

  static const int pinLength = 6;
  static const int pinMaxAttempts = 10;

  static const _pinHashKey = 'app_pin_hash';
  static const _pinSaltKey = 'app_pin_salt';
  static const _pinFailsKey = 'app_pin_fails';
  static const _pinIterations = 60000;

  /// Where the three PIN values are kept. Default: [PublicOS.secureStorage].
  /// A host whose secure storage writes into the app's own folder (Windows)
  /// sets all three to an OS store before the first call.
  static Future<String?> Function(String key)? pinStoreRead;
  static Future<void> Function(String key, String value)? pinStoreWrite;
  static Future<void> Function(String key)? pinStoreDelete;

  static Future<String?> _pinRead(String key) => pinStoreRead != null
      ? pinStoreRead!(key)
      : PublicOS.secureStorage.read(key: key);

  static Future<void> _pinWrite(String key, String value) =>
      pinStoreWrite != null
          ? pinStoreWrite!(key, value)
          : PublicOS.secureStorage.write(key: key, value: value);

  static Future<void> _pinDelete(String key) => pinStoreDelete != null
      ? pinStoreDelete!(key)
      : PublicOS.secureStorage.delete(key: key);

  /// Which gate this device gets at boot. Decided in this order: an existing
  /// app PIN wins, then the device's own lock, then nothing.
  static Future<AuthGate> authGate() async {
    if (kIsWeb) return AuthGate.deviceLock;
    if (await hasPin()) {
      return await pinAttemptsLeft() <= 0
          ? AuthGate.appPinLocked
          : AuthGate.appPin;
    }
    return await deviceHasLock() ? AuthGate.deviceLock : AuthGate.noLock;
  }

  /// True when the platform can run [authenticate] at all. On a failure to
  /// ask, answer true so the device takes the normal path and its real error
  /// shows.
  static Future<bool> deviceHasLock() async {
    if (kIsWeb) return true;
    try {
      return await PublicOS.localAuth.isDeviceSupported();
    } catch (e) {
      Log.e('Auth', 'isDeviceSupported failed: $e');
      return true;
    }
  }

  static Future<bool> hasPin() async {
    final hash = await _pinRead(_pinHashKey);
    return hash != null && hash.isNotEmpty;
  }

  static Future<int> pinAttemptsLeft() async {
    final fails = int.tryParse(await _pinRead(_pinFailsKey) ?? '') ?? 0;
    final left = pinMaxAttempts - fails;
    return left < 0 ? 0 : left;
  }

  static bool isValidPin(String pin) =>
      pin.length == pinLength && RegExp(r'^\d+$').hasMatch(pin);

  /// Set the app PIN and unlock. Only when none exists: there is no change
  /// path that skips the old PIN.
  static Future<bool> setPin(String pin) async {
    if (!PublicOS.isInitialized) throw Exception('Core not initialized');
    if (!isValidPin(pin)) return false;
    if (await hasPin()) return false;

    final rnd = Random.secure();
    final salt =
        Uint8List.fromList(List<int>.generate(16, (_) => rnd.nextInt(256)));
    final hash = await compute(_derivePin, [utf8.encode(pin), salt]);
    await _pinWrite(_pinSaltKey, base64Encode(salt));
    await _pinWrite(_pinFailsKey, '0');
    await _pinWrite(_pinHashKey, base64Encode(hash));
    PublicOS.isAuthenticated = true;
    return true;
  }

  /// Check a PIN. The failure is counted BEFORE the compare, so killing the
  /// app mid-check cannot buy a free try.
  static Future<PinCheck> verifyPin(String pin) async {
    if (!PublicOS.isInitialized) throw Exception('Core not initialized');
    final storedHash = await _pinRead(_pinHashKey);
    final storedSalt = await _pinRead(_pinSaltKey);
    if (storedHash == null || storedSalt == null) return PinCheck.locked;

    final fails = int.tryParse(await _pinRead(_pinFailsKey) ?? '') ?? 0;
    if (fails >= pinMaxAttempts) return PinCheck.locked;
    await _pinWrite(_pinFailsKey, '${fails + 1}');

    final hash = await compute(
        _derivePin, [utf8.encode(pin), base64Decode(storedSalt)]);
    final want = base64Decode(storedHash);
    var diff = hash.length ^ want.length;
    for (var i = 0; i < hash.length && i < want.length; i++) {
      diff |= hash[i] ^ want[i];
    }
    if (diff == 0) {
      await _pinWrite(_pinFailsKey, '0');
      PublicOS.isAuthenticated = true;
      return PinCheck.ok;
    }
    return fails + 1 >= pinMaxAttempts ? PinCheck.locked : PinCheck.wrong;
  }

  /// Test seam for [deviceLockConfirmed]; null asks the platform.
  @visibleForTesting
  static Future<bool> Function()? deviceLockProbe;

  /// Strict twin of [deviceHasLock] for [removePin]: a failure to ask is a
  /// no, because here a wrong yes would leave the app with no gate at all.
  static Future<bool> deviceLockConfirmed() async {
    if (kIsWeb) return false;
    try {
      return deviceLockProbe != null
          ? await deviceLockProbe!()
          : await PublicOS.localAuth.isDeviceSupported();
    } catch (e) {
      Log.e('Auth', 'isDeviceSupported failed: $e');
      return false;
    }
  }

  /// Turn the app PIN off, handing the gate back to the device's lock.
  /// Called from inside the app (Settings), so the person is already past
  /// the PIN; it is asked again anyway, and a wrong one counts as a try.
  /// Refused while the device has no lock. If the lock is removed later,
  /// [authGate] answers [AuthGate.noLock] at the next boot and the person
  /// is asked to choose again.
  static Future<PinRemoval> removePin(String pin) async {
    if (!await hasPin()) return PinRemoval.removed;
    if (!await deviceLockConfirmed()) return PinRemoval.noDeviceLock;
    switch (await verifyPin(pin)) {
      case PinCheck.wrong:
        return PinRemoval.wrong;
      case PinCheck.locked:
        return PinRemoval.locked;
      case PinCheck.ok:
        // Hash first: if this stops halfway, there is no PIN rather than a
        // PIN nobody can check.
        await _pinDelete(_pinHashKey);
        await _pinDelete(_pinSaltKey);
        await _pinDelete(_pinFailsKey);
        return PinRemoval.removed;
    }
  }

  /// The way out of a forgotten or locked PIN: delete everything this app
  /// keeps on the device. Needs no authentication on purpose: it gives
  /// access to nothing. Best effort, each step on its own; the caller closes
  /// the app afterwards (Core is left uninitialized).
  ///
  /// A host with a stronger native wipe (Android's clear-app-data) should
  /// use that and keep this as the fallback.
  static Future<void> wipeLocalData() async {
    Log.i('Auth', 'Wiping all local data');
    Future<void> step(String name, Future<void> Function() run) async {
      try {
        await run();
      } catch (e) {
        Log.e('Auth', 'wipe: $name failed: $e');
      }
    }

    await step('xmtp mirror', () async => PublicOS.onXmtpClientCleared?.call());
    await step('pin', () async {
      await _pinDelete(_pinHashKey);
      await _pinDelete(_pinSaltKey);
      await _pinDelete(_pinFailsKey);
    });
    await step('secure storage', () => PublicOS.secureStorage.deleteAll());
    await step('prefs',
        () async => (await SharedPreferences.getInstance()).clear());
    await step('database', () => PublicOS.database.close());

    if (!kIsWeb) {
      final dirs = <String>{};
      Future<void> add(Future<Directory> Function() get) =>
          step('dir', () async => dirs.add((await get()).path));
      // ⛔ Only folders that belong to this app alone. On a phone all four
      // are inside the app's sandbox. On a desktop the documents folder is
      // the person's own Documents and the temp folder is shared by every
      // program: emptying either would destroy files that are not ours.
      await add(getApplicationSupportDirectory);
      await add(getApplicationCacheDirectory);
      if (Platform.isAndroid || Platform.isIOS) {
        await add(getApplicationDocumentsDirectory);
        await add(getTemporaryDirectory);
      }
      if (PublicOS.xmtpDbDirectory != null) {
        dirs.add(PublicOS.xmtpDbDirectory!);
      }
      if (PublicOS.driftDbPath != null) {
        dirs.add(File(PublicOS.driftDbPath!).parent.path);
      }
      for (final path in dirs) {
        await step('empty $path', () async {
          final dir = Directory(path);
          if (!await dir.exists()) return;
          await for (final entity in dir.list(followLinks: false)) {
            try {
              await entity.delete(recursive: true);
            } catch (e) {
              Log.e('Auth', 'wipe: could not delete ${entity.path}: $e');
            }
          }
        });
      }
    }

    PublicOS.isAuthenticated = false;
    PublicOS.isInitialized = false;
  }
}

/// PBKDF2-HMAC-SHA256 of the PIN, run off the main isolate.
/// `args` = [pin bytes, salt bytes].
Uint8List _derivePin(List<List<int>> args) {
  final kdf = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))
    ..init(Pbkdf2Parameters(
        Uint8List.fromList(args[1]), PublicOSAuth._pinIterations, 32));
  return kdf.process(Uint8List.fromList(args[0]));
}

/// What stands between a cold start and the app. See [PublicOSAuth.authGate].
enum AuthGate {
  /// The device has a lock: [PublicOSAuth.authenticate] asks for it.
  deviceLock,

  /// An app PIN exists: ask for it.
  appPin,

  /// An app PIN exists and its tries are spent: only a wipe is left.
  appPinLocked,

  /// No device lock and no app PIN yet.
  noLock,
}

enum PinCheck { ok, wrong, locked }

/// What [PublicOSAuth.removePin] did. `noDeviceLock`: refused, the device
/// has no lock to hand the gate to (no try was counted).
enum PinRemoval { removed, wrong, locked, noDeviceLock }

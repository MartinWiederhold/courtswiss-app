import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:local_auth/local_auth.dart';

/// Service for biometric authentication (Face ID / Touch ID / Fingerprint).
/// Stores credentials securely in the platform keychain.
class BiometricService {
  static final _auth = LocalAuthentication();
  static const _storage = FlutterSecureStorage();

  static const _keyEmail = 'bio_email';
  static const _keyPassword = 'bio_password';
  static const _keyEnabled = 'bio_enabled';

  /// Check if biometrics are available on this device.
  static Future<bool> isAvailable() async {
    try {
      final canCheck = await _auth.canCheckBiometrics;
      final isSupported = await _auth.isDeviceSupported();
      return canCheck && isSupported;
    } catch (e) {
      debugPrint('[BiometricService] isAvailable error: $e');
      return false;
    }
  }

  /// Check if biometric login is enabled (user opted in + credentials stored).
  static Future<bool> isEnabled() async {
    try {
      final enabled = await _storage.read(key: _keyEnabled);
      if (enabled != 'true') return false;
      final email = await _storage.read(key: _keyEmail);
      final password = await _storage.read(key: _keyPassword);
      return email != null && password != null;
    } catch (e) {
      debugPrint('[BiometricService] isEnabled error: $e');
      return false;
    }
  }

  /// Store credentials and enable biometric login.
  static Future<void> enable(String email, String password) async {
    await _storage.write(key: _keyEmail, value: email);
    await _storage.write(key: _keyPassword, value: password);
    await _storage.write(key: _keyEnabled, value: 'true');
  }

  /// Disable biometric login and clear stored credentials.
  static Future<void> disable() async {
    await _storage.delete(key: _keyEmail);
    await _storage.delete(key: _keyPassword);
    await _storage.delete(key: _keyEnabled);
  }

  /// Authenticate using biometrics. Returns the stored credentials on success.
  static Future<({String email, String password})?> authenticate({
    String reason = 'Bitte authentifiziere dich, um dich anzumelden.',
  }) async {
    try {
      final didAuth = await _auth.authenticate(
        localizedReason: reason,
        options: const AuthenticationOptions(
          stickyAuth: true,
          biometricOnly: true,
        ),
      );
      if (!didAuth) return null;

      final email = await _storage.read(key: _keyEmail);
      final password = await _storage.read(key: _keyPassword);
      if (email == null || password == null) return null;

      return (email: email, password: password);
    } catch (e) {
      debugPrint('[BiometricService] authenticate error: $e');
      return null;
    }
  }
}

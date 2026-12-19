import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Leichtgewichtiger JSON-Cache für den Read-Only-Offline-Modus.
///
/// Namespace: jeder Eintrag liegt unter `cache:<uid>:<key>`. Das garantiert,
/// dass nach einem Nutzerwechsel keine fremden Daten sichtbar werden.
/// `clearForUser(uid)` beim Logout räumt alles weg.
class OfflineCache {
  OfflineCache._();

  static String _k(String uid, String key) => 'cache:$uid:$key';

  /// Schreibt einen beliebigen JSON-serialisierbaren Wert und speichert
  /// das Save-Datum als ISO-8601-String.
  static Future<void> write(String uid, String key, Object? data) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final payload = jsonEncode({
        'savedAt': DateTime.now().toIso8601String(),
        'data': data,
      });
      await prefs.setString(_k(uid, key), payload);
    } catch (e) {
      if (kDebugMode) debugPrint('[OfflineCache] write($key) failed: $e');
    }
  }

  /// Lädt einen Cache-Eintrag. `null`, wenn nichts da ist oder der
  /// Payload beschädigt ist.
  static Future<CacheEntry?> read(String uid, String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_k(uid, key));
      if (raw == null) return null;
      final map = jsonDecode(raw);
      if (map is! Map) return null;
      final savedAt = DateTime.tryParse(map['savedAt'] as String? ?? '');
      if (savedAt == null) return null;
      return CacheEntry(data: map['data'], savedAt: savedAt);
    } catch (e) {
      if (kDebugMode) debugPrint('[OfflineCache] read($key) failed: $e');
      return null;
    }
  }

  /// Entfernt einen einzelnen Eintrag.
  static Future<void> remove(String uid, String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_k(uid, key));
    } catch (_) {}
  }

  /// Löscht alle Cache-Einträge eines Nutzers. Beim Logout.
  static Future<void> clearForUser(String uid) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final prefix = 'cache:$uid:';
      final keys = prefs.getKeys().where((k) => k.startsWith(prefix)).toList();
      for (final k in keys) {
        await prefs.remove(k);
      }
    } catch (e) {
      if (kDebugMode) debugPrint('[OfflineCache] clearForUser failed: $e');
    }
  }
}

class CacheEntry {
  final Object? data;
  final DateTime savedAt;
  CacheEntry({required this.data, required this.savedAt});
}

/// Gemeinsame Rückgabestruktur für cache-fähige Reads.
class LoadResult<T> {
  final T data;
  final bool fromCache;
  final DateTime? cachedAt;

  LoadResult.fresh(this.data)
      : fromCache = false,
        cachedAt = null;
  LoadResult.cached(this.data, this.cachedAt) : fromCache = true;
}

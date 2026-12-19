import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Minimaler Online-/Offline-Wächter ohne extra Package.
///
/// Wir verzichten bewusst auf `connectivity_plus`: Flutter und das
/// darunterliegende OS können "Netz vorhanden" melden, obwohl kein
/// Internet durchgeht (Captive Portals, Flugmodus-Edgecases im
/// Simulator, VPN-Kippschalter). Die zuverlässigste Signale sind:
///   1. Erfolgreicher/fehlgeschlagener API-Call (via [reportOnline] /
///      [reportOffline] aus den Services).
///   2. Periodischer leichter DNS-Lookup auf einen bekannten Host.
///
/// Der Service behält den letzten bekannten Zustand und notifiziert
/// Listener nur, wenn er sich wirklich ändert.
class ConnectivityService {
  ConnectivityService._();
  static final ConnectivityService instance = ConnectivityService._();

  final ValueNotifier<bool> isOnline = ValueNotifier<bool>(true);
  Timer? _probeTimer;

  /// Einmalig beim App-Start aufrufen. Startet einen 30-s-DNS-Heartbeat.
  Future<void> init() async {
    await _probeOnce();
    _probeTimer ??= Timer.periodic(const Duration(seconds: 30), (_) => _probeOnce());
  }

  void dispose() {
    _probeTimer?.cancel();
    _probeTimer = null;
  }

  /// Von Services aufzurufen, wenn ein Call erfolgreich war.
  void reportOnline() {
    if (!isOnline.value) {
      isOnline.value = true;
    }
  }

  /// Von Services aufzurufen, wenn ein Call wegen Netz fehlgeschlagen ist.
  void reportOffline() {
    if (isOnline.value) {
      isOnline.value = false;
    }
  }

  Future<void> _probeOnce() async {
    try {
      final res = await InternetAddress.lookup('supabase.co')
          .timeout(const Duration(seconds: 3));
      final up = res.isNotEmpty && res.first.rawAddress.isNotEmpty;
      if (up != isOnline.value) {
        if (kDebugMode) {
          debugPrint('[Connectivity] probe → ${up ? 'online' : 'offline'}');
        }
        isOnline.value = up;
      }
    } catch (_) {
      if (isOnline.value) {
        if (kDebugMode) debugPrint('[Connectivity] probe → offline');
        isOnline.value = false;
      }
    }
  }
}

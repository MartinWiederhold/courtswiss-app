import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Kategorie, aus der die UI den richtigen Fehler-Zustand ableitet.
enum DataErrorKind {
  /// Kein Netz / Socket weg / Timeout. UI darf gecachte Daten anzeigen
  /// und einen "Offline"-Banner einblenden.
  offline,

  /// Server/Backend-Fehler (4xx/5xx, PostgREST, RLS, PGRST*). Für den Nutzer
  /// als "Serverfehler" darstellen, nicht als "Verbindungsproblem".
  server,

  /// Session/Token abgelaufen oder ungültig. AuthGate kümmert sich darum.
  auth,

  /// Alles andere.
  unknown,
}

class DataError implements Exception {
  final DataErrorKind kind;
  final String message;
  final String? details;
  final Object? cause;

  DataError(this.kind, this.message, {this.details, this.cause});

  @override
  String toString() => 'DataError($kind): $message${details != null ? ' — $details' : ''}';

  /// Klassifiziert einen beliebigen Fehler aus den Supabase-/HTTP-Stacks.
  /// Loggt im Debug-Build die originale Fehlermeldung (hilfreich für die
  /// nächste TestFlight-Diagnose), zeigt aber dem Nutzer nur eine klare
  /// Kategorie.
  static DataError classify(Object error, {String? context}) {
    if (kDebugMode) {
      debugPrint('[DataError] ${context ?? ''} raw=$error');
    }

    // ── Offline: SocketException, Timeout, DNS-Lookup, Connection refused.
    if (error is SocketException ||
        error is TimeoutException ||
        error is HttpException) {
      return DataError(
        DataErrorKind.offline,
        'Keine Internetverbindung',
        details: error.toString(),
        cause: error,
      );
    }

    // supabase_flutter wrappt manche Netzfehler in ClientException o.ä.;
    // wir prüfen anhand des toString() (Dart hat kein gemeinsames Interface).
    final s = error.toString();
    final lower = s.toLowerCase();
    if (lower.contains('socketexception') ||
        lower.contains('failed host lookup') ||
        lower.contains('connection closed') ||
        lower.contains('connection refused') ||
        lower.contains('connection reset') ||
        lower.contains('network is unreachable') ||
        lower.contains('timeoutexception') ||
        lower.contains('operation timed out')) {
      return DataError(
        DataErrorKind.offline,
        'Keine Internetverbindung',
        details: s,
        cause: error,
      );
    }

    // ── Auth-Fehler (abgelaufenes JWT, falsche Credentials).
    if (error is AuthException) {
      return DataError(
        DataErrorKind.auth,
        error.message,
        details: error.statusCode,
        cause: error,
      );
    }

    // ── PostgREST-Fehler (400/401/403/404/500 mit PGRST*-Code).
    if (error is PostgrestException) {
      return DataError(
        DataErrorKind.server,
        error.message,
        details: '${error.code ?? '?'} ${error.details ?? ''}'.trim(),
        cause: error,
      );
    }

    // ── Storage/Function-Fehler.
    if (error is StorageException || error is FunctionException) {
      return DataError(
        DataErrorKind.server,
        error.toString(),
        cause: error,
      );
    }

    return DataError(
      DataErrorKind.unknown,
      s,
      cause: error,
    );
  }
}

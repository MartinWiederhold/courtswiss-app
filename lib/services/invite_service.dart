import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class InviteService {
  static final _supabase = Supabase.instance.client;

  /// Creates an invite for a team. Returns the token string.
  ///
  /// Throws a descriptive [Exception] when:
  ///  - The current user is null (not authenticated).
  ///  - The RPC returns null or an unexpected type.
  ///  - The Supabase call fails (PostgrestException is re-thrown with detail).
  static Future<String> createInvite(String teamId) async {
    final uid = _supabase.auth.currentUser?.id;
    if (uid == null) {
      debugPrint('[InviteService] createInvite – user is null, cannot create invite');
      throw Exception('Nicht eingeloggt. Bitte erneut anmelden.');
    }
    if (teamId.isEmpty) {
      debugPrint('[InviteService] createInvite – teamId is empty');
      throw Exception('Ungültige Team-ID.');
    }

    debugPrint('[InviteService] createInvite teamId=$teamId uid=${uid.substring(0, 8)}…');

    try {
      final result = await _supabase.rpc(
        'create_team_invite',
        params: {'p_team_id': teamId},
      );

      if (result == null) {
        debugPrint('[InviteService] createInvite – RPC returned null');
        throw Exception('Server hat keinen Token zurückgegeben (null). '
            'Bitte prüfe ob die Datenbankfunktion "create_team_invite" existiert.');
      }

      if (result is! String) {
        debugPrint('[InviteService] createInvite – unexpected type: ${result.runtimeType} value=$result');
        throw Exception('Unerwarteter Servertyp (${result.runtimeType}). '
            'Erwartet: String.');
      }

      if (result.isEmpty) {
        debugPrint('[InviteService] createInvite – RPC returned empty string');
        throw Exception('Server hat einen leeren Token zurückgegeben.');
      }

      debugPrint('[InviteService] createInvite – token created OK (length=${result.length})');
      return result;
    } on PostgrestException catch (e) {
      debugPrint('[InviteService] createInvite PostgrestException: '
          'code=${e.code} message=${e.message} hint=${e.hint} details=${e.details}');
      // Provide the real reason to the UI layer
      final reason = e.hint ?? e.message;
      throw Exception('Datenbankfehler: $reason');
    }
  }

  /// Accepts an invite by token.
  /// Returns ({teamId, joined}) – joined=false means user was already a member.
  ///
  /// Throws a descriptive [Exception] on any failure.
  static Future<({String teamId, bool joined})> acceptInvite(
    String token,
  ) async {
    final uid = _supabase.auth.currentUser?.id;
    if (uid == null) {
      debugPrint('[InviteService] acceptInvite – user is null');
      throw Exception('Nicht eingeloggt. Bitte erneut anmelden.');
    }
    if (token.isEmpty) {
      debugPrint('[InviteService] acceptInvite – token is empty');
      throw Exception('Ungültiger Token (leer).');
    }

    debugPrint('[InviteService] acceptInvite token=${token.length > 8 ? token.substring(0, 8) : token}… uid=${uid.substring(0, 8)}…');

    try {
      final result = await _supabase.rpc(
        'accept_team_invite',
        params: {'p_token': token},
      );

      if (result == null) {
        debugPrint('[InviteService] acceptInvite – RPC returned null');
        throw Exception('Server hat keine Antwort zurückgegeben. '
            'Der Token könnte abgelaufen sein.');
      }

      if (result is! Map) {
        debugPrint('[InviteService] acceptInvite – unexpected type: ${result.runtimeType}');
        throw Exception('Unerwarteter Servertyp (${result.runtimeType}).');
      }

      final data = Map<String, dynamic>.from(result);

      final teamId = data['team_id'];
      if (teamId == null || teamId is! String || teamId.isEmpty) {
        debugPrint('[InviteService] acceptInvite – missing/invalid team_id in response: $data');
        throw Exception('Ungültige Serverantwort: team_id fehlt oder ist kein String.');
      }

      final joined = data['joined'];
      if (joined == null || joined is! bool) {
        debugPrint('[InviteService] acceptInvite – missing/invalid joined in response: $data');
        throw Exception('Ungültige Serverantwort: joined-Feld fehlt oder ist kein Boolean.');
      }

      debugPrint('[InviteService] acceptInvite OK teamId=$teamId joined=$joined');
      return (teamId: teamId, joined: joined);
    } on PostgrestException catch (e) {
      debugPrint('[InviteService] acceptInvite PostgrestException: '
          'code=${e.code} message=${e.message} hint=${e.hint} details=${e.details}');
      final reason = e.hint ?? e.message;
      throw Exception('Datenbankfehler beim Annehmen der Einladung: $reason');
    }
  }

  /// Build the invite deep link (custom scheme – used internally by the app)
  static String buildDeepLink(String token) {
    return 'lineup://join?token=$token';
  }

  /// Build the shareable HTTPS link (clickable in WhatsApp, etc.)
  static String buildShareLink(String token) {
    return 'https://courtswiss.netlify.app/join?token=$token';
  }

  /// Build the share text
  static String buildShareText(String token, String teamName) {
    final link = buildShareLink(token);
    return 'Tritt meinem Interclub-Team "$teamName" bei Lineup bei:\n$link';
  }
}

// ── DEV NOTE ──────────────────────────────────────────────────────
// New service: Handles linking anonymous identities to registered accounts.
//
// Strategy:
//   Supabase supports upgrading an anonymous user to an email/password
//   user via `updateUser(email, password)`. When this works, no data
//   migration is needed because the user_id stays the same (in-place
//   upgrade — the common, fully-authorized case).
//
//   However, if the user already has a *different* existing account
//   and logs in instead of upgrading, the old anon user_id is abandoned.
//   Historically we then called the RPC `migrate_anon_user_data(old,new)`
//   to fold the abandoned anon data into the new id.
//
// MIGRATION HARDENING (LineUp dedicated project):
//   In the shared source project that broad RPC was executable by
//   `authenticated`, which is an authorization hole: the function only
//   checks `auth.uid() = p_new_uid` and does NOT verify the caller is
//   entitled to `p_old_uid`. The dedicated target project does **not**
//   grant `authenticated` EXECUTE on it, so the cross-account call will
//   fail there by design.
//
//   This client is therefore defensive:
//     • In-place upgrade (same uid) → never calls the RPC. Preserved.
//     • Cross-account fold → attempts the RPC at most [_maxAttempts] times
//       for *transient* errors, then stops. A *permanent* error
//       (missing privilege / function absent) stops immediately — no
//       endless per-login retry storm.
//     • Success is only reported when the server actually confirms
//       `migrated == true` — never faked.
//     • When the automatic path is not permitted, the abandoned anon uid
//       is parked as a "pending claim" so the authorized, captain-approved
//       claim flow (admin/service-only `admin_relink_anon` + audit) can
//       pick it up. Automatic linking stays limited to the same-device
//       anonymous→registered case.
// ──────────────────────────────────────────────────────────────────

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Service for linking anonymous sessions to registered identities.
///
/// Usage:
///   - Call [saveAnonUid] whenever an anonymous session is created.
///   - Call [migrateIfNeeded] after a successful sign-up or login when the
///     active session is no longer anonymous.
class IdentityLinkService {
  static const _prefKey = 'cs_anon_uid';
  static const _prefKeyWasAnon = 'cs_anon_uid_was_anon';
  static const _prefKeyAttempts = 'cs_anon_migrate_attempts';

  /// Set when the automatic fold is not permitted (hardened target) or keeps
  /// failing transiently. Holds the abandoned anon uid so the authorized
  /// claim flow can surface/consume it. Never auto-retried as an RPC.
  static const _prefKeyPendingClaim = 'cs_anon_pending_claim_uid';

  /// Upper bound on transient retries so a flaky server can never turn into
  /// an endless per-login failure loop.
  static const _maxAttempts = 3;

  static final _supabase = Supabase.instance.client;

  /// Persist the current anonymous user_id so we can migrate later.
  ///
  /// Also stores a boolean flag confirming the user was anonymous
  /// (email == null) at the time of saving.
  static Future<void> saveAnonUid() async {
    final user = _supabase.auth.currentUser;
    if (user == null) return;
    if (user.isAnonymous != true) return;

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefKey, user.id);
    // Record that the user was genuinely anonymous (no email)
    await prefs.setBool(_prefKeyWasAnon, user.email == null);
    await prefs.remove(_prefKeyAttempts);
    debugPrint('IdentityLinkService: saved anon uid=${user.id}');
  }

  /// If there was a previous anonymous session, migrate its data
  /// to the current (newly registered/logged-in) user.
  ///
  /// Returns `true` only when the server **confirms** the data was migrated.
  ///
  /// Conditions for the automatic fold to even be attempted:
  ///   a) savedAnonUid != null
  ///   b) current user_id != savedAnonUid (different user → login, not upgrade)
  ///   c) the saved user was anon (email == null at time of save)
  static Future<bool> migrateIfNeeded() async {
    final prefs = await SharedPreferences.getInstance();
    final oldUid = prefs.getString(_prefKey);
    if (oldUid == null) return false;

    final newUser = _supabase.auth.currentUser;
    if (newUser == null) return false;
    if (newUser.isAnonymous == true) return false; // still anon, skip

    if (newUser.id == oldUid) {
      // Same user (upgraded in-place via updateUser), no migration needed.
      debugPrint('IdentityLinkService: same user_id after upgrade, no migration');
      await _clearAll(prefs);
      return false;
    }

    // ── Safety check: was the saved session genuinely anonymous? ──
    final wasAnon = prefs.getBool(_prefKeyWasAnon) ?? false;
    if (!wasAnon) {
      debugPrint(
        'IdentityLinkService: saved UID was not anon (wasAnon=$wasAnon), '
        'skipping migration',
      );
      await _clearAll(prefs);
      return false;
    }

    debugPrint(
      'IdentityLinkService: attempting data fold $oldUid → ${newUser.id}',
    );

    try {
      final result = await _supabase.rpc(
        'migrate_anon_user_data',
        params: {
          'p_old_uid': oldUid,
          'p_new_uid': newUser.id,
        },
      );

      // Never fake success: only clear + report migrated when the server
      // explicitly confirms it. The RPC returns jsonb {"migrated": bool,...}.
      if (_serverConfirmedMigration(result)) {
        debugPrint('IdentityLinkService: migration confirmed=$result');
        await _clearAll(prefs);
        return true;
      }

      // RPC ran but did not confirm a migration (e.g. {"migrated": false}).
      // Do not keep hammering it; hand the uid to the authorized claim flow.
      debugPrint(
        'IdentityLinkService: RPC did not confirm migration ($result) — '
        'parking as pending claim',
      );
      await _parkPendingClaim(prefs, oldUid);
      return false;
    } on PostgrestException catch (e) {
      if (_isPermanent(e)) {
        // Expected in the hardened target: `authenticated` has no EXECUTE, or
        // the broad RPC is intentionally absent. Never retry — route to the
        // authorized, captain-approved claim path instead.
        debugPrint(
          'IdentityLinkService: fold not permitted (${e.code}) — '
          'parking as pending claim, no retry',
        );
        await _parkPendingClaim(prefs, oldUid);
        return false;
      }
      // Transient server-side error → bounded retry.
      return _recordTransientFailure(prefs, oldUid, 'postgrest ${e.code}');
    } catch (e) {
      // Network / unknown → bounded retry, never infinite.
      return _recordTransientFailure(prefs, oldUid, '$e');
    }
  }

  /// The abandoned anonymous uid that still needs an authorized claim, if any.
  /// Surfaced for the captain-approved re-invite/claim flow; `null` otherwise.
  static Future<String?> pendingAnonClaimUid() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_prefKeyPendingClaim);
  }

  /// Clear a pending claim once the authorized flow has resolved (or declined) it.
  static Future<void> clearPendingClaim() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefKeyPendingClaim);
  }

  /// Clear any saved anon UID (e.g. on explicit sign-out or after migration).
  static Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await _clearAll(prefs);
  }

  // ── internals ────────────────────────────────────────────────────

  /// True only when the RPC's jsonb result explicitly reports `migrated: true`.
  static bool _serverConfirmedMigration(dynamic result) {
    if (result is Map) return result['migrated'] == true;
    // Any other shape is treated as unconfirmed on purpose (no faking).
    return false;
  }

  /// Permanent = no point retrying this session or any future one:
  /// insufficient privilege, undefined function, or PostgREST "function not
  /// found / not exposed".
  static bool _isPermanent(PostgrestException e) {
    final code = e.code ?? '';
    const permanent = {
      '42501', // insufficient_privilege (no EXECUTE grant)
      '42883', // undefined_function
      '42P01', // undefined_table (hardened target w/o these objects)
      'PGRST202', // function not found in schema cache
      'PGRST203', // ambiguous / not exposed
    };
    return permanent.contains(code);
  }

  /// Bounded transient retry. Keeps the saved uid for another attempt until
  /// [_maxAttempts] is reached, then parks it as a pending claim so it never
  /// loops forever.
  static Future<bool> _recordTransientFailure(
    SharedPreferences prefs,
    String oldUid,
    String reason,
  ) async {
    final attempts = (prefs.getInt(_prefKeyAttempts) ?? 0) + 1;
    if (attempts >= _maxAttempts) {
      debugPrint(
        'IdentityLinkService: transient fold failure ($reason), '
        'reached max attempts ($attempts) — parking as pending claim',
      );
      await _parkPendingClaim(prefs, oldUid);
      return false;
    }
    await prefs.setInt(_prefKeyAttempts, attempts);
    debugPrint(
      'IdentityLinkService: transient fold failure ($reason), '
      'attempt $attempts/$_maxAttempts — will retry',
    );
    return false;
  }

  /// Park the abandoned anon uid for the authorized claim flow and stop the
  /// automatic RPC path (removes the retry trigger + attempt counter).
  static Future<void> _parkPendingClaim(
    SharedPreferences prefs,
    String oldUid,
  ) async {
    await prefs.setString(_prefKeyPendingClaim, oldUid);
    await prefs.remove(_prefKey);
    await prefs.remove(_prefKeyWasAnon);
    await prefs.remove(_prefKeyAttempts);
  }

  static Future<void> _clearAll(SharedPreferences prefs) async {
    await prefs.remove(_prefKey);
    await prefs.remove(_prefKeyWasAnon);
    await prefs.remove(_prefKeyAttempts);
  }
}

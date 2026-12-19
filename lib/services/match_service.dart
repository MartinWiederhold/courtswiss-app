import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'connectivity_service.dart';
import 'data_error.dart';
import 'offline_cache.dart';

class MatchService {
  static final _supabase = Supabase.instance.client;

  static const _cacheKeyAll = 'matches_all';
  static String _cacheKeyForTeam(String teamId) => 'matches_team_$teamId';

  /// Fires whenever a match is created or deleted.
  /// Other screens (e.g. SpieleOverviewScreen) can listen to this to
  /// know when they should reload their data.
  static final ValueNotifier<int> matchChangeNotifier = ValueNotifier<int>(0);

  /// Increment the notifier to signal that matches have changed.
  static void notifyMatchesChanged() => matchChangeNotifier.value++;

  /// Lists all matches across ALL teams the current user belongs to.
  ///
  /// Each returned row includes the original match columns plus a joined
  /// `team_name` field resolved from `cs_teams.name`.
  /// Results are ordered by `match_at` ascending (next game first).
  static Future<List<Map<String, dynamic>>> listAllMyMatches() async {
    final user = _supabase.auth.currentUser;
    if (user == null) return [];

    // 1. Fetch team IDs the user belongs to
    final memberships = await _supabase
        .from('cs_team_members')
        .select('team_id')
        .eq('user_id', user.id);

    final teamIds =
        (memberships as List).map((m) => m['team_id'] as String).toList();
    if (teamIds.isEmpty) {
      await OfflineCache.write(user.id, _cacheKeyAll, const <Map<String, dynamic>>[]);
      ConnectivityService.instance.reportOnline();
      return [];
    }

    // 2. Fetch matches for those teams, joined with team name
    final rows = await _supabase
        .from('cs_matches')
        .select('*, cs_teams!inner(name)')
        .inFilter('team_id', teamIds)
        .order('match_at', ascending: true);

    // Flatten the joined team name into each row for easy access
    final flat = List<Map<String, dynamic>>.from(rows).map((row) {
      final team = row['cs_teams'];
      final teamName =
          (team is Map<String, dynamic>) ? team['name'] as String? : null;
      return {...row, 'team_name': teamName ?? '–'};
    }).toList();

    await OfflineCache.write(user.id, _cacheKeyAll, flat);
    ConnectivityService.instance.reportOnline();
    return flat;
  }

  /// Offline-fähige Variante von [listAllMyMatches].
  static Future<LoadResult<List<Map<String, dynamic>>>> listAllMyMatchesCached() async {
    final user = _supabase.auth.currentUser;
    if (user == null) return LoadResult.fresh(const <Map<String, dynamic>>[]);

    try {
      final fresh = await listAllMyMatches();
      return LoadResult.fresh(fresh);
    } catch (e) {
      final err = DataError.classify(e, context: 'MatchService.listAllMyMatches');
      if (err.kind == DataErrorKind.offline) {
        ConnectivityService.instance.reportOffline();
        final cached = await OfflineCache.read(user.id, _cacheKeyAll);
        if (cached != null) {
          final list = List<Map<String, dynamic>>.from(
              (cached.data as List? ?? const []).whereType<Map>()
                  .map((m) => Map<String, dynamic>.from(m)));
          return LoadResult.cached(list, cached.savedAt);
        }
      }
      throw err;
    }
  }

  /// Lists all matches for a team, ordered by date ascending.
  static Future<List<Map<String, dynamic>>> listMatches(String teamId) async {
    final rows = await _supabase
        .from('cs_matches')
        .select()
        .eq('team_id', teamId)
        .order('match_at', ascending: true);
    final list = List<Map<String, dynamic>>.from(rows);
    final user = _supabase.auth.currentUser;
    if (user != null) {
      await OfflineCache.write(user.id, _cacheKeyForTeam(teamId), list);
      ConnectivityService.instance.reportOnline();
    }
    return list;
  }

  /// Offline-fähige Variante von [listMatches].
  static Future<LoadResult<List<Map<String, dynamic>>>> listMatchesCached(
      String teamId) async {
    final user = _supabase.auth.currentUser;
    try {
      final fresh = await listMatches(teamId);
      return LoadResult.fresh(fresh);
    } catch (e) {
      final err = DataError.classify(e, context: 'MatchService.listMatches');
      if (err.kind == DataErrorKind.offline && user != null) {
        ConnectivityService.instance.reportOffline();
        final cached = await OfflineCache.read(user.id, _cacheKeyForTeam(teamId));
        if (cached != null) {
          final list = List<Map<String, dynamic>>.from(
              (cached.data as List? ?? const []).whereType<Map>()
                  .map((m) => Map<String, dynamic>.from(m)));
          return LoadResult.cached(list, cached.savedAt);
        }
      }
      throw err;
    }
  }

  /// Creates a new match. Only team admins (captain/creator) may call this.
  static Future<void> createMatch({
    required String teamId,
    required String opponent,
    required DateTime matchAt,
    bool? isHome,
    String? location,
    String? note,
  }) async {
    final uid = _supabase.auth.currentUser?.id;
    if (uid == null) throw Exception('Not authenticated');
    if (!ConnectivityService.instance.isOnline.value) {
      throw DataError(DataErrorKind.offline, 'onlineOnly');
    }

    await _supabase.from('cs_matches').insert({
      'team_id': teamId,
      'opponent': opponent,
      'match_at': matchAt.toUtc().toIso8601String(),
      'is_home': isHome,
      'location': location,
      'note': note,
      'created_by': uid,
    });
    notifyMatchesChanged();
  }

  /// Loads all availability rows for a single match.
  static Future<List<Map<String, dynamic>>> listAvailability(
    String matchId,
  ) async {
    final rows = await _supabase
        .from('cs_match_availability')
        .select()
        .eq('match_id', matchId);
    return List<Map<String, dynamic>>.from(rows);
  }

  /// Loads availability rows for multiple matches in one call.
  static Future<List<Map<String, dynamic>>> listAvailabilityBatch(
    List<String> matchIds,
  ) async {
    if (matchIds.isEmpty) return [];
    final rows = await _supabase
        .from('cs_match_availability')
        .select('match_id, user_id, status')
        .inFilter('match_id', matchIds);
    return List<Map<String, dynamic>>.from(rows);
  }

  /// Updates an existing match (only admins via RLS).
  static Future<void> updateMatch(
    String matchId,
    Map<String, dynamic> patch,
  ) async {
    await _supabase.from('cs_matches').update(patch).eq('id', matchId);
  }

  /// Deletes a match (only admins via RLS). Cascades to availability.
  static Future<void> deleteMatch(String matchId) async {
    await _supabase.from('cs_matches').delete().eq('id', matchId);
    notifyMatchesChanged();
  }

  /// Sets (upserts) the current user's availability for a match.
  static Future<void> setAvailability({
    required String matchId,
    required String status,
    String? comment,
  }) async {
    final uid = _supabase.auth.currentUser?.id;
    if (uid == null) throw Exception('Not authenticated');
    if (!ConnectivityService.instance.isOnline.value) {
      throw DataError(DataErrorKind.offline, 'onlineOnly');
    }

    debugPrint('[MatchService] SET_AVAILABILITY userId=${uid.substring(0, 8)}… matchId=$matchId status=$status');

    await _supabase.from('cs_match_availability').upsert({
      'match_id': matchId,
      'user_id': uid,
      'status': status,
      'comment': comment,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    }, onConflict: 'match_id,user_id');
  }
}

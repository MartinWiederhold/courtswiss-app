// ── DEV NOTE ──────────────────────────────────────────────────────
// UPDATED: AuthGate now shows AuthScreen when no session exists,
// instead of a loading spinner (we no longer auto-create anon).
// Invite links arriving without a session create an on-demand anon
// session so the invite can still be accepted.
// Password recovery deep links push ResetPasswordScreen.
// Modified as part of Auth/Onboarding v2 rework.
// ──────────────────────────────────────────────────────────────────

import 'dart:async';
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../l10n/app_localizations.dart';
import '../services/profile_service.dart';
import '../services/identity_link_service.dart';
import '../services/invite_service.dart';
import '../services/deep_link_service.dart';
import '../services/notification_service.dart';
import '../services/push_service.dart';
import '../services/team_player_service.dart';
import '../theme/cs_theme.dart';
import '../widgets/ui/ui.dart';
import '../screens/auth_screen.dart';
import '../screens/main_tab_screen.dart';
import '../screens/team_detail_screen.dart';
import '../screens/claim_screen.dart';
import '../screens/self_registration_screen.dart';
import '../screens/reset_password_screen.dart';

class AuthGate extends StatefulWidget {
  const AuthGate({super.key});

  @override
  State<AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<AuthGate> {
  StreamSubscription<String>? _inviteSub;
  StreamSubscription<AuthState>? _authEventSub;
  StreamSubscription<String>? _recoverySub;
  StreamSubscription<String>? _signupSub;

  /// True while we're creating an on-demand anon session for an invite.
  bool _creatingAnonForInvite = false;

  /// Guard so the "Neues Passwort" screen is pushed exactly once per recovery.
  bool _resetShown = false;

  @override
  void initState() {
    super.initState();
    _listenForInviteWithoutSession();
    _listenForAuthEvents();
    _listenForPasswordRecovery();
    _listenForSignupConfirmation();
  }

  @override
  void dispose() {
    _inviteSub?.cancel();
    _authEventSub?.cancel();
    _recoverySub?.cancel();
    _signupSub?.cancel();
    super.dispose();
  }

  /// Consume password-recovery deep links from the LineUp reset mail.
  ///
  /// The mail links to `io.courtswiss://reset-password?token_hash=…&type=recovery`.
  /// DeepLinkService surfaces the token_hash here; we exchange it via
  /// `verifyOTP(recovery)`, which establishes the recovery session and makes
  /// gotrue emit [AuthChangeEvent.passwordRecovery] — handled above to push the
  /// ResetPasswordScreen. Running verifyOTP only once we are listening avoids a
  /// cold-start race; a token_hash that arrived before this widget mounted is
  /// picked up from the pending slot.
  void _listenForPasswordRecovery() {
    _recoverySub =
        DeepLinkService.instance.onRecoveryTokenHash.listen(_consumeRecovery);
    final pending = DeepLinkService.instance.pendingRecoveryTokenHash;
    if (pending != null) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _consumeRecovery(pending));
    }
  }

  Future<void> _consumeRecovery(String tokenHash) async {
    DeepLinkService.instance.clearPendingRecovery();
    try {
      await Supabase.instance.client.auth
          .verifyOTP(type: OtpType.recovery, tokenHash: tokenHash);
      // Success → gotrue emits passwordRecovery → _listenForAuthEvents pushes
      // the ResetPasswordScreen.
    } catch (e) {
      debugPrint('AuthGate: recovery verifyOTP failed: $e');
      // ctx is fetched fresh from the global navigator AFTER the await (not a
      // captured/stale BuildContext), so this is safe.
      final ctx = navigatorKey.currentContext;
      if (ctx != null) {
        // ignore: use_build_context_synchronously
        CsToast.error(ctx, 'Link ungültig oder abgelaufen. Bitte neu anfordern.');
      }
    }
  }

  /// Consume signup-confirmation deep links from the LineUp signup mail.
  /// Mail link: https://courtswiss.netlify.app/confirm?token_hash=…&type=signup
  /// verifyOTP(signup) marks the account as confirmed AND establishes a session
  /// — AuthGate.build then switches to LoggedInScreen automatically.
  void _listenForSignupConfirmation() {
    _signupSub =
        DeepLinkService.instance.onSignupTokenHash.listen(_consumeSignup);
    final pending = DeepLinkService.instance.pendingSignupTokenHash;
    if (pending != null) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _consumeSignup(pending));
    }
  }

  Future<void> _consumeSignup(String tokenHash) async {
    DeepLinkService.instance.clearPendingSignup();
    try {
      await Supabase.instance.client.auth
          .verifyOTP(type: OtpType.signup, tokenHash: tokenHash);
      // Success → gotrue emits signedIn → AuthGate rebuilds → LoggedInScreen.
    } catch (e) {
      debugPrint('AuthGate: signup verifyOTP failed: $e');
      final ctx = navigatorKey.currentContext;
      if (ctx != null) {
        // ignore: use_build_context_synchronously
        CsToast.error(ctx, 'Link ungültig oder abgelaufen. Bitte neu anfordern.');
      }
    }
  }

  /// If an invite link arrives and there is NO session, create an anon
  /// session on-demand so the invite flow can proceed.
  void _listenForInviteWithoutSession() {
    _inviteSub = DeepLinkService.instance.onInviteToken.listen((token) async {
      final session = Supabase.instance.client.auth.currentSession;
      if (session != null) return; // already logged in → handled by LoggedInScreen

      if (_creatingAnonForInvite) return; // prevent double-fire
      _creatingAnonForInvite = true;
      try {
        debugPrint('AuthGate: creating anon session for invite token');
        await Supabase.instance.client.auth.signInAnonymously();
        // Save the anon UID so we can migrate data later if user registers
        await IdentityLinkService.saveAnonUid();
        // The auth state change will rebuild the widget tree → LoggedInScreen
        // will pick up the pending invite token.
      } catch (e) {
        debugPrint('AuthGate: anon session creation failed: $e');
      } finally {
        _creatingAnonForInvite = false;
      }
    });
  }

  /// Listen for auth events — specifically password recovery.
  ///
  /// When the user clicks a password-reset deep link
  /// (`io.courtswiss://reset-password?code=...`), `supabase_flutter`
  /// automatically exchanges the PKCE code for a session and fires
  /// [AuthChangeEvent.passwordRecovery].  We react by pushing the
  /// [ResetPasswordScreen].
  void _listenForAuthEvents() {
    _authEventSub =
        Supabase.instance.client.auth.onAuthStateChange.listen((data) {
      debugPrint('AuthGate: auth event=${data.event}');
      if (data.event == AuthChangeEvent.passwordRecovery) {
        if (_resetShown) return;
        // Push on the root navigator (works for cold- and warm-start deep links
        // and avoids using a possibly-stale BuildContext across the stream gap).
        final nav = navigatorKey.currentState;
        if (nav == null) return;
        _resetShown = true;
        nav
            .push(
              MaterialPageRoute(builder: (_) => const ResetPasswordScreen()),
            )
            .then((_) => _resetShown = false);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<AuthState>(
      stream: Supabase.instance.client.auth.onAuthStateChange,
      builder: (context, snapshot) {
        final session = Supabase.instance.client.auth.currentSession;

        if (session != null) {
          return const LoggedInScreen();
        }

        // No session → show Auth screen (Login / Register)
        return const AuthScreen();
      },
    );
  }
}

// ══════════════════════════════════════════════════════════════════
//  LoggedInScreen — wraps MainTabScreen + handles invites/push
// ══════════════════════════════════════════════════════════════════

class LoggedInScreen extends StatefulWidget {
  const LoggedInScreen({super.key});

  @override
  State<LoggedInScreen> createState() => _LoggedInScreenState();
}

class _LoggedInScreenState extends State<LoggedInScreen> {
  StreamSubscription<String>? _tokenSub;

  /// Incremented after each successful invite-accept to force TeamsScreen rebuild.
  int _refreshCounter = 0;

  /// Guard to prevent showing the name dialog more than once at a time.
  bool _nameDialogShowing = false;

  /// Guard to prevent concurrent invite processing (deep link can fire twice).
  bool _processingInvite = false;

  @override
  void initState() {
    super.initState();
    _init();
    _listenForInviteTokens();
    _subscribeNotifications();
  }

  @override
  void dispose() {
    _tokenSub?.cancel();
    NotificationService.unsubscribe();
    PushService.dispose();
    super.dispose();
  }

  void _subscribeNotifications() {
    NotificationService.subscribe(
      onInsert: (notification) {
        if (!mounted) return;
        final rootCtx = navigatorKey.currentContext;
        if (rootCtx == null) return;
        final l = AppLocalizations.of(rootCtx);
        final message = NotificationService.formatMessage(notification, l);
        CsToast.info(rootCtx, message);
      },
    );
  }

  Future<void> _init() async {
    // Migrate anon data if this is a fresh login after an anon session
    try {
      final migrated = await IdentityLinkService.migrateIfNeeded();
      if (migrated) {
        debugPrint('LoggedInScreen: anon data migrated successfully');
      }
    } catch (e) {
      debugPrint('IdentityLinkService.migrateIfNeeded error: $e');
    }

    // Ensure profile exists
    try {
      await ProfileService.ensureProfile();
    } catch (e) {
      debugPrint('ensureProfile error: $e');
    }

    // Initialise FCM push notifications (after auth session exists)
    try {
      await PushService.initPush();
    } catch (e) {
      debugPrint('PushService.initPush error: $e');
    }

    // Process pending token from deep link (app opened via link before login)
    final pending = DeepLinkService.instance.pendingToken;
    if (pending != null) {
      DeepLinkService.instance.clearPendingToken();
      await _acceptInviteToken(pending);
    }
  }

  void _listenForInviteTokens() {
    // Listen for deep links arriving while logged in
    _tokenSub = DeepLinkService.instance.onInviteToken.listen((token) {
      DeepLinkService.instance.clearPendingToken();
      _acceptInviteToken(token);
    });
  }

  Future<void> _acceptInviteToken(String token) async {
    // Guard against concurrent invite processing (deep link can fire twice).
    if (_processingInvite) return;
    _processingInvite = true;

    debugPrint('[AuthGate] ACCEPT_INVITE token=${token.length > 8 ? token.substring(0, 8) : token}…');
    try {
      final result = await InviteService.acceptInvite(token);
      debugPrint(
        '[AuthGate] ACCEPT_INVITE result teamId=${result.teamId} joined=${result.joined}',
      );
      if (!mounted) return;

      // Capture navigator via global key – safe across async gaps.
      final nav = navigatorKey.currentState;

      // Pop any pushed screens back to root
      nav?.popUntil((route) => route.isFirst);

      // Force TeamsScreen to rebuild and re-fetch
      setState(() => _refreshCounter++);

      if (result.joined) {
        // Check if user already has a claimed player slot (e.g. re-joining)
        final alreadyClaimed = await TeamPlayerService.getMyClaimedPlayer(
          result.teamId,
        );

        if (!mounted) return;

        if (alreadyClaimed != null) {
          // User already has a player slot → skip registration
          _showToast(CsToast.success, 'Willkommen zurück!');
          _navigateToTeam(result.teamId, null);
        } else {
          // ── New flow: Self-Registration Screen ──
          // Check if team has unclaimed player slots → offer ClaimScreen first
          final hasUnclaimed = await TeamPlayerService.hasUnclaimedPlayers(
            result.teamId,
          );

          Map<String, dynamic>? team;
          try {
            team = await Supabase.instance.client
                .from('cs_teams')
                .select()
                .eq('id', result.teamId)
                .single();
          } catch (_) {}

          if (!mounted) return;
          final teamName = team?['name'] as String? ?? 'Team';

          if (hasUnclaimed) {
            // Team has unclaimed slots → ClaimScreen (pick existing slot)
            final claimed = await nav?.push<bool>(
              MaterialPageRoute(
                builder: (_) => ClaimScreen(
                  teamId: result.teamId,
                  teamName: teamName,
                ),
              ),
            );

            if (!mounted) return;

            if (claimed == true) {
              _showToast(CsToast.success, 'Spieler zugeordnet');
              _navigateToTeam(result.teamId, team);
            } else {
              // User skipped claiming → Self-Registration
              final registered = await nav?.push<bool>(
                MaterialPageRoute(
                  builder: (_) => SelfRegistrationScreen(
                    teamId: result.teamId,
                    teamName: teamName,
                  ),
                ),
              );

              if (!mounted) return;
              if (registered != true) {
                // Fallback: mandatory name dialog
                final name = await _showMandatoryNameDialog(result.teamId);
                if (!mounted) return;
                _showToast(CsToast.success, name != null ? 'Willkommen, $name!' : null);
              }
              _navigateToTeam(result.teamId, team);
            }
          } else {
            // No unclaimed slots → Self-Registration directly
            final registered = await nav?.push<bool>(
              MaterialPageRoute(
                builder: (_) => SelfRegistrationScreen(
                  teamId: result.teamId,
                  teamName: teamName,
                ),
              ),
            );

            if (!mounted) return;
            if (registered != true) {
              // Fallback: mandatory name dialog
              final name = await _showMandatoryNameDialog(result.teamId);
              if (!mounted) return;
              _showToast(CsToast.success, name != null ? 'Willkommen, $name!' : null);
            }
            _navigateToTeam(result.teamId, team);
          }
        }
      } else {
        _showToast(CsToast.info, 'Du bist bereits Mitglied dieses Teams');
      }
    } catch (e) {
      debugPrint('[AuthGate] acceptInvite failed: $e');
      if (!mounted) return;
      final reason = e.toString().replaceFirst('Exception: ', '');
      _showToast(CsToast.error, 'Einladung konnte nicht angenommen werden.\n$reason');
    } finally {
      _processingInvite = false;
    }
  }

  /// Show a toast using the global [navigatorKey] context – safe after async gaps.
  void _showToast(void Function(BuildContext, String) toastFn, String? message) {
    if (message == null) return;
    final ctx = navigatorKey.currentContext;
    if (ctx != null) toastFn(ctx, message);
  }

  Future<void> _navigateToTeam(
    String teamId,
    Map<String, dynamic>? preloadedTeam,
  ) async {
    // Wait one frame so any pending route exit animations (sheet pop,
    // ClaimScreen pop) are fully processed before we push a new route.
    // Pushing in the same frame as a pop can corrupt the navigator
    // overlay's _children list → '_children.contains(child)' assertion.
    final completer = Completer<void>();
    WidgetsBinding.instance.addPostFrameCallback((_) => completer.complete());
    await completer.future;

    if (!mounted) return;

    try {
      final team =
          preloadedTeam ??
          await Supabase.instance.client
              .from('cs_teams')
              .select()
              .eq('id', teamId)
              .single();

      if (!mounted) return;
      navigatorKey.currentState?.push(
        MaterialPageRoute(
          builder: (_) => TeamDetailScreen(teamId: teamId, team: team),
        ),
      );
    } catch (e) {
      debugPrint('Failed to navigate to team detail: $e');
    }
  }

  // ── Mandatory name dialog (blocking, non-dismissible) ──────────

  Future<String?> _showMandatoryNameDialog(String teamId) async {
    if (_nameDialogShowing) return null;
    _nameDialogShowing = true;

    final controller = TextEditingController();
    String? savedName;

    // Capture the root navigator BEFORE showing the sheet – safe for
    // post-await usage even if the sheet's local context is deactivated.
    final rootNav = navigatorKey.currentState;

    await showModalBottomSheet<void>(
      context: context,
      isDismissible: false,
      enableDrag: false,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      sheetAnimationStyle: CsMotion.sheet,
      builder: (sheetCtx) {
        bool saving = false;
        String? errorText;

        return PopScope(
          canPop: false,
          child: StatefulBuilder(
            builder: (ctx, setStateSheet) {
              final text = controller.text.trim();
              final isValid = text.length >= 2 && text.length <= 30;

              // Use sheetCtx (outer route context) for MediaQuery so
              // the StatefulBuilder element does NOT register as a
              // MediaQuery dependent.  This prevents the
              // '_dependents.isEmpty' assertion when the keyboard
              // dismisses during the sheet's exit animation.
              final bottomInset =
                  MediaQuery.of(sheetCtx).viewInsets.bottom;
              final safeBottom =
                  MediaQuery.of(sheetCtx).padding.bottom;

              return ClipRRect(
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(CsRadii.xl),
                ),
                child: Container(
                  decoration: const BoxDecoration(
                    color: CsColors.white,
                    borderRadius: BorderRadius.vertical(
                      top: Radius.circular(CsRadii.xl),
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Drag handle
                      Center(
                        child: Container(
                          margin: const EdgeInsets.only(top: 10, bottom: 4),
                          width: 36,
                          height: 4,
                          decoration: BoxDecoration(
                            color: CsColors.gray300,
                            borderRadius:
                                BorderRadius.circular(CsRadii.full),
                          ),
                        ),
                      ),
                      // Content
                      Padding(
                        padding: EdgeInsets.fromLTRB(
                          20,
                          12,
                          20,
                          16 + bottomInset + safeBottom,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            // Icon
                            Center(
                              child: Container(
                                width: 52,
                                height: 52,
                                decoration: BoxDecoration(
                                  color: CsColors.gray100,
                                  shape: BoxShape.circle,
                                ),
                                child: const Icon(
                                  Icons.person_outline_rounded,
                                  color: CsColors.gray700,
                                  size: 26,
                                ),
                              ),
                            ),
                            const SizedBox(height: 16),
                            Center(
                              child: Text(
                                'Wie heisst du?',
                                style: CsTextStyles.titleLarge,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Center(
                              child: Text(
                                'Bitte gib deinen Namen ein,\ndamit dein Team dich erkennt.',
                                style: CsTextStyles.bodyMedium,
                                textAlign: TextAlign.center,
                              ),
                            ),
                            const SizedBox(height: 20),
                            Text(
                              'Dein Name im Team',
                              style: CsTextStyles.labelSmall,
                            ),
                            const SizedBox(height: 6),
                            TextField(
                              controller: controller,
                              style: TextStyle(
                                fontSize: 15,
                                color: CsColors.gray900,
                              ),
                              decoration: InputDecoration(
                                hintText: 'z.B. Max, Sandro, Martin W.',
                                errorText: errorText,
                                counterText: '${text.length}/30',
                                prefixIcon: const Icon(
                                  Icons.person_outline,
                                  color: CsColors.gray500,
                                  size: 20,
                                ),
                              ),
                              autofocus: true,
                              textCapitalization:
                                  TextCapitalization.words,
                              maxLength: 30,
                              onChanged: (_) => setStateSheet(() {}),
                            ),
                            if (saving) ...[
                              const SizedBox(height: 8),
                              ClipRRect(
                                borderRadius:
                                    BorderRadius.circular(CsRadii.md),
                                child: LinearProgressIndicator(
                                  color: CsColors.gray900,
                                  backgroundColor: CsColors.gray200,
                                ),
                              ),
                            ],
                            const SizedBox(height: 16),
                            CsPrimaryButton(
                              label: 'Speichern',
                              icon: const Icon(
                                Icons.check_rounded,
                                size: 18,
                              ),
                              onPressed: (!isValid || saving)
                                  ? null
                                  : () async {
                                      final name =
                                          controller.text.trim();

                                      if (name.length < 2) {
                                        setStateSheet(
                                          () => errorText =
                                              'Mindestens 2 Zeichen',
                                        );
                                        return;
                                      }

                                      setStateSheet(() {
                                        saving = true;
                                        errorText = null;
                                      });

                                      try {
                                        // Split name into first/last for player slot
                                        final parts = name.split(RegExp(r'\s+'));
                                        final firstName = parts.first;
                                        final lastName = parts.length > 1
                                            ? parts.sublist(1).join(' ')
                                            : '';
                                        // Create player slot so user is visible in Team tab
                                        await TeamPlayerService.selfRegisterPlayer(
                                          teamId: teamId,
                                          firstName: firstName,
                                          lastName: lastName,
                                        );
                                        savedName = name;
                                        // Use root navigator to pop –
                                        // the sheet's local ctx may
                                        // already be deactivated after
                                        // the await.
                                        rootNav?.pop();
                                      } catch (e) {
                                        // Guard: sheet may have been
                                        // dismissed externally while
                                        // the RPC was running.
                                        if (!ctx.mounted) return;
                                        setStateSheet(() {
                                          saving = false;
                                          errorText =
                                              'Name konnte nicht gespeichert werden.';
                                        });
                                      }
                                    },
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        );
      },
    );

    _nameDialogShowing = false;
    // Defer disposal: the sheet's exit animation is still running and the
    // TextField inside still references this controller.  Disposing it now
    // causes a repaint cascade → overlay '_children.contains(child)' assert.
    final ctrl = controller;
    WidgetsBinding.instance.addPostFrameCallback((_) => ctrl.dispose());
    return savedName;
  }

  @override
  Widget build(BuildContext context) {
    return MainTabScreen(key: ValueKey(_refreshCounter));
  }
}

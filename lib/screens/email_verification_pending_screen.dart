// ── DEV NOTE ──────────────────────────────────────────────────────
// Shown after sign-up (or anon-upgrade) when the session is null,
// i.e. email confirmation is required before login is possible.
//
// UX principles:
//   • Anti-enumeration: wording never confirms whether an account
//     with the given email actually exists.
//   • Resend with rate-limit handling.
//   • "Already have an account? Log in" CTA pops back to AuthScreen
//     with the email pre-filled on the login tab.
//   • Auto-detects successful confirmation via onAuthStateChange.
// ──────────────────────────────────────────────────────────────────

import 'dart:async';
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../l10n/app_localizations.dart';
import '../theme/cs_theme.dart';
import '../widgets/ui/ui.dart';

class EmailVerificationPendingScreen extends StatefulWidget {
  final String email;
  final String? password;

  const EmailVerificationPendingScreen({
    super.key,
    required this.email,
    this.password,
  });

  @override
  State<EmailVerificationPendingScreen> createState() =>
      _EmailVerificationPendingScreenState();
}

class _EmailVerificationPendingScreenState
    extends State<EmailVerificationPendingScreen> {
  bool _resending = false;
  bool _checking = false;
  StreamSubscription<AuthState>? _authSub;

  @override
  void initState() {
    super.initState();
    // Listen for auth state change → if user confirms email, they get a session
    _authSub =
        Supabase.instance.client.auth.onAuthStateChange.listen((authState) {
      if (authState.event == AuthChangeEvent.signedIn &&
          authState.session != null) {
        // User confirmed → pop back to root, AuthGate will show main app
        if (mounted) {
          Navigator.of(context).popUntil((route) => route.isFirst);
        }
      }
    });
  }

  @override
  void dispose() {
    _authSub?.cancel();
    super.dispose();
  }

  Future<void> _checkConfirmed() async {
    final l = AppLocalizations.of(context)!;
    if (widget.password == null) {
      // No password stored — fall back to login screen
      if (mounted) Navigator.pop(context, widget.email);
      return;
    }

    setState(() => _checking = true);
    try {
      await Supabase.instance.client.auth.signInWithPassword(
        email: widget.email,
        password: widget.password!,
      );
      // Success → session is now active, AuthGate will react
      if (mounted) {
        Navigator.of(context).popUntil((route) => route.isFirst);
      }
    } on AuthException catch (e) {
      if (!mounted) return;
      if (e.message.toLowerCase().contains('email not confirmed')) {
        CsToast.info(context, l.emailNotYetConfirmed);
      } else {
        CsToast.error(context, l.loginFailed);
      }
    } catch (_) {
      if (mounted) CsToast.error(context, l.loginFailed);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _resendEmail() async {
    final l = AppLocalizations.of(context)!;
    setState(() => _resending = true);
    try {
      // Re-issue via LineUp-branded signup function — never GoTrue's global
      // resend (which uses the shared SMTP / Onewell template). The function
      // is idempotent for pending accounts; already-confirmed accounts silently
      // receive no new mail. We optimistically show "success" either way.
      await Supabase.instance.client.functions.invoke(
        'lineup-signup',
        body: {'email': widget.email, 'password': widget.password ?? ''},
      );
      if (!mounted) return;
      CsToast.success(context, l.resendEmailSuccess);
    } catch (e) {
      if (!mounted) return;
      debugPrint('resendEmail error: $e');
      CsToast.error(context, l.resendEmailRateLimit);
    } finally {
      if (mounted) setState(() => _resending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;

    return Scaffold(
      backgroundColor: CsColors.white,
      appBar: const CsGlassAppBar(title: ''),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            children: [
              const Spacer(flex: 2),

              // ── Icon ──────────────────────────────────────────
              Container(
                width: 80,
                height: 80,
                decoration: BoxDecoration(
                  color: CsColors.lime.withValues(alpha: 0.15),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.mark_email_read_outlined,
                  color: CsColors.gray900,
                  size: 36,
                ),
              ),
              const SizedBox(height: 24),

              // ── Title ─────────────────────────────────────────
              Text(
                l.verificationPendingTitle,
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w700,
                  color: CsColors.gray900,
                  letterSpacing: -0.3,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 10),

              // ── Email (bold) ──────────────────────────────────
              Text(
                widget.email,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: CsColors.gray900,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 10),

              // ── Neutral body (anti-enumeration) ───────────────
              Text(
                l.verificationPendingBody,
                style: TextStyle(fontSize: 14, color: CsColors.gray600),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 32),

              // ── I confirmed my email ────────────────────────────
              CsPrimaryButton(
                label: l.iConfirmedEmail,
                loading: _checking,
                onPressed: _checking ? null : _checkConfirmed,
                icon: const Icon(Icons.check_circle_outline, size: 18),
              ),
              const SizedBox(height: 12),

              // ── Resend confirmation email ─────────────────────
              CsSecondaryButton(
                label: l.resendConfirmationEmail,
                loading: _resending,
                onPressed: _resending ? null : _resendEmail,
                icon: const Icon(Icons.refresh_rounded, size: 18),
              ),
              const SizedBox(height: 12),

              // ── Already have an account? Log in ───────────────
              TextButton(
                onPressed: () => Navigator.pop(context, widget.email),
                child: Text(
                  l.alreadyHaveAccountLogin,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    color: CsColors.gray600,
                  ),
                ),
              ),

              const Spacer(flex: 3),
            ],
          ),
        ),
      ),
    );
  }
}

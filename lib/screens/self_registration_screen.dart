import 'package:flutter/material.dart';
import '../l10n/app_localizations.dart';
import '../services/team_player_service.dart';
import '../services/push_service.dart' show navigatorKey;
import '../theme/cs_theme.dart';
import '../widgets/ui/ui.dart';
import '../widgets/ranking_selector.dart';

/// Screen shown after a player joins a team via invite link.
/// The player registers themselves with first name, last name and ranking.
/// A new player slot is created and automatically claimed by this user.
class SelfRegistrationScreen extends StatefulWidget {
  final String teamId;
  final String teamName;

  const SelfRegistrationScreen({
    super.key,
    required this.teamId,
    required this.teamName,
  });

  @override
  State<SelfRegistrationScreen> createState() => _SelfRegistrationScreenState();
}

class _SelfRegistrationScreenState extends State<SelfRegistrationScreen> {
  late AppLocalizations l;
  final _firstNameCtrl = TextEditingController();
  final _lastNameCtrl = TextEditingController();
  String _country = 'CH';
  int? _rankingValue;
  String? _rankingError;
  bool _loading = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    l = AppLocalizations.of(context)!;
  }

  @override
  void dispose() {
    _firstNameCtrl.dispose();
    _lastNameCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final firstName = _firstNameCtrl.text.trim();
    final lastName = _lastNameCtrl.text.trim();

    if (firstName.isEmpty || lastName.isEmpty) {
      CsToast.error(context, l.enterFirstAndLastName);
      return;
    }
    if (_rankingValue == null) {
      setState(() => _rankingError = l.selectRanking);
      return;
    }

    setState(() {
      _loading = true;
      _rankingError = null;
    });

    // Capture l10n strings before async gap
    final welcomeFn = l.selfRegWelcome;
    final errorMsg = l.selfRegError;

    try {
      final result = await TeamPlayerService.selfRegisterPlayer(
        teamId: widget.teamId,
        firstName: firstName,
        lastName: lastName,
        ranking: _rankingValue,
      );

      debugPrint('[SelfRegistration] registered: $result');
      if (!mounted) return;

      final fullName = result['full_name'] as String? ??
          '$firstName $lastName'.trim();

      final rootCtx = navigatorKey.currentContext;
      if (rootCtx != null) {
        CsToast.success(rootCtx, welcomeFn(fullName));
      }

      // Pop back with success = true
      navigatorKey.currentState?.pop(true);
    } catch (e) {
      debugPrint('[SelfRegistration] error: $e');
      if (!mounted) return;
      setState(() => _loading = false);
      final reason = e.toString().replaceFirst('Exception: ', '');
      final rootCtx = navigatorKey.currentContext;
      if (rootCtx != null) {
        CsToast.error(rootCtx, '$errorMsg\n$reason');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: CsScaffold(
        appBar: CsGlassAppBar(
          title: l.selfRegTitle,
          automaticallyImplyLeading: false,
        ),
        scrollable: true,
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SizedBox(height: 8),

            // ── Team info card ──
            CsCard(
              backgroundColor: CsColors.white,
              borderColor: CsColors.gray200.withValues(alpha: 0.45),
              boxShadow: CsShadows.soft,
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  Icon(
                    Icons.group_add,
                    color: CsColors.black,
                    size: 32,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    widget.teamName,
                    style: CsTextStyles.titleLarge.copyWith(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    l.selfRegSubtitle,
                    textAlign: TextAlign.center,
                    style: CsTextStyles.bodySmall.copyWith(fontSize: 13),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 20),

            // ── First name ──
            Text(l.firstName, style: CsTextStyles.labelSmall),
            const SizedBox(height: 6),
            TextField(
              controller: _firstNameCtrl,
              textCapitalization: TextCapitalization.words,
              decoration: InputDecoration(
                hintText: l.firstNameHint,
                prefixIcon: const Icon(Icons.person_outline, size: 20),
              ),
              enabled: !_loading,
            ),
            const SizedBox(height: 16),

            // ── Last name ──
            Text(l.lastName, style: CsTextStyles.labelSmall),
            const SizedBox(height: 6),
            TextField(
              controller: _lastNameCtrl,
              textCapitalization: TextCapitalization.words,
              decoration: InputDecoration(
                hintText: l.lastNameHint,
                prefixIcon: const Icon(Icons.person_outline, size: 20),
              ),
              enabled: !_loading,
            ),
            const SizedBox(height: 20),

            // ── Ranking selector ──
            RankingSelector(
              country: _country,
              rankingValue: _rankingValue,
              onCountryChanged: (c) => setState(() {
                _country = c;
                _rankingValue = null;
              }),
              onRankingChanged: (v) => setState(() {
                _rankingValue = v;
                _rankingError = null;
              }),
              rankingError: _rankingError,
              enabled: !_loading,
            ),

            const SizedBox(height: 28),

            // ── Submit button ──
            if (_loading)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(CsRadii.md),
                  child: LinearProgressIndicator(
                    color: CsColors.gray900,
                    backgroundColor: CsColors.gray200,
                  ),
                ),
              ),
            CsPrimaryButton(
              onPressed: _loading ? null : _submit,
              label: l.selfRegButton,
              icon: const Icon(Icons.check_rounded, size: 18),
              loading: _loading,
            ),
            const SizedBox(height: 32),
          ],
        ),
      ),
    );
  }
}

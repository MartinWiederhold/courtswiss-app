import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../../services/data_error.dart';

/// Hilfsfunktion: zeigt eine passende Snackbar für einen Fehler.
/// Fängt [DataError] mit `kind == offline` und übersetzt die spezielle
/// Kennung `onlineOnly` in die lokalisierte Meldung. Alle anderen Fehler
/// werden mit [fallback] oder dem rohen `message` angezeigt.
void showErrorSnackbar(BuildContext context, Object error, {String? fallback}) {
  final l = AppLocalizations.of(context);
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null || l == null) return;

  final err = error is DataError
      ? error
      : DataError.classify(error, context: 'showErrorSnackbar');

  String text;
  switch (err.kind) {
    case DataErrorKind.offline:
      text =
          err.message == 'onlineOnly' ? l.onlineOnly : l.connectionError;
      break;
    case DataErrorKind.server:
      text = l.serverError;
      break;
    case DataErrorKind.auth:
    case DataErrorKind.unknown:
      text = fallback ?? err.message;
      break;
  }

  messenger.showSnackBar(
    SnackBar(
      content: Text(text),
      behavior: SnackBarBehavior.floating,
      duration: const Duration(seconds: 3),
    ),
  );
}

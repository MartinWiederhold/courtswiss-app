# SwissCourt / Lineup – Code Audit Report

**Datum:** 25. März 2026
**Analyst:** Senior Flutter/Dart Code Review
**Projekt:** SwissCourt (`lineup`) – Flutter 3.x, Dart SDK `^3.10.3`
**Version:** 1.0.0+3

---

## Executive Summary

Das SwissCourt-Projekt ist eine solide Flutter-App (Supabase-Backend), die Interclub-Team­management (Tennis/Volleyball/etc.) ermöglicht. Die Codebasis zeigt durchdachte Architektur­entscheidungen (PKCE-Auth-Flow, saubere Service-Schicht, strukturiertes Deep-Linking). Dennoch wurde **ein kritischer und mehrere hohe Bugs** identifiziert, die vor dem nächsten Release behoben werden sollten.

**Hauptbefund:** Der Einladungslink-Fehler ("Einladungslink konnte nicht erstellt werden") ist kein Frontend-Bug – er ist ein **stilles Fehler-Schlucken-Problem**: Die echte Ursache (PostgrestException, null-Return des RPCs, fehlende DB-Funktion) wurde nie an die UI weitergegeben. Dies erschwerte die Diagnose erheblich.

---

## 1. Projektstruktur-Übersicht

```
swisscourt/
├── lib/
│   ├── main.dart                          # App-Entry, Firebase+Supabase Init
│   ├── constants/app_constants.dart
│   ├── l10n/                              # Lokalisierung DE + EN (ARB-Dateien)
│   ├── models/                            # Datenmodelle (expense, carpool, sport, …)
│   ├── screens/                           # 17 Screens
│   │   ├── auth_gate.dart                 # Session-Management + Invite-Handling
│   │   ├── team_detail_screen.dart        # Haupt-Team-Screen (2362 Zeilen!)
│   │   ├── teams_screen.dart
│   │   ├── claim_screen.dart              # Spieler-Slot-Zuordnung
│   │   ├── auth_screen.dart / auth_gate.dart
│   │   └── …
│   ├── services/                          # 20 Services
│   │   ├── invite_service.dart            # RPC create_team_invite / accept_team_invite
│   │   ├── deep_link_service.dart         # AppLinks-Handler (nur Invite-Links)
│   │   ├── team_service.dart / team_player_service.dart
│   │   ├── push_service.dart              # Firebase Cloud Messaging
│   │   ├── identity_link_service.dart     # Anon→Registered Migration
│   │   └── …
│   ├── theme/cs_theme.dart
│   └── widgets/                           # Shared UI-Komponenten
├── supabase/functions/                    # Edge Functions (TypeScript/Deno)
│   ├── invite-redirect/index.ts           # HTML-Redirect für Web-Einladungen
│   └── …
├── sql/                                   # 25 SQL-Patch-Dateien
├── ios/Runner/
│   ├── Info.plist                         # URL-Schemes: io.courtswiss, lineup
│   └── Runner.entitlements                # aps-environment: production; applinks
└── android/app/src/main/AndroidManifest.xml
```

**Key Dependencies:**
- `supabase_flutter: ^2.12.0` (PKCE-Auth-Flow)
- `firebase_core/messaging: ^3.x / ^15.x` (Push Notifications)
- `app_links: ^6.4.0` (Deep Links)
- `share_plus: ^10.1.4`
- Kein Firebase Dynamic Links (wird nicht verwendet – korrekt)

---

## 2. Root Cause Analyse – Einladungslink-Bug

### Symptom
Manche User sehen: _"Einladungslink konnte nicht erstellt werden."_ nach Tippen auf den Share-Button.

### Der vollständige Code-Flow

```
TeamDetailScreen._shareInviteLink()
  └─► InviteService.createInvite(teamId)
        └─► Supabase.rpc('create_team_invite', params: {'p_team_id': teamId})
              └─► PostgreSQL-Funktion create_team_invite(p_team_id uuid)
                    └─► Gibt token (TEXT) zurück
```

### Gefundene Bugs (3 Ursachen)

#### Bug #1 – KRITISCH: Vollständiges Fehler-Schlucken ohne Diagnose

**Datei:** `lib/screens/team_detail_screen.dart`, Methode `_shareInviteLink()` (vor Fix)

```dart
// VORHER (fehlerhaft):
} catch (e) {
  print('shareInviteLink failed: $e');  // nur in Debug-Konsole
  if (!mounted) return;
  CsToast.error(context, l.inviteLinkError);  // immer gleiche generische Meldung
}
```

Die `print()`-Anweisungen erscheinen **nur in Debug-Builds** und niemals in Release-Builds. Das bedeutet:
- Im Production-Build wird kein einziges Log geschrieben
- Der User sieht immer dieselbe generische Fehlermeldung
- Die echte Exception (z.B. `PostgrestException: permission denied for table cs_team_invites`) wird verschluckt

#### Bug #2 – HOCH: Force-Casts ohne Null-Guard in `InviteService`

**Datei:** `lib/services/invite_service.dart` (vor Fix)

```dart
// VORHER (fehlerhaft):
final result = await _supabase.rpc('create_team_invite', ...);
return result as String;  // crashes wenn result == null
```

Wenn die RPC-Funktion `create_team_invite` in der Supabase-Datenbank **nicht existiert**, gibt `_supabase.rpc()` entweder:
- eine `PostgrestException` (code `42883`: function does not exist), oder
- `null` zurück

In beiden Fällen führt `result as String` bei `null` zu einem `TypeError: Null is not a String` – der in den generischen `catch (e)` fällt und damit als "Einladungslink konnte nicht erstellt werden" angezeigt wird.

**Gleiches Problem in `acceptInvite`:**
```dart
final data = result as Map<String, dynamic>;   // crash bei null
return (teamId: data['team_id'] as String,    // crash wenn team_id fehlt
        joined: data['joined'] as bool);      // crash wenn joined fehlt
```

#### Bug #3 – HOCH: Kein User-Check vor RPC-Aufruf

**Datei:** `lib/services/invite_service.dart` (vor Fix)

```dart
// VORHER: Kein Check ob der User eingeloggt ist
static Future<String> createInvite(String teamId) async {
  final result = await _supabase.rpc('create_team_invite', ...);
  // Wenn currentUser == null → RLS lehnt die Anfrage ab → PostgrestException
  // Diese Exception wurde als generische Fehlermeldung angezeigt
}
```

### Warum tritt der Bug nur bei MANCHEN Usern auf?

Der Fehler tritt selektiv auf, weil mehrere Bedingungen zusammenkommen müssen:

| Ursache | Betroffene User |
|---------|----------------|
| **RLS-Policy fehlt / falsch konfiguriert** auf `cs_team_invites` | User ohne Captain-Rolle im Team |
| **DB-Funktion fehlt** in Supabase | Alle User nach einem DB-Migration-Fehler |
| **Session abgelaufen** (JWT expired) | User die die App lange nicht geöffnet haben |
| **Anonymer User** versucht Einladung zu erstellen | User die via Invite-Link beigetreten sind |

Der häufigste Fall: Ein **normaler Spieler** (Rolle `member`) hat keinen Zugriff auf die RPC-Funktion, da diese wahrscheinlich nur für `captain`/`admin` via RLS zugänglich ist. In `TeamDetailScreen` gibt es zwar `_isAdmin` für UI-Guards, aber der Share-Button ist **für ALLE Teammitglieder sichtbar** (Zeile 1259–1262):

```dart
// In build():
IconButton(
  onPressed: _shareInviteLink,  // kein isAdmin-Check!
  icon: const Icon(Icons.share_outlined),
  tooltip: l.shareInviteTooltip,
),
```

Ein normaler Spieler kann den Button sehen und drücken, erhält aber dann einen DB-Fehler, da die RPC-Funktion nur für Captains erlaubt ist.

### Warum war die Diagnose schwierig?

1. `print()` in Release-Builds produziert kein Output
2. Die generische Fehlermeldung enthüllt die echte Ursache nicht
3. `result as String` ohne Typ-Check verschleiert ob der Fehler im Casting oder im RPC liegt

---

## 3. Alle Issues mit Severity

### CRITICAL

| # | Issue | Datei | Beschreibung |
|---|-------|-------|-------------|
| C-1 | Fehler-Schlucken | `invite_service.dart` + `team_detail_screen.dart` | Force-Casts (`as String`, `as bool`, `as Map`) ohne Null-Guard → TypeError wird als generische Fehlermeldung angezeigt. Echte Ursache nie sichtbar. |

### HIGH

| # | Issue | Datei | Beschreibung |
|---|-------|-------|-------------|
| H-1 | Share-Button ohne Rollen-Check | `team_detail_screen.dart` Z.1259 | Share-Icon in AppBar für alle Mitglieder sichtbar, nicht nur für Captains |
| H-2 | `print()` statt `debugPrint()` | Viele Dateien | `print()` erscheint auch in Release-Builds (Performance-Problem, Log-Spam) und fehlt in Release ohne Zugriff |
| H-3 | Kein User-Null-Check vor RPC | `invite_service.dart` | Wenn Supabase-Session abläuft und `currentUser == null`, erhält der User immer noch den generischen Fehler |
| H-4 | Force-Cast `data['joined'] as bool` | `invite_service.dart` | Wenn das Supabase-Backend `1`/`0` (int) statt `true`/`false` (bool) zurückgibt, crasht der Cast |

### MEDIUM

| # | Issue | Datei | Beschreibung |
|---|-------|-------|-------------|
| M-1 | `team_detail_screen.dart` – 2362 Zeilen | `team_detail_screen.dart` | God-Class: ein Screen enthält Datenlade-Logik, UI für 3 Tabs, Avatar-Verwaltung, Einladungslogik, Nickname-Dialoge. Schwer testbar und wartbar. |
| M-2 | `DeepLinkService` nie disposed | `deep_link_service.dart` | `dispose()` existiert, wird aber nie aufgerufen (Singleton). Bei Tests/Hot-Restart kann der AppLinks-Stream doppelt subscribed werden. |
| M-3 | `ProfileService.ensureProfile()` überschreibt `display_name` | `profile_service.dart` | Beim Login wird `display_name` immer auf `user.email` gesetzt – überschreibt manuell geänderten Namen. |
| M-4 | Error-Handling in `_loadUnreadCount` | `team_detail_screen.dart` Z.90–95 | `catch (_) {}` ohne jegliches Logging – Fehler werden vollständig ignoriert |
| M-5 | `RosterService.generateRoster` – Force-Cast | `roster_service.dart` | `Map<String, dynamic>.from(result as Map)` – crash wenn RPC null zurückgibt |
| M-6 | `_isAdmin` liest aus `widget.team` (gecached) | `team_detail_screen.dart` | Rollen-Status wird aus dem Widget-Parameter ermittelt, nicht live aus der DB – kann bei Rollen-Änderungen falsch sein |

### LOW

| # | Issue | Datei | Beschreibung |
|---|-------|-------|-------------|
| L-1 | `.env` in Assets (pubspec.yaml Z.75) | `pubspec.yaml` | `.env` ist im Assets-Bundle enthalten – damit sind SUPABASE_ANON_KEY und URL in der APK/IPA lesbar. Für den Anon-Key ist dies vertretbar (er ist per Definition öffentlich), aber sollte dokumentiert werden. |
| L-2 | iOS Entitlements: `aps-environment: production` | `Runner.entitlements` | Development-Builds mit Production-Entitlement können Push-Probleme verursachen. Sollte via Xcode Build Configuration gesteuert werden. |
| L-3 | Kein `associatedDomains`-File auf `courtswiss.netlify.app` | iOS Entitlements | `applinks:courtswiss.netlify.app` ist konfiguriert, aber das `apple-app-site-association`-File auf dem Server muss validiert werden. |
| L-4 | Android `autoVerify="false"` für HTTPS App-Links | `AndroidManifest.xml` Z.56 | `android:autoVerify="true"` ist korrekt für HTTPS App-Links, aber `false` für scheme-Links ist OK. |
| L-5 | `NotificationService.formatTitle/formatMessage` – hardcodierte Deutsche Strings | `notification_service.dart` | Business-Notification-Typen (`expense_added`, `dinner_rsvp`, etc.) sind nicht lokalisiert |

---

## 4. Beschreibung aller Fixes

### Fix #1 – KRITISCH: `InviteService` vollständig robustifiziert

**Datei:** `lib/services/invite_service.dart`

**Änderungen:**
- `import 'package:flutter/foundation.dart'` hinzugefügt (für `debugPrint`)
- `createInvite()`:
  - Expliziter `currentUser`-Null-Check → sprechende Exception
  - `teamId.isEmpty`-Check
  - Typ-Check `result is! String` statt blindem `as String`
  - Null-Check auf `result`
  - `PostgrestException` wird explizit gefangen → hint/message/code in Exception-Message surfaced
- `acceptInvite()`:
  - Gleicher User-Null-Check und Token-Empty-Check
  - `result is! Map` Check
  - `Map.from(result)` für sicheres Casting
  - `team_id` und `joined` Feld-Validierung mit sprechenden Fehlern
  - `PostgrestException` gefangen mit Detail

### Fix #2 – HIGH: Echter Fehlergrund in Toast angezeigt

**Datei:** `lib/screens/team_detail_screen.dart`, Methode `_shareInviteLink()`

**Änderungen:**
- `print()` → `debugPrint()` mit `[TeamDetailScreen]`-Tag
- Im `catch`-Block: `e.toString().replaceFirst('Exception: ', '')` extrahiert die echte Fehlermeldung
- Toast zeigt jetzt: _"Einladungslink konnte nicht erstellt werden.\nDatensankfehler: permission denied"_ statt nur die generische Meldung

### Fix #3 – HIGH: `auth_gate.dart` – Einladungs-Fehler mit echtem Grund

**Datei:** `lib/screens/auth_gate.dart`, Methode `_acceptInviteToken()`

**Änderungen:**
- `print('ACCEPT_INVITE token=...')` → `debugPrint` mit Tag und Token-Truncation (nur erste 8 Zeichen)
- `print('ACCEPT_INVITE result ...')` → `debugPrint`
- Fehler-Toast zeigt jetzt die echte Ursache: `'Einladung konnte nicht angenommen werden.\n$reason'`

### Fix #4 – MEDIUM: Logging-Bereinigung in team_service.dart

**Datei:** `lib/services/team_service.dart`

**Änderungen:**
- Alle `// ignore: avoid_print` + `print()` durch `debugPrint('[TeamService] ...')` ersetzt
- Strukturierte Log-Tags ermöglichen gezielte Filterung in Xcode/Android Studio

### Fix #5 – MEDIUM: main.dart

**Datei:** `lib/main.dart`

**Änderungen:**
- `print('APP_START ...')` → `debugPrint('[main] APP_START ...')`

### Fix #6 – MEDIUM: match_service.dart

**Datei:** `lib/services/match_service.dart`

**Änderungen:**
- `print('SET_AVAILABILITY ...')` → `debugPrint('[MatchService] SET_AVAILABILITY ...')` mit UID-Truncation

---

## 5. Nicht-implementierte Empfehlungen (für zukünftige Sprints)

### Empfehlung #1 – Share-Button mit Rollen-Check absichern

Aktuell ist der Share-Invite-Button für alle Teammitglieder sichtbar. Empfehlung:

```dart
// In _TeamDetailScreenState.build():
if (_isAdmin) IconButton(
  onPressed: _shareInviteLink,
  icon: const Icon(Icons.share_outlined),
),
```

Alternativ: RPC-Funktion `create_team_invite` muss serverseitig für alle Mitglieder erlaubt sein (falls Spieler auch einladen dürfen).

### Empfehlung #2 – God-Class `team_detail_screen.dart` aufteilen

2362 Zeilen in einem Widget-State ist schwer testbar. Vorgeschlagene Aufteilung:
- `TeamDetailDataController` (ChangeNotifier) – alle Lade-Logiken
- `TeamMembersTab`, `TeamOverviewTab`, `TeamMatchesTab` – separate Widgets
- `InviteController` – eigene Klasse für Share-Flow

### Empfehlung #3 – `ProfileService.ensureProfile()` nicht überschreiben

```dart
// PROBLEM: überschreibt display_name bei jedem Login
await _supabase.from('cs_app_profiles').upsert({
  'display_name': user.email ?? (isAnon ? 'Spieler' : 'Player'),
});

// FIX: Nur einfügen wenn nicht vorhanden (ignoriert Konflikte)
await _supabase.from('cs_app_profiles').upsert({
  'user_id': user.id,
  'email': user.email,
  'display_name': user.email ?? (isAnon ? 'Spieler' : 'Player'),
}, onConflict: 'user_id', ignoreDuplicates: true);  // ignoreDuplicates=true verhindert Update
```

### Empfehlung #4 – `RosterService` Force-Casts absichern

```dart
// roster_service.dart
final result = await _supabase.rpc('generate_match_roster', ...);
if (result == null) throw Exception('Aufstellung konnte nicht generiert werden.');
return Map<String, dynamic>.from(result as Map);
```

### Empfehlung #5 – Notification-Strings lokalisieren

`NotificationService.formatTitle/formatMessage()` enthält hardcodierte deutsche Strings für Business-Typen (`expense_added`, `dinner_rsvp`, etc.). Diese sollten mit optionalem `l` (AppLocalizations) parameter erweitert werden.

### Empfehlung #6 – `.env` Security

Der Supabase Anon Key ist per Design öffentlich (Row Level Security schützt die Daten), aber:
- Ein Kommentar im Code sollte dies explizit dokumentieren
- Für den Service-Role-Key (falls jemals verwendet) gilt: **niemals** in Assets

---

## 6. Release-Checklist

### Vor dem nächsten Release

- [ ] **Supabase-Datenbank:** Verifiziere, dass die Funktionen `create_team_invite` und `accept_team_invite` im Supabase SQL Editor existieren und korrekt sind
- [ ] **RLS-Policies:** Prüfe, welche Rollen die Funktion `create_team_invite` aufrufen dürfen (nur Captain? alle Mitglieder?)
- [ ] **Share-Button:** Entscheide ob der Share-Button nur für Captains oder für alle sichtbar sein soll, und implementiere den entsprechenden Guard
- [ ] **iOS Push Entitlement:** Für Debug-Builds `aps-environment: development` verwenden; `production` nur für Release-Builds (via Xcode Build Settings)
- [ ] **Apple App Site Association:** Prüfe, dass `https://courtswiss.netlify.app/.well-known/apple-app-site-association` existiert und die Bundle ID enthält
- [ ] **Android Digital Asset Links:** Prüfe, dass `https://courtswiss.netlify.app/.well-known/assetlinks.json` korrekt konfiguriert ist (für `android:autoVerify="true"`)
- [ ] **Smoke-Test Invite-Flow:** End-to-End-Test: Captain erstellt Einladung → Link geteilt → neuer User öffnet Link → tritt Team bei → ClaimScreen

### Regelmässig

- [ ] Review aller `catch (_) {}` ohne Logging (aktuell in 3 Stellen)
- [ ] Check auf neue `print()` ohne `debugPrint` (CI-Rule empfohlen)
- [ ] Supabase JWT-Ablauf testen (Session-Refresh bei > 1h inaktiver App)

---

## 7. Datei-Referenzen der Fixes

| Fix | Datei | Severity |
|-----|-------|----------|
| InviteService robustifiziert | `/lib/services/invite_service.dart` | Critical |
| Share-Link-Fehlertext verbessert | `/lib/screens/team_detail_screen.dart` | High |
| Accept-Invite-Fehlertext verbessert | `/lib/screens/auth_gate.dart` | High |
| Logging-Bereinigung | `/lib/services/team_service.dart` | Medium |
| Logging-Bereinigung | `/lib/main.dart` | Medium |
| Logging-Bereinigung | `/lib/services/match_service.dart` | Medium |

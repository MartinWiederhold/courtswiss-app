# Changelog

## [1.1.0] – 2026-03-27

### Neues Feature: Self-Registration beim Team-Beitritt

Spieler, die über einen Einladungslink beitreten, können sich jetzt **selbst registrieren** – ohne dass der Captain sie vorher manuell anlegen muss.

**Neuer Flow:**
1. Captain teilt Einladungslink (WhatsApp, SMS, etc.)
2. Spieler klickt Link → tritt Team bei
3. **NEU:** Spieler gibt Vorname, Nachname und Ranking ein (`SelfRegistrationScreen`)
4. Spieler erscheint sofort im Team mit seinen Daten

**Bestehender Flow bleibt erhalten:**
- Falls der Captain bereits Spieler-Slots angelegt hat, wird zuerst der `ClaimScreen` angezeigt (Spieler ordnet sich existierendem Slot zu)
- Falls der Spieler den ClaimScreen überspringt → Self-Registration
- Manuelle Spieler-Anlage durch den Captain bleibt als Option

#### Neue Dateien
| Datei | Beschreibung |
|-------|-------------|
| `lib/screens/self_registration_screen.dart` | Neuer Screen: Vorname, Nachname, Ranking (RankingSelector) |
| `sql/cs_self_register_player.sql` | Neue Supabase RPC-Funktion `self_register_team_player` |

#### Geänderte Dateien
| Datei | Änderung |
|-------|---------|
| `lib/screens/auth_gate.dart` | Post-Invite-Flow: SelfRegistrationScreen statt nur MandatoryNameDialog |
| `lib/services/team_player_service.dart` | Neue Methode `selfRegisterPlayer()` |
| `lib/l10n/app_de.arb` | Neue Strings: `selfRegTitle`, `selfRegSubtitle`, `selfRegButton`, `selfRegWelcome`, `selfRegError` |
| `lib/l10n/app_en.arb` | Englische Übersetzungen für Self-Registration |

#### Datenbank-Migration
Vor dem Release muss die SQL-Datei `sql/cs_self_register_player.sql` im Supabase SQL Editor ausgeführt werden. Diese erstellt die RPC-Funktion `self_register_team_player`, die:
- Prüft ob der User authentifiziert und Teammitglied ist
- Einen neuen `cs_team_players`-Eintrag erstellt (auto-claimed)
- `cs_team_members.is_playing = true` setzt
- `{ id, full_name }` zurückgibt

---

### APK-Build & Netlify-Hosting

- **Release-APK** gebaut (`flutter build apk --release`) → `public/lineup.apk` (57 MB)
- **Netlify-Konfiguration** erstellt (`netlify.toml`):
  - `public/` als Publish-Directory
  - `/join` → Redirect zu Supabase Edge Function `invite-redirect`
  - Korrekte MIME-Types für `.apk` Dateien
  - AASA-Header für iOS Universal Links
- **Landing Page** erstellt (`public/index.html`) mit App Store + APK-Download Links

#### Deployment auf Netlify
```bash
# Option 1: Netlify CLI
cd /Users/martinwiederhold/Downloads/swisscourt
npx netlify deploy --prod --dir=public

# Option 2: Netlify Dashboard
# Drag & Drop den "public/" Ordner in das Netlify Dashboard
```

---

### Invite-Redirect Seite aktualisiert

Die Supabase Edge Function `invite-redirect` (`supabase/functions/invite-redirect/index.ts`) wurde erweitert:

- **Plattform-Erkennung** (iOS/Android/Desktop) via User-Agent
- **Android:** "APK herunterladen" Button mit Link zu `https://courtswiss.netlify.app/lineup.apk`
- **iOS:** "Im App Store öffnen" Button
- **Hinweis** für Android-User: "Du musst ggf. 'Installation aus unbekannten Quellen' erlauben"
- Buttons erscheinen nach 2 Sekunden als Fallback (wenn die App nicht automatisch öffnet)

#### Edge Function Deployment
```bash
supabase functions deploy invite-redirect
```

---

### Bugfixes aus dem Audit-Report (v1.0.1)

| Fix | Datei | Severity |
|-----|-------|----------|
| InviteService robustifiziert (Null-Checks, Typ-Guards, PostgrestException) | `lib/services/invite_service.dart` | Critical |
| Share-Link-Fehlertext zeigt echten Grund | `lib/screens/team_detail_screen.dart` | High |
| Share-Button nur für Captains sichtbar (`if (_isAdmin)`) | `lib/screens/team_detail_screen.dart` | High |
| Accept-Invite-Fehlertext mit echtem Grund | `lib/screens/auth_gate.dart` | High |
| `print()` → `debugPrint()` mit Tags | Mehrere Dateien | Medium |

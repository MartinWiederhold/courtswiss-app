# SwissCourt / Lineup – Status-Report

**Datum:** 2026-04-29
**Scope:** Push-Pipeline, Aufstellungs-/Ersatzlogik, DB-Trigger, RPCs, Edge Functions, Cron
**Bundle ID:** `ch.onewell.lineup` (iOS + Android)
**Firebase Projekt:** `courtswiss-65a34` (Project Number `73144175672`)
**Supabase Projekt-Ref:** `weuqodbgsarywmhyafhg`

---

## Executive Summary

Es gibt **zwei produktive Show-Stopper**, die beide unabhängig voneinander reproduzierbar sind:

| # | Problem | Status | Schwere |
|---|---------|--------|---------|
| 1 | **iOS Push Notifications schlagen mit `THIRD_PARTY_AUTH_ERROR` fehl** (FCM kann APNs nicht erreichen) | KAPUTT | Kritisch |
| 2 | **Aufstellungslogik bei Absage entspricht nicht dem Soll-Verhalten** – Ersatz wird sofort befördert statt vorher gefragt | KAPUTT | Kritisch |
| 3 | DB-Trigger `trg_auto_promote_on_absence` und `trg_emit_lineup_event_to_cs_events` existieren, der Captain wird aber **nur am Anfang/Ende** informiert, nicht "auf jeder Stufe der Kaskade" | TEILWEISE | Hoch |
| 4 | Cron-Auth in `cs_cron_send_push.sql` nutzt `current_setting('supabase.service_role_key', true)` – auf manchen Supabase-Plänen liefert das `NULL` → 401 statt Job-Run | RISIKO | Hoch |
| 5 | Edge Functions `send-push`, `match-reminders`, `invite-redirect` sind **prinzipiell ok** – `send-push` hat sauberes OAuth, sendet über FCM v1 HTTP API | OK | – |
| 6 | Alle wichtigen Notification-Trigger (`fn_emit_*`, `fn_cs_event_fanout`, `fn_bridge_delivery_to_notification`) sind als idempotente, exception-resiliente Funktionen vorhanden | OK | – |

**Kernaussage:** Wenn (1) gefixt ist, geht der gesamte Push-Pfad **auf iOS** wieder live. Android sollte bereits funktionieren, vorausgesetzt das richtige `google-services.json` (Block "ch.onewell.lineup") ist eingebaut – ist es. Punkt (2) ist eine **Logik-Änderung** in der Datenbank: der Trigger muss von "sofort befördern" auf "Ersatzanfrage stellen → erst nach Zusage befördern" umgestellt werden.

---

## 1. Push Notifications – `THIRD_PARTY_AUTH_ERROR` (KRITISCH)

### 1.1 Aktueller Push-Flow

```
[App-Aktion]
   │
   ▼
cs_match_availability INSERT/UPDATE
   ├── trg_emit_availability_changed_event → fn_emit_availability_changed_event
   │      └── INSERT cs_events (recipient_filter='captain')
   └── trg_auto_promote_on_absence → fn_auto_promote_on_absence
          └── auto_handle_absence(p_match_id, p_absent_user_id)
                 ├── UPDATE cs_match_lineup_slots (Reserve → Starter)
                 └── INSERT cs_lineup_events (event_type='auto_promotion')
                       └── trg_emit_lineup_event_to_cs_events
                              └── INSERT cs_events (target = nachgerückter Spieler)
                                     └── trg_cs_event_fanout
                                            └── INSERT cs_event_deliveries (status='pending')
                                                   └── trg_bridge_delivery_to_notification
                                                          └── INSERT cs_notifications (Realtime)

cron 'send-push-notifications' (alle 2 min)
   └── POST https://…/functions/v1/send-push
          ├── OAuth2 JWT (FCM_CLIENT_EMAIL / FCM_PRIVATE_KEY)
          ├── RPC cs_process_pending_deliveries (batch=100)
          ├── für jeden Token: POST https://fcm.googleapis.com/v1/projects/<FCM_PROJECT_ID>/messages:send
          └── RPC cs_mark_delivery_result + cs_cleanup_invalid_tokens
```

Der Edge-Funktions-Code (`supabase/functions/send-push/index.ts`) ist sauber:

- Loggt OAuth-Status (`OAuth OK email=… project=… token_len=…`).
- Sendet einen Sanity-Test (erwartet 400, bei 401 hartes Abbruchsignal).
- Akzeptiert `\\n` und echte Newlines im PEM (zwei häufige Bugquellen schon erschlagen).

### 1.2 Beobachteter Fehler

FCM antwortet auf den `messages:send`-Aufruf mit:

```
HTTP 401 / 500
{"error":{"code":401,"message":"…","status":"UNAUTHENTICATED",
 "details":[{"errorCode":"THIRD_PARTY_AUTH_ERROR"}]}}
```

`THIRD_PARTY_AUTH_ERROR` von FCM bedeutet **immer** dasselbe: FCM kennt die Bundle-ID des Geräts, **aber kein gültiger APNs-Auth-Key/-Cert ist mit genau dieser App im Firebase-Projekt verknüpft**. Es ist NICHT ein Problem des OAuth-Tokens (das ist `INVALID_ARGUMENT`).

### 1.3 Root Cause (höchstwahrscheinlich)

Befund auf dem Dateisystem:

| Datei | Inhalt |
|---|---|
| `ios/Runner/GoogleService-Info.plist` | `BUNDLE_ID = ch.onewell.lineup`, `GOOGLE_APP_ID = 1:73144175672:ios:7facc2483319c82383aacd`, `PROJECT_ID = courtswiss-65a34` |
| `ios/Runner.xcodeproj/project.pbxproj` | `PRODUCT_BUNDLE_IDENTIFIER = ch.onewell.lineup` |
| `android/app/google-services.json` | enthält **zwei** Android-Apps im Projekt: `ch.onewell.lineup` (`…:android:3e5f9e1…`) **und** `com.example.swisscourt` (`…:android:6f218e1…`) |
| `ios/Runner/Runner.entitlements` | `aps-environment = production` ✅ |
| Build-Archiv `build/ios/archive/Runner.xcarchive/.../GoogleService-Info.plist` | identisch zu Source: `BUNDLE_ID = ch.onewell.lineup` |

Die Tatsache, dass im **Android**-`google-services.json` zwei Apps stehen (eine davon `com.example.swisscourt`), ist der Beweis: das Firebase-Projekt wurde ursprünglich mit der FlutterFire-Default-Bundle-ID `com.example.swisscourt` angelegt; später wurde eine zweite App mit `ch.onewell.lineup` registriert. **Genau dasselbe Muster ist mit hoher Wahrscheinlichkeit auf der iOS-Seite passiert.**

Mögliche Konstellationen:

1. **Wahrscheinlichste Hypothese (User-These bestätigt):**
   Im Firebase-Projekt existieren **zwei iOS-Apps**:
   - alte App: `com.example.swisscourt`, App-ID `…:ios:7facc24…83aacd`
   - neue App: `ch.onewell.lineup`, App-ID `…:ios:<andere>`
   Die `GoogleService-Info.plist` mit App-ID `…:ios:7facc24…83aacd` gehört eigentlich zur **alten** App `com.example.swisscourt`. Jemand hat in der Plist nur das Feld `BUNDLE_ID` von `com.example.swisscourt` auf `ch.onewell.lineup` umgeschrieben, ohne eine neue Plist herunterzuladen.
   Folge:
   - APNs-Key ist nur an die `ch.onewell.lineup`-App gebunden.
   - FCM-Token wird unter der alten App-ID `…:ios:7facc24…83aacd` registriert.
   - Push geht zu FCM, FCM schaut die App nach: `com.example.swisscourt`. Für die ist kein APNs-Key gepflegt → `THIRD_PARTY_AUTH_ERROR`.
2. Variante: APNs-Auth-Key (`.p8`) ist im Firebase-Projekt **gar nicht oder mit falscher Team-ID** hinterlegt, oder ist abgelaufen worden (Apple lässt Keys nicht ablaufen, aber sie können widerrufen sein).
3. Variante: `aps-environment` mismatch (`development` vs. `production`). Im Repo steht `production` ✅. Wenn das Provisioning-Profile beim TestFlight-Build aber `development` produziert, käme dasselbe Symptom. Bei einem App-Store/TestFlight-Build ist das aber äußerst unwahrscheinlich.

### 1.4 Fix

**Schritt-für-Schritt (genau in dieser Reihenfolge):**

1. **Firebase Console öffnen** → Projekt `courtswiss-65a34` → ⚙️ Projekteinstellungen → Tab "Allgemein" → Abschnitt "Deine Apps".
2. Unter den iOS-Apps prüfen, welche Bundle-ID die App mit App-ID **`1:73144175672:ios:7facc2483319c82383aacd`** hat.
   - Wenn dort `com.example.swisscourt` steht → **Hypothese 1 ist bestätigt**.
3. Falls `com.example.swisscourt` registriert ist:
   - Auf "App hinzufügen → iOS" klicken und eine **neue iOS-App mit Bundle-ID `ch.onewell.lineup`** anlegen (falls noch nicht vorhanden).
   - Die alte `com.example.swisscourt`-iOS-App stehen lassen oder über "App entfernen" löschen (Achtung: irreversibel; die alte Plist verliert dadurch sofort die Auth).
4. **APNs-Auth-Key prüfen / hochladen:**
   - Tab "Cloud Messaging" → Sektion "Apple-App-Konfiguration" der **`ch.onewell.lineup`**-App.
   - Falls dort kein Auth-Key mit der korrekten Team-ID liegt: in [Apple Developer → Keys](https://developer.apple.com/account/resources/authkeys/list) einen `Apple Push Notifications service (APNs)`-Auth-Key erstellen, `.p8` herunterladen, **Key ID** und **Team ID** notieren, in Firebase hochladen.
5. Für die neue `ch.onewell.lineup`-iOS-App die **`GoogleService-Info.plist` neu herunterladen** (Button "GoogleService-Info.plist herunterladen").
6. `ios/Runner/GoogleService-Info.plist` ersetzen. Im neuen File **muss** stehen:
   - `BUNDLE_ID = ch.onewell.lineup`
   - `GOOGLE_APP_ID = 1:73144175672:ios:<NEUE Suffix>` (NICHT `…7facc24…83aacd`, da das die alte App war).
   - `PROJECT_ID = courtswiss-65a34`.
7. Den Build neu archivieren und über TestFlight bzw. das richtige Provisioning Profile signieren. `aps-environment = production` bleibt wie ist.
8. App auf einem realen Device starten. In den Logs erscheinen:
   - `APNS_TOKEN: <hex>` (nicht NULL)
   - `FCM_TOKEN: <token>`
   - `PushService REGISTER OK …`
9. Test: einen Match-Verfügbarkeits-Klick ausführen → 2 Min warten → in Supabase auf `cs_event_deliveries` schauen, `status = 'sent'` für die zugehörige `event_id` muss erscheinen.
10. Optional zur Bereinigung: `cs_device_tokens` einmal leeren (nur die Reihen mit alten Tokens vor dem Plist-Swap), damit beim nächsten App-Start die App neue Tokens registriert. SQL:
    ```sql
    UPDATE public.cs_device_tokens SET enabled = false WHERE platform = 'ios' AND last_seen_at < now() - interval '7 days';
    ```

**Code-Änderungen:** keine. Es ist ausschließlich ein Konfigurations-Fix in Firebase + neues `GoogleService-Info.plist`.

### 1.5 Diagnose-Befehle (zur Bestätigung BEFORE-FIX)

Aus `send-push`-Edge-Function-Logs (Supabase Studio → Edge Functions → send-push → Logs):

```
OAuth OK email=… project=courtswiss-65a34 token_len=…
FCM sanity: 400 (expected 400)        ← OAuth ist GUT
FCM 401 for token=…: { … "errorCode":"THIRD_PARTY_AUTH_ERROR" }
```

Erscheint `FCM SANITY FAILED 401`, dann ist der OAuth-Service-Account selbst falsch. Erscheint `FCM sanity: 400`, dann steht definitiv fest: OAuth → ok, das Problem liegt **App-spezifisch** auf der APNs-Seite.

---

## 2. Aufstellungslogik (Auto-Promotion) – KRITISCH

### 2.1 Soll-Verhalten (laut User)

```
Aktiver Spieler sagt ab
  └─► nächster Ersatzspieler bekommt Push: "Kannst du einspringen?"
        ├─► Zusage  → er wird Starter, Aufstellung aktualisiert, Captain informiert
        └─► Absage  → nächster Ersatzspieler wird gefragt (Kaskade)
              … (wiederholen, bis jemand zusagt oder keine Reserven mehr)
Captain wird auf JEDER Stufe der Kaskade informiert.
```

### 2.2 Ist-Verhalten (im Code)

**Datei:** `sql/cs_fix_autopromote_v4.sql` definiert `auto_handle_absence` und Trigger `trg_auto_promote_on_absence` auf `cs_match_availability`.

```sql
-- bei Status 'no':
auto_handle_absence(p_match_id, p_absent_user_id)
  └── findet 1. Reserve mit lowest position
  └── UPDATE cs_match_lineup_slots
        SET slot_type = 'starter', position = <abwesend>
       WHERE id = v_reserve_slot_id          ← SOFORTIGE PROMOTION
  └── DELETE cs_match_lineup_slots WHERE id = v_absent_slot_id
  └── INSERT cs_lineup_events (event_type='auto_promotion')
        └── trigger fn_emit_lineup_event_to_cs_events
              └── erzeugt cs_events: "Du bist nachgerückt"  ← Push an Reserve
              └── erzeugt Broadcast: "{X} ersetzt {Y}"
```

Anschließend: der nachgerückte Spieler bekommt einen Push **"Du bist nachgerückt"** – nicht "Kannst du einspringen?". Wenn er ablehnt, ruft die App `cs_decline_promotion(p_event_id)` auf:

```sql
-- cs_decline_promotion (cs_fix_autopromote_v4.sql:324):
UPDATE cs_lineup_events SET confirmed_at=now(), payload=payload||'{"declined":true}';
INSERT INTO cs_match_availability (match_id,user_id,status,...) VALUES (...,'no',...);
-- → re-feuert trg_auto_promote_on_absence für nächste Reserve
```

**Was daran kaputt ist:**

1. **Reihenfolge ist falsch:** Der Spieler ist bereits im Slot eingetragen, BEVOR er gefragt wird. Wenn er zwischenzeitlich (Push verzögert sich) niemanden ablehnt, sieht jeder ihn als Starter, obwohl er womöglich gar nicht spielt.
2. **Push-Text ist falsch:** "Du bist nachgerückt" statt "Kannst du einspringen?".
3. **Kaskade ist mehrstufig fragil:** Der Decline triggert `INSERT cs_match_availability`, was wiederum `trg_auto_promote_on_absence` triggert. Das funktioniert in der Theorie, aber:
   - Falls in den Slots zu dem Zeitpunkt schon `user_id` der gerade abgelehnten Person fehlt (sie wurde ja gepromotet, dann wieder ausgelöscht), dann findet `auto_handle_absence` ihn evtl. nicht mehr → `not_starter` → Kaskade bricht ab.
   - Race Condition: zwei Decline-Events gleichzeitig → beide promoten denselben nächsten Reserve.
4. **Captain-Informationen sind unvollständig:** `fn_emit_lineup_event_to_cs_events` schickt **Broadcasts** "Ersatz ist nachgerückt", aber **kein gezieltes Captain-Event** für den Zwischenschritt "X wurde gefragt" oder "X hat abgelehnt". Captain sieht nur das End-Ergebnis.

Es gibt **parallel** ein zweites, deutlich besser passendes Modell: `cs_sub_requests` aus `sql/cs_sub_requests_patch.sql` mit RPCs `cs_create_sub_request` und `cs_respond_sub_request`. Dieses Modell macht genau, was der User will (anfragen → akzeptieren/ablehnen → Slot ändern), wird auch im Frontend benutzt (`lib/services/sub_request_service.dart`, `lib/screens/match_detail_screen.dart:1020 _createSubRequest`) – aber **nur manuell durch den Captain**, nicht automatisch beim Absage-Trigger.

### 2.3 Fix (Empfehlung: hybrider Ansatz)

Den Trigger so anpassen, dass er **nicht mehr `auto_handle_absence` (sofortige Promotion) ruft**, sondern `cs_create_sub_request` (Anfrage). Die Kaskade läuft dann sauber über `cs_respond_sub_request`.

Konkret:

#### Schritt A – Neue SQL-Patch-Datei `sql/cs_aufstellung_request_flow.sql`:

```sql
-- ╔══════════════════════════════════════════════════════════════════╗
-- ║  Aufstellungslogik v5 – Sub-Request Flow                       ║
-- ║  Ersetzt sofortige Promotion durch Anfrage→Zusage→Update.      ║
-- ╚══════════════════════════════════════════════════════════════════╝

-- 1. Trigger-Funktion: bei Absage einen sub_request erzeugen
CREATE OR REPLACE FUNCTION fn_auto_request_sub_on_absence()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_lineup_id uuid;
  v_team_id   uuid;
  v_status    text;
  v_was_starter boolean;
  v_result jsonb;
BEGIN
  IF NEW.status IS DISTINCT FROM 'no' THEN
    RETURN NEW;
  END IF;

  -- Nur wenn veröffentlichte Aufstellung existiert
  SELECT l.id, l.team_id, l.status
    INTO v_lineup_id, v_team_id, v_status
    FROM public.cs_match_lineups l
   WHERE l.match_id = NEW.match_id;
  IF v_lineup_id IS NULL OR v_status <> 'published' THEN
    RETURN NEW;
  END IF;

  -- Prüfen: war der absagende User wirklich Starter?
  SELECT EXISTS (
    SELECT 1 FROM public.cs_match_lineup_slots s
    LEFT JOIN public.cs_team_players tp ON tp.id = s.player_slot_id
    WHERE s.match_id = NEW.match_id
      AND s.slot_type = 'starter'
      AND (s.user_id = NEW.user_id OR tp.claimed_by = NEW.user_id)
  ) INTO v_was_starter;

  IF NOT v_was_starter THEN
    RETURN NEW;
  END IF;

  -- Eine bestehende offene Anfrage für denselben Match+Original
  -- wird in cs_create_sub_request automatisch auf 'expired' gesetzt.
  BEGIN
    v_result := public.cs_create_sub_request(NEW.match_id, NEW.user_id);
    RAISE NOTICE 'auto sub_request: %', v_result;

    -- Captain explizit informieren (bei jeder Stufe)
    INSERT INTO public.cs_events
      (team_id, match_id, event_type, title, body, payload,
       recipient_filter, created_by)
    VALUES (
      v_team_id, NEW.match_id, 'sub_request_created',
      'Ersatzanfrage gesendet',
      coalesce(v_result->>'substitute_name', '?')
        || ' wurde als Ersatz angefragt',
      v_result || jsonb_build_object('absent_user_id', NEW.user_id),
      'captain', NEW.user_id
    );
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'fn_auto_request_sub_on_absence FAILED: % (%)', SQLERRM, SQLSTATE;
  END;

  RETURN NEW;
END;
$$;

-- 2. Alten Trigger ersetzen
DROP TRIGGER IF EXISTS trg_auto_promote_on_absence  ON public.cs_match_availability;
DROP TRIGGER IF EXISTS trg_auto_request_sub_on_absence ON public.cs_match_availability;
CREATE TRIGGER trg_auto_request_sub_on_absence
  AFTER INSERT OR UPDATE ON public.cs_match_availability
  FOR EACH ROW
  EXECUTE FUNCTION fn_auto_request_sub_on_absence();

-- 3. cs_respond_sub_request erweitern: bei 'declined' nächste Anfrage triggern
CREATE OR REPLACE FUNCTION public.cs_respond_sub_request(
  p_request_id uuid,
  p_response   text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_req           record;
  v_slot_id       uuid;
  v_sub_name      text;
  v_original_name text;
  v_next          jsonb;
BEGIN
  IF p_response NOT IN ('accepted','declined') THEN
    RAISE EXCEPTION 'Invalid response: %', p_response;
  END IF;

  SELECT * INTO v_req FROM public.cs_sub_requests
   WHERE id = p_request_id FOR UPDATE;
  IF v_req IS NULL OR v_req.status <> 'pending' THEN
    RETURN jsonb_build_object('success',false,'reason','not_pending');
  END IF;
  IF v_req.substitute_user_id <> auth.uid() THEN
    RAISE EXCEPTION 'Only substitute can respond';
  END IF;

  UPDATE public.cs_sub_requests
     SET status = p_response, responded_at = now()
   WHERE id = p_request_id;

  IF p_response = 'accepted' THEN
    -- Slot tauschen
    SELECT ls.id INTO v_slot_id
      FROM public.cs_match_lineup_slots ls
      LEFT JOIN public.cs_team_players tp ON tp.id = ls.player_slot_id
     WHERE ls.match_id = v_req.match_id
       AND (ls.user_id = v_req.original_user_id
            OR tp.claimed_by = v_req.original_user_id)
       AND ls.slot_type = 'starter'
     LIMIT 1;
    IF v_slot_id IS NOT NULL THEN
      UPDATE public.cs_match_lineup_slots
         SET user_id = v_req.substitute_user_id
       WHERE id = v_slot_id;
    END IF;

    -- Names
    SELECT CONCAT_WS(' ',tp.first_name,tp.last_name) INTO v_sub_name
      FROM public.cs_team_players tp
     WHERE tp.team_id=v_req.team_id AND tp.claimed_by=v_req.substitute_user_id LIMIT 1;
    SELECT CONCAT_WS(' ',tp.first_name,tp.last_name) INTO v_original_name
      FROM public.cs_team_players tp
     WHERE tp.team_id=v_req.team_id AND tp.claimed_by=v_req.original_user_id LIMIT 1;

    -- Broadcast + Captain info
    INSERT INTO public.cs_events
      (team_id,match_id,event_type,title,body,payload,created_by)
    VALUES (v_req.team_id, v_req.match_id, 'sub_accepted',
      'Ersatz bestätigt',
      coalesce(v_sub_name,'?') || ' ersetzt ' || coalesce(v_original_name,'?'),
      jsonb_build_object('team_id',v_req.team_id,'match_id',v_req.match_id,
        'request_id',p_request_id,'substitute_user_id',v_req.substitute_user_id,
        'original_user_id',v_req.original_user_id,
        'substitute_name',coalesce(v_sub_name,'?'),
        'original_name',coalesce(v_original_name,'?')),
      auth.uid());

    RETURN jsonb_build_object('success',true,'action','accepted');
  ELSE
    -- DECLINE: nächsten Reserve fragen
    BEGIN
      v_next := public.cs_create_sub_request(v_req.match_id, v_req.original_user_id);
    EXCEPTION WHEN OTHERS THEN
      v_next := jsonb_build_object('success',false,'reason','rpc_exception','error',SQLERRM);
    END;

    -- Captain bei jeder Stufe informieren
    INSERT INTO public.cs_events
      (team_id,match_id,event_type,title,body,payload,recipient_filter,created_by)
    VALUES (v_req.team_id, v_req.match_id, 'sub_declined',
      'Absage Ersatz',
      coalesce((SELECT CONCAT_WS(' ',first_name,last_name)
                FROM public.cs_team_players
                WHERE team_id=v_req.team_id AND claimed_by=v_req.substitute_user_id LIMIT 1),'?')
        || ' kann nicht einspringen',
      jsonb_build_object('request_id',p_request_id,
                         'next', v_next,
                         'absent_user_id',v_req.original_user_id),
      'captain', auth.uid());

    RETURN jsonb_build_object('success',true,'action','declined','next',v_next);
  END IF;
END;
$$;
GRANT EXECUTE ON FUNCTION public.cs_respond_sub_request(uuid,text) TO authenticated;

NOTIFY pgrst,'reload schema';
```

#### Schritt B – Push-Text in `cs_create_sub_request` anpassen

Die Push-Notification wird bereits korrekt erstellt (`title='Ersatzanfrage'`, `body='Du wurdest als Ersatz angefragt'`), kann aber sprachlich auf den vom User gewünschten Wortlaut umgestellt werden:

```sql
-- in cs_create_sub_request (Zeile ~178 cs_sub_requests_patch.sql)
INSERT INTO public.cs_events (...) VALUES (
  v_team_id, p_match_id, 'sub_request',
  'Kannst du einspringen?',          -- <-- Title
  '⚠️ Wir brauchen Ersatz für das Match',
  ...
);
```

#### Schritt C – Frontend (optional, aber empfohlen)

`lib/screens/match_detail_screen.dart` hat bereits einen **Promotion-Bestätigungs-Dialog** für `_pendingPromotion` (Zeile 695). Den Code-Pfad auf `cs_sub_requests` umstellen statt auf `cs_lineup_events.event_type='auto_promotion'`. Das `lib/services/sub_request_service.dart` ist bereits voll vorhanden – die UI schaut nur derzeit primär auf `_pendingPromotion`, sollte aber auch auf `myPendingSubRequests` (existiert schon, Zeile 447) reagieren.

#### Schritt D – Decommissioning der alten Promotion

`auto_handle_absence`, `cs_confirm_promotion`, `cs_decline_promotion` können vorerst stehen bleiben (sie schaden nicht), nachdem der Trigger nicht mehr darauf zeigt. Empfehlung: nach 2 Wochen stabilem Betrieb in einer eigenen `cs_remove_legacy_promotion.sql`-Datei droppen.

---

## 3. Alle Trigger – Inventur

Quellen: `sql/cs_trigger_resilience_fix.sql` (Stand of truth), ergänzt durch `cs_fix_autopromote_v4.sql`, `cs_business_notifications_v2_patch.sql`, `cs_publish_lineup_restore.sql`, `cs_fix_lineup_published_captain.sql`.

| Trigger | Tabelle | Funktion | Zweck | Status |
|---|---|---|---|---|
| `trg_emit_availability_changed_event` | `cs_match_availability` | `fn_emit_availability_changed_event` | INSERT cs_events, recipient='captain' | ✅ vorhanden, exception-resilient |
| `trg_auto_promote_on_absence` | `cs_match_availability` | `fn_auto_promote_on_absence` → `auto_handle_absence` | sofortige Promotion (FALSCHES Verhalten, siehe §2) | ⚠️ logisch falsch |
| `trg_emit_dinner_rsvp_event` | `cs_dinner_rsvps` | `fn_emit_dinner_rsvp_event` | RSVP-Push an Captain | ✅ |
| `trg_cs_event_fanout` | `cs_events` | `fn_cs_event_fanout` | erzeugt `cs_event_deliveries` per Filter (`team`/`captain`/`lineup_starters`/`team_no_reserves`) | ✅ |
| `trg_bridge_delivery_to_notification` | `cs_event_deliveries` | `fn_bridge_delivery_to_notification` | INSERT in `cs_notifications` (Realtime) | ✅ |
| `trg_emit_expense_created_event` | `cs_expenses` | `fn_emit_expense_created_event` | "Neue Spese" → team | ✅ |
| `trg_emit_carpool_created_event` | `cs_carpool_offers` | `fn_emit_carpool_created_event` | "Neue Fahrgemeinschaft" → team_no_reserves | ✅ |
| `trg_emit_carpool_passenger_joined` | `cs_carpool_passengers` | `fn_emit_carpool_passenger_joined_event` | Driver-Push | ✅ |
| `trg_emit_carpool_passenger_left` | `cs_carpool_passengers` | `fn_emit_carpool_passenger_left_event` | Driver-Push | ✅ |
| `trg_emit_expense_share_paid` | `cs_expense_shares` | `fn_emit_expense_share_paid_event` | "Spese bezahlt" | ✅ |
| `trg_emit_expense_share_due` | `cs_expense_shares` | `fn_emit_expense_share_due_event` | "Offene Spese" | ✅ |
| `trg_emit_lineup_published_event` | `cs_match_lineups` | `fn_emit_lineup_published_event` | Aufstellung veröffentlicht | ✅ |
| `trg_emit_lineup_event_to_cs_events` | `cs_lineup_events` | `fn_emit_lineup_event_to_cs_events` | Promotion → cs_events (broadcast + targeted) | ✅ (wird nach §2-Fix obsolet) |

**Tabellen `cs_team_players`, `cs_match_lineups`, `cs_match_lineup_slots`:** Es existieren **keine** notification-relevanten Trigger direkt auf diesen Tabellen (Push wird ausschließlich über `cs_lineup_events` und `cs_match_lineups` UPDATE-Trigger ausgelöst). Das ist intendiert.

**Cleanup-Hinweis:** `cs_trigger_resilience_fix.sql` droppt explizit alte/konfliktende Trigger (Zeilen 32–35: `trg_cs_events_enqueue_push`, `trg_on_event_create_enqueue_push`, `cs_on_event_create_enqueue_push`, `cs_on_event_create_enqueue_push()`). Wenn diese in der DB noch existieren, würde die Insert-Transaktion auf `cs_events` mit einer NOT-NULL-Verletzung auf `cs_push_jobs.user_id` brechen. Prüfen via:

```sql
SELECT tgname FROM pg_trigger WHERE tgrelid = 'public.cs_events'::regclass;
SELECT proname FROM pg_proc WHERE proname LIKE 'cs_on_event_create%';
```

---

## 4. Alle RPC-Funktionen – Inventur

Aus `sql/`-Dateien zusammengestellt; alle sind `SECURITY DEFINER` mit `SET search_path = public`.

| RPC | Datei | Zweck | Status |
|---|---|---|---|
| `auto_handle_absence(uuid,uuid)` | cs_fix_autopromote_v4.sql | Sofort-Promotion (legacy) | ⚠️ siehe §2 |
| `cs_confirm_promotion(uuid)` | cs_fix_autopromote_v4.sql | Promotion bestätigen (legacy) | ⚠️ |
| `cs_decline_promotion(uuid)` | cs_fix_autopromote_v4.sql | Promotion ablehnen → Re-Trigger (legacy) | ⚠️ |
| `cs_create_sub_request(uuid,uuid)` | cs_sub_requests_patch.sql | Ersatz anfragen | ✅ |
| `cs_respond_sub_request(uuid,text)` | cs_sub_requests_patch.sql | Ersatz antwortet (accepted/declined) | ⚠️ keine Auto-Kaskade bei decline (Fix in §2) |
| `cs_list_my_sub_requests()` | cs_sub_requests_patch.sql | offene Anfragen für mich | ✅ |
| `cs_expire_sub_requests()` | cs_sub_requests_timeout_patch.sql | abgelaufene Anfragen markieren | ✅ |
| `cs_create_match_reminders()` | cs_business_notifications_patch.sql | 24h+2h-Reminder | ✅ |
| `cs_process_pending_deliveries(int)` | cs_business_notifications_patch.sql | Batch für send-push | ✅ |
| `cs_mark_delivery_result(uuid,text,text)` | cs_business_notifications_patch.sql | Status-Update nach FCM | ✅ |
| `cs_cleanup_invalid_tokens()` | cs_push_fixes.sql / v2 | tote FCM-Tokens disablen | ✅ |
| `cs_upsert_device_token(text,text,text,boolean)` | cs_push_pipeline_patch.sql | Token-Registrierung | ✅ |
| `cs_get_notification_prefs(uuid)` | cs_push_pipeline_patch.sql | Push-Prefs lesen | ✅ |
| `cs_set_notification_prefs(uuid,boolean,text[])` | cs_push_pipeline_patch.sql | Push-Prefs setzen | ✅ |
| `is_team_member/admin/creator(uuid)` | cs_trigger_resilience_fix.sql | RLS-Helfer | ✅ |
| `publish_lineup(uuid)` | cs_publish_lineup_restore.sql | Aufstellung veröffentlichen (status='published'); Push wird per Trigger erzeugt | ✅ |
| `generate_lineup(...)` | (im Repo nicht erneut gepatcht – muss bestehen) | DRAFT-Aufstellung erzeugen | (nicht im Patch-Set, aber referenziert in `lib/services/lineup_service.dart`) |
| `move_lineup_slot/set_lineup_slot` | (außerhalb des Patch-Sets) | manuelle Reorder | (referenziert in `lib/services/lineup_service.dart`, vermutlich vorhandener DB-Code) |
| `cs_upsert_carpool_offer(...)` | cs_trigger_resilience_fix.sql | Carpool-Angebot anlegen | ✅ |
| `cs_remove_team_player(uuid)` | cs_remove_team_player.sql | Spieler aus Team entfernen | ✅ |
| `cs_update_team_player(...)` | cs_update_team_player.sql | Spielerprofil aktualisieren | ✅ |
| `cs_self_register_player(...)` | cs_self_register_player.sql | self-claim | ✅ |
| `cs_leave_team(uuid)` | cs_leave_team.sql | Team verlassen | ✅ |
| `create_team_invite(uuid)` / `accept_team_invite(text)` | (älterer Patch) | Invite-Flow | ✅ (siehe `SWISSCOURT_AUDIT_REPORT.md`) |
| `cs_delete_account()` | cs_delete_account.sql | Account löschen | ✅ |

**Empfohlene Sanity-Queries** (im Supabase SQL-Editor laufen lassen):

```sql
SELECT proname, pronargs FROM pg_proc
WHERE proname LIKE 'cs\_%' OR proname IN
  ('auto_handle_absence','publish_lineup','generate_lineup',
   'is_team_member','is_team_admin','is_team_creator')
ORDER BY proname;

SELECT tgname, tgrelid::regclass AS tbl
FROM pg_trigger
WHERE tgname LIKE 'trg\_%' OR tgname LIKE 'cs\_%'
ORDER BY tbl, tgname;
```

Es darf **kein** Trigger `trg_cs_events_enqueue_push`, `trg_on_event_create_enqueue_push` oder `cs_on_event_create_enqueue_push` mehr existieren.

---

## 5. Edge Functions

### 5.1 `send-push` – `supabase/functions/send-push/index.ts`

- v3 (kommentiert), nutzt FCM HTTP v1 API mit OAuth2.
- Liest Secrets `FCM_CLIENT_EMAIL`, `FCM_PRIVATE_KEY`, `FCM_PROJECT_ID`. Fehlt eines, kommt 500 zurück mit klarer Message – einfach zu diagnostizieren.
- PEM-Parsing ist robust (akzeptiert echte Newlines und literale `\n`).
- Sanity-Check vor dem ersten Real-Send: bei OAuth-Token-Fehler kommt 500, bei `invalid device token` 400 (erwartet).
- Loop iteriert über `cs_process_pending_deliveries(batch_size)` Ergebnisse, schreibt für jedes `cs_mark_delivery_result(...)`.
- Bei mind. einem Fail wird `cs_cleanup_invalid_tokens()` aufgerufen.

**Verifikation der Secrets:**

```bash
supabase functions secrets list --project-ref weuqodbgsarywmhyafhg
# Erwartet: FCM_CLIENT_EMAIL, FCM_PRIVATE_KEY, FCM_PROJECT_ID
```

`FCM_PROJECT_ID` MUSS `courtswiss-65a34` sein (passt zur App-Plist).
`FCM_CLIENT_EMAIL` ist die Service-Account-Email aus IAM (enden mit `@courtswiss-65a34.iam.gserviceaccount.com`).
`FCM_PRIVATE_KEY` ist der PEM-Block (`-----BEGIN PRIVATE KEY-----…`).

**Test-Aufruf (manuell auslösen, ohne auf den Cron zu warten):**

```bash
curl -X POST \
  https://weuqodbgsarywmhyafhg.supabase.co/functions/v1/send-push \
  -H "Authorization: Bearer $SUPABASE_SERVICE_ROLE_KEY" \
  -H "Content-Type: application/json" \
  -d '{"batch_size": 10}'
```

Erwartete Antwort bei gesundem System:

```json
{"processed":3,"sent":3,"failed":0,"tokens_disabled":0,"sanity_check":400,"errors":[],"duration_ms":880}
```

Bei aktuellem Bug:

```json
{"processed":3,"sent":0,"failed":3,"errors":["…fcm_401:…THIRD_PARTY_AUTH_ERROR…"]}
```

### 5.2 `match-reminders` – `supabase/functions/match-reminders/index.ts`

- Sehr schlanker Wrapper, ruft `RPC cs_create_match_reminders` mit Service-Role-Key auf.
- Existiert ✅, funktional ✅ (kein Token, kein OAuth notwendig).
- Wird vom Cron alle 5 min aufgerufen.

### 5.3 `invite-redirect` – `supabase/functions/invite-redirect/index.ts`

- Liefert nur statisches HTML mit Deep-Link `lineup://join?token=…` und Fallback-Buttons (App Store / APK).
- Existiert ✅, Logik korrekt.
- Bedeutung für Push-Pipeline: Keine. Reine Web-Landingpage.

### 5.4 `expire-sub-requests` und `support-contact`

Existieren als Edge Functions, sind nicht Teil der Push-Pipeline:

- `expire-sub-requests` – ruft `cs_expire_sub_requests()` periodisch.
- `support-contact` – Kontaktformular.

---

## 6. Cron-Jobs

Definiert in `sql/cs_cron_send_push.sql`:

```sql
SELECT cron.schedule('send-push-notifications', '*/2 * * * *',
  $$
  SELECT extensions.http_post(
    url := 'https://weuqodbgsarywmhyafhg.supabase.co/functions/v1/send-push',
    headers := jsonb_build_object(
      'Content-Type','application/json',
      'Authorization','Bearer ' || current_setting('supabase.service_role_key', true)
    ),
    body := '{"batch_size": 100}'::jsonb
  );
  $$);

SELECT cron.schedule('match-reminders','*/5 * * * *', /* analog */);
```

**Risiko:** `current_setting('supabase.service_role_key', true)` (zweiter Parameter `true` = `missing_ok`) liefert **NULL**, wenn dieser GUC nicht gesetzt ist. Auf hosted Supabase ist die Belegung instanzabhängig:

- In Standard-Supabase-Projekten ist `supabase.service_role_key` **nicht** als DB-Setting gesetzt.
- Stattdessen wird empfohlen, den Key über `vault` zu speichern und mit `vault.decrypted_secrets` zu lesen, **oder** den Job über Supabase's eingebaute "Schedule Function" UI zu legen, die das Auth-Header automatisch erzeugt.

**Diagnose-Query:**

```sql
SELECT jobid, jobname, schedule, command FROM cron.job ORDER BY jobname;

SELECT job_pid, status, return_message, start_time, end_time
FROM cron.job_run_details
WHERE jobname IN ('send-push-notifications','match-reminders')
ORDER BY start_time DESC LIMIT 20;
```

Wenn `return_message` etwas wie `401 Unauthorized` enthält → Auth-Header ist leer/falsch.

### Fix-Vorschlag (Datei `sql/cs_cron_fix_auth.sql`):

Variante A (sauber, hostingsicher): Service-Role-Key als Vault-Secret speichern und im Cron lesen.

```sql
-- Einmalig im Studio "Secrets" UI (oder vault.create_secret):
-- SELECT vault.create_secret('eyJhbGci…','service_role_key','Supabase service role key');

SELECT cron.unschedule('send-push-notifications');
SELECT cron.schedule('send-push-notifications','*/2 * * * *', $$
  SELECT extensions.http_post(
    url := 'https://weuqodbgsarywmhyafhg.supabase.co/functions/v1/send-push',
    headers := jsonb_build_object(
      'Content-Type','application/json',
      'Authorization','Bearer ' || (
        SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name='service_role_key'
      )
    ),
    body := '{"batch_size": 100}'::jsonb
  );
$$);
```

Variante B (pragmatisch): den Service-Role-Key hardcoded im Cron-Command einsetzen. **Nur wenn die `cron.job`-Tabelle unter ALTER TABLE … OWNER nicht öffentlich lesbar ist** — auf hosted Supabase ist sie es i.d.R. nicht für `anon`/`authenticated`, daher akzeptabel.

```sql
SELECT cron.schedule('send-push-notifications','*/2 * * * *', $$
  SELECT extensions.http_post(
    url := 'https://weuqodbgsarywmhyafhg.supabase.co/functions/v1/send-push',
    headers := jsonb_build_object(
      'Content-Type','application/json',
      'Authorization','Bearer eyJhbGci…<SERVICE_ROLE_KEY>'
    ),
    body := '{"batch_size": 100}'::jsonb
  );
$$);
```

**Ergebnis:** sobald die Cron-Authentifizierung gegen Supabase Edge stimmt, taucht in `cron.job_run_details.return_message` die JSON-Antwort von `send-push` auf (`{"processed":…,"sent":…}`).

---

## 7. Fix-Plan – Reihenfolge der Abarbeitung

```
[Tag 1 vormittags – Push wieder live]
1.  Firebase Console: prüfen welche Bundle-ID an App-ID
    "1:73144175672:ios:7facc2483319c82383aacd" hängt.
2.  Falls ≠ ch.onewell.lineup: neue iOS-App ch.onewell.lineup anlegen.
3.  APNs-Auth-Key (.p8 + Key ID + Team ID) in Firebase hochladen
    (für die ch.onewell.lineup-App).
4.  Neue GoogleService-Info.plist herunterladen → ios/Runner/ ersetzen.
5.  Build → TestFlight → install auf physischem iPhone.
6.  In den Logs prüfen: APNS_TOKEN nicht NULL, FCM_TOKEN da, REGISTER OK.
7.  Im Supabase Studio: send-push-Edge-Function manuell triggern,
    erwartete Antwort: sent>0, failed=0.

[Tag 1 nachmittags – Cron-Auth absichern]
8.  cron.job_run_details checken; falls 401:
    sql/cs_cron_fix_auth.sql ausführen (Variante A oder B).
9.  Cron erneut triggern lassen, Logs verifizieren.

[Tag 2 – Aufstellungslogik korrigieren]
10. sql/cs_aufstellung_request_flow.sql (siehe §2.3 Schritt A) erstellen
    und in Supabase ausführen.
11. cs_create_sub_request: Title/Body in Push anpassen
    ("Kannst du einspringen?").
12. Frontend (lib/screens/match_detail_screen.dart): Bestätigungs-Dialog
    auf cs_sub_requests umstellen falls nicht schon der Fall ist
    (lib/services/sub_request_service.dart ist bereits da).
13. Manueller Smoke-Test mit zwei Devices:
    a) Spieler A (Starter) sagt ab.
    b) Spieler B (1. Reserve) bekommt Push "Kannst du einspringen?".
    c) Captain bekommt Push "Ersatzanfrage gesendet: B angefragt".
    d) B lehnt ab → Spieler C (2. Reserve) bekommt Push.
    e) Captain bekommt Push "Absage Ersatz: B kann nicht einspringen".
    f) C nimmt an → Slot wechselt → Captain bekommt Push "Ersatz bestätigt".

[Tag 3 – Aufräumen]
14. Legacy-Promotion-Trigger entfernen, wenn 2 Wochen stabil
    (separate Datei sql/cs_remove_legacy_promotion.sql).
```

---

## 8. Checkliste

### 8.1 Firebase / iOS

- [ ] In Firebase Console verifizieren, dass App-ID `…:ios:7facc24…83aacd` zur Bundle-ID `ch.onewell.lineup` gehört.
- [ ] Falls nicht: neue iOS-App mit Bundle-ID `ch.onewell.lineup` anlegen.
- [ ] APNs-Auth-Key (.p8) in Firebase hochladen (Cloud Messaging → Apple-App-Konfig).
- [ ] Team ID + Key ID in Firebase hinterlegt.
- [ ] Neue `GoogleService-Info.plist` herunterladen und `ios/Runner/GoogleService-Info.plist` ersetzen.
- [ ] App neu builden und auf physischem Gerät testen.
- [ ] Logs prüfen: `APNS_TOKEN`, `FCM_TOKEN`, `REGISTER OK`.
- [ ] `send-push`-Function manuell triggern; `sent > 0`, keine `THIRD_PARTY_AUTH_ERROR`.

### 8.2 Supabase Edge Functions

- [ ] Secrets prüfen: `FCM_CLIENT_EMAIL`, `FCM_PRIVATE_KEY`, `FCM_PROJECT_ID = courtswiss-65a34`.
- [ ] Edge-Function-Logs für `send-push` checken: keine `OAuth FAILED`-Zeilen.
- [ ] Test-Call mit `curl` (siehe §5.1).

### 8.3 Cron

- [ ] `cron.job_run_details` der letzten Stunde prüfen.
- [ ] Falls `return_message` 401/Auth-Fehler: `sql/cs_cron_fix_auth.sql` ausführen.
- [ ] Beide Cron-Jobs (`send-push-notifications`, `match-reminders`) listet `cron.job` mit korrektem Schedule.

### 8.4 Aufstellungslogik

- [ ] `sql/cs_aufstellung_request_flow.sql` erstellt und ausgeführt.
- [ ] `cs_create_sub_request`-Push-Texte angepasst ("Kannst du einspringen?").
- [ ] Trigger `trg_auto_promote_on_absence` entfernt; `trg_auto_request_sub_on_absence` aktiv.
- [ ] `cs_respond_sub_request` triggert bei `declined` automatisch nächste Anfrage.
- [ ] Captain bekommt Push bei jedem Schritt der Kaskade.
- [ ] Frontend reagiert auf `cs_sub_requests` (Dialog "Kannst du einspringen?").
- [ ] Smoke-Test mit 2+ Devices durchgespielt (siehe §7 Tag 2/13).

### 8.5 SQL-Hygiene

```sql
-- müssen alle existieren:
SELECT proname FROM pg_proc WHERE proname IN
  ('cs_create_sub_request','cs_respond_sub_request','cs_list_my_sub_requests',
   'cs_create_match_reminders','cs_process_pending_deliveries',
   'cs_mark_delivery_result','cs_cleanup_invalid_tokens',
   'cs_upsert_device_token','fn_cs_event_fanout',
   'fn_bridge_delivery_to_notification','publish_lineup',
   'is_team_member','is_team_admin','is_team_creator');

-- darf NICHT mehr existieren:
SELECT proname FROM pg_proc WHERE proname = 'cs_on_event_create_enqueue_push';
SELECT tgname FROM pg_trigger WHERE tgname IN
  ('trg_cs_events_enqueue_push','trg_on_event_create_enqueue_push',
   'cs_on_event_create_enqueue_push');
```

### 8.6 Liste der durchzuführenden Änderungen

| Art | Datei / Aktion | Wo |
|---|---|---|
| Konfiguration | Neue `GoogleService-Info.plist` für `ch.onewell.lineup` | Firebase Console + `ios/Runner/` |
| Konfiguration | APNs Auth-Key in Firebase hochladen | Firebase Console |
| Build | iOS App neu builden + TestFlight | Xcode / CI |
| SQL (neu) | `sql/cs_aufstellung_request_flow.sql` (Trigger umstellen, Decline-Kaskade) | Supabase SQL Editor |
| SQL (Edit) | `sql/cs_sub_requests_patch.sql`: Push-Texte anpassen, danach erneut ausführen | Supabase SQL Editor |
| SQL (neu, optional) | `sql/cs_cron_fix_auth.sql` falls Cron 401 wirft | Supabase SQL Editor |
| Code (optional) | `lib/screens/match_detail_screen.dart`: pending sub_requests Dialog statt `_pendingPromotion` priorisieren | Flutter |
| Cleanup (später) | `sql/cs_remove_legacy_promotion.sql` (drop `auto_handle_absence`, `cs_confirm_promotion`, `cs_decline_promotion`, `trg_emit_lineup_event_to_cs_events`) | Nach 2 Wochen Stabilität |

---

## 9. Anhang – Schnelle Telemetrie-Queries

```sql
-- Hängende Deliveries (>10 Min im pending)
SELECT id, event_id, user_id, status, attempts, last_error, created_at
FROM public.cs_event_deliveries
WHERE status = 'pending' AND created_at < now() - interval '10 minutes'
ORDER BY created_at;

-- Häufigste Fehler
SELECT substring(last_error, 1, 80) AS err, count(*)
FROM public.cs_event_deliveries
WHERE status = 'failed' AND created_at > now() - interval '24 hours'
GROUP BY 1 ORDER BY 2 DESC LIMIT 20;

-- Aktive iOS Tokens
SELECT count(*) FROM public.cs_device_tokens
WHERE platform='ios' AND enabled=true AND last_seen_at > now() - interval '7 days';

-- Letzte Push-Events
SELECT created_at, event_type, title, recipient_filter, recipient_user_id IS NOT NULL AS targeted
FROM public.cs_events
ORDER BY created_at DESC LIMIT 30;

-- Cron-Status
SELECT jobname, status, return_message, start_time
FROM cron.job_run_details
WHERE jobname IN ('send-push-notifications','match-reminders')
ORDER BY start_time DESC LIMIT 30;

-- Offene Sub-Requests
SELECT match_id, original_user_id, substitute_user_id, status, created_at
FROM public.cs_sub_requests
WHERE status='pending' ORDER BY created_at DESC LIMIT 30;
```

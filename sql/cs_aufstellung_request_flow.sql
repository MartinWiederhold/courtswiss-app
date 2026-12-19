-- ╔══════════════════════════════════════════════════════════════════╗
-- ║  Aufstellungslogik v5 – Sub-Request Flow                       ║
-- ║  ============================================================  ║
-- ║                                                                ║
-- ║  Ersetzt die sofortige Promotion (auto_handle_absence) durch   ║
-- ║  einen Anfrage-/Zusage-Flow:                                   ║
-- ║                                                                ║
-- ║   Starter sagt ab                                              ║
-- ║      └─► nächster Ersatz wird gefragt: "Kannst du einspringen?"║
-- ║            ├─► Zusage   → Slot tauschen, Captain informieren  ║
-- ║            └─► Absage   → nächster Ersatz wird gefragt        ║
-- ║                  (Kaskade, bis jemand zusagt oder kein         ║
-- ║                   Ersatz mehr verfügbar)                       ║
-- ║      └─► Captain bekommt auf JEDER Stufe einen Push           ║
-- ║                                                                ║
-- ║  Idempotent – mehrfach ausführbar.                             ║
-- ║                                                                ║
-- ║  Voraussetzungen (müssen vorher eingespielt sein):             ║
-- ║   - cs_sub_requests_patch.sql                                  ║
-- ║   - cs_sub_requests_timeout_patch.sql                          ║
-- ║   - cs_push_pipeline_patch.sql                                 ║
-- ║   - cs_business_notifications_patch.sql                        ║
-- ║   - cs_trigger_resilience_fix.sql                              ║
-- ╚══════════════════════════════════════════════════════════════════╝


-- ═══════════════════════════════════════════════════════════════════
--  0. Alten Auto-Promotion-Trigger entfernen
--     (auto_handle_absence selbst bleibt vorerst stehen, damit ein
--      eventueller manueller Aufruf via LineupService.triggerAutoPromotion
--      nicht hart bricht; der Trigger zeigt darauf aber nicht mehr.)
-- ═══════════════════════════════════════════════════════════════════
DROP TRIGGER IF EXISTS trg_auto_promote_on_absence ON public.cs_match_availability;


-- ═══════════════════════════════════════════════════════════════════
--  1. cs_create_sub_request – Push-Texte angepasst (§2.3 Schritt B)
--
--     Title : "Kannst du einspringen?"
--     Body  : "Du wurdest als Ersatz angefragt für {gegner}"
--
--     Zusätzlich: 'declined' wird in den Ausschluss aufgenommen, damit
--     ein bereits abgelehnter Spieler nicht erneut für denselben Match
--     gefragt wird (sonst Endlos-Loop bei Decline-Kaskade).
-- ═══════════════════════════════════════════════════════════════════
DROP FUNCTION IF EXISTS public.cs_create_sub_request(uuid, uuid);
CREATE OR REPLACE FUNCTION public.cs_create_sub_request(
  p_match_id         uuid,
  p_original_user_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_team_id     uuid;
  v_opponent    text;
  v_sub_user_id uuid;
  v_sub_name    text;
  v_request_id  uuid;
BEGIN
  -- 1. Determine team_id + opponent from the match
  SELECT m.team_id, m.opponent
    INTO v_team_id, v_opponent
    FROM public.cs_matches m
   WHERE m.id = p_match_id;

  IF v_team_id IS NULL THEN
    RAISE EXCEPTION 'Match not found: %', p_match_id;
  END IF;

  -- 2. Expire any existing pending request for this match + original user.
  UPDATE public.cs_sub_requests
     SET status = 'expired', responded_at = now()
   WHERE match_id        = p_match_id
     AND original_user_id = p_original_user_id
     AND status          = 'pending';

  -- 3. Find best substitute candidate
  --    - Team member with claim
  --    - Not the original (absent) user
  --    - Not already starter in this match
  --    - Not already pending / accepted / declined for this match
  --      (declined ist neu im Ausschluss → keine Endlos-Kaskade)
  --    - Hat 'yes' oder noch keine Verfügbarkeitsantwort abgegeben
  --    - Beste Rangliste zuerst
  SELECT tp.claimed_by INTO v_sub_user_id
    FROM public.cs_team_players tp
    JOIN public.cs_team_members tm
      ON tm.team_id = v_team_id
     AND tm.user_id = tp.claimed_by
   WHERE tp.team_id = v_team_id
     AND tp.claimed_by IS NOT NULL
     AND tp.claimed_by <> p_original_user_id
     AND NOT EXISTS (
           SELECT 1 FROM public.cs_match_lineup_slots ls
            WHERE ls.match_id  = p_match_id
              AND ls.user_id   = tp.claimed_by
              AND ls.slot_type = 'starter'
         )
     AND NOT EXISTS (
           SELECT 1 FROM public.cs_sub_requests sr
            WHERE sr.match_id           = p_match_id
              AND sr.substitute_user_id = tp.claimed_by
              AND sr.status IN ('pending', 'accepted', 'declined')
         )
     AND (
           EXISTS (
             SELECT 1 FROM public.cs_match_availability ma
              WHERE ma.match_id = p_match_id
                AND ma.user_id  = tp.claimed_by
                AND ma.status   = 'yes'
           )
           OR NOT EXISTS (
             SELECT 1 FROM public.cs_match_availability ma
              WHERE ma.match_id = p_match_id
                AND ma.user_id  = tp.claimed_by
           )
         )
   ORDER BY tp.ranking ASC NULLS LAST
   LIMIT 1;

  IF v_sub_user_id IS NULL THEN
    RETURN jsonb_build_object(
      'success', false,
      'reason',  'no_candidate',
      'message', 'Kein verfügbarer Ersatzspieler gefunden'
    );
  END IF;

  -- 4. Get substitute name for response/payload
  SELECT CONCAT_WS(' ', tp.first_name, tp.last_name) INTO v_sub_name
    FROM public.cs_team_players tp
   WHERE tp.team_id = v_team_id
     AND tp.claimed_by = v_sub_user_id
   LIMIT 1;

  -- 5. Insert pending request (expires_at trigger setzt 30 Min default)
  INSERT INTO public.cs_sub_requests
    (match_id, team_id, original_user_id, substitute_user_id, status)
  VALUES
    (p_match_id, v_team_id, p_original_user_id, v_sub_user_id, 'pending')
  RETURNING id INTO v_request_id;

  -- 6. Targeted push at the substitute: "Kannst du einspringen?"
  INSERT INTO public.cs_events
    (team_id, match_id, event_type, title, body, payload,
     recipient_user_id, created_by)
  VALUES (
    v_team_id,
    p_match_id,
    'sub_request',
    'Kannst du einspringen?',
    CASE WHEN v_opponent IS NOT NULL
         THEN 'Wir brauchen Ersatz für das Match vs ' || v_opponent
         ELSE 'Wir brauchen einen Ersatzspieler' END,
    jsonb_build_object(
      'team_id',          v_team_id,
      'match_id',         p_match_id,
      'request_id',       v_request_id,
      'original_user_id', p_original_user_id,
      'opponent',         v_opponent
    ),
    v_sub_user_id,
    coalesce(auth.uid(), p_original_user_id)
  );

  RETURN jsonb_build_object(
    'success',            true,
    'request_id',         v_request_id,
    'substitute_user_id', v_sub_user_id,
    'substitute_name',    coalesce(v_sub_name, '?')
  );
END;
$$;
GRANT EXECUTE ON FUNCTION public.cs_create_sub_request(uuid, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cs_create_sub_request(uuid, uuid) TO service_role;


-- ═══════════════════════════════════════════════════════════════════
--  2. Trigger-Funktion: bei Absage eines Starters Sub-Request anstoßen
-- ═══════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.fn_auto_request_sub_on_absence()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_lineup_id   uuid;
  v_team_id     uuid;
  v_status      text;
  v_was_starter boolean;
  v_absent_name text := '?';
  v_result      jsonb;
BEGIN
  -- Schutz: NIE blockieren – Trigger-Fehler dürfen die
  -- Verfügbarkeits-Eingabe nicht zurückrollen.
  BEGIN
    -- Nur bei Status 'no'
    IF NEW.status IS DISTINCT FROM 'no' THEN
      RETURN NEW;
    END IF;

    -- Nur wenn veröffentlichte Aufstellung existiert
    SELECT l.id, l.team_id, l.status
      INTO v_lineup_id, v_team_id, v_status
      FROM public.cs_match_lineups l
     WHERE l.match_id = NEW.match_id
     LIMIT 1;
    IF v_lineup_id IS NULL OR v_status <> 'published' THEN
      RETURN NEW;
    END IF;

    -- Prüfen: war der absagende User Starter?
    SELECT EXISTS (
      SELECT 1
        FROM public.cs_match_lineup_slots s
        LEFT JOIN public.cs_team_players tp ON tp.id = s.player_slot_id
       WHERE s.match_id  = NEW.match_id
         AND s.slot_type = 'starter'
         AND (s.user_id = NEW.user_id OR tp.claimed_by = NEW.user_id)
    ) INTO v_was_starter;

    IF NOT v_was_starter THEN
      RETURN NEW;
    END IF;

    -- Name des Abwesenden für die Captain-Notiz
    BEGIN
      SELECT CONCAT_WS(' ', tp.first_name, tp.last_name) INTO v_absent_name
        FROM public.cs_team_players tp
       WHERE tp.team_id    = v_team_id
         AND tp.claimed_by = NEW.user_id
       LIMIT 1;
      v_absent_name := coalesce(v_absent_name, '?');
    EXCEPTION WHEN OTHERS THEN v_absent_name := '?'; END;

    -- Sub-Request anlegen
    BEGIN
      v_result := public.cs_create_sub_request(NEW.match_id, NEW.user_id);
    EXCEPTION WHEN OTHERS THEN
      v_result := jsonb_build_object(
        'success', false, 'reason', 'rpc_exception', 'error', SQLERRM
      );
    END;
    RAISE NOTICE 'auto sub_request: %', v_result;

    -- Captain-Push: "Ersatzanfrage gesendet" oder "Kein Ersatz verfügbar"
    IF coalesce((v_result->>'success')::boolean, false) THEN
      INSERT INTO public.cs_events
        (team_id, match_id, event_type, title, body, payload,
         recipient_filter, created_by)
      VALUES (
        v_team_id,
        NEW.match_id,
        'sub_request_created',
        'Ersatzanfrage gesendet',
        v_absent_name || ' hat abgesagt – '
          || coalesce(v_result->>'substitute_name', '?')
          || ' wurde angefragt',
        v_result || jsonb_build_object(
          'absent_user_id',  NEW.user_id,
          'absent_name',     v_absent_name,
          'team_id',         v_team_id,
          'match_id',        NEW.match_id
        ),
        'captain',
        NEW.user_id
      );
    ELSE
      INSERT INTO public.cs_events
        (team_id, match_id, event_type, title, body, payload,
         recipient_filter, created_by)
      VALUES (
        v_team_id,
        NEW.match_id,
        'no_reserve_available',
        'Kein Ersatz verfügbar',
        v_absent_name || ' hat abgesagt – kein Ersatz verfügbar!',
        jsonb_build_object(
          'absent_user_id', NEW.user_id,
          'absent_name',    v_absent_name,
          'team_id',        v_team_id,
          'match_id',       NEW.match_id,
          'detail',         v_result
        ),
        'captain',
        NEW.user_id
      );
    END IF;

  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'fn_auto_request_sub_on_absence FAILED: % (%)',
      SQLERRM, SQLSTATE;
  END;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_auto_request_sub_on_absence
  ON public.cs_match_availability;
CREATE TRIGGER trg_auto_request_sub_on_absence
  AFTER INSERT OR UPDATE OF status ON public.cs_match_availability
  FOR EACH ROW
  EXECUTE FUNCTION public.fn_auto_request_sub_on_absence();


-- ═══════════════════════════════════════════════════════════════════
--  3. cs_respond_sub_request – Decline-Kaskade + Captain-Notif
--
--     - bei 'accepted' : Slot tauschen + Broadcast + Captain-Push
--     - bei 'declined' : NÄCHSTEN Reserve fragen (cs_create_sub_request),
--                       Captain-Push "Absage Ersatz"
-- ═══════════════════════════════════════════════════════════════════
DROP FUNCTION IF EXISTS public.cs_respond_sub_request(uuid, text);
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
  v_opponent      text;
  v_next          jsonb;
BEGIN
  IF p_response NOT IN ('accepted', 'declined') THEN
    RAISE EXCEPTION 'Invalid response: %. Must be accepted or declined.',
      p_response;
  END IF;

  -- 1. Load and lock request
  SELECT * INTO v_req
    FROM public.cs_sub_requests
   WHERE id = p_request_id
   FOR UPDATE;

  IF v_req IS NULL THEN
    RAISE EXCEPTION 'Sub request not found: %', p_request_id;
  END IF;

  IF v_req.status <> 'pending' THEN
    RETURN jsonb_build_object(
      'success', false,
      'reason',  'not_pending',
      'message', 'Anfrage ist nicht mehr offen (Status: ' || v_req.status || ')'
    );
  END IF;

  -- Verify caller is the substitute
  IF v_req.substitute_user_id <> auth.uid() THEN
    RAISE EXCEPTION 'Only the substitute can respond to this request';
  END IF;

  -- 2. Update request status
  UPDATE public.cs_sub_requests
     SET status       = p_response,
         responded_at = now()
   WHERE id = p_request_id;

  -- Names + opponent for events
  SELECT CONCAT_WS(' ', tp.first_name, tp.last_name) INTO v_sub_name
    FROM public.cs_team_players tp
   WHERE tp.team_id    = v_req.team_id
     AND tp.claimed_by = v_req.substitute_user_id
   LIMIT 1;

  SELECT CONCAT_WS(' ', tp.first_name, tp.last_name) INTO v_original_name
    FROM public.cs_team_players tp
   WHERE tp.team_id    = v_req.team_id
     AND tp.claimed_by = v_req.original_user_id
   LIMIT 1;

  SELECT m.opponent INTO v_opponent
    FROM public.cs_matches m
   WHERE m.id = v_req.match_id;

  IF p_response = 'accepted' THEN
    -- ─────────────────────────────────────────────────────────────
    --  ACCEPTED → Slot tauschen + Broadcast + Captain-Push
    -- ─────────────────────────────────────────────────────────────

    -- Starter-Slot des ursprünglichen Spielers finden
    SELECT ls.id INTO v_slot_id
      FROM public.cs_match_lineup_slots ls
      LEFT JOIN public.cs_team_players tp ON tp.id = ls.player_slot_id
     WHERE ls.match_id  = v_req.match_id
       AND ls.slot_type = 'starter'
       AND (ls.user_id = v_req.original_user_id
            OR tp.claimed_by = v_req.original_user_id)
     LIMIT 1;

    IF v_slot_id IS NOT NULL THEN
      -- player_slot_id auf den Ersatz aus cs_team_players umsetzen
      UPDATE public.cs_match_lineup_slots ls
         SET user_id        = v_req.substitute_user_id,
             player_slot_id = (
               SELECT tp.id FROM public.cs_team_players tp
                WHERE tp.team_id    = v_req.team_id
                  AND tp.claimed_by = v_req.substitute_user_id
                LIMIT 1
             )
       WHERE ls.id = v_slot_id;

      -- Etwaigen Reserve-Slot des Ersatzes löschen, damit er nicht
      -- doppelt im Lineup steht
      DELETE FROM public.cs_match_lineup_slots ls
       USING public.cs_team_players tp
       WHERE ls.match_id  = v_req.match_id
         AND ls.slot_type = 'reserve'
         AND tp.id        = ls.player_slot_id
         AND tp.claimed_by = v_req.substitute_user_id;

      -- Verbleibende Reserves neu durchnummerieren
      WITH numbered AS (
        SELECT s.id, ROW_NUMBER() OVER (ORDER BY s.position) AS new_pos
          FROM public.cs_match_lineup_slots s
         WHERE s.match_id  = v_req.match_id
           AND s.slot_type = 'reserve'
      )
      UPDATE public.cs_match_lineup_slots ls
         SET position = numbered.new_pos
        FROM numbered
       WHERE ls.id = numbered.id;
    END IF;

    -- Broadcast: "Ersatz bestätigt"
    INSERT INTO public.cs_events
      (team_id, match_id, event_type, title, body, payload, created_by)
    VALUES (
      v_req.team_id,
      v_req.match_id,
      'sub_accepted',
      'Ersatz bestätigt',
      coalesce(v_sub_name, '?') || ' ersetzt '
        || coalesce(v_original_name, '?')
        || CASE WHEN v_opponent IS NOT NULL
                THEN ' (vs ' || v_opponent || ')' ELSE '' END,
      jsonb_build_object(
        'team_id',            v_req.team_id,
        'match_id',           v_req.match_id,
        'request_id',         p_request_id,
        'substitute_user_id', v_req.substitute_user_id,
        'original_user_id',   v_req.original_user_id,
        'substitute_name',    coalesce(v_sub_name, '?'),
        'original_name',      coalesce(v_original_name, '?')
      ),
      auth.uid()
    );

    -- Targeted Captain-Push (zusätzlich zum Broadcast)
    INSERT INTO public.cs_events
      (team_id, match_id, event_type, title, body, payload,
       recipient_filter, created_by)
    VALUES (
      v_req.team_id,
      v_req.match_id,
      'sub_accepted_captain',
      'Aufstellung aktualisiert',
      coalesce(v_sub_name, '?') || ' springt für '
        || coalesce(v_original_name, '?') || ' ein',
      jsonb_build_object(
        'team_id',            v_req.team_id,
        'match_id',           v_req.match_id,
        'request_id',         p_request_id,
        'substitute_user_id', v_req.substitute_user_id,
        'original_user_id',   v_req.original_user_id,
        'substitute_name',    coalesce(v_sub_name, '?'),
        'original_name',      coalesce(v_original_name, '?')
      ),
      'captain',
      auth.uid()
    );

    RETURN jsonb_build_object(
      'success',      true,
      'action',       'accepted',
      'slot_updated', v_slot_id IS NOT NULL
    );
  ELSE
    -- ─────────────────────────────────────────────────────────────
    --  DECLINED → nächsten Reserve fragen + Captain-Push
    -- ─────────────────────────────────────────────────────────────
    BEGIN
      v_next := public.cs_create_sub_request(
        v_req.match_id, v_req.original_user_id
      );
    EXCEPTION WHEN OTHERS THEN
      v_next := jsonb_build_object(
        'success', false, 'reason', 'rpc_exception', 'error', SQLERRM
      );
    END;

    -- Captain-Push: "Absage Ersatz"
    IF coalesce((v_next->>'success')::boolean, false) THEN
      INSERT INTO public.cs_events
        (team_id, match_id, event_type, title, body, payload,
         recipient_filter, created_by)
      VALUES (
        v_req.team_id,
        v_req.match_id,
        'sub_declined',
        'Absage Ersatz',
        coalesce(v_sub_name, '?') || ' kann nicht einspringen – '
          || coalesce(v_next->>'substitute_name', '?')
          || ' wurde angefragt',
        jsonb_build_object(
          'team_id',         v_req.team_id,
          'match_id',        v_req.match_id,
          'request_id',      p_request_id,
          'declined_by',     v_req.substitute_user_id,
          'declined_name',   coalesce(v_sub_name, '?'),
          'absent_user_id',  v_req.original_user_id,
          'absent_name',     coalesce(v_original_name, '?'),
          'next',            v_next
        ),
        'captain',
        auth.uid()
      );
    ELSE
      -- Kein weiterer Ersatz mehr verfügbar
      INSERT INTO public.cs_events
        (team_id, match_id, event_type, title, body, payload,
         recipient_filter, created_by)
      VALUES (
        v_req.team_id,
        v_req.match_id,
        'no_reserve_available',
        'Kein Ersatz mehr verfügbar',
        coalesce(v_sub_name, '?') || ' hat abgesagt – '
          || 'kein weiterer Ersatz für '
          || coalesce(v_original_name, '?'),
        jsonb_build_object(
          'team_id',         v_req.team_id,
          'match_id',        v_req.match_id,
          'request_id',      p_request_id,
          'declined_by',     v_req.substitute_user_id,
          'declined_name',   coalesce(v_sub_name, '?'),
          'absent_user_id',  v_req.original_user_id,
          'absent_name',     coalesce(v_original_name, '?'),
          'detail',          v_next
        ),
        'captain',
        auth.uid()
      );
    END IF;

    RETURN jsonb_build_object(
      'success', true,
      'action',  'declined',
      'next',    v_next
    );
  END IF;
END;
$$;
GRANT EXECUTE ON FUNCTION public.cs_respond_sub_request(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cs_respond_sub_request(uuid, text) TO service_role;


-- ═══════════════════════════════════════════════════════════════════
--  4. Diagnose
-- ═══════════════════════════════════════════════════════════════════
DO $$
DECLARE v_count int;
BEGIN
  RAISE NOTICE '═══════════════════════════════════════';
  RAISE NOTICE '  DIAGNOSE: Aufstellungslogik v5';
  RAISE NOTICE '═══════════════════════════════════════';

  SELECT count(*) INTO v_count FROM pg_trigger
   WHERE tgname = 'trg_auto_request_sub_on_absence'
     AND tgrelid = 'public.cs_match_availability'::regclass;
  IF v_count > 0 THEN RAISE NOTICE '✓ trg_auto_request_sub_on_absence aktiv';
  ELSE RAISE WARNING '✗ trg_auto_request_sub_on_absence FEHLT'; END IF;

  SELECT count(*) INTO v_count FROM pg_trigger
   WHERE tgname = 'trg_auto_promote_on_absence'
     AND tgrelid = 'public.cs_match_availability'::regclass;
  IF v_count = 0 THEN RAISE NOTICE '✓ trg_auto_promote_on_absence entfernt';
  ELSE RAISE WARNING '✗ trg_auto_promote_on_absence existiert noch'; END IF;

  SELECT count(*) INTO v_count FROM pg_proc
   WHERE proname = 'cs_create_sub_request';
  IF v_count > 0 THEN RAISE NOTICE '✓ cs_create_sub_request RPC';
  ELSE RAISE WARNING '✗ cs_create_sub_request fehlt'; END IF;

  SELECT count(*) INTO v_count FROM pg_proc
   WHERE proname = 'cs_respond_sub_request';
  IF v_count > 0 THEN RAISE NOTICE '✓ cs_respond_sub_request RPC';
  ELSE RAISE WARNING '✗ cs_respond_sub_request fehlt'; END IF;

  SELECT count(*) INTO v_count FROM pg_proc
   WHERE proname = 'fn_auto_request_sub_on_absence';
  IF v_count > 0 THEN RAISE NOTICE '✓ fn_auto_request_sub_on_absence';
  ELSE RAISE WARNING '✗ fn_auto_request_sub_on_absence fehlt'; END IF;

  RAISE NOTICE '═══════════════════════════════════════';
END $$;

NOTIFY pgrst, 'reload schema';
NOTIFY pgrst, 'reload config';

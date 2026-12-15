-- ╔══════════════════════════════════════════════════════════════════╗
-- ║  Fix: Captain receives lineup_published notification too       ║
-- ║  Currently created_by is excluded from ALL event types.        ║
-- ║  After this fix, lineup_published includes the creator.        ║
-- ║  Run in Supabase SQL Editor                                    ║
-- ╚══════════════════════════════════════════════════════════════════╝

CREATE OR REPLACE FUNCTION fn_cs_event_fanout()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user     record;
  v_prefs    record;
  v_status   text;
  v_filter   text;
  v_skip_creator boolean;
BEGIN
  BEGIN
    v_filter := coalesce(NEW.recipient_filter, 'team');

    -- For lineup_published: captain should ALSO get the notification
    v_skip_creator := NEW.event_type NOT IN ('lineup_published');

    FOR v_user IN
      SELECT DISTINCT x.user_id
      FROM (
        -- FILTER: lineup_starters
        SELECT ls.user_id
        FROM public.cs_match_lineup_slots ls
        WHERE v_filter = 'lineup_starters'
          AND NEW.match_id IS NOT NULL
          AND ls.match_id = NEW.match_id
          AND ls.slot_type = 'starter'
          AND ls.user_id IS NOT NULL

        UNION

        -- FILTER: team_no_reserves
        SELECT tm.user_id
        FROM public.cs_team_members tm
        WHERE v_filter = 'team_no_reserves'
          AND tm.team_id = NEW.team_id
          AND tm.user_id IS NOT NULL
          AND NOT EXISTS (
            SELECT 1 FROM public.cs_match_lineup_slots ls
            WHERE ls.match_id = NEW.match_id
              AND ls.user_id = tm.user_id
              AND ls.slot_type = 'reserve'
          )

        UNION

        -- FILTER: captain
        SELECT tm.user_id
        FROM public.cs_team_members tm
        WHERE v_filter = 'captain'
          AND tm.team_id = NEW.team_id
          AND tm.role = 'captain'
          AND tm.user_id IS NOT NULL

        UNION

        -- Captain fallback: team creator
        SELECT t.created_by
        FROM public.cs_teams t
        WHERE v_filter = 'captain'
          AND t.id = NEW.team_id
          AND t.created_by IS NOT NULL

        UNION

        -- FILTER: team (default)
        SELECT tm.user_id
        FROM public.cs_team_members tm
        WHERE v_filter = 'team'
          AND tm.team_id = NEW.team_id
          AND tm.user_id IS NOT NULL
      ) x
      WHERE (
        NEW.recipient_user_id IS NULL
        OR x.user_id = NEW.recipient_user_id
      )
      -- Skip creator for most events, but NOT for lineup_published
      AND (
        NOT v_skip_creator
        OR NEW.created_by IS NULL
        OR x.user_id <> NEW.created_by
      )
    LOOP
      -- Evaluate preferences: team-specific first, then global fallback
      BEGIN
        SELECT np.push_enabled, np.types_disabled
        INTO v_prefs
        FROM public.cs_notification_prefs np
        WHERE np.user_id = v_user.user_id
          AND np.team_id = NEW.team_id;

        IF NOT FOUND THEN
          SELECT np.push_enabled, np.types_disabled
          INTO v_prefs
          FROM public.cs_notification_prefs np
          WHERE np.user_id = v_user.user_id
            AND np.team_id IS NULL;
        END IF;
      EXCEPTION WHEN OTHERS THEN
        v_prefs := NULL;
      END;

      -- Determine status
      IF v_prefs IS NOT NULL
         AND (
           v_prefs.push_enabled = false
           OR NEW.event_type = ANY(v_prefs.types_disabled)
         )
      THEN
        v_status := 'skipped';
      ELSE
        v_status := 'pending';
      END IF;

      -- Insert delivery row
      INSERT INTO public.cs_event_deliveries
        (event_id, user_id, channel, status)
      VALUES
        (NEW.id, v_user.user_id, 'push', v_status)
      ON CONFLICT (event_id, user_id, channel) DO NOTHING;

    END LOOP;
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'fn_cs_event_fanout failed: % (SQLSTATE %)', SQLERRM, SQLSTATE;
  END;

  RETURN NEW;
END;
$$;

NOTIFY pgrst, 'reload schema';

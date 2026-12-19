-- LineUp (swisscourt) — courtswiss-only FK-Nachrüstung, additiv.
--
-- In kahdb fehlen im Schema `courtswiss` nahezu ALLE Foreign-Keys der
-- `cs_*`-Tabellen (empirisch geprüft: nur mein nachträglich gesetzter
-- `cs_matches.team_id → cs_teams(id)` existierte). Ohne FK scheitern
-- PostgREST-Embeds mit PGRST200 und die App zeigt „Verbindungsproblem".
--
-- Herkunft der ON DELETE-Regeln:
-- - sql/cs_events_patch.sql          → events/event_reads CASCADE
-- - sql/cs_dinner_rsvps_patch.sql    → dinner_rsvps CASCADE
-- - sql/cs_expenses_patch.sql        → expenses/shares CASCADE
-- - sql/cs_notifications_bridge_*    → notifications SET NULL
-- - sql/cs_push_pipeline_patch.sql   → event_deliveries CASCADE
-- - sql/cs_trigger_resilience_fix    → lineup_events CASCADE
-- - Rest (team_members/_players/_invites, _carpool_*, match_lineup*,
--   match_availability/_roster/_settings, notification_prefs,
--   team_member_counters, sub_requests.team_id) aus App-Code-
--   Semantik (ON DELETE CASCADE wenn Kind ohne Elternteil sinnlos).
-- - cs_match_lineup_slots.player_slot_id → cs_team_players(id) ON
--   DELETE SET NULL, damit das Löschen eines Spieler-Slots einen
--   Aufstellungs-Slot NICHT kollabieren lässt (App-Code kennt bereits
--   player_slot_id = NULL).
--
-- Jede FK wird nur gesetzt, wenn pre-check 0 Orphans ergab (siehe
-- Migrations-Protokoll).  Die 3 Fälle mit ursprünglich Orphan-Rows
-- (cs_sub_requests.match_id: 1 Row; cs_carpool_offers.match_id/team_id:
-- 4 Rows) sind inzwischen gelöst: Backup unter
-- ~/Backups/lineup-orphans-2026-12-19.json, Rows per exakter ID in einer
-- Transaktion gelöscht, Re-Check=0, danach FKs ergänzt. Jetzt alle drei
-- hier mit aufgenommen; der IF-NOT-EXISTS-Guard macht die Migration
-- auf jedem Projekt-Stand idempotent.
--
-- Nicht enthalten, weil projektübergreifend (auth-Schema, geteilt mit
-- Onewell u. a.): sämtliche `*_user_id`/`created_by`/`paid_by_user_id`/
-- `recipient_user_id`/`requested_user_id`/`substitute_user_id` → auth.users.
-- Bewusste Entscheidung vom 2026-12-19: KEINE FK-Verknüpfungen auf
-- auth.users anlegen. Konto-Löschungen in anderen Apps sollen nie in
-- courtswiss-Triggern landen oder blockieren. Verwaiste LineUp-Rows nach
-- fremder Kontolöschung sind akzeptiert; die Verknüpfung kommt ggf. mit
-- einem eigenen LineUp-Projekt.

begin;

do $$
declare
  stmts text[] := array[
    -- Priorität 1 (von App-Embeds direkt benötigt)
    'alter table courtswiss.cs_matches add constraint cs_matches_team_id_fkey foreign key (team_id) references courtswiss.cs_teams(id) on delete cascade',
    'alter table courtswiss.cs_carpool_passengers add constraint cs_carpool_passengers_offer_id_fkey foreign key (offer_id) references courtswiss.cs_carpool_offers(id) on delete cascade',
    'alter table courtswiss.cs_event_reads add constraint cs_event_reads_event_id_fkey foreign key (event_id) references courtswiss.cs_events(id) on delete cascade',
    'alter table courtswiss.cs_expense_shares add constraint cs_expense_shares_expense_id_fkey foreign key (expense_id) references courtswiss.cs_expenses(id) on delete cascade',

    -- Priorität 2 (aus sql/*.sql + App-Semantik)
    'alter table courtswiss.cs_events add constraint cs_events_team_id_fkey foreign key (team_id) references courtswiss.cs_teams(id) on delete cascade',
    'alter table courtswiss.cs_events add constraint cs_events_match_id_fkey foreign key (match_id) references courtswiss.cs_matches(id) on delete cascade',
    'alter table courtswiss.cs_event_deliveries add constraint cs_event_deliveries_event_id_fkey foreign key (event_id) references courtswiss.cs_events(id) on delete cascade',
    'alter table courtswiss.cs_dinner_rsvps add constraint cs_dinner_rsvps_match_id_fkey foreign key (match_id) references courtswiss.cs_matches(id) on delete cascade',
    'alter table courtswiss.cs_expenses add constraint cs_expenses_match_id_fkey foreign key (match_id) references courtswiss.cs_matches(id) on delete cascade',
    'alter table courtswiss.cs_expenses add constraint cs_expenses_team_id_fkey foreign key (team_id) references courtswiss.cs_teams(id) on delete cascade',
    'alter table courtswiss.cs_sub_requests add constraint cs_sub_requests_team_id_fkey foreign key (team_id) references courtswiss.cs_teams(id) on delete cascade',
    'alter table courtswiss.cs_sub_requests add constraint cs_sub_requests_match_id_fkey foreign key (match_id) references courtswiss.cs_matches(id) on delete cascade',
    'alter table courtswiss.cs_carpool_offers add constraint cs_carpool_offers_match_id_fkey foreign key (match_id) references courtswiss.cs_matches(id) on delete cascade',
    'alter table courtswiss.cs_carpool_offers add constraint cs_carpool_offers_team_id_fkey foreign key (team_id) references courtswiss.cs_teams(id) on delete cascade',
    'alter table courtswiss.cs_notifications add constraint cs_notifications_match_id_fkey foreign key (match_id) references courtswiss.cs_matches(id) on delete set null',
    'alter table courtswiss.cs_notifications add constraint cs_notifications_team_id_fkey foreign key (team_id) references courtswiss.cs_teams(id) on delete set null',
    'alter table courtswiss.cs_lineup_events add constraint cs_lineup_events_match_id_fkey foreign key (match_id) references courtswiss.cs_matches(id) on delete cascade',
    'alter table courtswiss.cs_lineup_events add constraint cs_lineup_events_team_id_fkey foreign key (team_id) references courtswiss.cs_teams(id) on delete cascade',
    'alter table courtswiss.cs_match_availability add constraint cs_match_availability_match_id_fkey foreign key (match_id) references courtswiss.cs_matches(id) on delete cascade',
    'alter table courtswiss.cs_match_lineup_slots add constraint cs_match_lineup_slots_match_id_fkey foreign key (match_id) references courtswiss.cs_matches(id) on delete cascade',
    'alter table courtswiss.cs_match_lineup_slots add constraint cs_match_lineup_slots_player_slot_id_fkey foreign key (player_slot_id) references courtswiss.cs_team_players(id) on delete set null',
    'alter table courtswiss.cs_match_lineups add constraint cs_match_lineups_match_id_fkey foreign key (match_id) references courtswiss.cs_matches(id) on delete cascade',
    'alter table courtswiss.cs_match_lineups add constraint cs_match_lineups_team_id_fkey foreign key (team_id) references courtswiss.cs_teams(id) on delete cascade',
    'alter table courtswiss.cs_match_roster add constraint cs_match_roster_match_id_fkey foreign key (match_id) references courtswiss.cs_matches(id) on delete cascade',
    'alter table courtswiss.cs_match_settings add constraint cs_match_settings_match_id_fkey foreign key (match_id) references courtswiss.cs_matches(id) on delete cascade',
    'alter table courtswiss.cs_team_members add constraint cs_team_members_team_id_fkey foreign key (team_id) references courtswiss.cs_teams(id) on delete cascade',
    'alter table courtswiss.cs_team_players add constraint cs_team_players_team_id_fkey foreign key (team_id) references courtswiss.cs_teams(id) on delete cascade',
    'alter table courtswiss.cs_team_invites add constraint cs_team_invites_team_id_fkey foreign key (team_id) references courtswiss.cs_teams(id) on delete cascade',
    'alter table courtswiss.cs_team_member_counters add constraint cs_team_member_counters_team_id_fkey foreign key (team_id) references courtswiss.cs_teams(id) on delete cascade',
    'alter table courtswiss.cs_notification_prefs add constraint cs_notification_prefs_team_id_fkey foreign key (team_id) references courtswiss.cs_teams(id) on delete cascade'
  ];
  s text;
  cname text;
begin
  foreach s in array stmts loop
    cname := split_part(split_part(s, 'add constraint ', 2), ' foreign key', 1);
    if not exists (
      select 1 from pg_constraint where conname = cname and contype = 'f'
    ) then
      begin
        execute s;
      exception when duplicate_object then null;
      end;
    end if;
  end loop;
end $$;

-- Verifikation
select conrelid::regclass::text as tbl, conname, pg_get_constraintdef(oid) as def
from pg_constraint
where contype = 'f'
  and connamespace = 'courtswiss'::regnamespace
  and conname like 'cs_%'
order by tbl, conname;

commit;

-- PostgREST-Schema-Cache neu laden, damit die neuen FKs sofort im
-- Embed-Resolver sichtbar sind.
notify pgrst, 'reload schema';

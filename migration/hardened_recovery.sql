-- ============================================================================
-- TARGET-ONLY hardened anonymous-account recovery.
-- Replaces the vulnerable courtswiss.migrate_anon_user_data (which was
-- EXECUTE-able by PUBLIC and verified only the new id). Apply this in the
-- dedicated LineUp target project AFTER the schema build. DO NOT run in kahdb.
--
-- Authorization model (a name alone never authorizes a claim):
--   * EXECUTE granted to service_role ONLY (invoked from a trusted server
--     context / edge function after an in-app captain approval).
--   * Verifies BOTH identities: p_old_uid must be anonymous; p_approver must
--     be a captain of a team that p_old_uid actually belongs to.
--   * Every run is written to an append-only audit table.
-- ============================================================================

create table if not exists courtswiss.anon_relink_audit (
  id           bigint generated always as identity primary key,
  old_uid      uuid not null,
  new_uid      uuid not null,
  approver_uid uuid not null,
  team_id      uuid,
  rows_moved   jsonb,
  created_at   timestamptz not null default now()
);
alter table courtswiss.anon_relink_audit enable row level security;
-- no policies → only SECURITY DEFINER / service_role can read/write it

create or replace function courtswiss.admin_relink_anon(
  p_old_uid uuid, p_new_uid uuid, p_approver uuid
) returns jsonb
language plpgsql
security definer
set search_path = courtswiss, auth, public
as $$
declare v_team uuid; v_moved jsonb := '{}'::jsonb; v_n int;
begin
  if p_old_uid = p_new_uid then
    return jsonb_build_object('relinked', false, 'reason', 'same user');
  end if;

  -- old identity must be anonymous (never fold a real account)
  if not exists (select 1 from auth.users
                 where id = p_old_uid and (is_anonymous = true or email is null)) then
    raise exception 'p_old_uid is not anonymous — refusing';
  end if;
  -- new identity must be a real (non-anonymous) account
  if exists (select 1 from auth.users
             where id = p_new_uid and coalesce(is_anonymous,false) = true) then
    raise exception 'p_new_uid is still anonymous — refusing';
  end if;

  -- approver must be a CAPTAIN of a team the old (anon) user belongs to
  select m_old.team_id into v_team
  from cs_team_members m_old
  join cs_team_members m_cap
    on m_cap.team_id = m_old.team_id
   and m_cap.user_id = p_approver
   and m_cap.role = 'captain'
  where m_old.user_id = p_old_uid
  limit 1;
  if v_team is null then
    raise exception 'approver % is not a captain of any team of the anon user', p_approver;
  end if;

  -- reassign LineUp data old → new (dedup on conflict), same coverage as before
  if exists (select 1 from cs_app_profiles where user_id = p_new_uid)
    then delete from cs_app_profiles where user_id = p_old_uid;
    else update cs_app_profiles set user_id = p_new_uid where user_id = p_old_uid; end if;
  delete from cs_team_members where user_id = p_old_uid
    and team_id in (select team_id from cs_team_members where user_id = p_new_uid);
  update cs_team_members    set user_id    = p_new_uid where user_id    = p_old_uid;
  update cs_team_players    set claimed_by = p_new_uid where claimed_by = p_old_uid;
  update cs_teams           set created_by = p_new_uid where created_by = p_old_uid;
  update cs_matches         set created_by = p_new_uid where created_by = p_old_uid;
  delete from cs_match_availability where user_id = p_old_uid
    and match_id in (select match_id from cs_match_availability where user_id = p_new_uid);
  update cs_match_availability set user_id = p_new_uid where user_id = p_old_uid;
  delete from cs_match_roster where user_id = p_old_uid
    and match_id in (select match_id from cs_match_roster where user_id = p_new_uid);
  update cs_match_roster    set user_id = p_new_uid where user_id = p_old_uid;
  update cs_match_lineup_slots set user_id = p_new_uid where user_id = p_old_uid;
  delete from cs_dinner_rsvps where user_id = p_old_uid
    and match_id in (select match_id from cs_dinner_rsvps where user_id = p_new_uid);
  update cs_dinner_rsvps    set user_id = p_new_uid where user_id = p_old_uid;
  update cs_carpool_offers  set driver_user_id = p_new_uid where driver_user_id = p_old_uid;
  delete from cs_event_reads where user_id = p_old_uid
    and event_id in (select event_id from cs_event_reads where user_id = p_new_uid);
  update cs_event_reads     set user_id = p_new_uid where user_id = p_old_uid;
  update cs_notifications   set recipient_user_id = p_new_uid where recipient_user_id = p_old_uid;
  delete from cs_device_tokens where user_id = p_old_uid
    and token in (select token from cs_device_tokens where user_id = p_new_uid);
  update cs_device_tokens   set user_id = p_new_uid where user_id = p_old_uid;
  delete from cs_notification_prefs where user_id = p_old_uid
    and team_id in (select team_id from cs_notification_prefs where user_id = p_new_uid);
  update cs_notification_prefs set user_id = p_new_uid where user_id = p_old_uid;

  insert into courtswiss.anon_relink_audit(old_uid,new_uid,approver_uid,team_id,rows_moved)
  values (p_old_uid, p_new_uid, p_approver, v_team, jsonb_build_object('relinked', true));
  return jsonb_build_object('relinked', true, 'team_id', v_team);
end;
$$;

-- Clients must NOT have this. Server/admin only.
revoke all on function courtswiss.admin_relink_anon(uuid,uuid,uuid) from public, anon, authenticated;
grant execute on function courtswiss.admin_relink_anon(uuid,uuid,uuid) to service_role;

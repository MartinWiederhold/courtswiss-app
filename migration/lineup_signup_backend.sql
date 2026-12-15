-- ============================================================================
-- OPTIONAL additive DB layer for the lineup-signup edge function.
--
-- The edge function already rate-limits in-memory (per instance), which covers
-- the realistic signup volume. Applying this file replaces the in-memory limit
-- with a durable per-email AND per-IP window that survives function restarts.
--
-- Rules (identical to cs_pw_reset_allow, minus the registered-account gate):
--   * per email:  3 signups / 15 minutes
--   * per IP:    20 signups / 15 minutes
-- EXECUTE is granted to service_role ONLY. No writes from app code.
--
-- This script is ADDITIVE and ONLY touches schema `courtswiss`. Run from the
-- Supabase SQL editor (or Management API) in a BEGIN/COMMIT transaction.
-- ============================================================================

begin;

create table if not exists courtswiss.cs_signup_throttle (
  ident        text primary key,          -- 'e:'||email  or  'i:'||ip
  window_start timestamptz not null default now(),
  cnt          int not null default 0
);
alter table courtswiss.cs_signup_throttle enable row level security;  -- no policies: definer/service only

create or replace function courtswiss.cs_signup_allow(p_email text, p_ip text)
returns boolean
language plpgsql
security definer
set search_path = courtswiss, public
as $$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_ip    text := coalesce(nullif(trim(p_ip), ''), 'unknown');
  v_win   interval := interval '15 minutes';
  v_email_limit int := 3;
  v_ip_limit    int := 20;
  v_ec int; v_ic int;
begin
  perform 1;
  delete from courtswiss.cs_signup_throttle where window_start < now() - interval '1 day';

  insert into courtswiss.cs_signup_throttle(ident, window_start, cnt)
    values ('i:' || v_ip, now(), 1)
  on conflict (ident) do update set
    cnt = case when courtswiss.cs_signup_throttle.window_start < now() - v_win then 1
               else courtswiss.cs_signup_throttle.cnt + 1 end,
    window_start = case when courtswiss.cs_signup_throttle.window_start < now() - v_win then now()
                        else courtswiss.cs_signup_throttle.window_start end
  returning cnt into v_ic;

  if v_ic > v_ip_limit then
    return false;
  end if;

  insert into courtswiss.cs_signup_throttle(ident, window_start, cnt)
    values ('e:' || v_email, now(), 1)
  on conflict (ident) do update set
    cnt = case when courtswiss.cs_signup_throttle.window_start < now() - v_win then 1
               else courtswiss.cs_signup_throttle.cnt + 1 end,
    window_start = case when courtswiss.cs_signup_throttle.window_start < now() - v_win then now()
                        else courtswiss.cs_signup_throttle.window_start end
  returning cnt into v_ec;

  return v_ec <= v_email_limit;
end;
$$;

revoke all on function courtswiss.cs_signup_allow(text, text) from public, anon, authenticated;
grant execute on function courtswiss.cs_signup_allow(text, text) to service_role;

commit;

-- ============================================================================
-- Backend for the LineUp-specific password-reset edge function (in kahdb).
-- ADDITIVE only (new table + function in schema courtswiss). Does NOT touch
-- other apps, global auth mail, Site URL, or migrate_anon_user_data.
--
-- Enforces, server-side:
--   * only REGISTERED LineUp accounts (present in courtswiss.cs_app_profiles)
--   * rate limit per email address AND per client IP (fixed window)
-- The edge function calls cs_pw_reset_allow() and returns the SAME public
-- response regardless of the outcome (no account-existence disclosure).
-- EXECUTE is granted to service_role ONLY.
-- ============================================================================

create table if not exists courtswiss.cs_pw_reset_throttle (
  ident        text primary key,          -- 'e:'||email  or  'i:'||ip
  window_start timestamptz not null default now(),
  cnt          int not null default 0
);
alter table courtswiss.cs_pw_reset_throttle enable row level security;  -- no policies: definer/service only

create or replace function courtswiss.cs_pw_reset_allow(p_email text, p_ip text)
returns boolean
language plpgsql
security definer
set search_path = courtswiss, public
as $$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_ip    text := coalesce(nullif(trim(p_ip), ''), 'unknown');
  v_win   interval := interval '15 minutes';
  v_email_limit int := 3;     -- per address / window
  v_ip_limit    int := 20;    -- per client IP / window
  v_ec int; v_ic int;
  v_registered boolean;
begin
  perform 1; -- (no-op to keep plpgsql happy on some linters)
  delete from courtswiss.cs_pw_reset_throttle where window_start < now() - interval '1 day';

  v_registered := exists (select 1 from courtswiss.cs_app_profiles where lower(email) = v_email);

  -- Always throttle the IP (also for unknown accounts → blocks enumeration).
  insert into courtswiss.cs_pw_reset_throttle(ident, window_start, cnt)
    values ('i:' || v_ip, now(), 1)
  on conflict (ident) do update set
    cnt = case when courtswiss.cs_pw_reset_throttle.window_start < now() - v_win then 1
               else courtswiss.cs_pw_reset_throttle.cnt + 1 end,
    window_start = case when courtswiss.cs_pw_reset_throttle.window_start < now() - v_win then now()
                        else courtswiss.cs_pw_reset_throttle.window_start end
  returning cnt into v_ic;

  if not v_registered then
    return false;                              -- unknown/non-LineUp account
  end if;
  if v_ic > v_ip_limit then
    return false;                              -- client over limit
  end if;

  insert into courtswiss.cs_pw_reset_throttle(ident, window_start, cnt)
    values ('e:' || v_email, now(), 1)
  on conflict (ident) do update set
    cnt = case when courtswiss.cs_pw_reset_throttle.window_start < now() - v_win then 1
               else courtswiss.cs_pw_reset_throttle.cnt + 1 end,
    window_start = case when courtswiss.cs_pw_reset_throttle.window_start < now() - v_win then now()
                        else courtswiss.cs_pw_reset_throttle.window_start end
  returning cnt into v_ec;

  return v_ec <= v_email_limit;
end;
$$;

revoke all on function courtswiss.cs_pw_reset_allow(text, text) from public, anon, authenticated;
grant execute on function courtswiss.cs_pw_reset_allow(text, text) to service_role;

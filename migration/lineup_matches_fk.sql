-- LineUp (swisscourt) — courtswiss-only, additive.
-- Behebt das "Verbindungsproblem" im Spiele-Tab in TestFlight 1.5.3(6):
-- PostgREST meldete PGRST200 ("Could not find a relationship between
-- 'cs_matches' and 'cs_teams'"), weil courtswiss.cs_matches zwar eine
-- team_id-Spalte vom gleichen uuid-Typ hat wie courtswiss.cs_teams.id,
-- aber KEINE Foreign-Key-Constraint. Dadurch konnte das App-Embed
-- `cs_matches.select('*, cs_teams!inner(name)')` nicht aufgelöst werden
-- und MatchService.listAllMyMatches warf PostgrestException → UI-Fehler.
--
-- Pre-Check: ein SELECT auf courtswiss.cs_matches LEFT JOIN cs_teams
-- auf team_id ergab 0 Orphans — die FK kann verlustfrei angelegt werden.
-- ON DELETE CASCADE spiegelt das App-Verhalten: Team weg → Spiele weg.

begin;

do $$
begin
  if not exists (
    select 1 from information_schema.table_constraints
    where table_schema = 'courtswiss'
      and table_name   = 'cs_matches'
      and constraint_name = 'cs_matches_team_id_fkey'
  ) then
    execute 'alter table courtswiss.cs_matches
             add constraint cs_matches_team_id_fkey
             foreign key (team_id)
             references courtswiss.cs_teams(id)
             on delete cascade';
  end if;
end $$;

-- Verifikation (sollte genau 1 Row liefern)
select conname, pg_get_constraintdef(oid) as def
from pg_constraint
where conrelid = 'courtswiss.cs_matches'::regclass
  and contype = 'f';

commit;

-- PostgREST-Schema-Cache neu laden, sonst greift der FK erst nach dem
-- nächsten reconnect.
notify pgrst, 'reload schema';

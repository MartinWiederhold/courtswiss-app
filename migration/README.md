# LineUp migration — preflight & scripts

Read-only preparation to move LineUp (`courtswiss.cs_*` + its 103 auth accounts)
out of the shared **kahdb** project into a dedicated project. **Nothing here
changes kahdb, creates a project, imports data, or publishes.**

## Files
| File | Purpose | Needs |
|---|---|---|
| `ddl_inventory.sql` | SELECT-only live inventory (types, grants, policies, triggers, functions, sequences, external deps, `migrate_anon_user_data` def+ACL) | SQL editor **or** psql |
| `preflight.sh` | runs the inventory + a `pg_dump` schema export + aggregate auth check | DB connection |
| `setup_readonly_role.sql` / `teardown_readonly_role.sql` | optional least-privilege read role (tested) | SQL editor |
| `lib_conn.sh` | keeps the DB URI out of argv (PG* env + protected `.pgpass`) | — |
| `migrate.sh` | TARGET build + id-preserving import (guarded; never writes source) | later, approved |
| `reconcile.sh` | source↔target diff by PK+hash (insert/update/delete) | later |

## DDL export: two different artifacts — don't conflate them
1. **Live inventory** (`ddl_inventory.sql`, runnable in the SQL editor): object
   definitions and dependency/grant/type/sequence lists. Great for review and
   for building the target set — but it is **assembled by hand and NOT a
   guaranteed-restorable dump**.
2. **Restorable schema dump** (`pg_dump`): the authoritative, reproducible
   artifact that recreates the schema deterministically. **Requires a database
   connection** — the SQL editor cannot produce it (no shell/`pg_dump`).

### Reproducible restorable export (run once, read-only)
```
# full courtswiss schema (truth reference; includes other apps — used only as reference)
pg_dump "$KAHDB_URL" --schema-only --no-owner --schema=courtswiss > courtswiss_full_schema.sql
# LineUp tables (+ their indexes/constraints/RLS/triggers)
pg_dump "$KAHDB_URL" --schema-only --no-owner -t 'courtswiss.cs_*' > cs_tables.sql
```
`-t 'courtswiss.cs_*'` MISSES, so add from the inventory: **schema-level
functions** (#7), **custom types/enums** (#2), **GRANTs** to anon/authenticated/
service_role (#8), **extensions** (#11), and any **dependency outside
courtswiss** (#7 rows whose schema ≠ courtswiss — e.g. `auth.uid()` used by RLS,
`gen_random_uuid()`/pgcrypto in `extensions`). The target build =
`cs_tables.sql` + these pieces.
(Alternative producing the same artifact: `supabase link` + `supabase db dump
--schema courtswiss -f cs_schema.sql`.)

### Validation loop (no target project needed)
Restore the assembled DDL into a throwaway local Postgres (the same isolated-
cluster method already used to verify the read role) and confirm it builds
clean **before** any target is created.

## Remaining access need (the one open item)
A **one-time read DB connection** to kahdb, as EITHER:
- the connection URI at `~/.config/lineup-migration/kahdb_ro.url` (the temp read
  role, or existing DB creds) → then `preflight.sh` produces everything, or
- someone runs the two `pg_dump` commands + `ddl_inventory.sql` via a session
  with DB access and hands over the output files.

The SQL editor session (used so far) covers the **inventory** but cannot emit a
`pg_dump` artifact.

## `migrate_anon_user_data` — authorization finding (carry into target carefully)
Installed: `SECURITY DEFINER`, and **both `anon` and `authenticated` effectively
have EXECUTE**. Its internal checks are `auth.uid() = p_new_uid` and "old is
anonymous" — it does **not** verify the caller is entitled to `p_old_uid`.
Effect: any (even anonymous) caller can fold **another anonymous** account's
data into their own id. Safe only in the original same-device flow.

**Target project (not kahdb):** do **NOT** copy the `anon`/`authenticated`
EXECUTE grant. Ship a hardened recovery path: an admin/service-only RPC
(`admin_relink_anon`) gated by a captain-approved claim + an audit record;
automatic linking stays limited to the same-device anonymous→registered case.
Any change to the function in kahdb needs separate approval (not planned).

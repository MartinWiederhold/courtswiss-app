-- ============================================================================
-- LineUp DDL INVENTORY (READ-ONLY, SELECT-only) — run in the kahdb SQL editor.
-- This is the "live inventory" cross-check. It is NOT a restorable dump
-- (see migration/README: a restorable artifact needs pg_dump / a DB connection).
-- It surfaces the pieces a table-scoped dump misses: external dependencies,
-- custom types, grants, full policy/trigger/function bodies, sequences, and the
-- installed migrate_anon_user_data definition + privileges.
-- Emits DDL/structure only — no table DATA, no auth rows, no PII.
-- ============================================================================

-- 1) cs_ tables + columns + types + defaults (spot extension-backed defaults
--    like gen_random_uuid(); custom/enum types show as USER-DEFINED).
SELECT '1_columns' AS section, table_name, column_name, data_type, udt_schema||'.'||udt_name AS udt, is_nullable, column_default
FROM information_schema.columns
WHERE table_schema='courtswiss' AND table_name LIKE 'cs\_%'
ORDER BY table_name, ordinal_position;

-- 2) custom TYPES / DOMAINS / ENUMS used by cs_ columns (must be created in target first)
SELECT '2_types' AS section, t.typname, t.typtype,
       CASE WHEN t.typtype='e' THEN (SELECT string_agg(e.enumlabel,',' ORDER BY e.enumsortorder)
                                     FROM pg_enum e WHERE e.enumtypid=t.oid) END AS enum_values
FROM pg_attribute a
JOIN pg_class c ON c.oid=a.attrelid
JOIN pg_namespace n ON n.oid=c.relnamespace
JOIN pg_type t ON t.oid=a.atttypid
JOIN pg_namespace tn ON tn.oid=t.typnamespace
WHERE n.nspname='courtswiss' AND c.relname LIKE 'cs\_%'
  AND t.typtype IN ('e','d','c') AND tn.nspname <> 'pg_catalog'
GROUP BY t.typname,t.typtype,t.oid;

-- 3) PRIMARY KEYS / UNIQUE / CHECK constraints (full DDL)
SELECT '3_constraints' AS section, conrelid::regclass::text AS tbl, conname,
       pg_get_constraintdef(oid) AS def
FROM pg_constraint
WHERE connamespace='courtswiss'::regnamespace AND conrelid::regclass::text LIKE 'courtswiss.cs\_%'
ORDER BY 2,3;

-- 4) INDEXES (full DDL)
SELECT '4_indexes' AS section, tablename, indexname, indexdef
FROM pg_indexes WHERE schemaname='courtswiss' AND tablename LIKE 'cs\_%' ORDER BY 2,3;

-- 5) RLS policies (full USING / WITH CHECK) — expect 38
SELECT '5_policies' AS section, tablename, policyname, cmd, roles::text,
       pg_get_expr(pol.polqual, pol.polrelid)      AS using_expr,
       pg_get_expr(pol.polwithcheck, pol.polrelid) AS check_expr
FROM pg_policies p
JOIN pg_policy pol ON pol.polname=p.policyname
JOIN pg_class c ON c.oid=pol.polrelid AND c.relname=p.tablename
WHERE p.schemaname='courtswiss' AND p.tablename LIKE 'cs\_%'
ORDER BY 2,3;

-- 6) TRIGGERS on cs_ tables (full DDL) + the function each calls (+ its schema)
SELECT '6_triggers' AS section, c.relname AS tbl, t.tgname,
       pg_get_triggerdef(t.oid) AS def,
       fn.nspname||'.'||p.proname AS trigger_fn
FROM pg_trigger t
JOIN pg_class c ON c.oid=t.tgrelid
JOIN pg_namespace n ON n.oid=c.relnamespace
JOIN pg_proc p ON p.oid=t.tgfoid
JOIN pg_namespace fn ON fn.oid=p.pronamespace
WHERE n.nspname='courtswiss' AND c.relname LIKE 'cs\_%' AND NOT t.tgisinternal
ORDER BY 1,2;

-- 7) FUNCTIONS: cs_* plus any trigger function used by cs_ tables (full DDL).
--    Watch 'schema' — anything NOT in courtswiss is an EXTERNAL dependency.
SELECT '7_functions' AS section, n.nspname AS schema, p.proname, p.prosecdef AS security_definer,
       pg_get_functiondef(p.oid) AS def
FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE (n.nspname='courtswiss' AND p.proname LIKE 'cs\_%')
   OR p.oid IN (SELECT tgfoid FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid
                JOIN pg_namespace nn ON nn.oid=c.relnamespace
                WHERE nn.nspname='courtswiss' AND c.relname LIKE 'cs\_%' AND NOT t.tgisinternal)
ORDER BY 1,2;

-- 8) GRANTS on cs_ tables (needed so RLS/roles work identically in target)
SELECT '8_grants' AS section, table_name, grantee, privilege_type
FROM information_schema.role_table_grants
WHERE table_schema='courtswiss' AND table_name LIKE 'cs\_%'
  AND grantee IN ('anon','authenticated','service_role')
ORDER BY 2,3,4;

-- 9) SEQUENCES owned by cs_ tables (for setval after import)
SELECT '9_sequences' AS section, s.relname AS seq, t.relname AS owned_by_table
FROM pg_class s JOIN pg_depend d ON d.objid=s.oid
JOIN pg_class t ON t.oid=d.refobjid JOIN pg_namespace n ON n.oid=t.relnamespace
WHERE s.relkind='S' AND n.nspname='courtswiss' AND t.relname LIKE 'cs\_%';

-- 10) migrate_anon_user_data: installed definition + EXECUTE privileges (AUDIT)
SELECT '10_anon_rpc_acl' AS section,
       p.oid::regprocedure::text AS signature, p.prosecdef AS security_definer,
       coalesce(array_to_string(p.proacl,','),'(default: PUBLIC)') AS acl
FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE p.proname='migrate_anon_user_data';

SELECT '10_anon_rpc_def' AS section, pg_get_functiondef(p.oid) AS def
FROM pg_proc p WHERE p.proname='migrate_anon_user_data';

-- 11) extensions installed (target must enable the same ones cs_ depends on)
SELECT '11_extensions' AS section, extname, extnamespace::regnamespace::text AS schema FROM pg_extension ORDER BY 1;

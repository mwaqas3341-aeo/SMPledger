# WhatsApp consumption intake v2 (30 Nov 2026) - deployment notes

Applied live in four Supabase migrations:
1. `wa_collect_parse_v2_pure_functions` / `..._fix_array_append` - `fn_wa_collect_norm`, `fn_wa_collect_parse` (read-only; also `wa_collect_settings.parse_dictionary` jsonb for extra product spellings).
2. `wa_collect_intake_v2_wire_parser` - original ingest kept as `fn_wa_collect_ingest_v1`; patched copy is `fn_wa_collect_ingest_core`; `fn_wa_collect_ingest` is now a thin wrapper (same name, signature, permissions) that calls the core and stores normalised text / mistakes / corrections on the `wa_collect_issues` audit row.
3. `wa_collect_parse_audit_view` - admin view `v_wa_collect_parse_audit`.

Rules: format is relaxed, data is not. EMIS stays a string exactly as typed; only exact 8-digit matches are processed; any other length is returned to the sender; no "Did you mean" suggestion any more; decimals / count mismatches are refused with the reason; replies show nothing was saved.

Validation chain (jurisdiction, date, product, consumption day, locks, duplicates/corrections) is unchanged.

## Rollback (instant, no data change)
```sql
create or replace function public.fn_wa_collect_ingest(p_group_jid text, p_sender text, p_msg_id text, p_text text, p_quoted text default null)
returns text language sql security definer set search_path to 'public','pg_temp'
as $$ select public.fn_wa_collect_ingest_v1(p_group_jid, p_sender, p_msg_id, p_text, p_quoted) $$;
```

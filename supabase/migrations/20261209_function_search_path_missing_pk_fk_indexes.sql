-- Applied live 2026-12-09 (advisors): pinned search_path, PK on three_way_decision_rows, indexes on unindexed foreign keys.
do $$
declare r record;
begin
  for r in select p.proname, pg_get_function_identity_arguments(p.oid) args from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.proname in ('fn_consumption_issue_remark','fn_missing_consumption','fn_default_invoice_item_unit','trg_schools_frozen','fn_wa_collect_norm','fn_missing_consumption_period_core','fn_missing_consumption_period','fn_wa_collect_digits')
  loop execute format('alter function public.%I(%s) set search_path = public, extensions, pg_temp', r.proname, r.args); end loop;
end $$;
do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema='public' and table_name='three_way_decision_rows' and column_name='id')
     and not exists (select 1 from pg_constraint where conrelid='public.three_way_decision_rows'::regclass and contype='p') then
    alter table public.three_way_decision_rows add column id bigint generated always as identity primary key;
  end if;
end $$;
do $$
declare r record; idx text;
begin
  for r in select c.conrelid, c.conkey, cl.relname tbl from pg_constraint c join pg_class cl on cl.oid=c.conrelid join pg_namespace n on n.oid=cl.relnamespace
    where c.contype='f' and n.nspname='public' and cl.relkind='r'
      and not exists (select 1 from pg_index i where i.indrelid=c.conrelid and i.indisvalid and (i.indkey::int2[])[0:array_length(c.conkey,1)-1] = c.conkey)
  loop
    idx := left('idx_fk_' || r.tbl || '_' || (select string_agg(a.attname,'_' order by k.ord) from unnest(r.conkey) with ordinality k(attnum,ord) join pg_attribute a on a.attrelid=r.conrelid and a.attnum=k.attnum), 63);
    execute format('create index if not exists %I on public.%I (%s)', idx, r.tbl,
      (select string_agg(quote_ident(a.attname), ', ' order by k.ord) from unnest(r.conkey) with ordinality k(attnum,ord) join pg_attribute a on a.attrelid=r.conrelid and a.attnum=k.attnum));
  end loop;
end $$;

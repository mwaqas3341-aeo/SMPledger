-- Applied live 2026-12-09 (performance advisor: multiple permissive policies). Same access rules, one policy per action.
do $$
declare
  pair record;
  a_qual text; a_chk text; s_qual text;
begin
  for pair in
    select * from (values
      ('aeo_markaz_receipts','aeo_receipts_admin_all','aeo_receipts_select'),
      ('company_invoice_items','invoice_items_admin_all','invoice_items_select'),
      ('company_invoices','company_invoices_admin_all','company_invoices_select'),
      ('consumption','consumption_admin_all','consumption_select'),
      ('inventory_adjustments','adjustments_admin_all','adjustments_select_scoped'),
      ('inventory_loan_returns','loan_returns_admin_all','loan_returns_select'),
      ('inventory_loans','loans_admin_all','loans_select'),
      ('inventory_transactions','ledger_admin_all','ledger_select'),
      ('markaz','markaz_write','markaz_select'),
      ('products','products_write','products_select'),
      ('schedule_exceptions','schedule_exceptions_admin_write','schedule_exceptions_select'),
      ('school_receipts','school_receipts_admin_all','school_receipts_select'),
      ('school_transfers','transfers_admin_all','transfers_select'),
      ('schools','schools_write','schools_select')
    ) v(t, a, s)
  loop
    select qual, with_check into a_qual, a_chk from pg_policies where schemaname='public' and tablename=pair.t and policyname=pair.a and cmd='ALL';
    select qual into s_qual from pg_policies where schemaname='public' and tablename=pair.t and policyname=pair.s and cmd='SELECT';
    if a_qual is null or s_qual is null then raise notice 'skipping %', pair.t; continue; end if;
    execute format('alter policy %I on public.%I using ((%s) or (%s))', pair.s, pair.t, a_qual, s_qual);
    execute format('drop policy %I on public.%I', pair.a, pair.t);
    execute format('create policy %I on public.%I for insert with check (%s)', pair.a || '_ins', pair.t, coalesce(a_chk, a_qual));
    execute format('create policy %I on public.%I for update using (%s) with check (%s)', pair.a || '_upd', pair.t, a_qual, coalesce(a_chk, a_qual));
    execute format('create policy %I on public.%I for delete using (%s)', pair.a || '_del', pair.t, a_qual);
  end loop;
end $$;
drop policy profiles_admin_all on public.profiles;
create policy profiles_admin_all_ins on public.profiles for insert with check (fn_is_admin());
create policy profiles_admin_all_del on public.profiles for delete using (fn_is_admin());
drop policy wa_collect_admin_insert_members on public.wa_collect_members;
drop policy wa_collect_admin_select_members on public.wa_collect_members;
drop policy wa_collect_admin_update_members on public.wa_collect_members;

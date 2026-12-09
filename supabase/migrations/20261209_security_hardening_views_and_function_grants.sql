-- Applied live 2026-12-09 (security advisor findings).
alter view public.v_three_way_base set (security_invoker = true);
alter view public.v_three_way_engine set (security_invoker = true);
revoke all on public.v_three_way_base from anon, public;
revoke all on public.v_three_way_engine from anon, public;

-- SECURITY DEFINER functions: no anonymous / PUBLIC execute (except the login-screen summary and the 4 RLS helper functions);
-- trigger functions are not callable through the API at all.
do $$
declare r record;
begin
  for r in
    select p.oid, p.proname, pg_get_function_identity_arguments(p.oid) args, p.prorettype::regtype::text ret
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prosecdef
      and has_function_privilege('anon', p.oid, 'execute')
      and p.proname not in ('fn_public_district_summary','fn_current_extra_markaz','fn_current_tehsil','fn_current_wing_scope','fn_is_admin_or_tr')
  loop
    execute format('revoke execute on function public.%I(%s) from public, anon', r.proname, r.args);
    if r.ret = 'trigger' then
      execute format('revoke execute on function public.%I(%s) from authenticated', r.proname, r.args);
    else
      execute format('grant execute on function public.%I(%s) to authenticated, service_role', r.proname, r.args);
    end if;
  end loop;
end $$;

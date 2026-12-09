-- Applied live 2026-12-09.
-- 1) Inventory-position list order: markaz, then EMIS code (ascending).
do $$
declare d text;
begin
  d := pg_get_functiondef('public.fn_wa_inv_build(text,date)'::regprocedure);
  if position('over (order by markaz, school_name, emis_code) rn' in d) = 0 then raise exception 'ordering clause not found'; end if;
  execute replace(d, 'over (order by markaz, school_name, emis_code) rn', 'over (order by markaz, emis_code) rn');
end $$;
-- 2) fn_wa_inv_claim_next now rebuilds the report from live data at send time (falls back to the stored copy on error).
--    See the live function definition; it calls fn_wa_inv_build(q.group_jid, q.report_date) and updates wa_inv_jobs before returning.

create or replace function public.fn_wa_inv_claim_next()
returns table(j_id uuid, j_jid text, j_text text, j_file_name text, j_columns jsonb, j_rows jsonb, j_min_gap integer, j_max_gap integer)
language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare ws public.wa_settings; v_today date := (now() at time zone 'Asia/Karachi')::date; q public.wa_inv_jobs; b record; v_fresh boolean := false;
begin
  perform pg_advisory_xact_lock(hashtext('wa_inv_claim'));
  select * into ws from public.wa_settings where id;
  if not found or not ws.enabled or ws.emergency_stop or ws.dry_run then return; end if;
  update public.wa_inv_jobs set status = 'failed', last_error = 'Worker interrupted mid-send; not retried' where status = 'processing' and claimed_at < now() - interval '15 minutes';
  update public.wa_inv_jobs set status = 'cancelled', last_error = 'Expired: not sent on the day it was created' where status = 'queued' and (created_at at time zone 'Asia/Karachi')::date < v_today;
  select * into q from public.wa_inv_jobs where status = 'queued' order by created_at limit 1 for update skip locked;
  if not found then return; end if;
  if public.fn_wa_collect_budget_left() < 1 then return; end if;
  begin
    select * into b from public.fn_wa_inv_build(q.group_jid, q.report_date);
    if b.total_schools is not null and b.total_schools > 0 then
      update public.wa_inv_jobs set message_text = b.message_text, file_name = b.file_name, columns = b.columns, rows = b.rows,
             total_schools = b.total_schools, low_milk = b.low_milk, low_biscuit = b.low_biscuit, enrol_note = b.enrol_note where id = q.id;
      q.message_text := b.message_text; q.file_name := b.file_name; q.columns := b.columns; q.rows := b.rows; v_fresh := true;
    end if;
  exception when others then
    insert into public.wa_logs(event, error_message) values ('inv_refresh_error', left('inventory ' || q.group_jid || ': ' || sqlerrm, 500));
  end;
  update public.wa_inv_jobs set status = 'processing', attempt_count = attempt_count + 1, claimed_at = now() where id = q.id;
  insert into public.wa_logs(event, dry_run, error_message) values ('claim', false, 'inventory_file|' || q.group_jid || case when v_fresh then '|fresh' else '|stored' end);
  return query select q.id, q.group_jid, q.message_text, q.file_name, q.columns, q.rows, ws.min_gap_seconds, ws.max_gap_seconds;
end $f$;
revoke all on function public.fn_wa_inv_claim_next() from public, anon, authenticated;
grant execute on function public.fn_wa_inv_claim_next() to service_role;

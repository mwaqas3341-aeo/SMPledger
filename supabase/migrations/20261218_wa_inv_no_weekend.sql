-- The automatic "inventory position" Excel report is not sent on Saturdays and Sundays (Pakistan time).
-- Only the automatic enqueue is gated; an admin can still send one by hand (fn_wa_inv_queue_now).
create or replace function public.fn_wa_inv_enqueue_due()
returns integer
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare g record; v_now timestamp := now() at time zone 'Asia/Karachi'; v_today date := (now() at time zone 'Asia/Karachi')::date; v_day date; v_sched timestamp; v_ids uuid[]; v_n int := 0; v_open boolean; b record;
begin
  select coalesce(is_open, true) into v_open from public.program_state where id;
  if v_open is false then return 0; end if;
  if extract(isodow from v_today) in (6, 7) then return 0; end if;     -- Saturday / Sunday: no automatic inventory report

  -- 1) groups with a fixed time: sent ONLY at that time (no early send), whole area, built fresh at send time.
  --    A time before 12:00 reports the day that has just ended. A job for that date that was built BEFORE the fixed time
  --    (e.g. an earlier mid-day report) is stale: it is rebuilt with the full-day figures and sent again.
  for g in select * from public.wa_collect_groups where inv_time is not null and inv_report loop
    begin
      continue when v_now::time < g.inv_time or (g.inv_time < time '12:00' and v_now::time >= time '12:00');
      v_day := case when g.inv_time < time '12:00' then v_today - 1 else v_today end;
      v_sched := v_today::timestamp + g.inv_time;
      continue when exists (select 1 from public.wa_inv_jobs j where j.group_jid = g.group_jid and j.report_date = v_day and (j.created_at at time zone 'Asia/Karachi') >= v_sched);
      continue when not exists (select 1 from public.products pr where pr.active and public.fn_wa_collect_is_day(pr.id, v_day));
      select * into b from public.fn_wa_inv_build(g.group_jid, v_day);
      continue when coalesce(b.total_schools, 0) = 0;
      insert into public.wa_inv_jobs(group_jid, report_date, message_text, file_name, columns, rows, total_schools, low_milk, low_biscuit, enrol_note)
      values (g.group_jid, v_day, b.message_text, b.file_name, b.columns, b.rows, b.total_schools, b.low_milk, b.low_biscuit, b.enrol_note)
      on conflict (group_jid, report_date) do update set
        status = 'queued', message_text = excluded.message_text, file_name = excluded.file_name, columns = excluded.columns, rows = excluded.rows,
        total_schools = excluded.total_schools, low_milk = excluded.low_milk, low_biscuit = excluded.low_biscuit, enrol_note = excluded.enrol_note,
        created_at = now(), claimed_at = null, sent_at = null, attempt_count = 0, provider_message_id = null, last_error = null
        where public.wa_inv_jobs.status <> 'processing';
      v_n := v_n + 1;
    exception when others then
      insert into public.wa_logs(event, error_message) values ('enqueue_error', left('inventory scheduled ' || g.group_jid || ': ' || sqlerrm, 500));
    end;
  end loop;

  -- 2) groups without a fixed time (old behaviour): as soon as every school that holds stock has entered the day's consumption
  for g in select * from public.wa_collect_groups where active and collect_enabled and inv_report and inv_time is null loop
    foreach v_day in array array[v_today, v_today - 1] loop
      begin
        continue when exists (select 1 from public.wa_inv_jobs j where j.group_jid = g.group_jid and j.report_date = v_day);
        select coalesce(array_agg(s.id), '{}'::uuid[]) into v_ids
          from public.schools s join public.markaz m on m.id = s.markaz_id
         where s.active and (g.wing is null or s.wing = g.wing) and (case when g.scope_type = 'markaz' then m.id = any(g.markaz_ids) else m.tehsil = g.tehsil and (g.district is null or m.district = g.district) end);
        continue when cardinality(v_ids) = 0;
        continue when not exists (select 1 from public.products pr where pr.active and public.fn_wa_collect_is_day(pr.id, v_day));
        continue when exists (
          select 1 from public.schools s join public.products pr on pr.active and public.fn_wa_collect_is_day(pr.id, v_day)
           where s.id = any(v_ids)
             and exists (select 1 from public.school_receipts sr where sr.school_id = s.id and sr.product_id = pr.id and sr.status = 'active' and sr.receipt_date <= v_day)
             and not exists (select 1 from public.consumption c where c.school_id = s.id and c.product_id = pr.id and c.consumption_date = v_day and c.status = 'active'));
        continue when not exists (select 1 from public.consumption c where c.school_id = any(v_ids) and c.consumption_date = v_day and c.status = 'active');
        continue when v_day < v_today and not exists (select 1 from public.consumption c where c.school_id = any(v_ids) and c.consumption_date = v_day and c.status = 'active' and (c.updated_at at time zone 'Asia/Karachi')::date >= v_today);
        select * into b from public.fn_wa_inv_build(g.group_jid, v_day);
        insert into public.wa_inv_jobs(group_jid, report_date, message_text, file_name, columns, rows, total_schools, low_milk, low_biscuit, enrol_note)
        values (g.group_jid, v_day, b.message_text, b.file_name, b.columns, b.rows, b.total_schools, b.low_milk, b.low_biscuit, b.enrol_note)
        on conflict (group_jid, report_date) do nothing;
        v_n := v_n + 1;
      exception when others then
        insert into public.wa_logs(event, error_message) values ('enqueue_error', left('inventory ' || g.group_jid || ': ' || sqlerrm, 500));
      end;
    end loop;
  end loop;
  return v_n;
end $function$;

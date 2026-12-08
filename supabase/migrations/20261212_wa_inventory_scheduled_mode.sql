-- Inventory-position report, scheduled mode (applied live).
-- wa_collect_groups.inv_time: when set, the group gets the report once a day at that time for the WHOLE area (all schools),
-- whether or not every school has entered consumption. Schools that have not entered that day's consumption stay in the list; their row's
-- Remarks says the figures are as per previously uploaded consumption and remaining stock, with the last entry date.
-- A group with inv_time ignores wa_collect_groups.active / collect_enabled, so enabling this does NOT switch on its other reports.
-- A time before 12:00 reports the day that has just ended (e.g. 00:03 sends yesterday's position).
-- inv_time null = old behaviour (sent once every school of a collecting group has entered the day's consumption).
-- Rollback: update wa_collect_groups set inv_time = null where group_jid = '<jid>';

alter table public.wa_collect_groups add column if not exists inv_time time;

create or replace function public.fn_wa_inv_build(p_group text, p_date date)
returns table(total_schools integer, low_milk integer, low_biscuit integer, enrol_note text, message_text text, columns jsonb, rows jsonb, file_name text)
language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare g public.wa_collect_groups; v_ids uuid[]; v_rows jsonb; v_total int; v_lm int; v_lb int; v_noe int; v_sys int; v_miss int; v_names text; v_head text; v_note text; v_text text;
  v_prods text; c_low constant numeric := 4;
begin
  select * into g from public.wa_collect_groups where group_jid = p_group;
  if not found then raise exception 'Group not set up'; end if;
  select coalesce(array_agg(s.id), '{}'::uuid[]) into v_ids
    from public.schools s join public.markaz m on m.id = s.markaz_id
   where s.active and (case when g.scope_type = 'markaz' then m.id = any(g.markaz_ids) else m.tehsil = g.tehsil and (g.district is null or m.district = g.district) end);

  drop table if exists _inv;
  create temp table _inv on commit drop as
  with rep as (select t.school_id, lower(p.product_name) pn, coalesce(sum(t.quantity), 0) rem from public.inventory_transactions t join public.products p on p.id = t.product_id where p.active and t.school_id = any(v_ids) and t.txn_date <= p_date group by t.school_id, lower(p.product_name)),   -- not fn_period_report: it is limited to the caller's schools and returns nothing for the scheduler
  b as (select m.name markaz, s.emis_code, s.school_name,
               case when se.enrolment > 0 and se.fetched_at >= now() - interval '30 hours' then se.enrolment end sis,
               case when s.enrollment > 0 then s.enrollment end sysn,
               coalesce((select sum(rem) from rep where rep.school_id = s.id and rep.pn like 'milk%'), 0) mrem,
               coalesce((select sum(rem) from rep where rep.school_id = s.id and rep.pn like 'biscuit%'), 0) brem,
               (select string_agg(pr.product_name || ': last entered ' || coalesce((select to_char(max(c.consumption_date), 'FMDD Mon YYYY') from public.consumption c where c.school_id = s.id and c.product_id = pr.id and c.status = 'active' and c.consumption_date < p_date), 'never'), ', ' order by pr.product_name)
                  from public.products pr
                 where pr.active and public.fn_wa_collect_is_day(pr.id, p_date)
                   and exists (select 1 from public.school_receipts sr where sr.school_id = s.id and sr.product_id = pr.id and sr.status = 'active' and sr.receipt_date <= p_date)
                   and not exists (select 1 from public.consumption c where c.school_id = s.id and c.product_id = pr.id and c.consumption_date = p_date and c.status = 'active')) miss
          from public.schools s join public.markaz m on m.id = s.markaz_id left join public.sis_enrolment se on se.emis_code = s.emis_code
         where s.id = any(v_ids))
  select markaz, emis_code, school_name, coalesce(sis, sysn) enrol, (sis is null and sysn is not null) from_sys, (coalesce(sis, sysn) is null) no_enrol, mrem, brem, miss,
         case when coalesce(sis, sysn) > 0 then round(mrem / coalesce(sis, sysn), 1) end mdays,
         case when coalesce(sis, sysn) > 0 then round(brem / coalesce(sis, sysn), 1) end bdays
    from b;

  select count(*)::int, count(*) filter (where mdays < c_low)::int, count(*) filter (where bdays < c_low)::int, count(*) filter (where no_enrol)::int, count(*) filter (where from_sys)::int, count(*) filter (where miss is not null)::int
    into v_total, v_lm, v_lb, v_noe, v_sys, v_miss from _inv;
  select coalesce(jsonb_agg(jsonb_build_array(rn, markaz, emis_code, school_name, enrol, mrem, mdays, brem, bdays,
           concat_ws('; ',
             case when miss is not null then 'Consumption for ' || to_char(p_date, 'FMDD Mon YYYY') || ' not entered - figures are as per previously uploaded consumption and remaining stock (' || miss || ')' end,
             case when no_enrol then 'Enrolment not found' when from_sys then 'Enrolment from system record (not in the SIS file)' end)) order by rn), '[]'::jsonb) into v_rows
    from (select i.*, row_number() over (order by markaz, school_name, emis_code) rn from _inv i) x;

  if g.scope_type = 'markaz' then
    select string_agg(m.name, ', ' order by m.name) into v_names from public.markaz m where m.id = any(g.markaz_ids);
    v_head := 'Tehsil: ' || coalesce(g.tehsil, '-') || E'\nMarkaz: ' || coalesce(v_names, '-');
  else v_head := 'Tehsil: ' || coalesce(g.tehsil, '-') || ' (all markaz)'; end if;
  select string_agg(pr.product_name, ' and ' order by pr.product_name) into v_prods from public.products pr where pr.active and public.fn_wa_collect_is_day(pr.id, p_date);
  v_note := case when v_noe > 0 then v_noe || ' school(s) have no enrolment, so their days are blank.' when v_sys > 0 then v_sys || ' school(s) use the system enrolment record.' else '' end;
  v_text := '*SMP Inventory Position*' || E'\n' || v_head || E'\n' || 'Date: ' || to_char(p_date, 'FMDay, DD Mon YYYY') || E'\n' ||
            case when v_miss = 0 then 'All ' || v_total || ' schools have entered ' || coalesce(v_prods, 'consumption') || ' consumption. Thank you.'
                 else (v_total - v_miss) || ' of ' || v_total || ' schools have entered ' || coalesce(v_prods, 'consumption') || ' consumption for this date. The other ' || v_miss ||
                      ' school(s) are shown as per their previously uploaded consumption and remaining stock - see the Remarks column for the date of their last entry.' end || E'\n\n' ||
            'Stock is counted up to the end of ' || to_char(p_date, 'FMDD Mon') || E'. "Sufficient for days" = stock remaining ÷ enrolment as per SIS (one pack per student per day).\n' ||
            'Less than ' || c_low::int || ' days left: Milk ' || v_lm || ' school(s), Biscuit ' || v_lb || ' school(s).' ||
            case when v_note <> '' then E'\n' || v_note else '' end || E'\nThe Excel list is attached.';
  return query select v_total, v_lm, v_lb, nullif(v_note, ''), v_text,
    jsonb_build_array('Sr', 'Markaz', 'EMIS Code', 'School Name', 'Enrolment (SIS)', 'Milk stock remaining', 'Milk sufficient for (days)', 'Biscuit stock remaining', 'Biscuit sufficient for (days)', 'Remarks'),
    v_rows,
    'SMP-inventory-position_' || to_char(p_date, 'YYYY-MM-DD') || '_' || regexp_replace(coalesce(g.label, 'group'), '[^A-Za-z0-9]+', '-', 'g') || '.xlsx';
end $f$;

create or replace function public.fn_wa_inv_enqueue_due() returns integer
language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare g record; v_now timestamp := now() at time zone 'Asia/Karachi'; v_today date := (now() at time zone 'Asia/Karachi')::date; v_day date; v_ids uuid[]; v_n int := 0; v_open boolean; b record;
begin
  select coalesce(is_open, true) into v_open from public.program_state where id;
  if v_open is false then return 0; end if;

  -- 1) scheduled groups: once a day at inv_time, whole area, whether or not everyone has entered
  for g in select * from public.wa_collect_groups where inv_time is not null and inv_report loop
    begin
      continue when v_now::time < g.inv_time;
      v_day := case when g.inv_time < time '12:00' then v_today - 1 else v_today end;
      continue when exists (select 1 from public.wa_inv_jobs j where j.group_jid = g.group_jid and j.report_date = v_day);
      continue when not exists (select 1 from public.products pr where pr.active and public.fn_wa_collect_is_day(pr.id, v_day));
      select * into b from public.fn_wa_inv_build(g.group_jid, v_day);
      continue when coalesce(b.total_schools, 0) = 0;
      insert into public.wa_inv_jobs(group_jid, report_date, message_text, file_name, columns, rows, total_schools, low_milk, low_biscuit, enrol_note)
      values (g.group_jid, v_day, b.message_text, b.file_name, b.columns, b.rows, b.total_schools, b.low_milk, b.low_biscuit, b.enrol_note)
      on conflict (group_jid, report_date) do nothing;
      v_n := v_n + 1;
    exception when others then
      insert into public.wa_logs(event, error_message) values ('enqueue_error', left('inventory scheduled ' || g.group_jid || ': ' || sqlerrm, 500));
    end;
  end loop;

  -- 2) collecting groups without a time: as soon as every school that holds stock has entered the day's consumption
  for g in select * from public.wa_collect_groups where active and collect_enabled and inv_report and inv_time is null loop
    foreach v_day in array array[v_today, v_today - 1] loop
      begin
        continue when exists (select 1 from public.wa_inv_jobs j where j.group_jid = g.group_jid and j.report_date = v_day);
        select coalesce(array_agg(s.id), '{}'::uuid[]) into v_ids
          from public.schools s join public.markaz m on m.id = s.markaz_id
         where s.active and (case when g.scope_type = 'markaz' then m.id = any(g.markaz_ids) else m.tehsil = g.tehsil and (g.district is null or m.district = g.district) end);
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
end $f$;

-- this group: whole tehsil, 00:03 every night (previous day's position); its other reports stay as they were
update public.wa_collect_groups set inv_time = time '00:03', inv_report = true where group_jid = '120363405936554457@g.us';

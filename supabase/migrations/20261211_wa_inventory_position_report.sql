-- Inventory-position Excel for WhatsApp groups (applied live; the live DB is authoritative).
-- When every school in a collecting group's area has entered the day's consumption, the group gets a short message and an Excel:
--   Markaz | EMIS Code | School Name | Enrolment (SIS) | stock remaining + sufficient for days (milk, biscuit).
-- Runs beside, and never touches, the missing-consumption report (own table, own claim/result functions).
-- Sent only to groups (active + collect_enabled + inv_report), never to individual users.
-- Rollback: select cron.unschedule('wa-inv-enqueue'); update wa_collect_groups set inv_report=false;

alter table public.wa_collect_groups add column if not exists inv_report boolean not null default true;
alter table public.wa_collect_settings add column if not exists sis_req bigint;
alter table public.wa_collect_settings add column if not exists sis_req_at timestamptz;

-- SIS enrolment (classes 6-12 excluded, same rule as the Demand page), refreshed from the SIS updater file
create table if not exists public.sis_enrolment (
  emis_code text primary key,
  enrolment integer not null,
  fetched_at timestamptz not null default now()
);
alter table public.sis_enrolment enable row level security;
drop policy if exists sis_enrolment_read on public.sis_enrolment;
create policy sis_enrolment_read on public.sis_enrolment for select to authenticated using (true);

create table if not exists public.wa_inv_jobs (
  id uuid primary key default gen_random_uuid(),
  group_jid text not null,
  report_date date not null,
  status text not null default 'queued',
  attempt_count integer not null default 0,
  message_text text, file_name text, columns jsonb, rows jsonb,
  total_schools integer, low_milk integer, low_biscuit integer, enrol_note text,
  created_at timestamptz not null default now(), claimed_at timestamptz, sent_at timestamptz,
  provider_message_id text, last_error text,
  unique (group_jid, report_date)
);
alter table public.wa_inv_jobs enable row level security;
drop policy if exists wa_inv_jobs_admin_read on public.wa_inv_jobs;
create policy wa_inv_jobs_admin_read on public.wa_inv_jobs for select to authenticated using (public.fn_is_admin());

-- ---- SIS enrolment refresh (pg_net: request now, read the answer on a later tick) ----
create or replace function public.fn_sis_enrol_tick() returns text
language plpgsql security definer set search_path to 'public', 'pg_temp', 'net' as $f$
declare cs public.wa_collect_settings; r record; v_body jsonb; v_n int := 0; v_msg text := ''; v_last timestamptz; v_id bigint;
  c_url constant text := 'https://raw.githubusercontent.com/mwaqas3341-aeo/SIS-online-Enrolment-Updater/main/data/layyah.json';
begin
  select * into cs from public.wa_collect_settings where id;
  if cs.sis_req is not null then
    select * into r from net._http_response where id = cs.sis_req;
    if found then
      if r.status_code = 200 and r.content is not null then
        begin
          v_body := r.content::jsonb;
          insert into public.sis_enrolment(emis_code, enrolment, fetched_at)
          select e, max(n), now() from (
            select s->>'emis_code' e,
                   (select coalesce(sum(coalesce(nullif(regexp_replace(g->>'male_students', '[^0-9]', '', 'g'), '')::numeric, 0)
                                     + coalesce(nullif(regexp_replace(g->>'female_students', '[^0-9]', '', 'g'), '')::numeric, 0)), 0)::int
                      from jsonb_array_elements(coalesce(s->'grades', '[]'::jsonb)) g
                     where btrim(g->>'grade_name') not in ('6', '7', '8', '9', '10', '11', '12')) n
              from jsonb_array_elements(coalesce(v_body->'schools', '[]'::jsonb)) s
             where s->>'emis_code' is not null) x
           group by e
          on conflict (emis_code) do update set enrolment = excluded.enrolment, fetched_at = excluded.fetched_at;
          get diagnostics v_n = row_count;
          v_msg := 'updated ' || v_n;
        exception when others then v_msg := 'parse failed: ' || sqlerrm; end;
      else v_msg := 'HTTP ' || coalesce(r.status_code::text, '?') || ' ' || coalesce(r.error_msg, '');
      end if;
      update public.wa_collect_settings set sis_req = null where id;
    elsif cs.sis_req_at < now() - interval '20 minutes' then
      update public.wa_collect_settings set sis_req = null where id; v_msg := 'no response';
    end if;
  end if;
  select max(fetched_at) into v_last from public.sis_enrolment;
  select sis_req, sis_req_at into cs.sis_req, cs.sis_req_at from public.wa_collect_settings where id;
  if cs.sis_req is null and (v_last is null or v_last < now() - interval '2 hours') and (cs.sis_req_at is null or cs.sis_req_at < now() - interval '10 minutes') then
    select net.http_get(url := c_url, timeout_milliseconds := 30000) into v_id;
    update public.wa_collect_settings set sis_req = v_id, sis_req_at = now() where id;
    v_msg := v_msg || ' requested ' || v_id;
  end if;
  return btrim(v_msg);
end $f$;

-- ---- the report: one row per school in the group's area ----
create or replace function public.fn_wa_inv_build(p_group text, p_date date)
returns table(total_schools integer, low_milk integer, low_biscuit integer, enrol_note text, message_text text, columns jsonb, rows jsonb, file_name text)
language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare g public.wa_collect_groups; v_ids uuid[]; v_rows jsonb; v_total int; v_lm int; v_lb int; v_noe int; v_sys int; v_names text; v_head text; v_note text; v_text text;
  v_prods text; c_low constant numeric := 4;
begin
  select * into g from public.wa_collect_groups where group_jid = p_group;
  if not found then raise exception 'Group not set up'; end if;
  select coalesce(array_agg(s.id), '{}'::uuid[]) into v_ids
    from public.schools s join public.markaz m on m.id = s.markaz_id
   where s.active and (case when g.scope_type = 'markaz' then m.id = any(g.markaz_ids) else m.tehsil = g.tehsil and (g.district is null or m.district = g.district) end);

  drop table if exists _inv;
  create temp table _inv on commit drop as
  with rep as (select t.school_id, lower(p.product_name) pn, coalesce(sum(t.quantity), 0) rem from public.inventory_transactions t join public.products p on p.id = t.product_id where p.active and t.school_id = any(v_ids) and t.txn_date <= p_date group by t.school_id, lower(p.product_name)),   -- not fn_period_report: that one is limited to the caller's schools and returns nothing for the scheduler
  b as (select m.name markaz, s.emis_code, s.school_name,
               case when se.enrolment > 0 and se.fetched_at >= now() - interval '30 hours' then se.enrolment end sis,
               case when s.enrollment > 0 then s.enrollment end sysn,
               coalesce((select sum(rem) from rep where rep.school_id = s.id and rep.pn like 'milk%'), 0) mrem,
               coalesce((select sum(rem) from rep where rep.school_id = s.id and rep.pn like 'biscuit%'), 0) brem
          from public.schools s join public.markaz m on m.id = s.markaz_id left join public.sis_enrolment se on se.emis_code = s.emis_code
         where s.id = any(v_ids))
  select markaz, emis_code, school_name, coalesce(sis, sysn) enrol, (sis is null and sysn is not null) from_sys, (coalesce(sis, sysn) is null) no_enrol, mrem, brem,
         case when coalesce(sis, sysn) > 0 then round(mrem / coalesce(sis, sysn), 1) end mdays,
         case when coalesce(sis, sysn) > 0 then round(brem / coalesce(sis, sysn), 1) end bdays
    from b;

  select count(*)::int, count(*) filter (where mdays < c_low)::int, count(*) filter (where bdays < c_low)::int, count(*) filter (where no_enrol)::int, count(*) filter (where from_sys)::int
    into v_total, v_lm, v_lb, v_noe, v_sys from _inv;
  select coalesce(jsonb_agg(jsonb_build_array(rn, markaz, emis_code, school_name, enrol, mrem, mdays, brem, bdays,
           case when no_enrol then 'Enrolment not found' when from_sys then 'Enrolment from system record (not in the SIS file)' else '' end) order by rn), '[]'::jsonb) into v_rows
    from (select i.*, row_number() over (order by markaz, school_name, emis_code) rn from _inv i) x;

  if g.scope_type = 'markaz' then
    select string_agg(m.name, ', ' order by m.name) into v_names from public.markaz m where m.id = any(g.markaz_ids);
    v_head := 'Tehsil: ' || coalesce(g.tehsil, '-') || E'\nMarkaz: ' || coalesce(v_names, '-');
  else v_head := 'Tehsil: ' || coalesce(g.tehsil, '-'); end if;
  select string_agg(pr.product_name, ' and ' order by pr.product_name) into v_prods from public.products pr where pr.active and public.fn_wa_collect_is_day(pr.id, p_date);
  v_note := case when v_noe > 0 then v_noe || ' school(s) have no enrolment, so their days are blank.' when v_sys > 0 then v_sys || ' school(s) use the system enrolment record.' else '' end;
  v_text := '*SMP Inventory Position*' || E'\n' || v_head || E'\n' || 'Date: ' || to_char(p_date, 'FMDay, DD Mon YYYY') || E'\n' ||
            'All ' || v_total || ' schools have entered ' || coalesce(v_prods, 'consumption') || ' consumption. Thank you.' || E'\n\n' ||
            'Stock is counted up to the end of ' || to_char(p_date, 'FMDD Mon') || E'. "Sufficient for days" = stock remaining ÷ enrolment as per SIS (one pack per student per day).\n' ||
            'Less than ' || c_low::int || ' days left: Milk ' || v_lm || ' school(s), Biscuit ' || v_lb || ' school(s).' ||
            case when v_note <> '' then E'\n' || v_note else '' end || E'\nThe Excel list is attached.';
  return query select v_total, v_lm, v_lb, nullif(v_note, ''), v_text,
    jsonb_build_array('Sr', 'Markaz', 'EMIS Code', 'School Name', 'Enrolment (SIS)', 'Milk stock remaining', 'Milk sufficient for (days)', 'Biscuit stock remaining', 'Biscuit sufficient for (days)', 'Remarks'),
    v_rows,
    'SMP-inventory-position_' || to_char(p_date, 'YYYY-MM-DD') || '_' || regexp_replace(coalesce(g.label, 'group'), '[^A-Za-z0-9]+', '-', 'g') || '.xlsx';
end $f$;

-- ---- when: every school that holds stock of a product distributed that day has entered it ----
create or replace function public.fn_wa_inv_enqueue_due() returns integer
language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare g record; v_today date := (now() at time zone 'Asia/Karachi')::date; v_day date; v_ids uuid[]; v_n int := 0; v_open boolean; b record;
begin
  select coalesce(is_open, true) into v_open from public.program_state where id;
  if v_open is false then return 0; end if;
  for g in select * from public.wa_collect_groups where active and collect_enabled and inv_report loop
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
        -- yesterday only when the last missing entry came in today (never re-announce an old completed day)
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

-- ---- worker side: claim the next job / report the result (same safety limits as the other WhatsApp sends) ----
create or replace function public.fn_wa_inv_claim_next()
returns table(j_id uuid, j_jid text, j_text text, j_file_name text, j_columns jsonb, j_rows jsonb, j_min_gap integer, j_max_gap integer)
language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare ws public.wa_settings; v_today date := (now() at time zone 'Asia/Karachi')::date; q public.wa_inv_jobs;
begin
  perform pg_advisory_xact_lock(hashtext('wa_inv_claim'));
  select * into ws from public.wa_settings where id;
  if not found or not ws.enabled or ws.emergency_stop or ws.dry_run then return; end if;
  update public.wa_inv_jobs set status = 'failed', last_error = 'Worker interrupted mid-send; not retried' where status = 'processing' and claimed_at < now() - interval '15 minutes';
  update public.wa_inv_jobs set status = 'cancelled', last_error = 'Expired: not sent on the day it was created' where status = 'queued' and (created_at at time zone 'Asia/Karachi')::date < v_today;
  select * into q from public.wa_inv_jobs where status = 'queued' order by created_at limit 1 for update skip locked;
  if not found then return; end if;
  if public.fn_wa_collect_budget_left() < 1 then return; end if;
  update public.wa_inv_jobs set status = 'processing', attempt_count = attempt_count + 1, claimed_at = now() where id = q.id;
  insert into public.wa_logs(event, dry_run, error_message) values ('claim', false, 'inventory_file|' || q.group_jid);
  return query select q.id, q.group_jid, q.message_text, q.file_name, q.columns, q.rows, ws.min_gap_seconds, ws.max_gap_seconds;
end $f$;

create or replace function public.fn_wa_inv_report_result(p_id uuid, p_ok boolean, p_provider_id text default null, p_error text default null)
returns void language plpgsql security definer set search_path to 'public' as $f$
begin
  if p_ok then
    update public.wa_inv_jobs set status = 'sent', sent_at = now(), provider_message_id = p_provider_id, last_error = null where id = p_id;
  else
    update public.wa_inv_jobs set status = case when attempt_count >= 3 then 'failed' else 'queued' end, last_error = left(coalesce(p_error, 'send failed'), 500) where id = p_id;
  end if;
end $f$;

-- Admin: queue the report now for one group (testing / re-send). Replaces an unsent job of that day.
create or replace function public.fn_wa_inv_queue_now(p_group text, p_day date default null)
returns text language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare v_day date := coalesce(p_day, (now() at time zone 'Asia/Karachi')::date); b record;
begin
  if not public.fn_is_admin() then raise exception 'Admin only'; end if;
  select * into b from public.fn_wa_inv_build(p_group, v_day);
  insert into public.wa_inv_jobs(group_jid, report_date, message_text, file_name, columns, rows, total_schools, low_milk, low_biscuit, enrol_note)
  values (p_group, v_day, b.message_text, b.file_name, b.columns, b.rows, b.total_schools, b.low_milk, b.low_biscuit, b.enrol_note)
  on conflict (group_jid, report_date) do update set message_text = excluded.message_text, file_name = excluded.file_name, columns = excluded.columns, rows = excluded.rows,
    total_schools = excluded.total_schools, low_milk = excluded.low_milk, low_biscuit = excluded.low_biscuit, enrol_note = excluded.enrol_note,
    status = 'queued', attempt_count = 0, created_at = now(), sent_at = null, last_error = null
  where public.wa_inv_jobs.status <> 'processing';
  return 'queued for ' || to_char(v_day, 'DD Mon YYYY') || ': ' || b.total_schools || ' schools';
end $f$;

revoke all on function public.fn_sis_enrol_tick() from public, anon, authenticated;
revoke all on function public.fn_wa_inv_build(text, date) from public, anon, authenticated;
revoke all on function public.fn_wa_inv_enqueue_due() from public, anon, authenticated;
revoke all on function public.fn_wa_inv_claim_next() from public, anon, authenticated;
revoke all on function public.fn_wa_inv_report_result(uuid, boolean, text, text) from public, anon, authenticated;
revoke all on function public.fn_wa_inv_queue_now(text, date) from public, anon;
grant execute on function public.fn_sis_enrol_tick() to service_role;
grant execute on function public.fn_wa_inv_build(text, date) to service_role;
grant execute on function public.fn_wa_inv_enqueue_due() to service_role;
grant execute on function public.fn_wa_inv_claim_next() to service_role;
grant execute on function public.fn_wa_inv_report_result(uuid, boolean, text, text) to service_role;
grant execute on function public.fn_wa_inv_queue_now(text, date) to authenticated, service_role;

select cron.schedule('sis-enrol-refresh', '*/5 * * * *', $$select public.fn_sis_enrol_tick()$$);
select cron.schedule('wa-inv-enqueue', '*/2 * * * *', $$select public.fn_wa_inv_enqueue_due()$$);

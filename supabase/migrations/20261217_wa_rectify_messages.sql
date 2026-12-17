-- Manual "Send to AEO" on WhatsApp: when the head teacher's inventory / consumption on SMP does not match what the AEO entered,
-- an admin can send each AEO (on the AEO's own WhatsApp number) a text message + Excel file listing what to rectify.
-- NOTHING is sent automatically: jobs are created only by fn_wa_rectify_queue(), called from the admin's button.
-- Sending is done by the existing worker (whatsapp-worker/rectify-file.mjs) under the same safety limits as the other reports
-- (enabled, emergency stop, dry run, daily cap, random gaps).

create table if not exists public.wa_rectify_jobs (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('inventory', 'consumption')),
  profile_id uuid not null,
  aeo_name text,
  markaz text,
  phone_e164 text not null,
  created_by uuid,
  status text not null default 'queued' check (status in ('queued', 'processing', 'sent', 'failed', 'cancelled')),
  attempt_count int not null default 0,
  item_count int not null default 0,
  message_text text not null default '',
  file_name text,
  columns jsonb,
  rows jsonb,
  created_at timestamptz not null default now(),
  claimed_at timestamptz,
  sent_at timestamptz,
  provider_message_id text,
  last_error text
);
create index if not exists wa_rectify_jobs_status_idx on public.wa_rectify_jobs (status, created_at);
alter table public.wa_rectify_jobs enable row level security;
drop policy if exists wa_rectify_jobs_admin_read on public.wa_rectify_jobs;
create policy wa_rectify_jobs_admin_read on public.wa_rectify_jobs for select to authenticated using (public.fn_is_admin());

-- 0300 1234567 / 3001234567 / +92 300 1234567  ->  923001234567   (null when it cannot be a mobile number)
create or replace function public.fn_wa_norm_phone(p text) returns text
language sql immutable as $f$
  select case when length(d) >= 10 then '92' || right(d, 10) else null end
    from (select regexp_replace(coalesce(p, ''), '\D', '', 'g') d) x
$f$;

-- Builds one message + Excel payload per AEO from the rows the admin is looking at.
-- p_rows: [{school_id, product, date, aeo_invoice, aeo_qty, head_invoice, head_qty, issue}]
--   issue: not_reported | qty_differs | invoice_differs | head_missing | aeo_missing   (inventory uses the first three)
create or replace function public.fn_wa_rectify_build(p_kind text, p_rows jsonb)
returns table(profile_id uuid, aeo_name text, markaz text, phone_e164 text, item_count int, message_text text, file_name text, columns jsonb, rows jsonb)
language plpgsql stable security definer set search_path to 'public', 'pg_temp' as $f$
declare v_link text; v_today text := to_char(now() at time zone 'Asia/Karachi', 'DD Mon YYYY');
begin
  if p_kind not in ('inventory', 'consumption') then raise exception 'Unknown kind'; end if;
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) = 0 then raise exception 'Nothing to send'; end if;
  if jsonb_array_length(p_rows) > 3000 then raise exception 'Too many rows (max 3000)'; end if;
  select app_link into v_link from public.wa_settings where id;

  return query
  with it as (
    select r.school_id, r.product, r.dt, r.aeo_invoice, r.aeo_qty, r.head_invoice, r.head_qty, r.issue
      from jsonb_to_recordset(p_rows) as r(school_id uuid, product text, dt text, aeo_invoice text, aeo_qty numeric, head_invoice text, head_qty numeric, issue text)
  ),
  j as (
    select a.id pid, a.full_name an, public.fn_wa_norm_phone(a.cell_no) ph, m.name mk, s.emis_code, s.school_name,
           it.product, it.dt, it.aeo_invoice, it.aeo_qty, it.head_invoice, it.head_qty, it.issue,
           case it.issue when 'not_reported' then 1 when 'qty_differs' then 2 when 'invoice_differs' then 3
                         when 'head_missing' then 1 when 'aeo_missing' then 2 else 4 end grp
      from it
      join public.schools s on s.id = it.school_id
      join public.markaz m on m.id = s.markaz_id
      join public.profiles a on a.role = 'aeo' and a.active and (a.markaz_id = s.markaz_id or s.markaz_id = any(coalesce(a.extra_markaz_ids, '{}')))
  ),
  lines as (
    select pid, grp, count(*) n,
           string_agg('  • ' || school_name || ' (' || emis_code || ') – ' || coalesce(product, '') || ' – ' || coalesce(dt, '') ||
             case issue
               when 'not_reported' then ' – Inv# ' || coalesce(nullif(aeo_invoice, ''), '-') || ', Qty ' || coalesce(aeo_qty::text, '-')
               when 'qty_differs' then ' – Inv# ' || coalesce(nullif(aeo_invoice, ''), nullif(head_invoice, ''), '-') || ', AEO Qty ' || coalesce(aeo_qty::text, '-') || ' vs Head teacher Qty ' || coalesce(head_qty::text, '-')
               when 'invoice_differs' then ' – AEO Inv# ' || coalesce(nullif(aeo_invoice, ''), '-') || ' vs Head teacher Inv# ' || coalesce(nullif(head_invoice, ''), '-') || ', Qty ' || coalesce(aeo_qty::text, '-')
               when 'head_missing' then ' – AEO Qty ' || coalesce(aeo_qty::text, '-') || ', head teacher has not entered'
               when 'aeo_missing' then ' – Head teacher Qty ' || coalesce(head_qty::text, '-') || ', not entered by AEO'
               else '' end,
             E'\n' order by school_name, product, dt) lst
      from j group by pid, grp
  ),
  txt as (
    select pid, string_agg(
             '*' || case p_kind
                      when 'inventory' then case grp when 1 then 'A. Not reported by head teacher on SMP' when 2 then 'B. Quantity differs from head teacher' else 'C. Invoice number differs from head teacher' end
                      else case grp when 1 then 'A. Head teacher has not entered consumption' when 2 then 'B. AEO has not entered (head teacher has)' else 'C. Consumption quantity differs' end
                    end || '* (' || n || ')' || E'\n' || lst, E'\n\n' order by grp) body
      from lines group by pid
  ),
  per as (
    select pid, max(an) an, max(ph) ph, string_agg(distinct mk, ', ' order by mk) mk, count(*)::int n,
           jsonb_agg(jsonb_build_array(mk, emis_code, school_name, product, dt, coalesce(aeo_invoice, ''), aeo_qty, coalesce(head_invoice, ''), head_qty,
             case issue when 'not_reported' then 'Not reported by head teacher' when 'qty_differs' then 'Quantity differs'
                        when 'invoice_differs' then 'Invoice number differs' when 'head_missing' then 'Head teacher has not entered'
                        when 'aeo_missing' then 'AEO has not entered' else coalesce(issue, '') end,
             case p_kind when 'inventory' then case issue when 'not_reported' then 'Ask head teacher to add this delivery on SMP' when 'qty_differs' then 'Ask head teacher to correct the quantity on SMP (or correct yours if wrong)'
                                                   when 'invoice_differs' then 'Ask head teacher to correct the invoice number on SMP' else 'Please check' end
                         else case issue when 'head_missing' then 'Ask head teacher to enter consumption on SMP' when 'aeo_missing' then 'Please enter consumption (or use Update from head teacher)' else 'Ask head teacher to correct on SMP (or correct yours if wrong)' end end
             ) order by mk, school_name, product, dt) arr
      from j group by pid
  )
  select per.pid, per.an, per.mk, per.ph, per.n,
         '*' || case p_kind when 'inventory' then 'SMP Inventory – Head Teacher Record Needs Rectification' else 'SMP Consumption – Mismatch with Head Teacher Record' end || '*' || E'\n' ||
         'To: ' || coalesce(per.an, 'AEO') || ' – Markaz: ' || coalesce(per.mk, '-') || E'\n' ||
         'Date: ' || v_today || E'\n\n' ||
         case p_kind
           when 'inventory' then 'The inventory entered by you in SMP Ledger does not match what the head teachers have reported on the SMP app (' || per.n || ' entries). Please get the head teachers to rectify their SMP data. If your own entry is wrong, correct it in SMP Ledger. These mismatches are being reported to the officials for rectification of the head teacher data.'
           else 'The consumption entered by you in SMP Ledger does not match what the head teachers have reported on the SMP app (' || per.n || ' entries). Please get it rectified: head teachers should correct the SMP app, or correct your entry here if it is wrong.'
         end || E'\n\n' ||
         case when length(t.body) > 2800 then left(t.body, 2800) || E'\n… more entries are in the Excel file' else t.body end ||
         E'\n\nThe full list is in the attached Excel file.' || coalesce(E'\nSMP Ledger: ' || v_link, ''),
         'SMP-' || p_kind || '-rectification_' || regexp_replace(coalesce(per.an, 'AEO'), '[^A-Za-z0-9]+', '-', 'g') || '_' || to_char(now() at time zone 'Asia/Karachi', 'YYYY-MM-DD') || '.xlsx',
         jsonb_build_array('Sr', 'Markaz', 'EMIS Code', 'School', 'Product', 'Date', 'AEO invoice #', 'AEO qty', 'Head teacher invoice #', 'Head teacher qty', 'Issue', 'Action required'),
         (select jsonb_agg(jsonb_build_array(x.ord) || x.v order by x.ord) from (select e.v, e.ord from jsonb_array_elements(per.arr) with ordinality e(v, ord)) x)
    from per join txt t on t.pid = per.pid;
end $f$;

-- Admin: preview who would get what (nothing is queued)
create or replace function public.fn_wa_rectify_preview(p_kind text, p_rows jsonb) returns jsonb
language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare v_rec jsonb; v_un jsonb; v_all int; v_assigned int;
begin
  if not public.fn_is_admin() then raise exception 'Admin only'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('profile_id', b.profile_id, 'name', b.aeo_name, 'markaz', b.markaz, 'count', b.item_count,
           'has_phone', b.phone_e164 is not null, 'phone_tail', right(coalesce(b.phone_e164, ''), 4), 'text', b.message_text) order by b.aeo_name), '[]'::jsonb)
    into v_rec from public.fn_wa_rectify_build(p_kind, p_rows) b;
  select coalesce(jsonb_agg(distinct jsonb_build_object('school', s.school_name, 'emis', s.emis_code, 'markaz', m.name)), '[]'::jsonb) into v_un
    from jsonb_to_recordset(p_rows) as r(school_id uuid)
    join public.schools s on s.id = r.school_id join public.markaz m on m.id = s.markaz_id
   where not exists (select 1 from public.profiles a where a.role = 'aeo' and a.active and (a.markaz_id = s.markaz_id or s.markaz_id = any(coalesce(a.extra_markaz_ids, '{}'))));
  return jsonb_build_object('recipients', v_rec, 'no_aeo', v_un);
end $f$;

-- Admin: queue one job per chosen AEO. Skips AEOs with no valid phone, and AEOs that already have an unsent job of this kind.
create or replace function public.fn_wa_rectify_queue(p_kind text, p_rows jsonb, p_profile_ids uuid[]) returns jsonb
language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare b record; v_q int := 0; v_nophone int := 0; v_dup int := 0;
begin
  if not public.fn_is_admin() then raise exception 'Admin only'; end if;
  for b in select * from public.fn_wa_rectify_build(p_kind, p_rows) where profile_id = any(p_profile_ids) loop
    if b.phone_e164 is null then v_nophone := v_nophone + 1; continue; end if;
    if exists (select 1 from public.wa_rectify_jobs j where j.profile_id = b.profile_id and j.kind = p_kind and j.status in ('queued', 'processing')) then v_dup := v_dup + 1; continue; end if;
    insert into public.wa_rectify_jobs(kind, profile_id, aeo_name, markaz, phone_e164, created_by, item_count, message_text, file_name, columns, rows)
    values (p_kind, b.profile_id, b.aeo_name, b.markaz, b.phone_e164, auth.uid(), b.item_count, b.message_text, b.file_name, b.columns, b.rows);
    v_q := v_q + 1;
  end loop;
  return jsonb_build_object('queued', v_q, 'skipped_no_phone', v_nophone, 'skipped_already_queued', v_dup);
end $f$;

-- Admin: what happened to the messages (last 14 days)
create or replace function public.fn_wa_rectify_status() returns table(created_at timestamptz, kind text, aeo_name text, markaz text, item_count int, status text, last_error text)
language sql stable security definer set search_path to 'public', 'pg_temp' as $f$
  select j.created_at, j.kind, j.aeo_name, j.markaz, j.item_count, j.status, j.last_error
    from public.wa_rectify_jobs j where public.fn_is_admin() and j.created_at > now() - interval '14 days' order by j.created_at desc limit 200
$f$;

-- Worker: claim the next queued job within the daily limit / emergency stop / dry-run settings
create or replace function public.fn_wa_rectify_claim_next()
returns table(j_id uuid, j_phone text, j_text text, j_file_name text, j_columns jsonb, j_rows jsonb, j_min_gap integer, j_max_gap integer)
language plpgsql security definer set search_path to 'public', 'pg_temp' as $f$
declare ws public.wa_settings; v_today date := (now() at time zone 'Asia/Karachi')::date; q public.wa_rectify_jobs;
begin
  perform pg_advisory_xact_lock(hashtext('wa_rectify_claim'));
  select * into ws from public.wa_settings where id;
  if not found or not ws.enabled or ws.emergency_stop or ws.dry_run then return; end if;
  update public.wa_rectify_jobs set status = 'failed', last_error = 'Worker interrupted mid-send; not retried' where status = 'processing' and claimed_at < now() - interval '15 minutes';
  update public.wa_rectify_jobs set status = 'cancelled', last_error = 'Expired: not sent on the day it was created'
   where status = 'queued' and (created_at at time zone 'Asia/Karachi')::date < v_today;
  select * into q from public.wa_rectify_jobs where status = 'queued' order by created_at limit 1 for update skip locked;
  if not found then return; end if;
  if public.fn_wa_collect_budget_left() < 1 then return; end if;
  update public.wa_rectify_jobs set status = 'processing', attempt_count = attempt_count + 1, claimed_at = now() where id = q.id;
  insert into public.wa_logs(event, dry_run, error_message) values ('claim', false, 'rectify|' || q.kind || '|' || right(q.phone_e164, 4));
  return query select q.id, q.phone_e164, q.message_text, q.file_name, q.columns, q.rows, ws.min_gap_seconds, ws.max_gap_seconds;
end $f$;

-- p_permanent: the number is not on WhatsApp / is invalid -> do not retry
create or replace function public.fn_wa_rectify_report_result(p_id uuid, p_ok boolean, p_provider_id text default null, p_error text default null, p_permanent boolean default false)
returns void language plpgsql security definer set search_path to 'public' as $f$
begin
  if p_ok then
    update public.wa_rectify_jobs set status = 'sent', sent_at = now(), provider_message_id = p_provider_id, last_error = null where id = p_id;
  else
    update public.wa_rectify_jobs set status = case when p_permanent or attempt_count >= 3 then 'failed' else 'queued' end, last_error = left(coalesce(p_error, 'send failed'), 500) where id = p_id;
  end if;
end $f$;

revoke all on function public.fn_wa_rectify_build(text, jsonb), public.fn_wa_rectify_claim_next(), public.fn_wa_rectify_report_result(uuid, boolean, text, text, boolean) from public, anon, authenticated;
grant execute on function public.fn_wa_rectify_claim_next(), public.fn_wa_rectify_report_result(uuid, boolean, text, text, boolean) to service_role;
revoke all on function public.fn_wa_rectify_preview(text, jsonb), public.fn_wa_rectify_queue(text, jsonb, uuid[]), public.fn_wa_rectify_status() from public, anon;
grant execute on function public.fn_wa_rectify_preview(text, jsonb), public.fn_wa_rectify_queue(text, jsonb, uuid[]), public.fn_wa_rectify_status() to authenticated;

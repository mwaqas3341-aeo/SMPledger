-- Message recognition for the WhatsApp consumption collection.
-- PURE: reads only the text (and the product list / optional dictionary); writes nothing.
-- Format is relaxed, data is not: EMIS digits are returned exactly as typed (text), never
-- corrected, padded, trimmed or matched approximately; non-8-digit EMIS values are returned
-- in "bad_emis" for the user to correct.

alter table public.wa_collect_settings add column if not exists parse_dictionary jsonb;

create or replace function public.fn_wa_collect_norm(p text)
returns text language sql immutable as $$
  select btrim(regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(
           translate(public.fn_wa_collect_digits(coalesce(p, '')), '–—−﹣－：،؛', '-----:,;'),
           '[​-‏‪-‮⁠﻿]', '', 'g'),
           '[   　\r]', ' ', 'g'),
           '[*_~`]+', ' ', 'g'),
           '[ \t]+', ' ', 'g'),
           ' ?\n ?', E'\n', 'g'),
           '\n{3,}', E'\n\n', 'g'));
$$;

create or replace function public.fn_wa_collect_parse(p_text text, p_quoted text default null)
returns jsonb language plpgsql stable set search_path to 'public', 'pg_temp' as $fn$
declare
  raw text := coalesce(p_text, '');
  n text; nq text; nl text; nql text;
  dict jsonb; corr text[] := '{}'; mist text[] := '{}'; amb text[] := '{}';
  months text[] := array['jan','feb','mar','apr','may','jun','jul','aug','sep','oct','nov','dec'];
  sep text := '[\s:=\-.,;#>]*';
  emis_rx text := '\me[m][ie]?[sz]\w{0,9}(?:\s*(?:code|cod\w?|no|num\w*|#))?' ;
  packs_rx text := '(?:pack(?:s|et|ets)?(?:\s*(?:consumed|consume))?|consumed(?:\s*pack\w*)?|consumption|consume)';
  num_rx text := '(\d{1,3}(?:,\d{3})+(?!\d)|\d+)(\.\d+)?';
  m text[]; r record; i int;
  emis_all text[] := '{}'; emis_ok boolean[] := '{}'; packs_all numeric[] := '{}'; packs_dec boolean := false;
  pairs jsonb := '[]'; bad jsonb := '[]'; k int; mm int;
  d date; dsrc text; v_prod uuid; v_pname text; psrc text;
  found_p uuid[] := '{}'; found_n text[] := '{}'; w text; rx text; pw text; dts date[] := '{}';
  has_header boolean; has_instr boolean; variant text; conf text; reportlike boolean; parsed boolean;
  quote_ok boolean; unl text[];
begin
  n := public.fn_wa_collect_norm(raw);
  nq := public.fn_wa_collect_norm(coalesce(p_quoted, ''));
  nl := lower(n); nql := lower(nq);
  -- the replied-to message counts only if it really is one of our collection requests
  quote_ok := nql ~ '(daily\s*consumption|data\s*collection)';

  select parse_dictionary into dict from public.wa_collect_settings where id;
  dict := coalesce(dict, '{}'::jsonb);

  -- ---- what was normalised / what was irregular (for the audit view) ----
  if raw ~ '[۰-۹٠-٩]' then corr := array_append(corr, 'Urdu/Arabic digits converted to 0-9'::text); end if;
  if raw ~ '[*_~`]' then corr := array_append(corr, 'bold/format markers ignored'::text); end if;
  if raw ~ '[–—−﹣－：،؛]' then corr := array_append(corr, 'dash/colon characters normalised'::text); end if;
  if raw ~ '[ \t]{2,}' then corr := array_append(corr, 'extra spaces removed'::text); end if;
  if nl ~ 'daily\s*consumption' and raw !~ '\*' then mist := array_append(mist, 'heading not in bold'::text); end if;
  if nl ~ 'emis[a-z ]{0,8}\.\s*\d' then mist := array_append(mist, 'full stop instead of colon (EMIS)'::text); end if;
  if nl ~ 'pack[a-z ]{0,12}\.\s*\d' then mist := array_append(mist, 'full stop instead of colon (packs)'::text); end if;
  if nl ~ 'emis(?: ?code)?\s+\d' then mist := array_append(mist, 'colon missing (EMIS)'::text); end if;
  if nl ~ 'packs?(?: ?consumed)?\s+\d' then mist := array_append(mist, 'colon missing (packs)'::text); end if;
  if nl ~ 'emis(?: ?code)? ?-\s*\d' or nl ~ 'packs?(?: ?consumed)? ?-\s*\d' then mist := array_append(mist, 'hyphen used as separator'::text); end if;
  if nl ~ 'emis\w*[ ]*[:=\-.]?[ ]*\n' and nl ~ '\n\s*\d{8}' then mist := array_append(mist, 'EMIS value on the next line'::text); end if;
  if nl ~ '\memis\w+' and nl !~ '\m(?:emis|emis code)\M' then mist := array_append(mist, 'EMIS heading spelling variant'::text); end if;
  if nl ~ 'packs?\s*consumed' and nl ~ 'consum\w*\s*:?\s*\d' then null; end if;

  -- ---- EMIS: every labelled number, exactly as typed ----
  for r in select (regexp_matches(nl, emis_rx || sep || '(\d+)', 'g')) a loop
    emis_all := emis_all || r.a[1];
    emis_ok := emis_ok || (length(r.a[1]) = 8);
  end loop;

  -- ---- packs: every labelled quantity ----
  for r in select (regexp_matches(nl, packs_rx || sep || num_rx, 'g')) a loop
    if r.a[2] is not null then packs_dec := true; end if;
    if length(replace(r.a[1], ',', '')) > 6 then amb := array_append(amb, ('quantity has too many digits: ' || r.a[1])::text);
    else
      if r.a[1] like '%,%' then corr := array_append(corr, 'thousands separator removed from quantity'::text); end if;
      packs_all := packs_all || replace(r.a[1], ',', '')::numeric;
    end if;
  end loop;
  if packs_dec then amb := array_append(amb, 'quantity is not a whole number'::text); end if;

  -- bare pair(s): a line that is only "<emis> <separator> <packs>"
  if cardinality(emis_all) = 0 and cardinality(packs_all) = 0 then
    for r in select (regexp_matches(nl, '^\s*(\d{5,10})\s*[-:=,.\s]\s*(\d{1,6})\s*$', 'gn')) a loop
      emis_all := emis_all || r.a[1]; emis_ok := emis_ok || (length(r.a[1]) = 8); packs_all := packs_all || r.a[2]::numeric;
      corr := array_append(corr, 'short reply (EMIS - packs) read with the replied-to request'::text);
    end loop;
  end if;
  -- an 8-digit number with no EMIS heading, next to a packs heading
  if cardinality(emis_all) = 0 and cardinality(packs_all) > 0 then
    select array_agg(x[1]) into unl from regexp_matches(nl, '(?<![0-9])(\d{8})(?![0-9])', 'g') x;
    if unl is not null and cardinality(unl) = cardinality(packs_all) then
      emis_all := unl; for i in 1 .. cardinality(unl) loop emis_ok := emis_ok || true; end loop;
      corr := array_append(corr, 'EMIS read without its heading'::text);
    end if;
  end if;

  k := cardinality(emis_all); mm := cardinality(packs_all);
  if k > 0 and mm > 0 and k <> mm then amb := array_append(amb, ('found ' || k || ' EMIS value(s) but ' || mm || ' quantity value(s)')::text); end if;
  if k > 0 and mm = k and cardinality(amb) = 0 then
    for i in 1 .. k loop
      if emis_ok[i] then pairs := pairs || jsonb_build_object('emis', emis_all[i], 'packs', packs_all[i]);
      else bad := bad || jsonb_build_object('emis', emis_all[i], 'digits', length(emis_all[i]), 'packs', packs_all[i]); end if;
    end loop;
  elsif k > 0 and mm = 0 then
    -- EMIS given but no readable quantity: still report wrong-length EMIS values back
    for i in 1 .. k loop
      if not emis_ok[i] then bad := bad || jsonb_build_object('emis', emis_all[i], 'digits', length(emis_all[i]), 'packs', null); end if;
    end loop;
  elsif k > 0 and mm > 0 and k <> mm then
    for i in 1 .. k loop
      if not emis_ok[i] then bad := bad || jsonb_build_object('emis', emis_all[i], 'digits', length(emis_all[i]), 'packs', null); end if;
    end loop;
  end if;

  -- ---- date: the message itself, then the request it replies to; never today by default ----
  for r in select unnest(array[nl, case when quote_ok then nql end]) s, unnest(array['message', 'replied-to request']) src loop
    exit when d is not null;
    continue when r.s is null;
    begin
      m := regexp_match(r.s, '\mdate\M[^\n]{0,40}?(\d{1,2})\s*[-/. ]?\s*([a-z]{3})[a-z]*\.?,?\s*[-/. ]?\s*(\d{4})');
      if m is not null and array_position(months, m[2]) is not null then d := make_date(m[3]::int, array_position(months, m[2]), m[1]::int); dsrc := r.src;
      else
        m := regexp_match(r.s, '\mdate\M[^\n]{0,40}?(\d{1,2})\s*[/\-.]\s*(\d{1,2})\s*[/\-.]\s*(\d{4})');
        if m is not null then d := make_date(m[3]::int, m[2]::int, m[1]::int); dsrc := r.src; end if;
      end if;
      if d is null then              -- no "Date" heading: accept a single unambiguous date written anywhere
        dts := '{}';
        for m in select x from regexp_matches(r.s, '(?<![0-9])(\d{1,2})\s*[-/. ]?\s*(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.?,?\s*[-/. ]?\s*(\d{4})(?![0-9])', 'g') x loop
          dts := dts || make_date(m[3]::int, array_position(months, m[2]), m[1]::int);
        end loop;
        for m in select x from regexp_matches(r.s, '(?<![0-9])(\d{1,2})[/\-.](\d{1,2})[/\-.](\d{4})(?![0-9])', 'g') x loop
          dts := dts || make_date(m[3]::int, m[2]::int, m[1]::int);
        end loop;
        if (select count(distinct x) from unnest(dts) x) = 1 then d := dts[1]; dsrc := r.src || ' (no Date heading)';
        elsif (select count(distinct x) from unnest(dts) x) > 1 then amb := array_append(amb, 'more than one date in the message'::text); exit; end if;
      end if;
    exception when others then d := null; mist := array_append(mist, 'date not valid'::text);
    end;
  end loop;
  if dsrc like 'replied-to%' then corr := array_append(corr, 'date taken from the replied-to request'::text); end if;
  if dsrc like '%no Date heading%' then corr := array_append(corr, 'date read without a Date heading'::text); end if;

  -- ---- product: "Product: x", else a product named anywhere in the message, else the replied-to request ----
  for r in select p.id, p.product_name from public.products p where p.active loop
    pw := lower(rtrim(r.product_name, 's'));
    rx := '\m(?:' || regexp_replace(pw, '([.*+?^${}()|\[\]\\])', '\\\1', 'g')
          || coalesce((select '|' || string_agg(regexp_replace(lower(x), '([.*+?^${}()|\[\]\\])', '\\\1', 'g'), '|') from jsonb_array_elements_text(dict -> pw) x), '')
          || ')s?\M';
    if nl ~ rx then found_p := found_p || r.id; found_n := found_n || r.product_name; end if;
  end loop;
  if cardinality(found_p) = 1 then v_prod := found_p[1]; v_pname := found_n[1]; psrc := 'message';
  elsif cardinality(found_p) > 1 then
    -- a "Product:" line decides; otherwise it is ambiguous
    for r in select p.id, p.product_name from public.products p where p.active loop
      if nl ~ ('product\s*[:=\-.]?\s*' || '\m' || lower(rtrim(r.product_name, 's'))) then v_prod := r.id; v_pname := r.product_name; psrc := 'message'; end if;
    end loop;
    if v_prod is null then amb := array_append(amb, 'more than one product named'::text); end if;
  elsif quote_ok then
    for r in select p.id, p.product_name from public.products p where p.active loop
      pw := lower(rtrim(r.product_name, 's'));
      rx := '\m(?:' || regexp_replace(pw, '([.*+?^${}()|\[\]\\])', '\\\1', 'g')
            || coalesce((select '|' || string_agg(regexp_replace(lower(x), '([.*+?^${}()|\[\]\\])', '\\\1', 'g'), '|') from jsonb_array_elements_text(dict -> pw) x), '') || ')s?\M';
      if nql ~ rx then v_prod := r.id; v_pname := r.product_name; psrc := 'replied-to request'; end if;
    end loop;
    if v_prod is not null then corr := array_append(corr, 'product taken from the replied-to request'::text); end if;
  end if;
  if v_prod is not null and psrc = 'message' and nl !~ 'product' then corr := array_append(corr, 'product read without a Product heading'::text); end if;
  if v_prod is not null and psrc = 'message' and nl ~ 'product\s*[:=\-.]?\s*\w+' and not exists (
       select 1 from public.products p where p.id = v_prod and nl ~ ('product\s*[:=\-.]?\s*' || lower(rtrim(p.product_name, 's')))) then
    corr := array_append(corr, 'product spelling variant mapped'::text); mist := array_append(mist, 'product spelled differently'::text);
  end if;

  has_header := nl ~ '(smp\s*)?daily\s*consumption' or nl ~ 'data\s*collection';
  has_instr := nl ~ 'please\s*reply';
  parsed := jsonb_array_length(pairs) > 0;
  reportlike := parsed or jsonb_array_length(bad) > 0 or k > 0 or mm > 0 or nl ~ '(^|\n)\s*\d{7,10}\s*[-:=,.\s]\s*\d{1,6}\s*$' and quote_ok;
  variant := case
    when has_header and has_instr then 'full_template'
    when has_header then 'no_instruction_line'
    when d is not null and v_prod is not null then 'no_header'
    when k > 0 and mm > 0 then 'labels_only'
    when nl ~ '^\s*\d{5,10}\s*[-:=,.\s]\s*\d{1,6}\s*$' then 'bare_pair'
    else 'free_text' end;
  conf := case
    when parsed and cardinality(amb) = 0 and jsonb_array_length(bad) = 0 and d is not null and v_prod is not null
         and corr::text !~ 'without its heading|without a' then 'high'
    when parsed and cardinality(amb) = 0 then 'medium'
    else 'low' end;

  return jsonb_build_object(
    'normalized', n, 'pairs', pairs, 'bad_emis', bad, 'parsed', parsed, 'reportlike', reportlike,
    'date', d, 'date_src', dsrc, 'product_id', v_prod, 'product', v_pname, 'product_src', psrc,
    'variant', variant, 'confidence', conf, 'ambiguity', to_jsonb(amb), 'mistakes', to_jsonb(mist), 'corrections', to_jsonb(corr),
    'fields', jsonb_build_object('date', d is not null, 'product', v_prod is not null, 'emis_8_digits', jsonb_array_length(pairs) > 0,
                                 'packs', mm > 0, 'header', has_header, 'instruction_line', has_instr));
end $fn$;

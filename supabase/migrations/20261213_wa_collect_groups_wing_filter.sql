-- wa_collect_groups.wing: optional wing filter (null = all). Applied by fn_wa_inv_build and fn_wa_inv_enqueue_due.
-- Karor tehsil group is set to 'M-EE' (132 male schools only; W-EE schools excluded).
-- Rollback: update wa_collect_groups set wing = null where group_jid = '120363405936554457@g.us';
alter table public.wa_collect_groups add column if not exists wing text;
-- Both functions' school selection became: where s.active and (g.wing is null or s.wing = g.wing) and (case when g.scope_type ...)
update public.wa_collect_groups set wing = 'M-EE' where group_jid = '120363405936554457@g.us';

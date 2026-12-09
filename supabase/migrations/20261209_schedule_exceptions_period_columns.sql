-- Applied live 2026-12-09. A vacation/long-break period is stored as one exception per consumption day of each product;
-- these columns tie those rows together so the admin screen shows/removes the whole period as one item.
alter table public.schedule_exceptions
  add column if not exists period_id uuid,
  add column if not exists period_from date,
  add column if not exists period_to date;
create index if not exists idx_schedule_exceptions_period on public.schedule_exceptions (period_id) where period_id is not null;

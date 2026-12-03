-- بازار پیوند ایران: تنظیمات کمیسیون دوطرفه
create table if not exists public.commission_settings (
 id boolean primary key default true check (id = true),
 buyer_rate numeric(5,2) not null default 1 check (buyer_rate between 0 and 100),
 supplier_rate numeric(5,2) not null default 2 check (supplier_rate between 0 and 100),
 updated_at timestamptz not null default now()
);
insert into public.commission_settings(id,buyer_rate,supplier_rate) values (true,1,2) on conflict (id) do nothing;
alter table public.commission_settings enable row level security;
drop policy if exists commission_settings_admin_only on public.commission_settings;
create policy commission_settings_admin_only on public.commission_settings for all to authenticated using (public.is_admin()) with check (public.is_admin());
grant select,insert,update on public.commission_settings to authenticated;
alter table public.deals add column if not exists buyer_commission_rate numeric(5,2) not null default 1 check (buyer_commission_rate between 0 and 100);
alter table public.deals add column if not exists supplier_commission_rate numeric(5,2) not null default 2 check (supplier_commission_rate between 0 and 100);
alter table public.deals add column if not exists buyer_commission_amount numeric(14,2) generated always as (round(agreed_amount * buyer_commission_rate / 100, 2)) stored;
alter table public.deals add column if not exists supplier_commission_amount numeric(14,2) generated always as (round(agreed_amount * supplier_commission_rate / 100, 2)) stored;
grant select,insert,update on public.deals to authenticated;

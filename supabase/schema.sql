-- بازار پیوند ایران: پایگاه داده اولیه Supabase
-- این فایل را در Supabase SQL Editor اجرا کنید.
create extension if not exists pgcrypto;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null default '',
  phone text,
  role text not null default 'buyer' check (role in ('buyer','supplier','admin')),
  created_at timestamptz not null default now()
);

create table if not exists public.suppliers (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null unique references public.profiles(id) on delete cascade,
  business_name text not null,
  categories text[] not null default '{}',
  service_cities text[] not null default '{}',
  description text,
  verified boolean not null default false,
  active boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.products (
  id uuid primary key default gen_random_uuid(),
  supplier_id uuid not null references public.suppliers(id) on delete cascade,
  name text not null,
  category text not null,
  unit text,
  price numeric(14,2),
  minimum_order numeric(14,2),
  city text,
  available boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.supply_requests (
  id uuid primary key default gen_random_uuid(),
  buyer_id uuid not null references public.profiles(id) on delete cascade,
  item_name text not null,
  category text not null,
  quantity text,
  city text not null,
  details text,
  status text not null default 'sent' check (status in ('sent','offers_received','completed','cancelled')),
  created_at timestamptz not null default now()
);

create table if not exists public.request_recipients (
  id uuid primary key default gen_random_uuid(),
  request_id uuid not null references public.supply_requests(id) on delete cascade,
  supplier_id uuid not null references public.suppliers(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending','viewed','responded','declined','expired')),
  sent_at timestamptz not null default now(),
  unique(request_id, supplier_id)
);

create table if not exists public.supplier_offers (
  id uuid primary key default gen_random_uuid(),
  request_id uuid not null references public.supply_requests(id) on delete cascade,
  supplier_id uuid not null references public.suppliers(id) on delete cascade,
  price numeric(14,2) not null check (price >= 0),
  quantity text,
  minimum_order text,
  delivery_terms text,
  valid_until date,
  notes text,
  created_at timestamptz not null default now(),
  unique(request_id, supplier_id)
);

create table if not exists public.deals (
  id uuid primary key default gen_random_uuid(),
  request_id uuid not null references public.supply_requests(id) on delete restrict,
  supplier_id uuid not null references public.suppliers(id) on delete restrict,
  agreed_amount numeric(14,2) not null check (agreed_amount >= 0),
  commission_rate numeric(5,2) not null default 0 check (commission_rate between 0 and 100),
  commission_amount numeric(14,2) generated always as (round(agreed_amount * commission_rate / 100, 2)) stored,
  status text not null default 'pending' check (status in ('pending','confirmed','completed','cancelled')),
  created_at timestamptz not null default now()
);

create index if not exists suppliers_matching_idx on public.suppliers using gin(categories);
create index if not exists suppliers_cities_idx on public.suppliers using gin(service_cities);
create index if not exists requests_buyer_idx on public.supply_requests(buyer_id, created_at desc);
create index if not exists recipients_supplier_idx on public.request_recipients(supplier_id, status);
create index if not exists offers_request_idx on public.supplier_offers(request_id);

-- ساخت پروفایل خریدار هنگام ثبت‌نام در Supabase Auth
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  insert into public.profiles(id, full_name, phone, role)
  values (
    new.id,
    coalesce(new.raw_user_meta_data->>'full_name',''),
    new.phone,
    'buyer'
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
after insert on auth.users
for each row execute procedure public.handle_new_user();

-- تابع امن تشخیص مدیر؛ کاربر عادی نمی‌تواند نقش خود را مدیر کند.
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role = 'admin'
  );
$$;

-- پس از ثبت درخواست، حداکثر ۵ تأمین‌کننده فعال و تأییدشده مرتبط انتخاب می‌شوند.
create or replace function public.match_request_to_suppliers()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  insert into public.request_recipients(request_id, supplier_id)
  select new.id, s.id
  from public.suppliers s
  where s.active = true
    and s.verified = true
    and new.category = any(s.categories)
    and (new.city = any(s.service_cities) or '*' = any(s.service_cities))
  order by s.created_at asc
  limit 5
  on conflict (request_id, supplier_id) do nothing;

  return new;
end;
$$;

drop trigger if exists on_supply_request_created on public.supply_requests;
create trigger on_supply_request_created
after insert on public.supply_requests
for each row execute procedure public.match_request_to_suppliers();

-- به‌روزرسانی وضعیت درخواست پس از ثبت پیشنهاد
create or replace function public.refresh_request_offer_status()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  update public.supply_requests
  set status = 'offers_received'
  where id = new.request_id and status = 'sent';
  update public.request_recipients
  set status = 'responded'
  where request_id = new.request_id and supplier_id = new.supplier_id;
  return new;
end;
$$;

drop trigger if exists on_supplier_offer_created on public.supplier_offers;
create trigger on_supplier_offer_created
after insert on public.supplier_offers
for each row execute procedure public.refresh_request_offer_status();

alter table public.profiles enable row level security;
alter table public.suppliers enable row level security;
alter table public.products enable row level security;
alter table public.supply_requests enable row level security;
alter table public.request_recipients enable row level security;
alter table public.supplier_offers enable row level security;
alter table public.deals enable row level security;

-- پروفایل: هر فرد فقط پروفایل خودش را می‌خواند و اطلاعات پایه خودش را ویرایش می‌کند.
drop policy if exists "profile_select_own_or_admin" on public.profiles;
create policy "profile_select_own_or_admin" on public.profiles
for select to authenticated using (id = auth.uid() or public.is_admin());

drop policy if exists "profile_update_own" on public.profiles;
create policy "profile_update_own" on public.profiles
for update to authenticated using (id = auth.uid() and role <> 'admin')
with check (id = auth.uid() and role <> 'admin');
-- کاربران عادی اجازه تغییر نقش یا شناسه پروفایل را ندارند.
revoke update on public.profiles from authenticated;
grant update (full_name, phone) on public.profiles to authenticated;

-- تأمین‌کننده‌ها: فهرست تأییدشده‌ها عمومی؛ مدیریت رکورد فقط برای صاحب آن و مدیر.
drop policy if exists "suppliers_public_verified" on public.suppliers;
create policy "suppliers_public_verified" on public.suppliers
for select to anon, authenticated using ((verified = true and active = true) or owner_id = auth.uid() or public.is_admin());

drop policy if exists "supplier_insert_self" on public.suppliers;
create policy "supplier_insert_self" on public.suppliers
for insert to authenticated with check (owner_id = auth.uid() and verified = false and active = false);

drop policy if exists "supplier_update_owner_or_admin" on public.suppliers;
create policy "supplier_update_owner_or_admin" on public.suppliers
for update to authenticated using (owner_id = auth.uid() or public.is_admin())
with check ((owner_id = auth.uid() and verified = false and active = false) or public.is_admin());

-- کالاها: کالای تأمین‌کننده تأییدشده عمومی است؛ مدیریت فقط برای صاحب کالا یا مدیر.
drop policy if exists "products_public_available" on public.products;
create policy "products_public_available" on public.products
for select to anon, authenticated using (
  available = true and exists (
    select 1 from public.suppliers s
    where s.id = supplier_id and s.active = true and s.verified = true
  )
  or exists (select 1 from public.suppliers s where s.id = request_recipients.supplier_id and s.owner_id = auth.uid())
  or public.is_admin()
);

drop policy if exists "products_insert_owner" on public.products;
create policy "products_insert_owner" on public.products
for insert to authenticated with check (
  exists (select 1 from public.suppliers s where s.id = supplier_id and s.owner_id = auth.uid())
  or public.is_admin()
);

drop policy if exists "products_update_owner" on public.products;
create policy "products_update_owner" on public.products
for update to authenticated using (
  exists (select 1 from public.suppliers s where s.id = supplier_id and s.owner_id = auth.uid())
  or public.is_admin()
) with check (
  exists (select 1 from public.suppliers s where s.id = supplier_id and s.owner_id = auth.uid())
  or public.is_admin()
);

-- درخواست‌ها: خریدار فقط درخواست‌های خودش؛ تأمین‌کننده فقط درخواست تخصیص‌یافته به خودش.
drop policy if exists "requests_read_buyer_supplier_admin" on public.supply_requests;
create policy "requests_read_buyer_supplier_admin" on public.supply_requests
for select to authenticated using (
  buyer_id = auth.uid()
  or exists (
    select 1 from public.request_recipients rr
    join public.suppliers s on s.id = rr.supplier_id
    where rr.request_id = supply_requests.id and s.owner_id = auth.uid()
  )
  or public.is_admin()
);

drop policy if exists "requests_insert_buyer" on public.supply_requests;
create policy "requests_insert_buyer" on public.supply_requests
for insert to authenticated with check (buyer_id = auth.uid());

drop policy if exists "requests_update_buyer_admin" on public.supply_requests;
create policy "requests_update_buyer_admin" on public.supply_requests
for update to authenticated using (buyer_id = auth.uid() or public.is_admin())
with check (buyer_id = auth.uid() or public.is_admin());

-- تخصیص‌ها فقط برای تأمین‌کننده مربوط و خریدار صاحب درخواست قابل مشاهده است.
drop policy if exists "recipients_read_parties" on public.request_recipients;
create policy "recipients_read_parties" on public.request_recipients
for select to authenticated using (
  exists (select 1 from public.suppliers s where s.id = supplier_id and s.owner_id = auth.uid())
  or exists (select 1 from public.supply_requests r where r.id = request_recipients.request_id and r.buyer_id = auth.uid())
  or public.is_admin()
);

-- پیشنهادها: تأمین‌کننده تخصیص‌یافته پیشنهاد خودش را ثبت می‌کند؛ طرفین همان درخواست آن را می‌بینند.
drop policy if exists "offers_read_parties" on public.supplier_offers;
create policy "offers_read_parties" on public.supplier_offers
for select to authenticated using (
  exists (select 1 from public.supply_requests r where r.id = supplier_offers.request_id and r.buyer_id = auth.uid())
  or exists (select 1 from public.suppliers s where s.id = supplier_offers.supplier_id and s.owner_id = auth.uid())
  or public.is_admin()
);

drop policy if exists "offers_insert_assigned_supplier" on public.supplier_offers;
create policy "offers_insert_assigned_supplier" on public.supplier_offers
for insert to authenticated with check (
  exists (
    select 1 from public.request_recipients rr
    join public.suppliers s on s.id = rr.supplier_id
    where rr.request_id = supplier_offers.request_id
      and rr.supplier_id = supplier_offers.supplier_id
      and s.owner_id = auth.uid()
      and rr.status in ('pending','viewed')
  )
);

-- معامله فقط برای طرفین درخواست یا مدیر قابل مشاهده است؛ ایجاد و تغییر فعلاً توسط مدیر.
drop policy if exists "deals_read_parties_admin" on public.deals;
create policy "deals_read_parties_admin" on public.deals
for select to authenticated using (
  exists (select 1 from public.supply_requests r where r.id = deals.request_id and r.buyer_id = auth.uid())
  or exists (select 1 from public.suppliers s where s.id = deals.supplier_id and s.owner_id = auth.uid())
  or public.is_admin()
);

drop policy if exists "deals_admin_manage" on public.deals;
create policy "deals_admin_manage" on public.deals
for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- دسترسی عمومی به داده‌های حساس یا نوشتن بدون ورود فعال نیست.


-- توابع کمکی SECURITY DEFINER برای جلوگیری از چرخه بازگشتی بین سیاست‌های RLS
create or replace function public.is_supplier_owner(_supplier_id uuid)
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (
    select 1 from public.suppliers s
    where s.id = _supplier_id and s.owner_id = auth.uid()
  );
$$;

create or replace function public.is_request_buyer(_request_id uuid)
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (
    select 1 from public.supply_requests r
    where r.id = _request_id and r.buyer_id = auth.uid()
  );
$$;

create or replace function public.is_assigned_supplier(_request_id uuid)
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (
    select 1
    from public.request_recipients rr
    join public.suppliers s on s.id = rr.supplier_id
    where rr.request_id = _request_id and s.owner_id = auth.uid()
  );
$$;

-- جایگزینی سیاست‌های وابسته به یکدیگر با توابع امن بالا
drop policy if exists "requests_read_buyer_supplier_admin" on public.supply_requests;
create policy "requests_read_buyer_supplier_admin" on public.supply_requests
for select to authenticated using (
  buyer_id = auth.uid() or public.is_assigned_supplier(id) or public.is_admin()
);

drop policy if exists "recipients_read_parties" on public.request_recipients;
create policy "recipients_read_parties" on public.request_recipients
for select to authenticated using (
  public.is_supplier_owner(supplier_id)
  or public.is_request_buyer(request_id)
  or public.is_admin()
);

drop policy if exists "offers_read_parties" on public.supplier_offers;
create policy "offers_read_parties" on public.supplier_offers
for select to authenticated using (
  public.is_request_buyer(request_id)
  or public.is_supplier_owner(supplier_id)
  or public.is_admin()
);

drop policy if exists "offers_insert_assigned_supplier" on public.supplier_offers;
create policy "offers_insert_assigned_supplier" on public.supplier_offers
for insert to authenticated with check (
  exists (
    select 1 from public.request_recipients rr
    where rr.request_id = supplier_offers.request_id
      and rr.supplier_id = supplier_offers.supplier_id
      and rr.status in ('pending','viewed')
  )
  and public.is_supplier_owner(supplier_id)
);

drop policy if exists "deals_read_parties_admin" on public.deals;
create policy "deals_read_parties_admin" on public.deals
for select to authenticated using (
  public.is_request_buyer(request_id)
  or public.is_supplier_owner(supplier_id)
  or public.is_admin()
);

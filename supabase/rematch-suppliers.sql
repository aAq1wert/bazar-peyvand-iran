-- بازار پیوند ایران: اصلاح تطبیق تأمین‌کنندگان و بررسی دوباره درخواست‌های قبلی
-- این فایل را یک‌بار در Supabase > SQL Editor اجرا کنید.

create or replace function public.match_request_to_suppliers()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  matched_count integer;
begin
  insert into public.request_recipients(request_id, supplier_id)
  select new.id, s.id
  from public.suppliers s
  where s.active = true
    and s.verified = true
    and exists (
      select 1 from unnest(s.categories) c
      where lower(replace(replace(trim(c), 'ي', 'ی'), 'ك', 'ک')) =
            lower(replace(replace(trim(new.category), 'ي', 'ی'), 'ك', 'ک'))
    )
    and (
      exists (
        select 1 from unnest(s.service_cities) city
        where lower(replace(replace(trim(city), 'ي', 'ی'), 'ك', 'ک')) =
              lower(replace(replace(trim(new.city), 'ي', 'ی'), 'ك', 'ک'))
      )
      or '*' = any(s.service_cities)
      or 'سراسر ایران' = any(s.service_cities)
    )
  order by s.created_at asc
  limit 5
  on conflict (request_id, supplier_id) do nothing;

  select count(*) into matched_count
  from public.request_recipients rr
  where rr.request_id = new.id;

  update public.supply_requests
  set status = case when matched_count = 0 then 'waiting_suppliers' else 'sent' end
  where id = new.id;

  return new;
end;
$$;

create or replace function public.match_waiting_requests_for_supplier()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  req record;
  current_count integer;
begin
  if new.active = true and new.verified = true then
    for req in
      select r.id, r.category, r.city
      from public.supply_requests r
      where r.status in ('waiting_suppliers','sent','offers_received')
        and exists (
          select 1 from unnest(new.categories) c
          where lower(replace(replace(trim(c), 'ي', 'ی'), 'ك', 'ک')) =
                lower(replace(replace(trim(r.category), 'ي', 'ی'), 'ك', 'ک'))
        )
        and (
          exists (
            select 1 from unnest(new.service_cities) city
            where lower(replace(replace(trim(city), 'ي', 'ی'), 'ك', 'ک')) =
                  lower(replace(replace(trim(r.city), 'ي', 'ی'), 'ك', 'ک'))
          )
          or '*' = any(new.service_cities)
          or 'سراسر ایران' = any(new.service_cities)
        )
      order by r.created_at asc
    loop
      select count(*) into current_count
      from public.request_recipients rr
      where rr.request_id = req.id;

      if current_count < 5 then
        insert into public.request_recipients(request_id, supplier_id)
        values (req.id, new.id)
        on conflict (request_id, supplier_id) do nothing;

        select count(*) into current_count
        from public.request_recipients rr
        where rr.request_id = req.id;

        update public.supply_requests r
        set status = case
          when exists (select 1 from public.supplier_offers o where o.request_id = r.id)
            then 'offers_received'
          when current_count > 0 then 'sent'
          else 'waiting_suppliers'
        end
        where r.id = req.id;
      end if;
    end loop;
  end if;
  return new;
end;
$$;

drop trigger if exists on_supplier_approved_match_waiting on public.suppliers;
create trigger on_supplier_approved_match_waiting
after insert or update on public.suppliers
for each row
execute function public.match_waiting_requests_for_supplier();

create or replace function public.rematch_open_requests()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  req record;
  current_count integer;
  added_count integer := 0;
  inserted_count integer;
begin
  for req in
    select r.id, r.category, r.city
    from public.supply_requests r
    where r.status in ('waiting_suppliers','sent','offers_received')
    order by r.created_at asc
  loop
    select count(*) into current_count
    from public.request_recipients rr
    where rr.request_id = req.id;

    if current_count < 5 then
      insert into public.request_recipients(request_id, supplier_id)
      select req.id, s.id
      from public.suppliers s
      where s.active = true
        and s.verified = true
        and exists (
          select 1 from unnest(s.categories) c
          where lower(replace(replace(trim(c), 'ي', 'ی'), 'ك', 'ک')) =
                lower(replace(replace(trim(req.category), 'ي', 'ی'), 'ك', 'ک'))
        )
        and (
          exists (
            select 1 from unnest(s.service_cities) city
            where lower(replace(replace(trim(city), 'ي', 'ی'), 'ك', 'ک')) =
                  lower(replace(replace(trim(req.city), 'ي', 'ی'), 'ك', 'ک'))
          )
          or '*' = any(s.service_cities)
          or 'سراسر ایران' = any(s.service_cities)
        )
        and not exists (
          select 1 from public.request_recipients rr
          where rr.request_id = req.id and rr.supplier_id = s.id
        )
      order by s.created_at asc
      limit (5 - current_count)
      on conflict (request_id, supplier_id) do nothing;

      get diagnostics inserted_count = row_count;
      added_count := added_count + inserted_count;
    end if;

    select count(*) into current_count
    from public.request_recipients rr
    where rr.request_id = req.id;

    update public.supply_requests r
    set status = case
      when exists (select 1 from public.supplier_offers o where o.request_id = r.id)
        then 'offers_received'
      when current_count > 0 then 'sent'
      else 'waiting_suppliers'
    end
    where r.id = req.id;
  end loop;

  return added_count;
end;
$$;

create or replace function public.register_supplier_product(
  p_seller text,
  p_phone text,
  p_item text,
  p_category text,
  p_price numeric,
  p_unit text,
  p_city text
)
returns table(supplier_id uuid, product_id uuid)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user_id uuid := auth.uid();
  v_supplier_id uuid;
  v_product_id uuid;
  v_city text := coalesce(nullif(trim(p_city), ''), 'یزد');
begin
  if v_user_id is null then
    raise exception 'ابتدا وارد حساب کاربری شوید';
  end if;
  if nullif(trim(p_seller), '') is null
     or nullif(trim(p_item), '') is null
     or nullif(trim(p_category), '') is null then
    raise exception 'نام فروشنده، کالا و دسته‌بندی الزامی است';
  end if;

  select s.id into v_supplier_id
  from public.suppliers s
  where s.owner_id = v_user_id
  limit 1;

  if v_supplier_id is null then
    insert into public.suppliers(owner_id, business_name, categories, service_cities, description)
    values (v_user_id, trim(p_seller), array[trim(p_category)], array[v_city], 'تماس: ' || coalesce(trim(p_phone), ''))
    returning id into v_supplier_id;
  else
    update public.suppliers s
    set business_name = trim(p_seller),
        categories = array(
          select distinct t.value
          from unnest(coalesce(s.categories, array[]::text[]) || array[trim(p_category)]) as t(value)
        ),
        service_cities = array(
          select distinct t.value
          from unnest(coalesce(s.service_cities, array[]::text[]) || array[v_city]) as t(value)
        ),
        description = 'تماس: ' || coalesce(trim(p_phone), '')
    where s.id = v_supplier_id;
  end if;

  insert into public.products(supplier_id, name, category, unit, price, city)
  values (v_supplier_id, trim(p_item), trim(p_category), nullif(trim(p_unit), ''), p_price, v_city)
  returning id into v_product_id;

  return query select v_supplier_id, v_product_id;
end;
$$;

-- محدودسازی اجرای RPCها: تطبیق سراسری فقط هنگام اجرای مدیر پایگاه داده انجام شود.
revoke all on function public.rematch_open_requests() from public, anon, authenticated;

-- ساختار دقیق‌تر اطلاعات کالای فروشنده
alter table public.products alter column minimum_order type text using minimum_order::text;
alter table public.products add column if not exists sales_type text not null default 'عمده';

-- نسخه قبلی RPC حذف می‌شود تا فرم جدید نوع فروش و حداقل سفارش را جداگانه ذخیره کند.
drop function if exists public.register_supplier_product(text,text,text,text,numeric,text,text);

create or replace function public.register_supplier_product(
  p_seller text,
  p_phone text,
  p_item text,
  p_category text,
  p_price numeric,
  p_unit text,
  p_minimum_order text,
  p_sales_type text,
  p_city text
)
returns table(supplier_id uuid, product_id uuid)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user_id uuid := auth.uid();
  v_supplier_id uuid;
  v_product_id uuid;
  v_city text := coalesce(nullif(trim(p_city), ''), 'یزد');
begin
  if v_user_id is null then
    raise exception 'ابتدا وارد حساب کاربری شوید';
  end if;
  if nullif(trim(p_seller), '') is null
     or nullif(trim(p_item), '') is null
     or nullif(trim(p_category), '') is null then
    raise exception 'نام فروشنده، کالا و دسته‌بندی الزامی است';
  end if;
  if p_price is not null and p_price < 0 then
    raise exception 'قیمت نمی‌تواند منفی باشد';
  end if;

  select s.id into v_supplier_id
  from public.suppliers s
  where s.owner_id = v_user_id
  limit 1;

  if v_supplier_id is null then
    insert into public.suppliers(owner_id, business_name, categories, service_cities, description)
    values (v_user_id, trim(p_seller), array[trim(p_category)], array[v_city], 'تماس: ' || coalesce(trim(p_phone), ''))
    returning id into v_supplier_id;
  else
    update public.suppliers s
    set business_name = trim(p_seller),
        categories = array(
          select distinct t.value
          from unnest(coalesce(s.categories, array[]::text[]) || array[trim(p_category)]) as t(value)
        ),
        service_cities = array(
          select distinct t.value
          from unnest(coalesce(s.service_cities, array[]::text[]) || array[v_city]) as t(value)
        ),
        description = 'تماس: ' || coalesce(trim(p_phone), '')
    where s.id = v_supplier_id;
  end if;

  insert into public.products(supplier_id, name, category, unit, price, minimum_order, sales_type, city)
  values (
    v_supplier_id, trim(p_item), trim(p_category), nullif(trim(p_unit), ''),
    p_price, nullif(trim(p_minimum_order), ''),
    coalesce(nullif(trim(p_sales_type), ''), 'عمده'), v_city
  )
  returning id into v_product_id;

  return query select v_supplier_id, v_product_id;
end;
$$;

revoke all on function public.register_supplier_product(text,text,text,text,numeric,text,text,text,text) from public, anon;
grant execute on function public.register_supplier_product(text,text,text,text,numeric,text,text,text,text) to authenticated;

-- این فراخوانی در SQL Editor با نقش مالک اجرا می‌شود.
select public.rematch_open_requests() as new_supplier_assignments;

-- بازار پیوند ایران: تکمیل ارسال درخواست، پنل تأمین‌کننده و پیشنهاد قیمت
-- این فایل را یک‌بار در Supabase > SQL Editor اجرا کنید.

-- وضعیت انتظار برای درخواست‌هایی که هنوز تأمین‌کننده مناسب ندارند
alter table public.supply_requests drop constraint if exists supply_requests_status_check;
alter table public.supply_requests
  add constraint supply_requests_status_check
  check (status in ('sent','waiting_suppliers','offers_received','completed','cancelled'));

-- تطبیق دقیق دسته و محدوده شهر؛ حداکثر ۵ تأمین‌کننده برای هر درخواست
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
      where lower(trim(c)) = lower(trim(new.category))
    )
    and (
      exists (select 1 from unnest(s.service_cities) city where lower(trim(city)) = lower(trim(new.city)))
      or '*' = any(s.service_cities)
      or 'سراسر ایران' = any(s.service_cities)
    )
  order by s.created_at asc
  limit 5
  on conflict (request_id, supplier_id) do nothing;

  select count(*) into matched_count
  from public.request_recipients rr where rr.request_id = new.id;

  update public.supply_requests
  set status = case when matched_count = 0 then 'waiting_suppliers' else 'sent' end
  where id = new.id;

  return new;
end;
$$;

drop trigger if exists on_supply_request_created on public.supply_requests;
create trigger on_supply_request_created
after insert on public.supply_requests
for each row execute function public.match_request_to_suppliers();

-- وقتی تأمین‌کننده جدید تأیید شد، درخواست‌های منتظر را تا سقف ۵ گیرنده تکمیل کن.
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
  if new.active = true and new.verified = true
     and (old.active is distinct from new.active or old.verified is distinct from new.verified) then
    for req in
      select r.id, r.category, r.city
      from public.supply_requests r
      where r.status in ('waiting_suppliers','sent')
        and exists (
          select 1 from unnest(new.categories) c
          where lower(trim(c)) = lower(trim(r.category))
        )
        and (
          exists (select 1 from unnest(new.service_cities) city where lower(trim(city)) = lower(trim(r.city)))
          or '*' = any(new.service_cities)
          or 'سراسر ایران' = any(new.service_cities)
        )
      order by r.created_at asc
    loop
      select count(*) into current_count
      from public.request_recipients rr where rr.request_id = req.id;

      if current_count < 5 then
        insert into public.request_recipients(request_id, supplier_id)
        values (req.id, new.id)
        on conflict (request_id, supplier_id) do nothing;

        update public.supply_requests
        set status = 'sent'
        where id = req.id
          and exists (select 1 from public.request_recipients rr where rr.request_id = req.id);
      end if;
    end loop;
  end if;
  return new;
end;
$$;

drop trigger if exists on_supplier_approved_match_waiting on public.suppliers;
create trigger on_supplier_approved_match_waiting
after update of active, verified on public.suppliers
for each row execute function public.match_waiting_requests_for_supplier();

-- تأمین‌کننده فقط وضعیت مشاهده درخواست تخصیص‌یافته خودش را تغییر دهد.
drop policy if exists "recipient_update_assigned_supplier" on public.request_recipients;
create policy "recipient_update_assigned_supplier"
on public.request_recipients
for update to authenticated
using (public.is_supplier_owner(supplier_id))
with check (public.is_supplier_owner(supplier_id));

-- تأمین‌کننده بتواند پیشنهاد خودش را در صورت نیاز اصلاح کند.
drop policy if exists "offers_update_assigned_supplier" on public.supplier_offers;
create policy "offers_update_assigned_supplier"
on public.supplier_offers
for update to authenticated
using (public.is_supplier_owner(supplier_id))
with check (public.is_supplier_owner(supplier_id));

-- ایندکس‌های کمکی
create index if not exists request_recipients_request_idx
  on public.request_recipients(request_id, supplier_id);
create index if not exists supplier_offers_supplier_idx
  on public.supplier_offers(supplier_id, created_at desc);

-- به‌روزرسانی وضعیت درخواست پس از دریافت پیشنهاد (قابل اجرای مجدد)
create or replace function public.refresh_request_offer_status()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.supply_requests
  set status = 'offers_received'
  where id = new.request_id and status in ('sent','waiting_suppliers');

  update public.request_recipients
  set status = 'responded'
  where request_id = new.request_id and supplier_id = new.supplier_id;

  return new;
end;
$$;

drop trigger if exists on_supplier_offer_created on public.supplier_offers;
create trigger on_supplier_offer_created
after insert or update on public.supplier_offers
for each row execute function public.refresh_request_offer_status();

-- مجوزهای لازم برای عملیات کاربری تحت RLS
grant select, insert, update on public.request_recipients to authenticated;
grant select, insert, update on public.supplier_offers to authenticated;
grant select, insert, update on public.supply_requests to authenticated;
grant select, insert, update on public.suppliers to authenticated;
grant select, insert, update on public.products to authenticated;

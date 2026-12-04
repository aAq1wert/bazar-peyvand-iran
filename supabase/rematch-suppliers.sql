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
      select 1
      from unnest(s.categories) c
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

select public.rematch_open_requests() as new_supplier_assignments;

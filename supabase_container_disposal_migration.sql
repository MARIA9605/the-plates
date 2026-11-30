-- Run in the existing Supabase project before deploying the updated app.
alter table public.service_days
  add column if not exists is_holiday boolean not null default false;

drop policy if exists "public reads open dates" on public.service_days;
create policy "public reads open dates" on public.service_days for select using (
  ordering_open = true or is_holiday = true
);

alter table public.orders
  add column if not exists disposable_container boolean not null default false;

drop function if exists public.place_meal_order(date, text, text, text, jsonb);
create or replace function public.place_meal_order(
  p_service_date date,
  p_customer_name text,
  p_phone text,
  p_delivery_address text,
  p_items jsonb,
  p_disposable_container boolean
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  d service_days;
  item jsonb;
  m menu_items;
  qty integer := 0;
  total numeric := 0;
  o orders;
  code text;
  deadline timestamptz;
begin
  if p_disposable_container is null then
    raise exception 'Choose whether you need a disposable container.';
  end if;
  select * into d from service_days where service_date = p_service_date for update;
  if not found then
    raise exception 'Ordering is not open for this date.';
  end if;
  if d.is_holiday then
    raise exception 'This service date is a holiday.';
  end if;
  if not d.ordering_open then
    raise exception 'Ordering is not open for this date.';
  end if;
  deadline := ((p_service_date - 1) + time '21:00') at time zone 'Asia/Kolkata';
  if now() >= deadline then
    raise exception 'Orders for this date closed at 9:00 PM on the previous day.';
  end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Choose at least one plate.';
  end if;
  for item in select * from jsonb_array_elements(p_items) loop
    select * into m from menu_items
    where id = (item->>'menu_item_id')::uuid
      and service_date = p_service_date
      and enabled = true;
    if not found then
      raise exception 'A selected menu item is no longer available. Please refresh the menu.';
    end if;
    if (item->>'quantity')::integer < 1 then
      raise exception 'Quantity must be at least one.';
    end if;
    qty := qty + (item->>'quantity')::integer;
    total := total + m.price * (item->>'quantity')::integer;
  end loop;
  if p_disposable_container then
    total := total + 10;
  end if;
  if d.booked_meals + qty > d.capacity then
    raise exception 'Only % plate(s) are remaining for today. Please adjust your quantity to continue.',
      greatest(0, d.capacity - d.booked_meals);
  end if;
  code := 'TP-' || to_char(now() at time zone 'Asia/Kolkata', 'YYMMDD') || '-' ||
    upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12));
  insert into orders(
    order_code, service_date, customer_name, phone, delivery_address,
    total_quantity, total_amount, disposable_container
  )
  values (
    code, p_service_date, trim(p_customer_name), trim(p_phone),
    nullif(trim(p_delivery_address), ''), qty, total, p_disposable_container
  )
  returning * into o;
  for item in select * from jsonb_array_elements(p_items) loop
    select * into m from menu_items where id = (item->>'menu_item_id')::uuid;
    insert into order_items(order_id, menu_item_id, item_name, unit_price, quantity, line_total)
    values (
      o.id, m.id, m.name, m.price, (item->>'quantity')::integer,
      m.price * (item->>'quantity')::integer
    );
  end loop;
  update service_days set booked_meals = booked_meals + qty where service_date = p_service_date;
  return jsonb_build_object('order_code', o.order_code, 'total_amount', o.total_amount);
end;
$$;
grant execute on function public.place_meal_order(date, text, text, text, jsonb, boolean) to anon, authenticated;

create or replace function public.set_service_day_holiday(
  p_service_date date,
  p_is_holiday boolean
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  cancelled_order_count integer := 0;
begin
  if not is_kitchen_admin() then
    raise exception 'Not authorized';
  end if;
  if p_service_date is null or p_is_holiday is null then
    raise exception 'A service date and holiday choice are required.';
  end if;

  if p_is_holiday then
    perform o.id
    from public.orders o
    where o.service_date = p_service_date and o.order_status = 'accepted'
    order by o.id
    for update;
  end if;

  insert into public.service_days(service_date, ordering_open, is_holiday)
  values (p_service_date, false, p_is_holiday)
  on conflict (service_date) do nothing;

  perform 1 from public.service_days where service_date = p_service_date for update;

  if p_is_holiday then
    update public.orders
    set order_status = 'cancelled'
    where service_date = p_service_date and order_status = 'accepted';
    get diagnostics cancelled_order_count = row_count;
    update public.service_days
    set is_holiday = true, ordering_open = false, booked_meals = 0
    where service_date = p_service_date;
  else
    update public.service_days
    set is_holiday = false, ordering_open = false
    where service_date = p_service_date;
  end if;

  return jsonb_build_object(
    'is_holiday', p_is_holiday,
    'cancelled_orders', cancelled_order_count
  );
end;
$$;
revoke all on function public.set_service_day_holiday(date, boolean) from public;
grant execute on function public.set_service_day_holiday(date, boolean) to authenticated;

notify pgrst, 'reload schema';

-- Run this once in the Supabase SQL Editor.
create extension if not exists pgcrypto;

create table if not exists public.kitchen_admins (
  user_id uuid primary key references auth.users(id) on delete cascade
);
create table if not exists public.service_days (
  service_date date primary key,
  capacity integer not null default 5 check (capacity >= 0),
  booked_meals integer not null default 0 check (booked_meals >= 0),
  ordering_open boolean not null default false,
  is_holiday boolean not null default false,
  created_at timestamptz not null default now(),
  check (capacity >= booked_meals),
  check (extract(dow from service_date) in (2, 3, 4))
);
create table if not exists public.menu_items (
  id uuid primary key default gen_random_uuid(),
  service_date date not null unique references public.service_days(service_date) on delete cascade,
  name text not null check (char_length(name) between 1 and 100),
  description text,
  price numeric(10,2) not null check(price > 0),
  enabled boolean not null default true,
  created_at timestamptz not null default now()
);
create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  order_code text unique not null,
  service_date date not null references public.service_days(service_date),
  customer_name text not null,
  phone text not null,
  delivery_address text,
  total_quantity integer not null check(total_quantity > 0),
  total_amount numeric(10,2) not null check(total_amount > 0),
  disposable_container boolean not null default false,
  payment_status text not null default 'pending' check(payment_status in ('pending', 'paid')),
  order_status text not null default 'accepted' check(order_status in ('accepted', 'cancelled')),
  created_at timestamptz not null default now()
);

create or replace function public.enforce_ordering_deadline()
returns trigger
language plpgsql
set search_path = public
as $$
declare
  deadline timestamptz;
begin
  deadline := ((new.service_date - 1) + time '21:00') at time zone 'Asia/Kolkata';
  if now() >= deadline then
    raise exception 'Orders for this date closed at 9:00 PM on the previous day.';
  end if;
  new.order_code := 'TP-' || to_char(now() at time zone 'Asia/Kolkata', 'YYMMDD') || '-' ||
    upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12));
  return new;
end;
$$;
drop trigger if exists enforce_ordering_deadline on public.orders;
create trigger enforce_ordering_deadline
before insert on public.orders
for each row execute function public.enforce_ordering_deadline();

create table if not exists public.order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  menu_item_id uuid,
  item_name text not null,
  unit_price numeric(10,2) not null,
  quantity integer not null check(quantity > 0),
  line_total numeric(10,2) not null
);

alter table public.kitchen_admins enable row level security;
alter table public.service_days enable row level security;
alter table public.menu_items enable row level security;
alter table public.orders enable row level security;
alter table public.order_items enable row level security;

create or replace function public.is_kitchen_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$ select exists(select 1 from kitchen_admins where user_id = auth.uid()) $$;

create policy "public reads open dates" on public.service_days for select using (
  ordering_open = true or is_holiday = true
);
create policy "admins manage dates" on public.service_days for all using (is_kitchen_admin()) with check (is_kitchen_admin());
create policy "public reads enabled menu" on public.menu_items for select using (
  enabled = true and exists(
    select 1 from service_days d
    where d.service_date = menu_items.service_date and d.ordering_open
  )
);
create policy "admins manage menu" on public.menu_items for all using (is_kitchen_admin()) with check (is_kitchen_admin());
create policy "admins read orders" on public.orders for select using (is_kitchen_admin());
create policy "admins update orders" on public.orders for update using (is_kitchen_admin()) with check (is_kitchen_admin());
create policy "admins read order items" on public.order_items for select using (is_kitchen_admin());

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

create or replace function public.cancel_customer_order(p_order_code text, p_phone text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  o orders;
  deadline timestamptz;
  normalized_phone text;
begin
  normalized_phone := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
  if length(normalized_phone) < 8 then
    raise exception 'Enter the phone number used for this order.';
  end if;

  select * into o
  from orders
  where order_code = upper(trim(coalesce(p_order_code, '')))
    and regexp_replace(phone, '[^0-9]', '', 'g') = normalized_phone
  for update;

  if not found then
    raise exception 'We could not find an order matching that ID and phone number.';
  end if;
  if o.order_status = 'cancelled' then
    return jsonb_build_object('status', 'cancelled', 'message', 'This order has already been cancelled.');
  end if;

  deadline := ((o.service_date - 1) + time '21:00') at time zone 'Asia/Kolkata';
  if now() >= deadline then
    raise exception 'Cancellation is no longer available. Orders can be cancelled until 9:00 PM IST on the day before service.';
  end if;

  perform 1 from service_days where service_date = o.service_date for update;
  if not found then
    raise exception 'The service date for this order could not be found.';
  end if;

  update orders set order_status = 'cancelled' where id = o.id;
  update service_days
  set booked_meals = greatest(0, booked_meals - o.total_quantity)
  where service_date = o.service_date;

  return jsonb_build_object(
    'status', 'cancelled',
    'message', 'Your order has been cancelled and the plates released back to available capacity.'
  );
end;
$$;
revoke all on function public.cancel_customer_order(text, text) from public;
grant execute on function public.cancel_customer_order(text, text) to anon, authenticated;

create or replace function public.cancel_order_and_release(p_order_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  o orders;
  d service_days;
begin
  if not is_kitchen_admin() then
    raise exception 'Not authorized';
  end if;
  select * into o from orders where id = p_order_id for update;
  if not found then
    raise exception 'Order not found';
  end if;
  if o.order_status = 'cancelled' then
    return;
  end if;
  select * into d from service_days where service_date = o.service_date for update;
  update orders set order_status = 'cancelled' where id = o.id;
  update service_days
  set booked_meals = greatest(0, booked_meals - o.total_quantity)
  where service_date = o.service_date;
end;
$$;
grant execute on function public.cancel_order_and_release(uuid) to authenticated;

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

-- Create an admin user in Authentication > Users, then add that user with:
-- insert into public.kitchen_admins(user_id)
-- select id from auth.users where email = 'YOUR_ADMIN_EMAIL';

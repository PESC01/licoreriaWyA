create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  role text not null default 'seller' check (role in ('admin', 'seller')),
  created_at timestamptz not null default now()
);

create table if not exists public.business_state (
  id integer primary key check (id = 1),
  payload jsonb not null,
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users(id)
);

alter table public.profiles enable row level security;
alter table public.business_state enable row level security;

revoke all on public.profiles from anon, authenticated;
revoke all on public.business_state from anon, authenticated;
grant select on public.profiles to authenticated;

drop policy if exists "Users can read their own profile" on public.profiles;
create policy "Users can read their own profile"
  on public.profiles for select to authenticated
  using (id = (select auth.uid()));

create or replace function public.create_profile_for_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, role) values (new.id, 'seller')
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists create_profile_after_signup on auth.users;
create trigger create_profile_after_signup
  after insert on auth.users
  for each row execute function public.create_profile_for_new_user();

create or replace function public.load_app_data()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_role text;
  v_payload jsonb;
  v_updated_at timestamptz;
begin
  select role into v_role from public.profiles where id = (select auth.uid());
  if v_role is null then
    raise exception 'User profile not found';
  end if;

  select payload, updated_at
    into v_payload, v_updated_at
    from public.business_state
    where id = 1;
  if v_payload is null then
    return null;
  end if;
  if v_role = 'admin' then
    return jsonb_build_object('payload', v_payload, 'version', v_updated_at);
  end if;

  v_payload := jsonb_set(
    v_payload,
    '{products}',
    coalesce(
      (select jsonb_agg(item - 'cost') from jsonb_array_elements(v_payload->'products') item),
      '[]'::jsonb
    )
  );
  v_payload := jsonb_set(
    v_payload,
    '{sales}',
    coalesce(
      (select jsonb_agg(item - 'profit') from jsonb_array_elements(v_payload->'sales') item),
      '[]'::jsonb
    )
  );
  v_payload := jsonb_set(v_payload, '{purchases}', '[]'::jsonb);
  return jsonb_build_object('payload', v_payload, 'version', v_updated_at);
end;
$$;

create or replace function public.save_app_data(
  p_payload jsonb,
  p_expected_updated_at timestamptz
)
returns timestamptz
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_updated_at timestamptz;
begin
  if not exists (
    select 1 from public.profiles
    where id = (select auth.uid()) and role = 'admin'
  ) then
    raise exception 'Only administrators can update business data';
  end if;
  if jsonb_typeof(p_payload) is distinct from 'object'
     or jsonb_typeof(p_payload->'products') is distinct from 'array'
     or jsonb_typeof(p_payload->'sales') is distinct from 'array'
     or jsonb_typeof(p_payload->'purchases') is distinct from 'array'
     or jsonb_typeof(p_payload->'cash') is distinct from 'object' then
    raise exception 'Invalid business data';
  end if;

  if p_expected_updated_at is null then
    insert into public.business_state (id, payload, updated_at, updated_by)
    values (1, p_payload, clock_timestamp(), (select auth.uid()))
    on conflict (id) do nothing
    returning updated_at into v_updated_at;
  else
    update public.business_state
      set payload = p_payload,
          updated_at = clock_timestamp(),
          updated_by = (select auth.uid())
      where id = 1 and updated_at = p_expected_updated_at
      returning updated_at into v_updated_at;
  end if;
  if v_updated_at is null then
    raise exception 'Business data changed in another session. Reload and retry.';
  end if;
  return v_updated_at;
end;
$$;

create or replace function public.register_sale(
  p_product_id text,
  p_quantity integer,
  p_payment text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_payload jsonb;
  v_product jsonb;
  v_stock integer;
  v_cost numeric;
  v_price numeric;
  v_sale jsonb;
begin
  if not exists (
    select 1 from public.profiles
    where id = (select auth.uid()) and role in ('admin', 'seller')
  ) then
    raise exception 'Not authorized';
  end if;
  if p_quantity is null or p_quantity < 1 or p_payment is null
     or p_payment not in ('Efectivo', 'Tarjeta', 'Transferencia') then
    raise exception 'Invalid sale';
  end if;

  select payload into v_payload
    from public.business_state
    where id = 1
    for update;
  if v_payload is null then
    raise exception 'Business data has not been initialized by an administrator';
  end if;
  select item into v_product
    from jsonb_array_elements(v_payload->'products') item
    where item->>'id' = p_product_id;
  if v_product is null then
    raise exception 'Product not found';
  end if;
  v_stock := (v_product->>'stock')::integer;
  v_cost := coalesce((v_product->>'cost')::numeric, 0);
  v_price := (v_product->>'price')::numeric;
  if v_stock < p_quantity then
    raise exception 'Insufficient stock';
  end if;

  v_payload := jsonb_set(
    v_payload,
    '{products}',
    (
      select jsonb_agg(
        case when item->>'id' = p_product_id
          then jsonb_set(item, '{stock}', to_jsonb(v_stock - p_quantity), true)
          else item
        end
      )
      from jsonb_array_elements(v_payload->'products') item
    )
  );
  v_sale := jsonb_build_object(
    'id', gen_random_uuid()::text,
    'productId', p_product_id,
    'productName', v_product->>'name',
    'quantity', p_quantity,
    'total', v_price * p_quantity,
    'profit', (v_price - v_cost) * p_quantity,
    'payment', p_payment,
    'date', now()::text
  );
  v_payload := jsonb_set(
    v_payload,
    '{sales}',
    (v_payload->'sales') || jsonb_build_array(v_sale)
  );
  update public.business_state
    set payload = v_payload,
        updated_at = clock_timestamp(),
        updated_by = (select auth.uid())
    where id = 1;
  return public.load_app_data();
end;
$$;

create or replace function public.close_cash_register(p_counted numeric)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_payload jsonb;
  v_last_close timestamptz;
  v_sales_cash numeric := 0;
  v_purchase_cash numeric := 0;
  v_expected numeric := 0;
  v_sales_count integer := 0;
  v_closure jsonb;
begin
  if not exists (
    select 1 from public.profiles
    where id = (select auth.uid()) and role in ('admin', 'seller')
  ) then
    raise exception 'Not authorized';
  end if;
  if p_counted is null or p_counted < 0 then
    raise exception 'Invalid cash count';
  end if;

  select payload into v_payload
    from public.business_state
    where id = 1
    for update;
  if v_payload is null then
    raise exception 'Business data has not been initialized by an administrator';
  end if;
  select max((item->>'date')::timestamptz) into v_last_close
    from jsonb_array_elements(v_payload->'cash'->'closures') item
    where ((item->>'date')::timestamptz at time zone 'America/La_Paz')::date
      = (now() at time zone 'America/La_Paz')::date;

  select
    coalesce(sum((item->>'total')::numeric) filter (where item->>'payment' = 'Efectivo'), 0),
    count(*)
    into v_sales_cash, v_sales_count
    from jsonb_array_elements(v_payload->'sales') item
    where ((item->>'date')::timestamptz at time zone 'America/La_Paz')::date
        = (now() at time zone 'America/La_Paz')::date
      and (v_last_close is null or (item->>'date')::timestamptz > v_last_close);
  select coalesce(sum((item->>'total')::numeric), 0)
    into v_purchase_cash
    from jsonb_array_elements(v_payload->'purchases') item
    where coalesce(item->>'payment', 'Efectivo') = 'Efectivo'
      and ((item->>'date')::timestamptz at time zone 'America/La_Paz')::date
        = (now() at time zone 'America/La_Paz')::date
      and (v_last_close is null or (item->>'date')::timestamptz > v_last_close);

  v_expected := coalesce((v_payload->'cash'->>'opening')::numeric, 0)
    + v_sales_cash - v_purchase_cash;
  v_closure := jsonb_build_object(
    'date', now()::text,
    'expected', v_expected,
    'counted', p_counted,
    'difference', p_counted - v_expected,
    'salesCount', v_sales_count
  );
  v_payload := jsonb_set(
    v_payload,
    '{cash,closures}',
    coalesce(v_payload->'cash'->'closures', '[]'::jsonb) || jsonb_build_array(v_closure)
  );
  v_payload := jsonb_set(v_payload, '{cash,opening}', '0'::jsonb);
  update public.business_state
    set payload = v_payload,
        updated_at = clock_timestamp(),
        updated_by = (select auth.uid())
    where id = 1;
  return public.load_app_data();
end;
$$;

revoke all on function public.create_profile_for_new_user() from public, anon, authenticated;
revoke all on function public.load_app_data() from public, anon;
revoke all on function public.save_app_data(jsonb, timestamptz) from public, anon;
revoke all on function public.register_sale(text, integer, text) from public, anon;
revoke all on function public.close_cash_register(numeric) from public, anon;
grant execute on function public.load_app_data() to authenticated;
grant execute on function public.save_app_data(jsonb, timestamptz) to authenticated;
grant execute on function public.register_sale(text, integer, text) to authenticated;
grant execute on function public.close_cash_register(numeric) to authenticated;
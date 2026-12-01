create or replace function public.register_sale_with_payment(
  p_product_id text,
  p_quantity integer,
  p_payment text,
  p_cash_amount numeric,
  p_card_amount numeric,
  p_transfer_amount numeric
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
  v_total numeric;
  v_cash_amount numeric;
  v_card_amount numeric;
  v_transfer_amount numeric;
  v_sale jsonb;
begin
  if not exists (
    select 1 from public.profiles
    where id = (select auth.uid()) and role in ('admin', 'seller')
  ) then
    raise exception 'Not authorized';
  end if;
  if p_quantity is null or p_quantity < 1 or p_payment is null
     or p_payment not in ('Efectivo', 'Tarjeta', 'Transferencia', 'Mixto') then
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
  v_total := v_price * p_quantity;

  if p_payment = 'Mixto' then
    if p_cash_amount is null or p_card_amount is null or p_transfer_amount is null
       or p_cash_amount < 0 or p_card_amount < 0 or p_transfer_amount < 0
       or round(p_cash_amount + p_card_amount + p_transfer_amount, 2) <> round(v_total, 2) then
      raise exception 'Invalid mixed payment amounts';
    end if;
    v_cash_amount := p_cash_amount;
    v_card_amount := p_card_amount;
    v_transfer_amount := p_transfer_amount;
  else
    v_cash_amount := case when p_payment = 'Efectivo' then v_total else 0 end;
    v_card_amount := case when p_payment = 'Tarjeta' then v_total else 0 end;
    v_transfer_amount := case when p_payment = 'Transferencia' then v_total else 0 end;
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
    'total', v_total,
    'profit', (v_price - v_cost) * p_quantity,
    'payment', p_payment,
    'cashAmount', v_cash_amount,
    'cardAmount', v_card_amount,
    'transferAmount', v_transfer_amount,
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

create or replace function public.register_sale(
  p_product_id text,
  p_quantity integer,
  p_payment text
)
returns jsonb
language sql
security definer
set search_path = ''
as $$
  select public.register_sale_with_payment(
    p_product_id,
    p_quantity,
    p_payment,
    null,
    null,
    null
  );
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
    coalesce(sum(
      case
        when item->>'payment' = 'Efectivo' then (item->>'total')::numeric
        when item->>'payment' = 'Mixto' then coalesce((item->>'cashAmount')::numeric, 0)
        else 0
      end
    ), 0),
    count(*)
    into v_sales_cash, v_sales_count
    from jsonb_array_elements(v_payload->'sales') item
    where ((item->>'date')::timestamptz at time zone 'America/La_Paz')::date
        = (now() at time zone 'America/La_Paz')::date
      and (v_last_close is null or (item->>'date')::timestamptz > v_last_close);
  select coalesce(sum(
      case
        when coalesce(item->>'payment', 'Efectivo') = 'Efectivo' then (item->>'total')::numeric
        when item->>'payment' = 'Mixto' then coalesce((item->>'cashAmount')::numeric, 0)
        else 0
      end
    ), 0)
    into v_purchase_cash
    from jsonb_array_elements(v_payload->'purchases') item
    where ((item->>'date')::timestamptz at time zone 'America/La_Paz')::date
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

revoke all on function public.register_sale_with_payment(text, integer, text, numeric, numeric, numeric) from public, anon;
revoke all on function public.register_sale(text, integer, text) from public, anon;
revoke all on function public.close_cash_register(numeric) from public, anon;
grant execute on function public.register_sale_with_payment(text, integer, text, numeric, numeric, numeric) to authenticated;
grant execute on function public.register_sale(text, integer, text) to authenticated;
grant execute on function public.close_cash_register(numeric) to authenticated;

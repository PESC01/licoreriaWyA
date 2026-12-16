create or replace function public.register_multi_credit_sale(
  p_items jsonb,
  p_customer_name text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_result jsonb;
  v_payload jsonb;
  v_sale_id text;
begin
  if length(trim(coalesce(p_customer_name, ''))) = 0 then
    raise exception 'Customer name is required for credit sales';
  end if;

  v_result := public.register_multi_sale_with_payment(
    p_items,
    p_customer_name,
    'Efectivo',
    null,
    null,
    null
  );
  select sale->>'id'
    into v_sale_id
    from jsonb_array_elements(v_result->'payload'->'sales') with ordinality as sales(sale, position)
    order by position desc
    limit 1;
  if v_sale_id is null then
    raise exception 'Could not identify the registered credit sale';
  end if;

  select payload into v_payload
    from public.business_state
    where id = 1
    for update;
  v_payload := jsonb_set(
    v_payload,
    '{sales}',
    (
      select jsonb_agg(
        case when sale->>'id' = v_sale_id then
          jsonb_set(
            jsonb_set(
              jsonb_set(
                jsonb_set(sale, '{payment}', to_jsonb('Crédito'::text), true),
                '{cashAmount}', '0'::jsonb, true
              ),
              '{cardAmount}', '0'::jsonb, true
            ),
            '{transferAmount}', '0'::jsonb, true
          )
        else sale end
        order by position
      )
      from jsonb_array_elements(v_payload->'sales') with ordinality as sales(sale, position)
    )
  );
  update public.business_state
    set payload = v_payload,
        updated_at = clock_timestamp(),
        updated_by = (select auth.uid())
    where id = 1;
  return public.load_app_data();
end;
$$;

create or replace function public.collect_credit_sale(
  p_sale_id text,
  p_amount numeric,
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
  v_sale jsonb;
  v_paid numeric;
  v_balance numeric;
  v_cash_amount numeric;
  v_card_amount numeric;
  v_transfer_amount numeric;
  v_collection jsonb;
begin
  if not exists (
    select 1 from public.profiles
    where id = (select auth.uid()) and role in ('admin', 'seller')
  ) then
    raise exception 'Not authorized';
  end if;
  if p_amount is null or p_amount <= 0 or round(p_amount, 2) <= 0 or p_payment is null
     or p_payment not in ('Efectivo', 'Tarjeta', 'Transferencia', 'Mixto') then
    raise exception 'Invalid credit collection';
  end if;

  select payload into v_payload
    from public.business_state
    where id = 1
    for update;
  if v_payload is null then
    raise exception 'Business data has not been initialized by an administrator';
  end if;
  select sale into v_sale
    from jsonb_array_elements(v_payload->'sales') sale
    where sale->>'id' = p_sale_id;
  if v_sale is null or v_sale->>'payment' <> 'Crédito' then
    raise exception 'Credit sale not found';
  end if;

  select coalesce(sum((collection->>'amount')::numeric), 0)
    into v_paid
    from jsonb_array_elements(coalesce(v_sale->'collections', '[]'::jsonb)) collection;
  v_balance := round((v_sale->>'total')::numeric - v_paid, 2);
  if round(p_amount, 2) > v_balance then
    raise exception 'Collection exceeds the outstanding balance';
  end if;

  if p_payment = 'Mixto' then
    if p_cash_amount is null or p_card_amount is null or p_transfer_amount is null
       or p_cash_amount < 0 or p_card_amount < 0 or p_transfer_amount < 0
       or round(p_cash_amount + p_card_amount + p_transfer_amount, 2) <> round(p_amount, 2) then
      raise exception 'Invalid mixed collection amounts';
    end if;
    v_cash_amount := p_cash_amount;
    v_card_amount := p_card_amount;
    v_transfer_amount := p_transfer_amount;
  else
    v_cash_amount := case when p_payment = 'Efectivo' then p_amount else 0 end;
    v_card_amount := case when p_payment = 'Tarjeta' then p_amount else 0 end;
    v_transfer_amount := case when p_payment = 'Transferencia' then p_amount else 0 end;
  end if;

  v_collection := jsonb_build_object(
    'id', gen_random_uuid()::text,
    'amount', round(p_amount, 2),
    'payment', p_payment,
    'cashAmount', v_cash_amount,
    'cardAmount', v_card_amount,
    'transferAmount', v_transfer_amount,
    'date', now()::text
  );
  v_payload := jsonb_set(
    v_payload,
    '{sales}',
    (
      select jsonb_agg(
        case when sale->>'id' = p_sale_id then
          jsonb_set(
            sale,
            '{collections}',
            coalesce(sale->'collections', '[]'::jsonb) || jsonb_build_array(v_collection),
            true
          )
        else sale end
        order by position
      )
      from jsonb_array_elements(v_payload->'sales') with ordinality as sales(sale, position)
    )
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
  v_opening numeric := 0;
  v_sales_total numeric := 0;
  v_cash_sales numeric := 0;
  v_card_sales numeric := 0;
  v_transfer_sales numeric := 0;
  v_purchase_cash numeric := 0;
  v_expected numeric := 0;
  v_sales_count integer := 0;
  v_collection_total numeric := 0;
  v_collection_cash numeric := 0;
  v_collection_card numeric := 0;
  v_collection_transfer numeric := 0;
  v_collection_count integer := 0;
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
    coalesce(sum(coalesce((sale->>'total')::numeric, 0)), 0),
    coalesce(sum(case
      when coalesce(sale->>'payment', 'Efectivo') = 'Efectivo'
        then coalesce((sale->>'total')::numeric, 0)
      when sale->>'payment' = 'Mixto'
        then coalesce((sale->>'cashAmount')::numeric, 0)
      else 0
    end), 0),
    coalesce(sum(case
      when sale->>'payment' = 'Tarjeta'
        then coalesce((sale->>'total')::numeric, 0)
      when sale->>'payment' = 'Mixto'
        then coalesce((sale->>'cardAmount')::numeric, 0)
      else 0
    end), 0),
    coalesce(sum(case
      when sale->>'payment' = 'Transferencia'
        then coalesce((sale->>'total')::numeric, 0)
      when sale->>'payment' = 'Mixto'
        then coalesce((sale->>'transferAmount')::numeric, 0)
      else 0
    end), 0),
    count(*)
    into v_sales_total, v_cash_sales, v_card_sales, v_transfer_sales, v_sales_count
    from jsonb_array_elements(v_payload->'sales') sale
    where coalesce(sale->>'payment', '') <> 'Crédito'
      and ((sale->>'date')::timestamptz at time zone 'America/La_Paz')::date
        = (now() at time zone 'America/La_Paz')::date
      and (v_last_close is null or (sale->>'date')::timestamptz > v_last_close);

  select
    coalesce(sum((collection->>'amount')::numeric), 0),
    coalesce(sum(coalesce((collection->>'cashAmount')::numeric, 0)), 0),
    coalesce(sum(coalesce((collection->>'cardAmount')::numeric, 0)), 0),
    coalesce(sum(coalesce((collection->>'transferAmount')::numeric, 0)), 0),
    count(*)
    into v_collection_total, v_collection_cash, v_collection_card, v_collection_transfer, v_collection_count
    from jsonb_array_elements(v_payload->'sales') sale
    cross join lateral jsonb_array_elements(coalesce(sale->'collections', '[]'::jsonb)) collection
    where ((collection->>'date')::timestamptz at time zone 'America/La_Paz')::date
        = (now() at time zone 'America/La_Paz')::date
      and (v_last_close is null or (collection->>'date')::timestamptz > v_last_close);

  v_sales_total := v_sales_total + v_collection_total;
  v_cash_sales := v_cash_sales + v_collection_cash;
  v_card_sales := v_card_sales + v_collection_card;
  v_transfer_sales := v_transfer_sales + v_collection_transfer;
  v_sales_count := v_sales_count + v_collection_count;

  select coalesce(sum(case
      when coalesce(item->>'payment', 'Efectivo') = 'Efectivo'
        then coalesce((item->>'total')::numeric, 0)
      when item->>'payment' = 'Mixto'
        then coalesce((item->>'cashAmount')::numeric, 0)
      else 0
    end), 0)
    into v_purchase_cash
    from jsonb_array_elements(v_payload->'purchases') item
    where ((item->>'date')::timestamptz at time zone 'America/La_Paz')::date
        = (now() at time zone 'America/La_Paz')::date
      and (v_last_close is null or (item->>'date')::timestamptz > v_last_close);

  v_opening := coalesce((v_payload->'cash'->>'opening')::numeric, 0);
  v_expected := v_opening + v_sales_total - v_purchase_cash;
  v_closure := jsonb_build_object(
    'date', now()::text,
    'expected', v_expected,
    'counted', p_counted,
    'difference', p_counted - v_expected,
    'salesCount', v_sales_count,
    'details', jsonb_build_object(
      'opening', v_opening,
      'salesTotal', v_sales_total,
      'cashSales', v_cash_sales,
      'cardSales', v_card_sales,
      'transferSales', v_transfer_sales,
      'cashPurchases', v_purchase_cash
    )
  );
  v_payload := jsonb_set(
    v_payload,
    '{cash,closures}',
    coalesce(v_payload->'cash'->'closures', '[]'::jsonb) || jsonb_build_array(v_closure)
  );
  v_payload := jsonb_set(
    v_payload,
    '{cash,opening}',
    to_jsonb(greatest(v_expected - p_counted, 0))
  );
  update public.business_state
    set payload = v_payload,
        updated_at = clock_timestamp(),
        updated_by = (select auth.uid())
    where id = 1;
  return public.load_app_data();
end;
$$;

revoke all on function public.register_multi_credit_sale(jsonb, text) from public, anon;
revoke all on function public.collect_credit_sale(text, numeric, text, numeric, numeric, numeric) from public, anon;
revoke all on function public.close_cash_register(numeric) from public, anon;
grant execute on function public.register_multi_credit_sale(jsonb, text) to authenticated;
grant execute on function public.collect_credit_sale(text, numeric, text, numeric, numeric, numeric) to authenticated;
grant execute on function public.close_cash_register(numeric) to authenticated;

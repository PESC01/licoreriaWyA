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
    coalesce(sum(coalesce((item->>'total')::numeric, 0)), 0),
    coalesce(sum(case
      when coalesce(item->>'payment', 'Efectivo') = 'Efectivo'
        then coalesce((item->>'total')::numeric, 0)
      when item->>'payment' = 'Mixto'
        then coalesce((item->>'cashAmount')::numeric, 0)
      else 0
    end), 0),
    coalesce(sum(case
      when item->>'payment' = 'Tarjeta'
        then coalesce((item->>'total')::numeric, 0)
      when item->>'payment' = 'Mixto'
        then coalesce((item->>'cardAmount')::numeric, 0)
      else 0
    end), 0),
    coalesce(sum(case
      when item->>'payment' = 'Transferencia'
        then coalesce((item->>'total')::numeric, 0)
      when item->>'payment' = 'Mixto'
        then coalesce((item->>'transferAmount')::numeric, 0)
      else 0
    end), 0),
    count(*)
    into v_sales_total, v_cash_sales, v_card_sales, v_transfer_sales, v_sales_count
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

revoke all on function public.close_cash_register(numeric) from public, anon;
grant execute on function public.close_cash_register(numeric) to authenticated;

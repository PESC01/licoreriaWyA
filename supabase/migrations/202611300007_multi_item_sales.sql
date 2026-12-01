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
      (
        select jsonb_agg(
          case
            when jsonb_typeof(item->'items') = 'array' then jsonb_set(
              item - 'profit',
              '{items}',
              coalesce(
                (select jsonb_agg(line - 'profit') from jsonb_array_elements(item->'items') line),
                '[]'::jsonb
              ),
              true
            )
            else item - 'profit'
          end
        )
        from jsonb_array_elements(v_payload->'sales') item
      ),
      '[]'::jsonb
    )
  );
  v_payload := jsonb_set(v_payload, '{purchases}', '[]'::jsonb);
  return jsonb_build_object('payload', v_payload, 'version', v_updated_at);
end;
$$;

create or replace function public.register_multi_sale_with_payment(
  p_items jsonb,
  p_customer_name text,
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
  v_item jsonb;
  v_product jsonb;
  v_product_id text;
  v_first_product_id text;
  v_first_product_name text;
  v_quantity integer;
  v_total_quantity integer := 0;
  v_stock integer;
  v_cost numeric;
  v_price numeric;
  v_line_total numeric;
  v_line_profit numeric;
  v_total numeric := 0;
  v_profit numeric := 0;
  v_cash_amount numeric;
  v_card_amount numeric;
  v_transfer_amount numeric;
  v_items jsonb := '[]'::jsonb;
  v_sale jsonb;
  v_order_id uuid := gen_random_uuid();
begin
  if not exists (
    select 1 from public.profiles
    where id = (select auth.uid()) and role in ('admin', 'seller')
  ) then
    raise exception 'Not authorized';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'At least one sale item is required';
  end if;
  if p_payment is null or p_payment not in ('Efectivo', 'Tarjeta', 'Transferencia', 'Mixto') then
    raise exception 'Invalid sale payment';
  end if;
  if length(coalesce(p_customer_name, '')) > 120 then
    raise exception 'Customer name is too long';
  end if;

  select payload into v_payload
    from public.business_state
    where id = 1
    for update;
  if v_payload is null then
    raise exception 'Business data has not been initialized by an administrator';
  end if;

  for v_item in
    select value from jsonb_array_elements(p_items) as sale_items(value)
  loop
    v_product_id := coalesce(v_item->>'productId', '');
    if v_product_id = '' or coalesce(v_item->>'quantity', '') !~ '^[1-9][0-9]*$' then
      raise exception 'Invalid sale item';
    end if;
    v_quantity := (v_item->>'quantity')::integer;
    select item into v_product
      from jsonb_array_elements(v_payload->'products') item
      where item->>'id' = v_product_id;
    if v_product is null then
      raise exception 'Product not found';
    end if;
    v_stock := coalesce((v_product->>'stock')::integer, 0);
    v_cost := coalesce((v_product->>'cost')::numeric, 0);
    v_price := (v_product->>'price')::numeric;
    if v_price is null or v_price <= 0 or v_stock < v_quantity then
      raise exception 'Invalid product price or insufficient stock';
    end if;
    v_line_total := v_price * v_quantity;
    v_line_profit := (v_price - v_cost) * v_quantity;
    v_total := v_total + v_line_total;
    v_profit := v_profit + v_line_profit;
    v_total_quantity := v_total_quantity + v_quantity;
    if v_first_product_id is null then
      v_first_product_id := v_product_id;
      v_first_product_name := v_product->>'name';
    end if;
    v_items := v_items || jsonb_build_array(jsonb_build_object(
      'productId', v_product_id,
      'productName', v_product->>'name',
      'quantity', v_quantity,
      'unitPrice', v_price,
      'total', v_line_total,
      'profit', v_line_profit
    ));
    v_payload := jsonb_set(
      v_payload,
      '{products}',
      (
        select jsonb_agg(
          case when item->>'id' = v_product_id
            then jsonb_set(item, '{stock}', to_jsonb(v_stock - v_quantity), true)
            else item
          end
        )
        from jsonb_array_elements(v_payload->'products') item
      )
    );
  end loop;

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

  v_sale := jsonb_build_object(
    'id', v_order_id::text,
    'productId', v_first_product_id,
    'productName', v_first_product_name,
    'quantity', v_total_quantity,
    'items', v_items,
    'customerName', trim(coalesce(p_customer_name, '')),
    'total', v_total,
    'profit', v_profit,
    'payment', p_payment,
    'cashAmount', v_cash_amount,
    'cardAmount', v_card_amount,
    'transferAmount', v_transfer_amount,
    'date', now()::text
  );
  v_payload := jsonb_set(
    v_payload,
    '{sales}',
    coalesce(v_payload->'sales', '[]'::jsonb) || jsonb_build_array(v_sale)
  );
  update public.business_state
    set payload = v_payload,
        updated_at = clock_timestamp(),
        updated_by = (select auth.uid())
    where id = 1;
  return public.load_app_data();
end;
$$;

revoke all on function public.register_multi_sale_with_payment(jsonb, text, text, numeric, numeric, numeric) from public, anon;
grant execute on function public.register_multi_sale_with_payment(jsonb, text, text, numeric, numeric, numeric) to authenticated;

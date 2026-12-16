create or replace function public.cancel_credit_sale(p_sale_id text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_payload jsonb;
  v_sale jsonb;
  v_sale_item jsonb;
  v_items jsonb;
  v_product jsonb;
  v_products jsonb;
  v_sales jsonb;
  v_product_id text;
  v_quantity integer;
  v_paid numeric;
begin
  if not exists (
    select 1 from public.profiles
    where id = (select auth.uid()) and role in ('admin', 'seller')
  ) then
    raise exception 'Not authorized';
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
  if v_paid > 0 then
    raise exception 'Credit sales with recorded collections cannot be cancelled';
  end if;

  v_items := case
    when jsonb_typeof(v_sale->'items') = 'array'
      and jsonb_array_length(v_sale->'items') > 0 then v_sale->'items'
    else jsonb_build_array(jsonb_build_object(
      'productId', v_sale->>'productId',
      'quantity', v_sale->>'quantity'
    ))
  end;
  v_products := v_payload->'products';

  for v_sale_item in
    select value from jsonb_array_elements(v_items) as sale_items(value)
  loop
    v_product_id := coalesce(v_sale_item->>'productId', '');
    if v_product_id = '' or coalesce(v_sale_item->>'quantity', '') !~ '^[1-9][0-9]*$' then
      raise exception 'Credit sale has an invalid product line';
    end if;
    v_quantity := (v_sale_item->>'quantity')::integer;
    select product into v_product
      from jsonb_array_elements(v_products) as products(product)
      where product->>'id' = v_product_id;
    if v_product is null then
      raise exception 'Product must exist in inventory before cancelling this credit sale';
    end if;
    v_products := (
      select jsonb_agg(
        case when product->>'id' = v_product_id
          then jsonb_set(
            product,
            '{stock}',
            to_jsonb(coalesce((product->>'stock')::integer, 0) + v_quantity),
            true
          )
          else product
        end
        order by position
      )
      from jsonb_array_elements(v_products) with ordinality as products(product, position)
    );
  end loop;

  select coalesce(
      jsonb_agg(sale order by position) filter (where sale->>'id' <> p_sale_id),
      '[]'::jsonb
    )
    into v_sales
    from jsonb_array_elements(v_payload->'sales') with ordinality as sales(sale, position);
  v_payload := jsonb_set(v_payload, '{products}', v_products);
  v_payload := jsonb_set(v_payload, '{sales}', v_sales);

  update public.business_state
    set payload = v_payload,
        updated_at = clock_timestamp(),
        updated_by = (select auth.uid())
    where id = 1;
  return public.load_app_data();
end;
$$;

revoke all on function public.cancel_credit_sale(text) from public, anon;
grant execute on function public.cancel_credit_sale(text) to authenticated;

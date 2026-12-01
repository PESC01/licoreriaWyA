create or replace function public.set_cash_opening(p_opening numeric)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_payload jsonb;
begin
  if not exists (
    select 1 from public.profiles
    where id = (select auth.uid()) and role in ('admin', 'seller')
  ) then
    raise exception 'Not authorized';
  end if;
  if p_opening is null or p_opening < 0 then
    raise exception 'Invalid cash opening balance';
  end if;

  select payload into v_payload
    from public.business_state
    where id = 1
    for update;
  if v_payload is null then
    raise exception 'Business data has not been initialized by an administrator';
  end if;

  v_payload := jsonb_set(v_payload, '{cash,opening}', to_jsonb(p_opening), true);
  v_payload := jsonb_set(v_payload, '{cash,openedAt}', to_jsonb(now()::text), true);
  update public.business_state
    set payload = v_payload,
        updated_at = clock_timestamp(),
        updated_by = (select auth.uid())
    where id = 1;
  return public.load_app_data();
end;
$$;

revoke all on function public.set_cash_opening(numeric) from public, anon;
grant execute on function public.set_cash_opening(numeric) to authenticated;

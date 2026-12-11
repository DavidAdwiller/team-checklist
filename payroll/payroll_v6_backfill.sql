-- v6: временно разрешить работникам вносить прошлые дни текущего месяца (настройка backfill = 1)
insert into pr_private.settings(key,value) values ('backfill','1') on conflict (key) do update set value='1';

create or replace function pr_private.worker_date_ok(p_date date) returns boolean
language sql stable security definer set search_path='' as $$
  select p_date = pr_private.biz_date()
      or (coalesce(pr_private.setting('backfill'),'0') = '1'
          and p_date between date_trunc('month', pr_private.biz_date())::date and pr_private.biz_date()) $$;

create or replace function public.pr_save_day(p_token text, p_user bigint, p_date date, p_start time, p_end time, p_role1 bigint, p_role2 bigint)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  u pr_private.users := pr_private.who(p_token);
  tgt pr_private.users;
  r pr_private.roles; old pr_private.shifts;
  s int; e int; sp int; ta int; last_sl int; a int; b int; sl int; rid bigint;
  tot_min int; sal numeric; norm numeric; dpay numeric; first_pay numeric := 0; slot_pay numeric; st text;
begin
  if u.access='worker' then
    p_user := u.id;
    if not pr_private.worker_date_ok(p_date) then return jsonb_build_object('ok',false,'error','Можно вносить только сегодняшнюю смену'); end if;
    if exists(select 1 from pr_private.shifts where user_id=u.id and work_date=p_date and status='confirmed') then
      return jsonb_build_object('ok',false,'error','Смена уже подтверждена шеф-поваром'); end if;
  end if;
  select * into tgt from pr_private.users where id=coalesce(p_user,u.id);
  if tgt.id is null then return jsonb_build_object('ok',false,'error','Сотрудник не найден'); end if;

  rid := coalesce(p_role1, p_role2);
  select * into r from pr_private.roles where id=rid;
  if r.id is null then return jsonb_build_object('ok',false,'error','Выберите должность'); end if;

  s := pr_private.tmin(p_start); e := pr_private.tmin(p_end);
  if e <= s then e := e + 1440; end if;
  if e - s > 20*60 then return jsonb_build_object('ok',false,'error','Слишком длинная смена'); end if;
  tot_min := e - s;
  sp := pr_private.tmin(pr_private.setting('split')::time);
  ta := pr_private.tmin(coalesce(pr_private.setting('taxi_after'),'23:00')::time);
  if ta < pr_private.tmin(pr_private.setting('day_starts')::time) then ta := ta + 1440; end if;
  last_sl := case when e > sp then 2 else 1 end;
  st := case when u.access in ('chef','admin') or tgt.access in ('chef','admin') then 'confirmed' else 'pending' end;

    select * into old from pr_private.shifts where user_id=tgt.id and work_date=p_date and role_id=r.id and rate_type='month' order by slot limit 1;
  if old.id is not null then sal := old.rate;
  else
    if not r.active then return jsonb_build_object('ok',false,'error','Должность «'||r.name||'» отключена'); end if;
    sal := case when tgt.role_id = r.id and tgt.salary > 0 then tgt.salary else r.base_salary end;
  end if;
  norm := coalesce(nullif(r.norm_hours,0), pr_private.setting('norm_hours')::numeric, 8);
  if coalesce(sal,0) <= 0 then return jsonb_build_object('ok',false,'error','Не задан оклад для «'||r.name||'». Обратитесь к админу'); end if;
  dpay := round(pr_private.day_rate(sal, p_date) * least(tot_min/60.0/greatest(norm,0.5), 1));

  for sl in 1..2 loop
    a := null;
    if sl=1 and s < sp then a := s; b := least(e, sp);
    elsif sl=2 and e > sp then a := greatest(s, sp); b := e; end if;
    if a is null or b <= a then
      delete from pr_private.shifts where user_id=tgt.id and work_date=p_date and slot=sl;
      continue;
    end if;
    if sl = last_sl then slot_pay := dpay - first_pay; else slot_pay := round(dpay * (b-a) / tot_min); first_pay := slot_pay; end if;
    insert into pr_private.shifts(user_id,work_date,slot,start_m,end_m,hours,role_id,rate_type,rate,norm_hours,pay,taxi,status,confirmed_by,confirmed_at,edited_by,updated_at)
    values (tgt.id,p_date,sl,a,b,round((b-a)/60.0,2),r.id,'month',sal,norm,slot_pay,
            case when sl=last_sl and tgt.taxi_ok and e > ta then coalesce(pr_private.setting('taxi')::numeric,0) else 0 end,
            st, case when st='confirmed' then u.id end, case when st='confirmed' then now() end, u.id, now())
    on conflict (user_id,work_date,slot) do update set
      start_m=excluded.start_m,end_m=excluded.end_m,hours=excluded.hours,role_id=excluded.role_id,rate_type=excluded.rate_type,
      rate=excluded.rate,norm_hours=excluded.norm_hours,pay=excluded.pay,taxi=excluded.taxi,status=excluded.status,confirmed_by=excluded.confirmed_by,
      confirmed_at=excluded.confirmed_at,edited_by=excluded.edited_by,updated_at=now();
  end loop;
  return jsonb_build_object('ok',true);
end $$;

-- должность: + норма часов полного выхода

create or replace function public.pr_delete_day(p_token text, p_user bigint, p_date date) returns jsonb
language plpgsql security definer set search_path='' as $$
declare u pr_private.users := pr_private.who(p_token);
begin
  if u.access='worker' then
    if not pr_private.worker_date_ok(p_date) or exists(select 1 from pr_private.shifts where user_id=u.id and work_date=p_date and status='confirmed') then
      return jsonb_build_object('ok',false,'error','Удалить нельзя'); end if;
    p_user := u.id;
  end if;
  delete from pr_private.shifts where user_id=coalesce(p_user,u.id) and work_date=p_date;
  return jsonb_build_object('ok',true);
end $$;

create or replace function public.pr_setting_save(p_token text, p_key text, p_value text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare u pr_private.users := pr_private.who(p_token);
begin
  if u.access<>'admin' then return jsonb_build_object('ok',false,'error','Нет прав'); end if;
  if p_key not in ('taxi','split','day_starts','taxi_after','norm_hours','week_days','backfill') then return jsonb_build_object('ok',false,'error','Неизвестная настройка'); end if;
  insert into pr_private.settings(key,value) values (p_key,p_value) on conflict (key) do update set value=excluded.value;
  return jsonb_build_object('ok',true);
end $$;

revoke all on all functions in schema pr_private from public, anon, authenticated;
do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid=p.pronamespace
           where n.nspname='public' and p.proname like 'pr\_%' loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated', f);
  end loop; end $$;
select 'ok' r;

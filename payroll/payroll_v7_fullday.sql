-- v7: второй и следующие полные дни за неделю (пн–вс) оплачиваются ×2
alter table pr_private.shifts add column if not exists base_pay numeric(12,2);
alter table pr_private.shifts add column if not exists mult numeric(4,2) not null default 1;
update pr_private.shifts set base_pay = pay where base_pay is null;
insert into pr_private.settings(key,value) values ('full_day_hours','14'),('full_day_mult','2') on conflict (key) do nothing;

-- пересчитать множители для всех дней недели сотрудника
create or replace function pr_private.recalc_week(p_user bigint, p_date date) returns void
language plpgsql security definer set search_path='' as $$
declare
  w0 date := date_trunc('week', p_date)::date;
  fh numeric := coalesce(pr_private.setting('full_day_hours')::numeric, 14);
  fm numeric := coalesce(pr_private.setting('full_day_mult')::numeric, 2);
begin
  with days as (
    select work_date, sum(hours) h from pr_private.shifts
     where user_id=p_user and work_date between w0 and w0+6 group by work_date),
  ranked as (
    select work_date, h >= fh as full_day,
           count(*) filter (where h >= fh) over (order by work_date rows between unbounded preceding and current row) as n
      from days)
  update pr_private.shifts s
     set mult = case when r.full_day and r.n > 1 then fm else 1 end,
         pay  = round(coalesce(s.base_pay, s.pay) * case when r.full_day and r.n > 1 then fm else 1 end)
    from ranked r
   where s.user_id=p_user and s.work_date=r.work_date
     and (s.mult is distinct from case when r.full_day and r.n > 1 then fm else 1 end
          or s.pay is distinct from round(coalesce(s.base_pay, s.pay) * case when r.full_day and r.n > 1 then fm else 1 end));
end $$;

create or replace function public.pr_shifts(p_token text, p_from date, p_to date, p_user bigint default null) returns jsonb
language plpgsql security definer set search_path='' as $$
declare u pr_private.users := pr_private.who(p_token);
begin
  if u.access='worker' then p_user := u.id; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
     'id',s.id,'user_id',s.user_id,'user_name',us.full_name,'date',s.work_date,'slot',s.slot,'start_m',s.start_m,'end_m',s.end_m,
     'hours',s.hours,'role_id',s.role_id,'role',r.name,'rate_type',s.rate_type,'rate',s.rate,'norm_hours',s.norm_hours,
     'base_pay',coalesce(s.base_pay,s.pay),'mult',s.mult,'pay',s.pay,'taxi',s.taxi,'status',s.status)
     order by s.work_date desc, us.full_name, s.slot)
   from pr_private.shifts s join pr_private.users us on us.id=s.user_id join pr_private.roles r on r.id=s.role_id
   where s.work_date between p_from and p_to and (p_user is null or s.user_id=p_user)),'[]'::jsonb);
end $$;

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
    insert into pr_private.shifts(user_id,work_date,slot,start_m,end_m,hours,role_id,rate_type,rate,norm_hours,base_pay,mult,pay,taxi,status,confirmed_by,confirmed_at,edited_by,updated_at)
    values (tgt.id,p_date,sl,a,b,round((b-a)/60.0,2),r.id,'month',sal,norm,slot_pay,1,slot_pay,
            case when sl=last_sl and tgt.taxi_ok and e > ta then coalesce(pr_private.setting('taxi')::numeric,0) else 0 end,
            st, case when st='confirmed' then u.id end, case when st='confirmed' then now() end, u.id, now())
    on conflict (user_id,work_date,slot) do update set
      start_m=excluded.start_m,end_m=excluded.end_m,hours=excluded.hours,role_id=excluded.role_id,rate_type=excluded.rate_type,
      rate=excluded.rate,norm_hours=excluded.norm_hours,base_pay=excluded.base_pay,mult=excluded.mult,pay=excluded.pay,taxi=excluded.taxi,status=excluded.status,confirmed_by=excluded.confirmed_by,
      confirmed_at=excluded.confirmed_at,edited_by=excluded.edited_by,updated_at=now();
  end loop;
  perform pr_private.recalc_week(tgt.id, p_date);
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
  perform pr_private.recalc_week(coalesce(p_user,u.id), p_date);
  return jsonb_build_object('ok',true);
end $$;

create or replace function public.pr_setting_save(p_token text, p_key text, p_value text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare u pr_private.users := pr_private.who(p_token);
begin
  if u.access<>'admin' then return jsonb_build_object('ok',false,'error','Нет прав'); end if;
  if p_key not in ('taxi','split','day_starts','taxi_after','norm_hours','week_days','backfill','full_day_hours','full_day_mult') then return jsonb_build_object('ok',false,'error','Неизвестная настройка'); end if;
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

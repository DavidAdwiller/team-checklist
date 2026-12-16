-- v9: правило полного дня — своё у каждой должности
--   double   — каждый полный день оплачивается ×(full_day_mult)
--   limit    — N полных дней за зарплатный период (1–15 / 16–конец) без доплаты, остальные ×
--   included — полный день всегда входит в оклад
alter table pr_private.roles add column if not exists full_mode text not null default 'double';
alter table pr_private.roles add column if not exists full_free int not null default 2;
update pr_private.roles set full_mode='limit', full_free=2 where name='Шаурмист';
update pr_private.roles set full_mode='included' where name in ('Уборщица','Посудомойщица');

-- пересчёт множителей за зарплатный период, содержащий p_date (имя прежнее — его вызывают save/delete)
create or replace function pr_private.recalc_week(p_user bigint, p_date date) returns void
language plpgsql security definer set search_path='' as $$
declare
  p0 date := case when extract(day from p_date) <= 15 then date_trunc('month',p_date)::date else date_trunc('month',p_date)::date + 15 end;
  p1 date := case when extract(day from p_date) <= 15 then date_trunc('month',p_date)::date + 14 else (date_trunc('month',p_date) + interval '1 month - 1 day')::date end;
  fh numeric := coalesce(pr_private.setting('full_day_hours')::numeric, 14);
  fm numeric := coalesce(pr_private.setting('full_day_mult')::numeric, 2);
begin
  with days as (
    select s.work_date, sum(s.hours) h, min(s.role_id) role_id from pr_private.shifts s
     where s.user_id=p_user and s.work_date between p0 and p1 group by s.work_date),
  ranked as (
    select d.work_date, d.h >= fh as full_day, r.full_mode, r.full_free,
           count(*) filter (where d.h >= fh and r.full_mode='limit')
             over (order by d.work_date rows between unbounded preceding and current row) as n
      from days d join pr_private.roles r on r.id=d.role_id),
  m as (
    select work_date, case when not full_day then 1
                           when full_mode='double' then fm
                           when full_mode='limit' and n > full_free then fm
                           else 1 end as mult
      from ranked)
  update pr_private.shifts s
     set mult = m.mult, pay = round(coalesce(s.base_pay, s.pay) * m.mult)
    from m
   where s.user_id=p_user and s.work_date=m.work_date
     and (s.mult is distinct from m.mult or s.pay is distinct from round(coalesce(s.base_pay, s.pay) * m.mult));
end $$;

create or replace function pr_private.state(u pr_private.users) returns jsonb
language sql stable security definer set search_path='' as $$
select jsonb_build_object(
  'me', jsonb_build_object('id',u.id,'login',u.login,'name',u.full_name,'access',u.access,'role_id',u.role_id,'salary',u.salary,'taxi_ok',u.taxi_ok),
  'today', pr_private.biz_date(),
  'settings', (select jsonb_object_agg(key,value) from pr_private.settings),
  'roles', coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name,'base_salary',base_salary,'norm_hours',norm_hours,
                       'full_mode',full_mode,'full_free',full_free,'active',active,'sort',sort) order by sort,name)
            from pr_private.roles where active or u.access='admin'),'[]'::jsonb),
  'last_role', jsonb_build_object(
     '1',(select role_id from pr_private.shifts where user_id=u.id order by work_date desc, slot desc limit 1)),
  'users', case when u.access in ('chef','admin') then
     coalesce((select jsonb_agg(jsonb_build_object('id',id,'login',case when u.access='admin' then login end,'name',full_name,'legal_name',legal_name,'access',access,'active',active,
                 'role_id',role_id,'salary',salary,'taxi_ok',taxi_ok) order by full_name)
       from pr_private.users where u.access='admin' or active),'[]'::jsonb) end
) $$;

-- должность: + правило полного дня
create or replace function public.pr_role_save(p_token text, p_id bigint, p_name text, p_salary numeric, p_active boolean, p_sort int, p_norm numeric,
                                               p_full_mode text, p_full_free int) returns jsonb
language plpgsql security definer set search_path='' as $$
declare u pr_private.users := pr_private.who(p_token); res jsonb; rid bigint;
begin
  if u.access<>'admin' then return jsonb_build_object('ok',false,'error','Нет прав'); end if;
  if p_full_mode not in ('double','limit','included') then return jsonb_build_object('ok',false,'error','Правило полного дня'); end if;
  res := public.pr_role_save(p_token,p_id,p_name,p_salary,p_active,p_sort,p_norm);
  if not (res->>'ok')::boolean then return res; end if;
  rid := coalesce(p_id,(select max(id) from pr_private.roles where name=trim(p_name)));
  update pr_private.roles set full_mode=p_full_mode, full_free=greatest(coalesce(p_full_free,0),0) where id=rid;
  return jsonb_build_object('ok',true);
end $$;

revoke all on all functions in schema pr_private from public, anon, authenticated;
do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid=p.pronamespace
           where n.nspname='public' and p.proname like 'pr\_%' loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated', f);
  end loop; end $$;

-- пересчитать всё уже внесённое по новому правилу
select count(*) from (select distinct user_id, work_date from pr_private.shifts) x, lateral (select pr_private.recalc_week(x.user_id, x.work_date)) y;

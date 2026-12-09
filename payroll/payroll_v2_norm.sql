-- v2: норма часов для ролей «за смену» — оплата пропорционально (не больше полной ставки)
alter table pr_private.roles  add column if not exists norm_hours numeric(5,2) not null default 8;
alter table pr_private.shifts add column if not exists norm_hours numeric(5,2);

create or replace function pr_private.calc_pay(p_type text, p_rate numeric, p_hours numeric, p_norm numeric) returns numeric
language sql immutable set search_path='' as $$
  select case when p_type='hour' then round(p_hours*p_rate)
              when coalesce(p_norm,0)<=0 then p_rate
              else round(p_rate*least(p_hours/p_norm,1)) end $$;

create or replace function pr_private.state(u pr_private.users) returns jsonb
language sql stable security definer set search_path='' as $$
select jsonb_build_object(
  'me', jsonb_build_object('id',u.id,'login',u.login,'name',u.full_name,'access',u.access),
  'today', pr_private.biz_date(),
  'settings', (select jsonb_object_agg(key,value) from pr_private.settings),
  'roles', coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name,'rate_type',rate_type,'rate',rate,'norm_hours',norm_hours,'active',active,'sort',sort) order by sort,name)
            from pr_private.roles where active or u.access='admin'),'[]'::jsonb),
  'last_role', jsonb_build_object(
     '1',(select role_id from pr_private.shifts where user_id=u.id and slot=1 order by work_date desc limit 1),
     '2',(select role_id from pr_private.shifts where user_id=u.id and slot=2 order by work_date desc limit 1)),
  'users', case when u.access in ('chef','admin') then
     coalesce((select jsonb_agg(jsonb_build_object('id',id,'login',case when u.access='admin' then login end,'name',full_name,'access',access,'active',active) order by full_name)
       from pr_private.users where u.access='admin' or active),'[]'::jsonb) end
) $$;

create or replace function public.pr_save_day(p_token text, p_user bigint, p_date date, p_start time, p_end time, p_role1 bigint, p_role2 bigint)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  u pr_private.users := pr_private.who(p_token);
  tgt pr_private.users;
  s int; e int; sp int; a int; b int; sl int; rid bigint;
  r pr_private.roles; old pr_private.shifts; hrs numeric; st text;
begin
  if u.access='worker' then
    p_user := u.id;
    if p_date <> pr_private.biz_date() then return jsonb_build_object('ok',false,'error','Можно вносить только сегодняшнюю смену'); end if;
    if exists(select 1 from pr_private.shifts where user_id=u.id and work_date=p_date and status='confirmed') then
      return jsonb_build_object('ok',false,'error','Смена уже подтверждена шеф-поваром'); end if;
  end if;
  select * into tgt from pr_private.users where id=coalesce(p_user,u.id);
  if tgt.id is null then return jsonb_build_object('ok',false,'error','Сотрудник не найден'); end if;

  s := pr_private.tmin(p_start); e := pr_private.tmin(p_end);
  if e <= s then e := e + 1440; end if;
  if e - s > 20*60 then return jsonb_build_object('ok',false,'error','Слишком длинная смена'); end if;
  sp := pr_private.tmin(pr_private.setting('split')::time);
  st := case when u.access in ('chef','admin') or tgt.access in ('chef','admin') then 'confirmed' else 'pending' end;

  for sl in 1..2 loop
    if (sl=1 and s < sp) or (sl=2 and e > sp) then
      rid := case when sl=1 then p_role1 else p_role2 end;
      if not exists(select 1 from pr_private.roles where id=rid) then
        return jsonb_build_object('ok',false,'error','Выберите роль для смены '||sl); end if;
    end if;
  end loop;

  for sl in 1..2 loop
    a := null;
    if sl=1 and s < sp then a := s; b := least(e, sp);
    elsif sl=2 and e > sp then a := greatest(s, sp); b := e; end if;

    if a is null or b <= a then
      delete from pr_private.shifts where user_id=tgt.id and work_date=p_date and slot=sl;
      continue;
    end if;
    rid := case when sl=1 then p_role1 else p_role2 end;
    select * into r from pr_private.roles where id=rid;
    old := null;
    select * into old from pr_private.shifts where user_id=tgt.id and work_date=p_date and slot=sl;
    if old.id is not null and old.role_id=r.id then
      r.rate_type := old.rate_type; r.rate := old.rate; r.norm_hours := coalesce(old.norm_hours, r.norm_hours);
    elsif not r.active then return jsonb_build_object('ok',false,'error','Роль «'||r.name||'» отключена'); end if;
    hrs := round((b-a)/60.0, 2);
    insert into pr_private.shifts(user_id,work_date,slot,start_m,end_m,hours,role_id,rate_type,rate,norm_hours,pay,taxi,status,confirmed_by,confirmed_at,edited_by,updated_at)
    values (tgt.id,p_date,sl,a,b,hrs,r.id,r.rate_type,r.rate,r.norm_hours,
            pr_private.calc_pay(r.rate_type,r.rate,hrs,r.norm_hours),
            case when sl=2 then coalesce(pr_private.setting('taxi')::numeric,0) else 0 end,
            st, case when st='confirmed' then u.id end, case when st='confirmed' then now() end, u.id, now())
    on conflict (user_id,work_date,slot) do update set
      start_m=excluded.start_m,end_m=excluded.end_m,hours=excluded.hours,role_id=excluded.role_id,rate_type=excluded.rate_type,
      rate=excluded.rate,norm_hours=excluded.norm_hours,pay=excluded.pay,taxi=excluded.taxi,status=excluded.status,confirmed_by=excluded.confirmed_by,
      confirmed_at=excluded.confirmed_at,edited_by=excluded.edited_by,updated_at=now();
  end loop;
  return jsonb_build_object('ok',true);
end $$;

create or replace function public.pr_shifts(p_token text, p_from date, p_to date, p_user bigint default null) returns jsonb
language plpgsql security definer set search_path='' as $$
declare u pr_private.users := pr_private.who(p_token);
begin
  if u.access='worker' then p_user := u.id; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
     'id',s.id,'user_id',s.user_id,'user_name',us.full_name,'date',s.work_date,'slot',s.slot,'start_m',s.start_m,'end_m',s.end_m,
     'hours',s.hours,'role_id',s.role_id,'role',r.name,'rate_type',s.rate_type,'rate',s.rate,'norm_hours',s.norm_hours,'pay',s.pay,'taxi',s.taxi,'status',s.status)
     order by s.work_date desc, us.full_name, s.slot)
   from pr_private.shifts s join pr_private.users us on us.id=s.user_id join pr_private.roles r on r.id=s.role_id
   where s.work_date between p_from and p_to and (p_user is null or s.user_id=p_user)),'[]'::jsonb);
end $$;

-- новая версия с нормой (старая 7-аргументная остаётся для совместимости)
create or replace function public.pr_role_save(p_token text, p_id bigint, p_name text, p_rate_type text, p_rate numeric, p_active boolean, p_sort int, p_norm numeric) returns jsonb
language plpgsql security definer set search_path='' as $$
declare u pr_private.users := pr_private.who(p_token);
begin
  if u.access<>'admin' then return jsonb_build_object('ok',false,'error','Нет прав'); end if;
  if coalesce(trim(p_name),'')='' then return jsonb_build_object('ok',false,'error','Название пустое'); end if;
  if p_rate_type not in ('hour','shift') then return jsonb_build_object('ok',false,'error','Тип оплаты'); end if;
  if p_rate_type='shift' and coalesce(p_norm,0)<=0 then return jsonb_build_object('ok',false,'error','Укажите норму часов смены'); end if;
  if p_id is null then insert into pr_private.roles(name,rate_type,rate,active,sort,norm_hours) values (trim(p_name),p_rate_type,coalesce(p_rate,0),coalesce(p_active,true),coalesce(p_sort,0),coalesce(p_norm,8));
  else update pr_private.roles set name=trim(p_name),rate_type=p_rate_type,rate=coalesce(p_rate,0),active=coalesce(p_active,true),sort=coalesce(p_sort,0),norm_hours=coalesce(p_norm,8) where id=p_id; end if;
  return jsonb_build_object('ok',true);
end $$;

revoke all on all functions in schema pr_private from public, anon, authenticated;
do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid=p.pronamespace
           where n.nspname='public' and p.proname like 'pr\_%' loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated', f);
  end loop; end $$;

-- v3: такси только если день заканчивается позже taxi_after (по умолчанию 23:00)
insert into pr_private.settings(key,value) values ('taxi_after','23:00') on conflict (key) do nothing;

create or replace function public.pr_save_day(p_token text, p_user bigint, p_date date, p_start time, p_end time, p_role1 bigint, p_role2 bigint)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  u pr_private.users := pr_private.who(p_token);
  tgt pr_private.users;
  s int; e int; sp int; ta int; last_sl int; a int; b int; sl int; rid bigint;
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
  -- такси: если день заканчивается позже taxi_after (ночное время считается после полуночи)
  ta := pr_private.tmin(coalesce(pr_private.setting('taxi_after'),'23:00')::time);
  if ta < pr_private.tmin(pr_private.setting('day_starts')::time) then ta := ta + 1440; end if;
  last_sl := case when e > sp then 2 else 1 end;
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
            case when sl=last_sl and e > ta then coalesce(pr_private.setting('taxi')::numeric,0) else 0 end,
            st, case when st='confirmed' then u.id end, case when st='confirmed' then now() end, u.id, now())
    on conflict (user_id,work_date,slot) do update set
      start_m=excluded.start_m,end_m=excluded.end_m,hours=excluded.hours,role_id=excluded.role_id,rate_type=excluded.rate_type,
      rate=excluded.rate,norm_hours=excluded.norm_hours,pay=excluded.pay,taxi=excluded.taxi,status=excluded.status,confirmed_by=excluded.confirmed_by,
      confirmed_at=excluded.confirmed_at,edited_by=excluded.edited_by,updated_at=now();
  end loop;
  return jsonb_build_object('ok',true);
end $$;


create or replace function public.pr_setting_save(p_token text, p_key text, p_value text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare u pr_private.users := pr_private.who(p_token);
begin
  if u.access<>'admin' then return jsonb_build_object('ok',false,'error','Нет прав'); end if;
  if p_key not in ('taxi','split','day_starts','taxi_after') then return jsonb_build_object('ok',false,'error','Неизвестная настройка'); end if;
  insert into pr_private.settings(key,value) values (p_key,p_value) on conflict (key) do update set value=excluded.value;
  return jsonb_build_object('ok',true);
end $$;

select 'ok' r;

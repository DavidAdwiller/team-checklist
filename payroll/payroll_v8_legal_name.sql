-- v8: полное имя для выгрузки в Excel
alter table pr_private.users add column if not exists legal_name text;

create or replace function pr_private.state(u pr_private.users) returns jsonb
language sql stable security definer set search_path='' as $$
select jsonb_build_object(
  'me', jsonb_build_object('id',u.id,'login',u.login,'name',u.full_name,'access',u.access,'role_id',u.role_id,'salary',u.salary,'taxi_ok',u.taxi_ok),
  'today', pr_private.biz_date(),
  'settings', (select jsonb_object_agg(key,value) from pr_private.settings),
  'roles', coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name,'base_salary',base_salary,'norm_hours',norm_hours,'active',active,'sort',sort) order by sort,name)
            from pr_private.roles where active or u.access='admin'),'[]'::jsonb),
  'last_role', jsonb_build_object(
     '1',(select role_id from pr_private.shifts where user_id=u.id order by work_date desc, slot desc limit 1)),
  'users', case when u.access in ('chef','admin') then
     coalesce((select jsonb_agg(jsonb_build_object('id',id,'login',case when u.access='admin' then login end,'name',full_name,'legal_name',legal_name,'access',access,'active',active,
                 'role_id',role_id,'salary',salary,'taxi_ok',taxi_ok) order by full_name)
       from pr_private.users where u.access='admin' or active),'[]'::jsonb) end
) $$;

create or replace function public.pr_user_save(p_token text, p_id bigint, p_login text, p_name text, p_access text, p_active boolean, p_password text,
                                               p_role bigint, p_salary numeric, p_taxi boolean, p_legal text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare u pr_private.users := pr_private.who(p_token); res jsonb;
begin
  if u.access<>'admin' then return jsonb_build_object('ok',false,'error','Нет прав'); end if;
  res := public.pr_user_save(p_token,p_id,p_login,p_name,p_access,p_active,p_password,p_role,p_salary,p_taxi);
  if not (res->>'ok')::boolean then return res; end if;
  update pr_private.users set legal_name=nullif(trim(p_legal),'')
   where id=coalesce(p_id,(select id from pr_private.users where login=lower(trim(p_login))));
  return jsonb_build_object('ok',true);
end $$;

update pr_private.users set legal_name = v.n from (values
 ('marianna','Մարիաննա Կարապետյան'),('viktoria','Վիկտորիա Սարուխանյան'),('lilit','Լիլիթ Պողոսյան'),('angelina','Անգելինա Աղաջանյան'),
 ('gevorg','Գևորգ Հարությունյան'),('arsen','Արսեն Սիմոնյան'),('baghdasar','Բաղդասար Բայաթյան'),('davit.s','Դավիթ Սարգսյան'),
 ('hovhannes','Հովհաննես Հակոբյան'),('davit.k','Դավիթ Կիզիրյան'),('dunyagozel','Դունյագոզել Գուլմեդովա'),('karine.d','Կարինե Դավթյան'),
 ('khoren','Խորեն Սարկիսյան'),('karine','Կարինե')) v(l,n)
 where login = v.l and legal_name is null;

revoke all on all functions in schema pr_private from public, anon, authenticated;
do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid=p.pronamespace
           where n.nspname='public' and p.proname like 'pr\_%' loop
    execute format('revoke all on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated', f);
  end loop; end $$;
select login, legal_name from pr_private.users order by id;

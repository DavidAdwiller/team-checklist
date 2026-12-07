-- Зарплаты: таблицы (уже созданы в Supabase team-checklist)
create schema if not exists pr_private;
revoke all on schema pr_private from public, anon, authenticated;
create table pr_private.users(id bigint generated always as identity primary key, login text not null unique, full_name text not null, pass_hash text not null, access text not null check (access in ('worker','chef','admin')), active boolean not null default true, created_at timestamptz not null default now());
create table pr_private.sessions(token text primary key default encode(extensions.gen_random_bytes(24),'hex'), user_id bigint not null references pr_private.users(id) on delete cascade, expires_at timestamptz not null default now() + interval '60 days');
create table pr_private.failed(id bigint generated always as identity primary key, login text, at timestamptz default now());
create table pr_private.settings(key text primary key, value text not null);
insert into pr_private.settings values ('taxi','1000'),('split','17:00'),('day_starts','06:00');
create table pr_private.roles(id bigint generated always as identity primary key, name text not null, rate_type text not null default 'hour' check (rate_type in ('hour','shift')), rate numeric(12,2) not null default 0, active boolean not null default true, sort int not null default 0);
create table pr_private.shifts(id bigint generated always as identity primary key, user_id bigint not null references pr_private.users(id) on delete cascade, work_date date not null, slot smallint not null check (slot in (1,2)), start_m int not null, end_m int not null, hours numeric(6,2) not null, role_id bigint not null references pr_private.roles(id), rate_type text not null, rate numeric(12,2) not null, pay numeric(12,2) not null, taxi numeric(12,2) not null default 0, status text not null default 'pending' check (status in ('pending','confirmed')), confirmed_by bigint references pr_private.users(id), confirmed_at timestamptz, edited_by bigint references pr_private.users(id), updated_at timestamptz not null default now(), unique(user_id, work_date, slot));
create index on pr_private.shifts(work_date);

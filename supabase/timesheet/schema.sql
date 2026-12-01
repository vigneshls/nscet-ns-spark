-- NS Spark Timesheet (multi-user, /timesheet/) — database schema, RLS and reporting functions.
-- Run once on a fresh Supabase project (SQL editor). Deploy supabase/timesheet/functions/admin-users as an Edge Function (verify_jwt = true).
-- Roles: admin (sees all projects, allots projects) and faculty/HoD (sees only allotted projects).

create table public.profiles(
  id uuid primary key references auth.users(id) on delete cascade,
  email text not null,
  name text not null default '',
  department text not null default '',
  role text not null default 'faculty' check (role in ('admin','faculty')),
  active boolean not null default false,
  created_at timestamptz not null default now()
);

create function public.handle_new_user() returns trigger language plpgsql security definer set search_path='' as $$
begin
  insert into public.profiles(id,email) values (new.id, coalesce(new.email,''));
  return new;
end $$;
revoke execute on function public.handle_new_user() from public, anon, authenticated;
create trigger on_auth_user_created after insert on auth.users for each row execute function public.handle_new_user();

create function public.is_admin() returns boolean language sql stable security definer set search_path='' as $$
  select exists(select 1 from public.profiles where id=(select auth.uid()) and role='admin' and active)
$$;
create function public.has_admin() returns boolean language sql stable security definer set search_path='' as $$
  select exists(select 1 from public.profiles where role='admin' and active)
$$;

create table public.projects(
  id uuid primary key default gen_random_uuid(),
  name text not null,
  mentor text not null default '',
  dept text not null default '',
  start_date date,
  end_date date,
  description text not null default '',
  created_at timestamptz not null default now(),
  last_update_at timestamptz,
  last_update_by uuid
);
create table public.project_access(
  project_id uuid not null references public.projects(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key(project_id,user_id)
);
create index on public.project_access(user_id);

create function public.can_access(pid uuid) returns boolean language sql stable security definer set search_path='' as $$
  select public.is_admin() or exists(
    select 1 from public.project_access a join public.profiles p on p.id=a.user_id
    where a.project_id=pid and a.user_id=(select auth.uid()) and p.active)
$$;

create table public.project_members(
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects(id) on delete cascade,
  name text not null, role text not null default '', grp text not null default '',
  created_at timestamptz not null default now(),
  unique(id,project_id)
);
create index on public.project_members(project_id);
create table public.project_tasks(
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects(id) on delete cascade,
  code text not null, title text not null,
  status text not null default 'Not started' check (status in ('Not started','In progress','Done','Blocked')),
  created_at timestamptz not null default now(),
  unique(id,project_id)
);
create index on public.project_tasks(project_id);
create table public.timesheet_rows(
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects(id) on delete cascade,
  member_id uuid not null,
  task_id uuid,
  created_at timestamptz not null default now(),
  unique(id,project_id),
  foreign key(member_id,project_id) references public.project_members(id,project_id) on delete cascade,
  foreign key(task_id,project_id) references public.project_tasks(id,project_id) on delete cascade,
  unique nulls not distinct (project_id,member_id,task_id)
);
create index on public.timesheet_rows(member_id,project_id);
create index on public.timesheet_rows(task_id,project_id);
create table public.timesheet_entries(
  row_id uuid not null,
  project_id uuid not null,
  work_date date not null,
  hours numeric(4,2) not null check (hours>0 and hours<=24),
  updated_by uuid default auth.uid(),
  updated_at timestamptz not null default now(),
  primary key(row_id,work_date),
  foreign key(row_id,project_id) references public.timesheet_rows(id,project_id) on delete cascade
);
create index on public.timesheet_entries(project_id,work_date);

-- Admin edits are logged so the HoD can see them (shown in the app as "Admin changes").
create table public.timesheet_changes(
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects(id) on delete cascade,
  work_date date not null,
  member_name text,
  task_label text,
  old_hours numeric(4,2),
  new_hours numeric(4,2),
  changed_by uuid,
  changed_by_name text,
  changed_at timestamptz not null default now(),
  seen boolean not null default false
);
create index on public.timesheet_changes(project_id, changed_at desc);
create index on public.timesheet_changes(project_id) where not seen;

create function public.log_admin_change() returns trigger language plpgsql security definer set search_path='' as $$
declare pid uuid; rid uuid; wd date; vo numeric; vn numeric; mname text; tlabel text; aname text; uid uuid:=(select auth.uid());
begin
  if uid is null or not public.is_admin() then return null; end if;
  if tg_op='DELETE' then
    pid:=old.project_id; rid:=old.row_id; wd:=old.work_date; vo:=old.hours; vn:=null;
  elsif tg_op='INSERT' then
    pid:=new.project_id; rid:=new.row_id; wd:=new.work_date; vo:=null; vn:=new.hours;
  else
    pid:=new.project_id; rid:=new.row_id; wd:=new.work_date; vo:=old.hours; vn:=new.hours;
    if vo is not distinct from vn then return null; end if;
  end if;
  if not exists(select 1 from public.projects where id=pid) then return null; end if;
  select m.name, case when k.id is null then 'General' else k.code||' – '||k.title end into mname, tlabel
    from public.timesheet_rows r join public.project_members m on m.id=r.member_id left join public.project_tasks k on k.id=r.task_id where r.id=rid;
  select coalesce(nullif(name,''),email) into aname from public.profiles where id=uid;
  insert into public.timesheet_changes(project_id,work_date,member_name,task_label,old_hours,new_hours,changed_by,changed_by_name)
  values (pid,wd,coalesce(mname,'(removed member/row)'),coalesce(tlabel,'—'),vo,vn,uid,aname);
  return null;
end $$;
revoke execute on function public.log_admin_change() from public, anon, authenticated;
create trigger entries_admin_log after insert or update or delete on public.timesheet_entries for each row execute function public.log_admin_change();

-- Admin edits must not make a project look "recently updated by the HoD".
create function public.touch_project() returns trigger language plpgsql security definer set search_path='' as $$
begin
  if public.is_admin() then return null; end if;
  update public.projects set last_update_at=now(), last_update_by=(select auth.uid())
  where id=coalesce(new.project_id,old.project_id);
  return null;
end $$;
revoke execute on function public.touch_project() from public, anon, authenticated;
create trigger entries_touch after insert or update or delete on public.timesheet_entries for each row execute function public.touch_project();

-- Row level security
alter table public.profiles enable row level security;
alter table public.projects enable row level security;
alter table public.project_access enable row level security;
alter table public.project_members enable row level security;
alter table public.project_tasks enable row level security;
alter table public.timesheet_rows enable row level security;
alter table public.timesheet_entries enable row level security;
alter table public.timesheet_changes enable row level security;

create policy profiles_read on public.profiles for select to authenticated using (id=(select auth.uid()) or (select public.is_admin()));
create policy profiles_admin_update on public.profiles for update to authenticated using ((select public.is_admin())) with check ((select public.is_admin()));
create policy profiles_admin_delete on public.profiles for delete to authenticated using ((select public.is_admin()));

create policy projects_read on public.projects for select to authenticated using ((select public.can_access(id)));
create policy projects_admin_insert on public.projects for insert to authenticated with check ((select public.is_admin()));
create policy projects_admin_update on public.projects for update to authenticated using ((select public.is_admin())) with check ((select public.is_admin()));
create policy projects_admin_delete on public.projects for delete to authenticated using ((select public.is_admin()));

create policy access_read on public.project_access for select to authenticated using (user_id=(select auth.uid()) or (select public.is_admin()));
create policy access_admin_insert on public.project_access for insert to authenticated with check ((select public.is_admin()));
create policy access_admin_delete on public.project_access for delete to authenticated using ((select public.is_admin()));

create policy members_all on public.project_members for all to authenticated using ((select public.can_access(project_id))) with check ((select public.can_access(project_id)));
create policy tasks_all on public.project_tasks for all to authenticated using ((select public.can_access(project_id))) with check ((select public.can_access(project_id)));
create policy rows_all on public.timesheet_rows for all to authenticated using ((select public.can_access(project_id))) with check ((select public.can_access(project_id)));
create policy entries_all on public.timesheet_entries for all to authenticated using ((select public.can_access(project_id))) with check ((select public.can_access(project_id)));

create policy changes_read on public.timesheet_changes for select to authenticated using ((select public.can_access(project_id)));
create policy changes_mark_seen on public.timesheet_changes for update to authenticated
  using ((select public.can_access(project_id)) and not (select public.is_admin()))
  with check ((select public.can_access(project_id)) and not (select public.is_admin()));
revoke insert, update, delete on public.timesheet_changes from authenticated, anon;
grant update(seen) on public.timesheet_changes to authenticated;

revoke execute on function public.is_admin(), public.can_access(uuid), public.has_admin() from public, anon;
grant execute on function public.is_admin(), public.can_access(uuid) to authenticated;
grant execute on function public.has_admin() to anon, authenticated;

-- Reporting functions (security invoker: RLS applies). Week/month boundaries use Asia/Kolkata.
create function public.dashboard_stats() returns table(project_id uuid, member_count int, task_count int, tasks_done int, total_hours numeric, week_hours numeric, month_hours numeric, last_update_at timestamptz)
language sql stable set search_path='' as $$
  with t as (select (now() at time zone 'Asia/Kolkata')::date d)
  select p.id,
    (select count(*) from public.project_members m where m.project_id=p.id)::int,
    (select count(*) from public.project_tasks k where k.project_id=p.id)::int,
    (select count(*) from public.project_tasks k where k.project_id=p.id and k.status='Done')::int,
    coalesce((select sum(e.hours) from public.timesheet_entries e where e.project_id=p.id),0),
    coalesce((select sum(e.hours) from public.timesheet_entries e, t where e.project_id=p.id and e.work_date>=date_trunc('week',t.d)::date and e.work_date<date_trunc('week',t.d)::date+7),0),
    coalesce((select sum(e.hours) from public.timesheet_entries e, t where e.project_id=p.id and e.work_date>=date_trunc('month',t.d)::date and e.work_date<(date_trunc('month',t.d)+interval '1 month')::date),0),
    p.last_update_at
  from public.projects p order by p.name
$$;
create function public.daily_hours(n int default 14) returns table(work_date date, hours numeric)
language sql stable set search_path='' as $$
  select g::date, coalesce((select sum(e.hours) from public.timesheet_entries e where e.work_date=g::date),0)
  from generate_series(((now() at time zone 'Asia/Kolkata')::date - (n-1)), (now() at time zone 'Asia/Kolkata')::date, interval '1 day') g
  order by 1
$$;
create function public.project_summary(pid uuid) returns jsonb language sql stable set search_path='' as $$
  with t as (select (now() at time zone 'Asia/Kolkata')::date d),
  x as (
    select e.hours, e.work_date, m.name mname, coalesce(k.code||' – '||k.title,'General') tname
    from public.timesheet_entries e
    join public.timesheet_rows r on r.id=e.row_id and r.project_id=e.project_id
    join public.project_members m on m.id=r.member_id
    left join public.project_tasks k on k.id=r.task_id
    where e.project_id=pid)
  select jsonb_build_object(
    'by_member',(select coalesce(jsonb_agg(jsonb_build_object('name',n,'total',tot,'week',wk) order by tot desc),'[]') from (select mname n, sum(hours) tot, sum(hours) filter (where work_date>=date_trunc('week',(select d from t))::date and work_date<date_trunc('week',(select d from t))::date+7) wk from x group by mname) q),
    'by_task',(select coalesce(jsonb_agg(jsonb_build_object('name',n,'total',tot,'week',wk) order by tot desc),'[]') from (select tname n, sum(hours) tot, sum(hours) filter (where work_date>=date_trunc('week',(select d from t))::date and work_date<date_trunc('week',(select d from t))::date+7) wk from x group by tname) q))
$$;
revoke execute on function public.dashboard_stats(), public.daily_hours(int), public.project_summary(uuid) from public, anon;
grant execute on function public.dashboard_stats(), public.daily_hours(int), public.project_summary(uuid) to authenticated;

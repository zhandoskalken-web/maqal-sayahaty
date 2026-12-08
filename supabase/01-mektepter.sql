-- «Мақал саяхаты» — 3-кезең: мектептер, сыныптар, рөлдер және админ басқаруы.
-- Supabase → SQL Editor → түгел қойып → Run. Қайта іске қосуға болады (бар деректер өшпейді).
-- Алдында setup.sql, progress.sql, survey_report.sql іске қосылған болуы керек.
-- Бұл файлда құпия сөздер ЖОҚ (репозиторий ашық). Бар оқушылардың құпия сөздерін көрсету үшін
-- жеке файл (qupiya/02-qupiya-sozder.sql) бөлек іске қосылады.
--
-- Рөлдер (teachers.role):
--   admin  — барлық мектеп: мектеп, жауапты, сынып, жетекші, оқушы қосады, логин-құпия сөздерді көреді;
--   school — мектеп жауаптысы: тек өз мектебінде дәл солай;
--   class  — сынып жетекшісі: өз сыныбының нәтижесін және оқушыларының логиндерін көреді (өзгертпейді).
-- Рейтинг әр мектепте бөлек. Құпия сөздер шифрланған (bcrypt) және админдер көруі үшін ашық түрде де сақталады.

-- ═══ Кестелер ═══
create table if not exists public.schools (
  id int generated always as identity primary key,
  name text not null unique check (char_length(name) between 2 and 120),
  created_at timestamptz not null default now()
);
alter table public.schools enable row level security;
revoke all on public.schools from anon, authenticated;

create table if not exists public.classes (
  id int generated always as identity primary key,
  school_id int not null references public.schools(id) on delete cascade,
  name text not null check (char_length(name) between 1 and 20),
  unique (school_id, name)
);
alter table public.classes enable row level security;
revoke all on public.classes from anon, authenticated;

insert into public.schools (name) values ('Жолдасқали Досмұхамбетов лицейі') on conflict (name) do nothing;

alter table public.pupils add column if not exists school_id int references public.schools(id) on delete cascade;
alter table public.pupils add column if not exists pass_plain text;
update public.pupils set school_id = (select min(id) from public.schools) where school_id is null;
alter table public.pupils alter column school_id set not null;

alter table public.teachers add column if not exists school_id int references public.schools(id) on delete cascade;
alter table public.teachers add column if not exists role text not null default 'class';
alter table public.teachers add column if not exists pass_plain text;
alter table public.teachers drop constraint if exists teachers_role_check;
alter table public.teachers add constraint teachers_role_check check (role in ('admin', 'school', 'class'));
update public.teachers set role = 'admin', school_id = null where login in ('admin', 'adminmaqalspace');
update public.teachers set school_id = (select min(id) from public.schools) where role <> 'admin' and school_id is null;

-- Бас админнің логині: admin → adminmaqalspace (ашық сессиялары жабылады)
delete from public.teacher_sessions where login = 'admin';
update public.teachers set login = 'adminmaqalspace'
 where login = 'admin' and not exists (select 1 from public.teachers where login = 'adminmaqalspace');

insert into public.classes (school_id, name) select distinct school_id, cls from public.pupils on conflict do nothing;
insert into public.classes (school_id, name)
  select distinct school_id, cls from public.teachers where role = 'class' and cls is not null on conflict do nothing;

-- Сауалнама: мектебі (бар жауаптар — лицейдікі)
alter table public.survey add column if not exists school_id int;
update public.survey set school_id = (select min(id) from public.schools) where school_id is null and coalesce(cls, '') <> 'TEST';

-- ═══ Көмекші функциялар (сайттан шақырылмайды) ═══
-- Кириллица → латын (логин үшін): Жұмабай → zhumabay
create or replace function public.mq_translit(t text) returns text language sql immutable as $$
  select regexp_replace(
           translate(
             replace(replace(replace(replace(replace(replace(replace(replace(lower(coalesce(t, '')),
               'ж', 'zh'), 'ч', 'ch'), 'ш', 'sh'), 'щ', 'sh'), 'ю', 'yu'), 'я', 'ya'), 'ё', 'yo'), 'ц', 'ts'),
             'аәбвгғдезийкқлмнңоөпрстуұүфхһыіэ',
             'aabvggdeziykqlmnnooprstuuufhhyie'),
           '[^a-z0-9]', '', 'g')
$$;

-- Кездейсоқ құпия сөз: n әріп + m сан (тек кіші латын әріптері — кіру беті соған келтіреді)
create or replace function public.mq_gen_pass(n int, m int) returns text language plpgsql volatile
set search_path = public, extensions as $$
declare b bytea := extensions.gen_random_bytes(n + m); s text := ''; i int;
begin
  for i in 0 .. n - 1 loop s := s || substr('bcdfghjkmnprstvz', get_byte(b, i) % 16 + 1, 1); end loop;
  for i in n .. n + m - 1 loop s := s || (get_byte(b, i) % 10)::text; end loop;
  return s;
end $$;

-- Бос логин: base, base2, base3 …
create or replace function public.mq_free_login(base text) returns text language plpgsql stable
set search_path = public as $$
declare l text := base; i int := 1;
begin
  while exists (select 1 from public.pupils where login = l) or exists (select 1 from public.teachers where login = l) loop
    i := i + 1; l := base || i;
  end loop;
  return l;
end $$;

-- Мұғалім (админ) сессиясы бойынша кім екені
create or replace function public.mq_staff(p_token uuid) returns public.teachers language sql stable
security definer set search_path = public as $$
  select t.* from public.teacher_sessions s join public.teachers t on t.login = s.login where s.token = p_token
$$;

-- Осы мектепті басқара ала ма (admin — бәрін, school — өз мектебін)
create or replace function public.mq_manage(p_token uuid, p_school int) returns public.teachers language plpgsql stable
security definer set search_path = public as $$
declare t public.teachers := public.mq_staff(p_token);
begin
  if t.login is null then raise exception 'Сессия аяқталды, қайта кіріңіз'; end if;
  if t.role = 'admin' then
    if p_school is not null and not exists (select 1 from public.schools where id = p_school) then raise exception 'Мектеп табылмады'; end if;
    return t;
  end if;
  if t.role = 'school' and t.school_id = p_school then return t; end if;
  raise exception 'Бұл әрекетке рұқсат жоқ';
end $$;

-- ═══ Кіру (мектебі де қайтарылады) ═══
create or replace function public.pupil_login(p_login text, p_pass text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare r record; t uuid;
begin
  select p.*, s.name school_name into r from public.pupils p join public.schools s on s.id = p.school_id
   where p.login = lower(trim(p_login)) and p.pass_hash = extensions.crypt(p_pass, p.pass_hash);
  if not found then return null; end if;
  insert into public.sessions(login) values (r.login) returning token into t;
  return json_build_object('login', r.login, 'name', r.name, 'cls', r.cls, 'token', t,
                           'school_id', r.school_id, 'school', r.school_name);
end $$;

create or replace function public.teacher_login(p_login text, p_pass text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare r record; t uuid;
begin
  select tt.*, s.name school_name into r from public.teachers tt left join public.schools s on s.id = tt.school_id
   where tt.login = lower(trim(p_login)) and tt.pass_hash = extensions.crypt(p_pass, tt.pass_hash);
  if not found then return null; end if;
  insert into public.teacher_sessions(login) values (r.login) returning token into t;
  return json_build_object('login', r.login, 'name', r.name, 'cls', r.cls, 'token', t, 'teacher', true,
                           'role', r.role, 'school_id', r.school_id, 'school', r.school_name);
end $$;

-- Рейтинг — тек өз мектебінің оқушылары
create or replace function public.get_rank(p_token uuid)
returns json language plpgsql stable security definer set search_path = public as $$
declare l text; sc int;
begin
  select s.login, p.school_id into l, sc from public.sessions s join public.pupils p on p.login = s.login where s.token = p_token;
  if l is null then return null; end if;
  return (select coalesce(json_agg(json_build_object('name', p.name, 'cls', p.cls, 'xp', coalesce(g.xp, 0),
            'lessons', coalesce(g.lessons, 0), 'me', p.login = l) order by coalesce(g.xp, 0) desc, p.name), '[]'::json)
          from public.pupils p left join public.progress g on g.login = p.login
          where p.school_id = sc);
end $$;

-- Мұғалімге оқушылардың прогресі: admin — бәрі, school — өз мектебі, class — өз сыныбы
create or replace function public.teacher_report(p_token uuid)
returns json language plpgsql stable security definer set search_path = public as $$
declare t public.teachers := public.mq_staff(p_token);
begin
  if t.login is null then return null; end if;
  return (select coalesce(json_agg(json_build_object('login', p.login, 'name', p.name, 'cls', p.cls,
            'school_id', p.school_id, 'school', s.name,
            'xp', coalesce(g.xp, 0), 'lessons', coalesce(g.lessons, 0), 'updated', g.updated_at, 'data', g.data)
            order by s.name, p.cls, p.name), '[]'::json)
          from public.pupils p join public.schools s on s.id = p.school_id left join public.progress g on g.login = p.login
          where t.role = 'admin' or (p.school_id = t.school_id and (t.role = 'school' or p.cls = t.cls)));
end $$;

create or replace function public.teacher_survey(p_token uuid)
returns json language plpgsql stable security definer set search_path = public as $$
declare t public.teachers := public.mq_staff(p_token);
begin
  if t.login is null then return null; end if;
  return (select coalesce(json_agg(json_build_object('t', v.created_at, 'kind', v.kind, 'cls', v.cls, 'lesson', v.lesson,
            'school_id', v.school_id, 'score', v.score, 'stages', v.stages, 'a', v.answers) order by v.created_at), '[]'::json)
          from public.survey v
          where coalesce(v.cls, '') <> 'TEST'
            and (t.role = 'admin' or (v.school_id = t.school_id and (t.role = 'school' or v.cls = t.cls))));
end $$;

-- ═══ Админ: логиндер мен басқару ═══
-- Мектептер, сыныптар, мұғалімдер мен оқушылар (логин + құпия сөз) — рөлге қарай
create or replace function public.mq_admin_data(p_token uuid)
returns json language plpgsql stable security definer set search_path = public as $$
declare t public.teachers := public.mq_staff(p_token);
begin
  if t.login is null then return null; end if;
  return json_build_object(
    'me', json_build_object('login', t.login, 'role', t.role, 'school_id', t.school_id, 'cls', t.cls),
    'schools', (select coalesce(json_agg(json_build_object('id', s.id, 'name', s.name) order by s.name), '[]'::json)
                  from public.schools s where t.role = 'admin' or s.id = t.school_id),
    'classes', (select coalesce(json_agg(json_build_object('school_id', c.school_id, 'name', c.name) order by c.name), '[]'::json)
                  from public.classes c
                 where t.role = 'admin' or (c.school_id = t.school_id and (t.role = 'school' or c.name = t.cls))),
    'teachers', (select coalesce(json_agg(json_build_object('login', x.login, 'name', x.name, 'role', x.role,
                   'school_id', x.school_id, 'cls', x.cls, 'pass', x.pass_plain) order by x.role, x.cls nulls first, x.name), '[]'::json)
                   from public.teachers x
                  where t.role = 'admin' or (t.role = 'school' and x.school_id = t.school_id) or x.login = t.login),
    'pupils', (select coalesce(json_agg(json_build_object('login', p.login, 'name', p.name, 'cls', p.cls,
                 'school_id', p.school_id, 'pass', p.pass_plain) order by p.cls, p.name), '[]'::json)
                 from public.pupils p
                where t.role = 'admin' or (p.school_id = t.school_id and (t.role = 'school' or p.cls = t.cls))));
end $$;

-- Мұғалім/жауапты аккаунтын жасау (ішкі): логин мен құпия сөзді қайтарады
create or replace function public.mq_make_staff(p_school int, p_role text, p_name text, p_cls text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare l text; pw text := public.mq_gen_pass(4, 4); nm text := left(regexp_replace(trim(coalesce(p_name, '')), '\s+', ' ', 'g'), 80);
begin
  if p_role = 'school' then
    l := public.mq_free_login('jauapty.' || p_school);
    if nm = '' then nm := 'Мектеп жауаптысы'; end if;
  else
    l := public.mq_free_login('jetekshi.' || coalesce(nullif(public.mq_translit(p_cls), ''), 'x')
                              || case when p_school = (select min(id) from public.schools) then '' else '.' || p_school end);
    if nm = '' then nm := p_cls || ' сынып жетекшісі'; end if;
  end if;
  insert into public.teachers (login, pass_hash, pass_plain, name, cls, school_id, role)
  values (l, extensions.crypt(pw, extensions.gen_salt('bf', 8)), pw, nm, case when p_role = 'class' then p_cls end, p_school, p_role);
  return json_build_object('login', l, 'pass', pw, 'name', nm, 'role', p_role, 'cls', p_cls);
end $$;

-- Жаңа мектеп (тек бас админ) + қаласа жауаптысы
create or replace function public.mq_add_school(p_token uuid, p_name text, p_resp text)
returns json language plpgsql security definer set search_path = public as $$
declare t public.teachers := public.mq_manage(p_token, null); v_id int;
  nm text := left(regexp_replace(trim(coalesce(p_name, '')), '\s+', ' ', 'g'), 120);
begin
  if t.role <> 'admin' then raise exception 'Мектепті тек бас админ қосады'; end if;
  if char_length(nm) < 2 then raise exception 'Мектеп атауын жазыңыз'; end if;
  if exists (select 1 from public.schools where lower(name) = lower(nm)) then raise exception 'Мұндай мектеп бар'; end if;
  insert into public.schools (name) values (nm) returning id into v_id;
  return json_build_object('school_id', v_id, 'name', nm,
    'staff', case when coalesce(trim(p_resp), '') <> '' then public.mq_make_staff(v_id, 'school', p_resp, null) end);
end $$;

-- Мектеп жауаптысы (бас админ) немесе сынып жетекшісі (бас админ / мектеп жауаптысы)
create or replace function public.mq_add_staff(p_token uuid, p_school int, p_role text, p_name text, p_cls text)
returns json language plpgsql security definer set search_path = public as $$
declare t public.teachers := public.mq_manage(p_token, p_school); c text := upper(left(trim(coalesce(p_cls, '')), 20));
begin
  if p_role not in ('school', 'class') then raise exception 'Рөл қате'; end if;
  if p_role = 'school' and t.role <> 'admin' then raise exception 'Мектеп жауаптысын тек бас админ қосады'; end if;
  if p_role = 'class' then
    if c = '' then raise exception 'Сыныпты көрсетіңіз'; end if;
    insert into public.classes (school_id, name) values (p_school, c) on conflict do nothing;
  end if;
  return public.mq_make_staff(p_school, p_role, p_name, case when p_role = 'class' then c end);
end $$;

-- Сынып қосу (қаласа сынып жетекшісімен бірге)
create or replace function public.mq_add_class(p_token uuid, p_school int, p_cls text, p_teacher text)
returns json language plpgsql security definer set search_path = public as $$
declare t public.teachers := public.mq_manage(p_token, p_school); c text := upper(left(regexp_replace(trim(coalesce(p_cls, '')), '\s+', '', 'g'), 20));
begin
  if c = '' then raise exception 'Сынып атауын жазыңыз (мысалы, 7А)'; end if;
  if exists (select 1 from public.classes where school_id = p_school and name = c) then raise exception 'Бұл сынып бар: %', c; end if;
  insert into public.classes (school_id, name) values (p_school, c);
  return json_build_object('cls', c,
    'staff', case when coalesce(trim(p_teacher), '') <> '' then public.mq_make_staff(p_school, 'class', p_teacher, c) end);
end $$;

-- Оқушыларды қосу. p_list: [{"surname": "Жұмабай", "name": "Ануар"}, …] → логин anuar.z, аты «Ануар Ж.»
create or replace function public.mq_add_pupils(p_token uuid, p_school int, p_cls text, p_list jsonb)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare t public.teachers := public.mq_manage(p_token, p_school);
  c text := upper(left(regexp_replace(trim(coalesce(p_cls, '')), '\s+', '', 'g'), 20));
  x jsonb; sn text; fn text; l text; pw text; nm text; out jsonb := '[]'::jsonb;
begin
  if c = '' then raise exception 'Сыныпты көрсетіңіз'; end if;
  if p_list is null or jsonb_typeof(p_list) <> 'array' or jsonb_array_length(p_list) = 0 then raise exception 'Оқушылар тізімі бос'; end if;
  if jsonb_array_length(p_list) > 60 then raise exception 'Бір рет ең көбі 60 оқушы қосуға болады'; end if;
  insert into public.classes (school_id, name) values (p_school, c) on conflict do nothing;
  for x in select * from jsonb_array_elements(p_list) loop
    sn := left(regexp_replace(trim(coalesce(x ->> 'surname', '')), '\s+', ' ', 'g'), 60);
    fn := left(regexp_replace(trim(coalesce(x ->> 'name', '')), '\s+', ' ', 'g'), 60);
    if fn = '' or public.mq_translit(fn) = '' then raise exception 'Оқушының аты жазылмаған: «% %»', sn, fn; end if;
    l := public.mq_free_login(left(public.mq_translit(split_part(fn, ' ', 1)), 20)
                              || case when public.mq_translit(sn) <> '' then '.' || left(public.mq_translit(sn), 1) else '' end);
    pw := public.mq_gen_pass(3, 3);
    nm := fn || case when sn <> '' then ' ' || upper(left(sn, 1)) || '.' else '' end;
    insert into public.pupils (login, pass_hash, pass_plain, name, cls, school_id)
    values (l, extensions.crypt(pw, extensions.gen_salt('bf', 8)), pw, nm, c, p_school);
    out := out || jsonb_build_array(jsonb_build_object('login', l, 'pass', pw, 'name', nm, 'full', trim(sn || ' ' || fn), 'cls', c));
  end loop;
  return json_build_object('cls', c, 'pupils', out);
end $$;

-- Құпия сөзді жаңарту (оқушы немесе мұғалім). Ашық сессиялары жабылады.
create or replace function public.mq_reset_pass(p_token uuid, p_kind text, p_login text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare sc int; rl text; pw text; t public.teachers;
begin
  if p_kind = 'pupil' then
    select school_id into sc from public.pupils where login = p_login;
    if sc is null then raise exception 'Оқушы табылмады'; end if;
    t := public.mq_manage(p_token, sc);
    pw := public.mq_gen_pass(3, 3);
    update public.pupils set pass_hash = extensions.crypt(pw, extensions.gen_salt('bf', 8)), pass_plain = pw where login = p_login;
    delete from public.sessions where login = p_login;
  elsif p_kind = 'teacher' then
    select school_id, role into sc, rl from public.teachers where login = p_login;
    if rl is null then raise exception 'Мұғалім табылмады'; end if;
    t := public.mq_staff(p_token);
    if t.login is null then raise exception 'Сессия аяқталды, қайта кіріңіз'; end if;
    if not (t.role = 'admin' or (t.role = 'school' and rl = 'class' and sc = t.school_id)) then
      raise exception 'Бұл әрекетке рұқсат жоқ';
    end if;
    pw := public.mq_gen_pass(4, 4);
    update public.teachers set pass_hash = extensions.crypt(pw, extensions.gen_salt('bf', 8)), pass_plain = pw where login = p_login;
    delete from public.teacher_sessions where login = p_login and token <> p_token;
  else
    raise exception 'Түрі қате';
  end if;
  return json_build_object('login', p_login, 'pass', pw);
end $$;

-- Оқушыны өшіру (прогресімен бірге)
create or replace function public.mq_delete_pupil(p_token uuid, p_login text)
returns boolean language plpgsql security definer set search_path = public as $$
declare sc int;
begin
  select school_id into sc from public.pupils where login = p_login;
  if sc is null then raise exception 'Оқушы табылмады'; end if;
  perform public.mq_manage(p_token, sc);
  delete from public.pupils where login = p_login;
  return true;
end $$;

-- Мектеп атауын өзгерту (тек бас админ)
create or replace function public.mq_rename_school(p_token uuid, p_school int, p_name text)
returns boolean language plpgsql security definer set search_path = public as $$
declare t public.teachers := public.mq_manage(p_token, p_school); nm text := left(regexp_replace(trim(coalesce(p_name, '')), '\s+', ' ', 'g'), 120);
begin
  if t.role <> 'admin' then raise exception 'Мектеп атауын тек бас админ өзгертеді'; end if;
  if char_length(nm) < 2 then raise exception 'Мектеп атауын жазыңыз'; end if;
  update public.schools set name = nm where id = p_school;
  return true;
end $$;

-- ═══ Құқықтар ═══
revoke all on function public.mq_translit(text), public.mq_gen_pass(int, int), public.mq_free_login(text),
  public.mq_staff(uuid), public.mq_manage(uuid, int), public.mq_make_staff(int, text, text, text) from public, anon, authenticated;
revoke all on function public.pupil_login(text, text), public.teacher_login(text, text), public.get_rank(uuid),
  public.teacher_report(uuid), public.teacher_survey(uuid), public.mq_admin_data(uuid), public.mq_add_school(uuid, text, text),
  public.mq_add_staff(uuid, int, text, text, text), public.mq_add_class(uuid, int, text, text),
  public.mq_add_pupils(uuid, int, text, jsonb), public.mq_reset_pass(uuid, text, text), public.mq_delete_pupil(uuid, text),
  public.mq_rename_school(uuid, int, text) from public;
grant execute on function public.pupil_login(text, text), public.teacher_login(text, text), public.get_rank(uuid),
  public.teacher_report(uuid), public.teacher_survey(uuid), public.mq_admin_data(uuid), public.mq_add_school(uuid, text, text),
  public.mq_add_staff(uuid, int, text, text, text), public.mq_add_class(uuid, int, text, text),
  public.mq_add_pupils(uuid, int, text, jsonb), public.mq_reset_pass(uuid, text, text), public.mq_delete_pupil(uuid, text),
  public.mq_rename_school(uuid, int, text) to anon;

-- «Мақал саяхаты» — құпия сөздерде ұятсыз тіркес болмасын.
-- Supabase → SQL Editor → түгел қойып → Run. Қайта іске қосуға болады. 01-mektepter.sql бұрын іске қосылған болуы керек.
-- 1) mq_bad_password — ұятсыз/дөрекі тіркес бар ма (ағылшын, орыс, қазақ сөздерінің латынша жазылуы).
-- 2) mq_gen_pass — ондай құпия сөз шықса, қайта жасайды (оқушы, жетекші, мектеп жауаптысы).
-- 3) Бар құпия сөздер тексеріледі: ұятсыз тіркесі барлары ауыстырылады; соңында ауыстырылғандардың тізімі шығады.

create or replace function public.mq_bad_password(p text) returns boolean
language sql immutable as $$
  select regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(lower(coalesce(p, '')),
           '(?<=[a-z])3(?=[a-z])', 'e', 'g'), '(?<=[a-z])4(?=[a-z])', 'a', 'g'), '(?<=[a-z])5(?=[a-z])', 's', 'g'),
           '(?<=[a-z])7(?=[a-z])', 't', 'g'), '(?<=[a-z])8(?=[a-z])', 'b', 'g')
         ~ '(sex|seks|xxx|fuc|fuk|fck|phuk|cum|cunt|dick|dik|dck|cock|ass|arse|gay|fag|nig|negr|porn|prn|pzd|pizd|pezd|huy|huj|hue|hui|xuy|xuj|xue|xyu|xer|eba|ebl|ebn|yeb|eby|bly|suka|syka|sik|sig|nax|nah|mudak|mdk|pdr|pidr|pedik|gnd|gondon|zhop|jop|zop|kut|kot|qot|amk|amq|anal|anus|tit|vag|shit|crap|piss|bitch|btch|whor|slut|trah|trax|chmo|loh|lox|daun|dibil|durak|nazi|kkk|kys|wtf|tvar|sper|chlen|pipi|popa|zad)'
$$;

create or replace function public.mq_gen_pass(n int, m int) returns text language plpgsql volatile
set search_path = public, extensions as $$
declare b bytea; s text; i int; tries int := 0;
begin
  loop
    b := extensions.gen_random_bytes(n + m); s := '';
    for i in 0 .. n - 1 loop s := s || substr('bcdfghjkmnprstvz', get_byte(b, i) % 16 + 1, 1); end loop;
    for i in n .. n + m - 1 loop s := s || (get_byte(b, i) % 10)::text; end loop;
    exit when not public.mq_bad_password(s) or tries >= 100;
    tries := tries + 1;
  end loop;
  return s;
end $$;

revoke all on function public.mq_bad_password(text), public.mq_gen_pass(int, int) from public, anon, authenticated;

-- Бар құпия сөздерді тазалау
drop table if exists _mq_pw_changed;
create temp table _mq_pw_changed (kind text, login text, name text, cls text, school_id int, pass text);
with bad as (select login, public.mq_gen_pass(3, 3) np from public.pupils where pass_plain is not null and public.mq_bad_password(pass_plain)),
upd as (update public.pupils p set pass_plain = bad.np, pass_hash = extensions.crypt(bad.np, extensions.gen_salt('bf', 8))
          from bad where p.login = bad.login returning p.login, p.name, p.cls, p.school_id, p.pass_plain)
insert into _mq_pw_changed select 'Оқушы', login, name, cls, school_id, pass_plain from upd;
with bad as (select login, public.mq_gen_pass(4, 4) np from public.teachers where pass_plain is not null and public.mq_bad_password(pass_plain)),
upd as (update public.teachers t set pass_plain = bad.np, pass_hash = extensions.crypt(bad.np, extensions.gen_salt('bf', 8))
          from bad where t.login = bad.login returning t.login, t.name, t.cls, t.school_id, t.pass_plain)
insert into _mq_pw_changed select 'Мұғалім', login, name, cls, school_id, pass_plain from upd;
delete from public.sessions where login in (select login from _mq_pw_changed where kind = 'Оқушы');

select c.kind as "Кім", c.name as "Аты", coalesce(c.cls, '') as "Сынып", coalesce(s.name, '') as "Мектеп",
       c.login as "Логин", c.pass as "Жаңа құпия сөз"
  from _mq_pw_changed c left join public.schools s on s.id = c.school_id
 order by s.name, c.cls, c.name;

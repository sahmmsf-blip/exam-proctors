-- =====================================================================
--  المنصة الذكية لإدارة الاختبارات وتوزيع المراقبين — الإصدار 2.0 (Supabase)
--  Developed & Engineered By Sahm Al-Ajarma & Malik Al-Rawashda
--
--  شغّل هذا الملف كاملاً مرة واحدة من: Supabase > SQL Editor > New query
--  آمن لإعادة التشغيل (لا يحذف بيانات موجودة).
--  كل الجداول تبدأ بـ exam_ حتى لا تتعارض مع أي تطبيق آخر في نفس المشروع.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------------
-- الجداول
-- ---------------------------------------------------------------------

create table if not exists public.exam_profiles (
  user_id      uuid primary key references auth.users(id) on delete cascade,
  role         text not null check (role in ('admin', 'teacher')),
  display_name text not null default ''
);

create table if not exists public.exam_settings (
  id              int primary key default 1 check (id = 1),
  school_name     text not null default 'مدرسة جميل شاكر الثانوية للبنين',
  period_name     text not null default '',
  announcements   text not null default 'أهلاً بكم في المنصة الذكية | يرجى الالتزام بالتعليمات.',
  alarm_active    boolean not null default false,
  alarm_message   text not null default 'يرجى الانتباه لتعليمات الإدارة والتعميمات الجديدة فوراً.',
  alarm_at        timestamptz,
  exam_date       date,
  exam_start      text not null default '',
  exam_end        text not null default '',
  standby_count   int not null default 5 check (standby_count between 0 and 50),
  last_final_key  text not null default '',
  last_final_at   timestamptz,
  version         bigint not null default 0,
  updated_at      timestamptz not null default now()
);
insert into public.exam_settings (id) values (1) on conflict (id) do nothing;

create table if not exists public.exam_teachers (
  id         bigint generated always as identity primary key,
  name       text not null unique check (length(trim(name)) > 0),
  status     text not null default 'متاح' check (status in (
               'متاح','غائب','معفى (حالة مرضية)','لجنة اختبارات','واضع اختبار اليوم',
               'موكل بمهمة أخرى','احتياط','استراحة')),
  reason     text not null default '',
  burden     int  not null default 0 check (burden >= 0),
  created_at timestamptz not null default now()
);

create table if not exists public.exam_rooms (
  id               bigint generated always as identity primary key,
  name             text not null unique check (length(trim(name)) > 0),
  sort_order       int  not null default 0,
  capacity         smallint not null default 2 check (capacity in (1, 2)),
  active           boolean not null default true,
  p1               bigint references public.exam_teachers(id) on delete set null,
  p2               bigint references public.exam_teachers(id) on delete set null,
  emergency        boolean not null default false,
  emergency_reason text not null default '',
  check (p1 is null or p2 is null or p1 <> p2)
);

create table if not exists public.exam_archives (
  id          bigint generated always as identity primary key,
  created_at  timestamptz not null default now(),
  exam_date   date,
  exam_start  text not null default '',
  exam_end    text not null default '',
  period_name text not null default '',
  rooms       jsonb not null default '[]'::jsonb,
  standby     jsonb not null default '[]'::jsonb,
  created_by  text not null default ''
);

create table if not exists public.exam_audit (
  id      bigint generated always as identity primary key,
  at      timestamptz not null default now(),
  action  text not null,
  details text not null default '',
  actor   text not null default ''
);
create index if not exists exam_audit_at_idx on public.exam_audit (at desc);

-- 28 قاعة افتراضياً (فقط إن كان الجدول فارغاً)
insert into public.exam_rooms (name, sort_order)
select 'قاعة ' || g, g from generate_series(1, 28) g
where not exists (select 1 from public.exam_rooms);

-- ---------------------------------------------------------------------
-- دوال مساعدة
-- ---------------------------------------------------------------------

create or replace function public.exam_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.exam_profiles where user_id = auth.uid()
$$;

create or replace function public.exam_is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select role = 'admin' from public.exam_profiles where user_id = auth.uid()), false)
$$;

create or replace function public.exam_actor() returns text
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select nullif(display_name, '') from public.exam_profiles where user_id = auth.uid()),
    (select case role when 'admin' then 'المدير' else 'معلم' end from public.exam_profiles where user_id = auth.uid()),
    'النظام')
$$;

create or replace function public.exam_log(p_action text, p_details text) returns void
language sql security definer set search_path = public as $$
  insert into public.exam_audit (action, details, actor) values (p_action, coalesce(p_details, ''), public.exam_actor());
$$;

create or replace function public.exam_require_admin() returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.exam_is_admin() then
    raise exception 'هذه العملية متاحة للمدير فقط' using errcode = '42501';
  end if;
end $$;

create or replace function public.exam_tname(p_id bigint) returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select name from public.exam_teachers where id = p_id), '---')
$$;

-- رفع رقم الإصدار عند أي تغيير (يستقبله الجميع لحظياً عبر Realtime)
create or replace function public.exam_bump() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.exam_settings set version = version + 1, updated_at = now() where id = 1;
  return null;
end $$;

drop trigger if exists exam_bump_teachers on public.exam_teachers;
create trigger exam_bump_teachers after insert or update or delete on public.exam_teachers
  for each statement execute function public.exam_bump();
drop trigger if exists exam_bump_rooms on public.exam_rooms;
create trigger exam_bump_rooms after insert or update or delete on public.exam_rooms
  for each statement execute function public.exam_bump();

-- تسجيل تلقائي للتعديلات المباشرة (خارج الدوال الجماعية التي تسجل بنفسها)
create or replace function public.exam_audit_row() returns trigger
language plpgsql security definer set search_path = public as $$
declare d text := '';
begin
  if coalesce(current_setting('exam.bulk', true), '') = 'on' then
    return coalesce(new, old);
  end if;
  if tg_table_name = 'exam_teachers' then
    if tg_op = 'INSERT' then perform public.exam_log('إضافة معلم', new.name);
    elsif tg_op = 'DELETE' then perform public.exam_log('حذف معلم', old.name || ' — العبء كان: ' || old.burden);
    else
      if new.name   is distinct from old.name   then d := d || ' الاسم: ' || old.name || ' ← ' || new.name; end if;
      if new.status is distinct from old.status then d := d || ' الحالة: ' || new.status; end if;
      if new.reason is distinct from old.reason and new.reason <> '' then d := d || ' السبب: ' || new.reason; end if;
      if new.burden is distinct from old.burden then d := d || ' العبء: ' || old.burden || ' ← ' || new.burden; end if;
      if d <> '' then perform public.exam_log('تعديل معلم', '(' || new.name || ')' || d); end if;
    end if;
  elsif tg_table_name = 'exam_rooms' then
    if tg_op = 'INSERT' then perform public.exam_log('إضافة قاعة', new.name);
    elsif tg_op = 'DELETE' then perform public.exam_log('حذف قاعة', old.name);
    else
      if new.name     is distinct from old.name     then d := d || ' الاسم: ' || old.name || ' ← ' || new.name; end if;
      if new.capacity is distinct from old.capacity then d := d || ' السعة: ' || case new.capacity when 1 then 'مراقب واحد' else 'مراقبان' end; end if;
      if new.active   is distinct from old.active   then d := d || case when new.active then ' فُعّلت' else ' أُغلقت' end; end if;
      if d <> '' then perform public.exam_log('تعديل قاعة', new.name || d); end if;
    end if;
  elsif tg_table_name = 'exam_settings' then
    if new.announcements is distinct from old.announcements then perform public.exam_log('نشر تعميم', new.announcements); end if;
    if new.alarm_active  is distinct from old.alarm_active  then
      perform public.exam_log(case when new.alarm_active then 'تفعيل إنذار' else 'إيقاف إنذار' end, case when new.alarm_active then new.alarm_message else '' end);
    end if;
    if new.exam_date is distinct from old.exam_date or new.exam_start is distinct from old.exam_start or new.exam_end is distinct from old.exam_end then
      perform public.exam_log('تعديل التوقيت', coalesce(new.exam_date::text, '') || ' — ' || new.exam_start || ' إلى ' || new.exam_end);
    end if;
    if new.school_name is distinct from old.school_name or new.standby_count is distinct from old.standby_count or new.period_name is distinct from old.period_name then
      perform public.exam_log('تعديل الإعدادات', new.school_name || ' | الاحتياط: ' || new.standby_count || ' | ' || new.period_name);
    end if;
  end if;
  return coalesce(new, old);
end $$;

drop trigger if exists exam_audit_teachers on public.exam_teachers;
create trigger exam_audit_teachers after insert or update or delete on public.exam_teachers
  for each row execute function public.exam_audit_row();
drop trigger if exists exam_audit_rooms on public.exam_rooms;
create trigger exam_audit_rooms after insert or update or delete on public.exam_rooms
  for each row execute function public.exam_audit_row();
drop trigger if exists exam_audit_settings on public.exam_settings;
create trigger exam_audit_settings after update on public.exam_settings
  for each row when (old.version = new.version) execute function public.exam_audit_row();

-- منع تعيين نفس المعلم في قاعتين
create or replace function public.exam_no_double() returns trigger
language plpgsql set search_path = public as $$
begin
  if new.p1 is not null and exists (select 1 from public.exam_rooms where id <> new.id and (p1 = new.p1 or p2 = new.p1)) then
    raise exception 'المعلم (%) مكلّف في قاعة أخرى', public.exam_tname(new.p1);
  end if;
  if new.p2 is not null and exists (select 1 from public.exam_rooms where id <> new.id and (p1 = new.p2 or p2 = new.p2)) then
    raise exception 'المعلم (%) مكلّف في قاعة أخرى', public.exam_tname(new.p2);
  end if;
  return new;
end $$;
drop trigger if exists exam_no_double_trg on public.exam_rooms;
create constraint trigger exam_no_double_trg after insert or update of p1, p2 on public.exam_rooms
  deferrable initially deferred for each row execute function public.exam_no_double();

-- ---------------------------------------------------------------------
-- الصلاحيات (Row Level Security)
-- ---------------------------------------------------------------------

alter table public.exam_profiles enable row level security;
alter table public.exam_settings enable row level security;
alter table public.exam_teachers enable row level security;
alter table public.exam_rooms    enable row level security;
alter table public.exam_archives enable row level security;
alter table public.exam_audit    enable row level security;

drop policy if exists exam_profiles_self on public.exam_profiles;
create policy exam_profiles_self on public.exam_profiles for select to authenticated
  using (user_id = auth.uid() or public.exam_is_admin());

drop policy if exists exam_settings_read on public.exam_settings;
create policy exam_settings_read on public.exam_settings for select to authenticated using (public.exam_role() is not null);
drop policy if exists exam_settings_write on public.exam_settings;
create policy exam_settings_write on public.exam_settings for update to authenticated using (public.exam_is_admin()) with check (public.exam_is_admin());

drop policy if exists exam_rooms_read on public.exam_rooms;
create policy exam_rooms_read on public.exam_rooms for select to authenticated using (public.exam_role() is not null);
drop policy if exists exam_rooms_write on public.exam_rooms;
create policy exam_rooms_write on public.exam_rooms for all to authenticated using (public.exam_is_admin()) with check (public.exam_is_admin());

-- المعلمون: المدير يقرأ الجدول مباشرة. المعلم يقرأ عبر الدالة exam_get_teachers (تُخفي أسباب الإعفاء الطبي).
drop policy if exists exam_teachers_admin on public.exam_teachers;
create policy exam_teachers_admin on public.exam_teachers for all to authenticated using (public.exam_is_admin()) with check (public.exam_is_admin());

drop policy if exists exam_archives_admin on public.exam_archives;
create policy exam_archives_admin on public.exam_archives for all to authenticated using (public.exam_is_admin()) with check (public.exam_is_admin());

drop policy if exists exam_audit_admin on public.exam_audit;
create policy exam_audit_admin on public.exam_audit for select to authenticated using (public.exam_is_admin());

revoke all on public.exam_audit from anon;
revoke all on public.exam_profiles, public.exam_settings, public.exam_teachers, public.exam_rooms, public.exam_archives from anon;

-- ---------------------------------------------------------------------
-- دوال المنصة (RPC)
-- ---------------------------------------------------------------------

-- قائمة المعلمين لجميع المستخدمين المسجلين (مع إخفاء الأسباب الطبية عن غير المدير)
create or replace function public.exam_get_teachers()
returns table (id bigint, name text, status text, reason text, burden int)
language plpgsql stable security definer set search_path = public as $$
begin
  if public.exam_role() is null then raise exception 'غير مصرح' using errcode = '42501'; end if;
  return query
    select t.id, t.name, t.status,
           case when public.exam_is_admin() or t.status <> 'معفى (حالة مرضية)' then t.reason else '' end,
           t.burden
    from public.exam_teachers t order by t.name;
end $$;

-- تغيير حالة مجموعة معلمين
create or replace function public.exam_set_status(p_ids bigint[], p_status text, p_reason text default '')
returns int language plpgsql security definer set search_path = public as $$
declare n int; names text;
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  update public.exam_teachers set status = p_status, reason = coalesce(p_reason, '') where id = any(p_ids);
  get diagnostics n = row_count;
  select string_agg(name, '، ') into names from public.exam_teachers where id = any(p_ids);
  perform public.exam_log('تعديل حالة', '(' || coalesce(names, '') || ') ← ' || p_status || case when coalesce(p_reason, '') <> '' then ' — السبب: ' || p_reason else '' end);
  return n;
end $$;

-- إضافة/استيراد معلمين (مع العبء اختيارياً). p_update_burden = تحديث عبء الموجودين أيضاً
create or replace function public.exam_import_teachers(p_names text[], p_burdens int[] default null, p_update_burden boolean default false)
returns json language plpgsql security definer set search_path = public as $$
declare i int; nm text; b int; added int := 0; updated int := 0;
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  for i in 1 .. coalesce(array_length(p_names, 1), 0) loop
    nm := trim(p_names[i]);
    continue when nm is null or nm = '';
    b := greatest(0, coalesce(p_burdens[i], 0));
    if exists (select 1 from public.exam_teachers where name = nm) then
      if p_update_burden and p_burdens is not null then
        update public.exam_teachers set burden = b where name = nm; updated := updated + 1;
      end if;
    else
      insert into public.exam_teachers (name, burden) values (nm, b); added := added + 1;
    end if;
  end loop;
  perform public.exam_log('استيراد معلمين', 'أُضيف ' || added || '، حُدّث عبء ' || updated);
  return json_build_object('added', added, 'updated', updated);
end $$;

-- تعيين يدوي لمراقب (ينقله تلقائياً من قاعته السابقة)
create or replace function public.exam_assign(p_room bigint, p_slot int, p_teacher bigint)
returns text language plpgsql security definer set search_path = public as $$
declare moved text; rname text;
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  select name into rname from public.exam_rooms where id = p_room;
  if rname is null then raise exception 'القاعة غير موجودة'; end if;
  if p_teacher is not null then
    select string_agg(name, '، ') into moved from public.exam_rooms where id <> p_room and (p1 = p_teacher or p2 = p_teacher);
    update public.exam_rooms set p1 = null where p1 = p_teacher;
    update public.exam_rooms set p2 = null where p2 = p_teacher;
  end if;
  if p_slot = 2 then update public.exam_rooms set p2 = p_teacher where id = p_room;
  else update public.exam_rooms set p1 = p_teacher where id = p_room; end if;
  perform public.exam_log('تحرير يدوي', 'تعيين (' || public.exam_tname(p_teacher) || ') في (' || rname || ')' || coalesce(' — نُقل من ' || moved, ''));
  return coalesce(moved, '');
end $$;

-- استبدال طارئ أثناء الاختبار
create or replace function public.exam_emergency_replace(p_room bigint, p_slot int, p_new bigint, p_reason text, p_mark_absent boolean default false)
returns text language plpgsql security definer set search_path = public as $$
declare r public.exam_rooms; old_t bigint; old_name text; new_name text;
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  if coalesce(trim(p_reason), '') = '' then raise exception 'سبب الاستبدال إجباري'; end if;
  select * into r from public.exam_rooms where id = p_room for update;
  if r.id is null then raise exception 'القاعة غير موجودة'; end if;
  if exists (select 1 from public.exam_rooms where p1 = p_new or p2 = p_new) then raise exception 'المعلم البديل مكلّف في قاعة أخرى'; end if;
  old_t := case when p_slot = 2 then r.p2 else r.p1 end;
  old_name := public.exam_tname(old_t); new_name := public.exam_tname(p_new);
  update public.exam_rooms set
    p1 = case when p_slot = 2 then p1 else p_new end,
    p2 = case when p_slot = 2 then p_new else p2 end,
    emergency = true,
    emergency_reason = case when old_t is null then '' else old_name || ' ← ' || new_name || ': ' end || p_reason
  where id = p_room;
  update public.exam_teachers set burden = burden + 1, status = 'متاح', reason = 'بديل طارئ في ' || r.name where id = p_new;
  if old_t is not null then
    update public.exam_teachers set burden = greatest(0, burden - 1),
      status = case when p_mark_absent then 'غائب' else status end,
      reason = case when p_mark_absent then p_reason else reason end
    where id = old_t;
  end if;
  perform public.exam_log('استبدال طارئ', r.name || ': (' || old_name || ') ← (' || new_name || ') — ' || p_reason);
  return 'ok';
end $$;

-- توليد التوزيع المبدئي: الأقل عبئاً أولاً مع خلط عشوائي عادل بين المتساوين
create or replace function public.exam_generate_draft()
returns json language plpgsql security definer set search_path = public as $$
declare avail bigint[]; idx int := 1; rr record; need int := 0; filled int := 0; v1 bigint; v2 bigint;
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  update public.exam_teachers set status = 'متاح', reason = '' where status in ('احتياط', 'استراحة');
  select coalesce(array_agg(id order by burden, random()), '{}') into avail from public.exam_teachers where status = 'متاح';
  update public.exam_rooms set p1 = null, p2 = null, emergency = false, emergency_reason = '';
  for rr in select id, capacity, active from public.exam_rooms order by sort_order, id loop
    continue when not rr.active;
    v1 := null; v2 := null;
    need := need + 1;
    if idx <= coalesce(array_length(avail, 1), 0) then v1 := avail[idx]; idx := idx + 1; filled := filled + 1; end if;
    if rr.capacity = 2 then
      need := need + 1;
      if idx <= coalesce(array_length(avail, 1), 0) then v2 := avail[idx]; idx := idx + 1; filled := filled + 1; end if;
    end if;
    update public.exam_rooms set p1 = v1, p2 = v2 where id = rr.id;
  end loop;
  perform public.exam_log('توليد جدول مبدئي', 'توزيع آلي: ' || filled || ' من ' || need || ' مقعد مراقبة');
  return json_build_object('filled', filled, 'needed', need, 'available', coalesce(array_length(avail, 1), 0));
end $$;

-- اعتماد الجدول: رفع العبء + الاحتياط/الاستراحة + أرشفة. يرفض الاعتماد المكرر لنفس الموعد إلا مع p_force
create or replace function public.exam_finalize(p_force boolean default false)
returns json language plpgsql security definer set search_path = public as $$
declare s public.exam_settings; k text; assigned bigint[]; nstandby int; standby_names jsonb; snap jsonb; arch_id bigint;
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  select * into s from public.exam_settings where id = 1 for update;
  k := coalesce(s.exam_date, current_date)::text || '|' || s.exam_start;
  if not p_force and s.last_final_key = k then
    return json_build_object('needConfirm', true, 'at', s.last_final_at);
  end if;

  select coalesce(array_agg(x), '{}') into assigned from (
    select p1 x from public.exam_rooms where active and p1 is not null
    union select p2 from public.exam_rooms where active and capacity = 2 and p2 is not null) q;

  update public.exam_teachers set burden = burden + 1, status = 'متاح',
    reason = case when reason like 'بديل%' then reason else '' end
  where id = any(assigned);

  with u as (
    select id, row_number() over (order by burden, random()) rn from public.exam_teachers
    where not (id = any(assigned)) and status in ('متاح', 'احتياط', 'استراحة'))
  update public.exam_teachers t set status = case when u.rn <= s.standby_count then 'احتياط' else 'استراحة' end, reason = ''
  from u where t.id = u.id;

  select coalesce(jsonb_agg(name order by burden, name), '[]') into standby_names from public.exam_teachers where status = 'احتياط';
  select coalesce(jsonb_agg(jsonb_build_object(
      'room', r.name, 'capacity', r.capacity, 'active', r.active,
      'p1', t1.name, 'p2', case when r.capacity = 2 then t2.name end,
      'emergency', r.emergency, 'reason', r.emergency_reason) order by r.sort_order, r.id), '[]')
    into snap
  from public.exam_rooms r left join public.exam_teachers t1 on t1.id = r.p1 left join public.exam_teachers t2 on t2.id = r.p2;

  insert into public.exam_archives (exam_date, exam_start, exam_end, period_name, rooms, standby, created_by)
  values (s.exam_date, s.exam_start, s.exam_end, s.period_name, snap, standby_names, public.exam_actor())
  returning id into arch_id;

  update public.exam_settings set last_final_key = k, last_final_at = now() where id = 1;
  perform public.exam_log('اعتماد ونشر', 'اعتماد ' || coalesce(array_length(assigned, 1), 0) || ' مراقب و' || jsonb_array_length(standby_names) || ' احتياط — أرشيف رقم ' || arch_id);
  return json_build_object('ok', true, 'assigned', coalesce(array_length(assigned, 1), 0), 'standby', jsonb_array_length(standby_names), 'archive', arch_id);
end $$;

-- تفريغ القاعات / يوم جديد
create or replace function public.exam_reset_day(p_reset_status boolean default false, p_keep_absences boolean default true)
returns text language plpgsql security definer set search_path = public as $$
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  update public.exam_rooms set p1 = null, p2 = null, emergency = false, emergency_reason = '';
  if p_reset_status then
    update public.exam_teachers set status = 'متاح', reason = ''
    where not (p_keep_absences and status in ('غائب', 'معفى (حالة مرضية)'));
  end if;
  perform public.exam_log(case when p_reset_status then 'يوم جديد' else 'تفريغ الجدول' end,
    'تفريغ أسماء المراقبين' || case when p_reset_status then ' وإرجاع الحالات إلى متاح' || case when p_keep_absences then ' (مع إبقاء الغياب والإعفاءات)' else '' end else '' end);
  return 'ok';
end $$;

-- تغيير كلمة مرور حساب المعلمين المشترك (من لوحة المدير)
create or replace function public.exam_set_teacher_password(p_new text)
returns int language plpgsql security definer set search_path = public, extensions, auth as $$
declare n int;
begin
  perform public.exam_require_admin();
  if length(coalesce(p_new, '')) < 6 then raise exception 'كلمة المرور يجب أن تكون 6 أحرف على الأقل'; end if;
  update auth.users set encrypted_password = extensions.crypt(p_new, extensions.gen_salt('bf')), updated_at = now()
  where id in (select user_id from public.exam_profiles where role = 'teacher');
  get diagnostics n = row_count;
  perform public.exam_log('تغيير كلمة مرور', 'كلمة مرور حساب المعلمين');
  return n;
end $$;

-- السماح للمستخدمين المسجلين فقط باستدعاء الدوال
do $$
declare f text;
begin
  foreach f in array array[
    'exam_get_teachers()', 'exam_set_status(bigint[], text, text)', 'exam_import_teachers(text[], int[], boolean)',
    'exam_assign(bigint, int, bigint)', 'exam_emergency_replace(bigint, int, bigint, text, boolean)',
    'exam_generate_draft()', 'exam_finalize(boolean)', 'exam_reset_day(boolean, boolean)',
    'exam_set_teacher_password(text)', 'exam_role()', 'exam_is_admin()']
  loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- التحديث اللحظي (Realtime): الإعدادات (الإنذار/التعميمات/رقم الإصدار) والقاعات
-- ---------------------------------------------------------------------
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    begin alter publication supabase_realtime add table public.exam_settings; exception when duplicate_object then null; end;
    begin alter publication supabase_realtime add table public.exam_rooms;    exception when duplicate_object then null; end;
  end if;
end $$;

-- =====================================================================
--  بعد التشغيل: أنشئ حسابين من Authentication > Users > Add user
--  (فعّل Auto Confirm)، ثم شغّل السطرين التاليين بعد تعديل البريدين:
--
--  insert into public.exam_profiles (user_id, role, display_name)
--    select id, 'admin', 'المدير' from auth.users where email = 'admin@exam.school' on conflict (user_id) do update set role = 'admin';
--  insert into public.exam_profiles (user_id, role, display_name)
--    select id, 'teacher', 'معلم' from auth.users where email = 'teachers@exam.school' on conflict (user_id) do update set role = 'teacher';
-- =====================================================================
alter table public.exam_teachers add column if not exists needs_support boolean not null default false;
alter table public.exam_rooms add column if not exists support_auto boolean not null default false;

create or replace function public.exam_generate_draft()
returns json language plpgsql security definer set search_path to 'public' as $function$
declare avail bigint[]; weak bigint[]; used bigint[] := '{}'; rr record; need int := 0; filled int := 0;
        v1 bigint; v2 bigint; cap int; paired int := 0; unpaired int := 0;
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  update public.exam_teachers set status = 'متاح', reason = '' where status in ('احتياط', 'استراحة');
  select coalesce(array_agg(id order by burden, random()), '{}') into avail from public.exam_teachers where status = 'متاح';
  select coalesce(array_agg(id), '{}') into weak from public.exam_teachers where needs_support;
  update public.exam_rooms set capacity = 1, support_auto = false where support_auto;
  update public.exam_rooms set p1 = null, p2 = null, emergency = false, emergency_reason = '';
  for rr in select id, capacity, active from public.exam_rooms order by sort_order, id loop
    continue when not rr.active;
    cap := rr.capacity; v1 := null; v2 := null;
    -- الأول: الأقل عبئاً من الجميع
    select x into v1 from unnest(avail) with ordinality u(x, o) where not (x = any(used)) order by o limit 1;
    if v1 is not null then used := used || v1; end if;
    if v1 is not null and v1 = any(weak) then
      -- يحتاج مسانداً: الأقل عبئاً من غير المحتاجين للمساندة
      select x into v2 from unnest(avail) with ordinality u(x, o) where not (x = any(used)) and not (x = any(weak)) order by o limit 1;
      if v2 is not null then used := used || v2; paired := paired + 1; else unpaired := unpaired + 1; end if;
      if cap = 1 then cap := 2; update public.exam_rooms set capacity = 2, support_auto = true where id = rr.id; end if;
    elsif cap = 2 then
      select x into v2 from unnest(avail) with ordinality u(x, o) where not (x = any(used)) order by o limit 1;
      if v2 is not null then used := used || v2; end if;
    end if;
    need := need + cap;
    filled := filled + (v1 is not null)::int + (v2 is not null)::int;
    update public.exam_rooms set p1 = v1, p2 = v2 where id = rr.id;
  end loop;
  perform public.exam_log('توليد جدول مبدئي', 'توزيع آلي: ' || filled || ' من ' || need || ' مقعد مراقبة'
    || case when paired + unpaired > 0 then ' — مساند تلقائي لـ ' || paired || ' معلم' || case when unpaired > 0 then ' (تعذر لـ ' || unpaired || ')' else '' end else '' end);
  return json_build_object('filled', filled, 'needed', need, 'available', coalesce(array_length(avail, 1), 0), 'paired', paired, 'unpaired', unpaired);
end $function$;

create or replace function public.exam_reset_day(p_reset_status boolean default false, p_keep_absences boolean default true)
returns text language plpgsql security definer set search_path to 'public' as $function$
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  update public.exam_rooms set capacity = 1, support_auto = false where support_auto;
  update public.exam_rooms set p1 = null, p2 = null, emergency = false, emergency_reason = '';
  if p_reset_status then
    update public.exam_teachers set status = 'متاح', reason = ''
    where not (p_keep_absences and status in ('غائب', 'معفى (حالة مرضية)'));
  end if;
  perform public.exam_log(case when p_reset_status then 'يوم جديد' else 'تفريغ الجدول' end,
    'تفريغ أسماء المراقبين' || case when p_reset_status then ' وإرجاع الحالات إلى متاح' || case when p_keep_absences then ' (مع إبقاء الغياب والإعفاءات)' else '' end else '' end);
  return 'ok';
end $function$;

create or replace function public.exam_set_support(p_ids bigint[], p_on boolean)
returns int language plpgsql security definer set search_path to 'public' as $function$
declare n int;
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  update public.exam_teachers set needs_support = p_on where id = any(p_ids);
  get diagnostics n = row_count;
  perform public.exam_log(case when p_on then 'يحتاج مسانداً' else 'إلغاء المساند' end,
    (select string_agg(name, '، ') from public.exam_teachers where id = any(p_ids)));
  return n;
end $function$;
grant execute on function public.exam_set_support(bigint[], boolean) to authenticated;

-- جدول الامتحانات (2026-11-30)
create table if not exists public.exam_schedule (
  id bigint generated always as identity primary key, exam_date date not null, grade text not null,
  grade_order int not null default 0, subject text not null, unique (exam_date, grade));
alter table public.exam_schedule enable row level security;
alter table public.exam_settings add column if not exists schedule_title text not null default '';
-- ملاحظة: في قاعدة البيانات الحية أُنشئت نسختا exam_generate_draft2 و exam_reset_day2 بنفس منطق الدالتين أعلاه، والواجهة تستدعيهما أولاً.

-- v2.5 (2026-11-30): أساسي فقط + صف القاعة + الصفوف الأساسية
alter table public.exam_teachers add column if not exists basic_only boolean not null default false;
alter table public.exam_rooms add column if not exists stage text not null default '';
alter table public.exam_settings add column if not exists basic_grades text[] not null default '{الرابع,الخامس,السادس,السابع,الثامن}';
create function public.exam_generate_draft3()
returns json language plpgsql security definer set search_path to 'public' as $function$
declare avail bigint[]; weak bigint[]; basic bigint[]; used bigint[] := '{}'; rr record; need int := 0; filled int := 0;
        v1 bigint; v2 bigint; cap int; paired int := 0; unpaired int := 0; isbasic boolean; bg text[];
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  update public.exam_teachers set status = 'متاح', reason = '' where status in ('احتياط', 'استراحة');
  select coalesce(array_agg(id order by burden, random()), '{}') into avail from public.exam_teachers where status = 'متاح';
  select coalesce(array_agg(id), '{}') into weak from public.exam_teachers where needs_support;
  select coalesce(basic_grades, '{}') into bg from public.exam_settings where id = 1;
  select coalesce(array_agg(id), '{}') into basic from public.exam_teachers where basic_only;
  update public.exam_rooms set capacity = 1, support_auto = false where support_auto;
  update public.exam_rooms set p1 = null, p2 = null, emergency = false, emergency_reason = '' where p1 is not null or p2 is not null or emergency;
  -- القاعات الأساسية أولاً حتى يحصل المقيّدون بالأساسي على مكانهم
  for rr in select id, capacity, active, stage from public.exam_rooms order by (stage = any(bg)) desc, sort_order, id loop
    continue when not rr.active;
    isbasic := rr.stage = any(bg);
    cap := rr.capacity; v1 := null; v2 := null;
    select x into v1 from unnest(avail) with ordinality u(x, o)
      where not (x = any(used)) and (isbasic or not (x = any(basic))) order by o limit 1;
    if v1 is not null then used := used || v1; end if;
    if v1 is not null and v1 = any(weak) then
      select x into v2 from unnest(avail) with ordinality u(x, o)
        where not (x = any(used)) and not (x = any(weak)) and (isbasic or not (x = any(basic))) order by o limit 1;
      if v2 is not null then used := used || v2; paired := paired + 1; else unpaired := unpaired + 1; end if;
      if cap = 1 then cap := 2; update public.exam_rooms set capacity = 2, support_auto = true where id = rr.id; end if;
    elsif cap = 2 then
      select x into v2 from unnest(avail) with ordinality u(x, o)
        where not (x = any(used)) and (isbasic or not (x = any(basic))) and (v1 is not null or not (x = any(weak))) order by o limit 1;
      if v2 is not null then used := used || v2; end if;
    end if;
    need := need + cap;
    filled := filled + (v1 is not null)::int + (v2 is not null)::int;
    update public.exam_rooms set p1 = v1, p2 = v2 where id = rr.id;
  end loop;
  perform public.exam_log('توليد جدول مبدئي', 'توزيع آلي: ' || filled || ' من ' || need || ' مقعد مراقبة'
    || case when paired + unpaired > 0 then ' — مساند تلقائي لـ ' || paired || ' معلم' || case when unpaired > 0 then ' (تعذر لـ ' || unpaired || ')' else '' end else '' end);
  return json_build_object('filled', filled, 'needed', need, 'available', coalesce(array_length(avail, 1), 0), 'paired', paired, 'unpaired', unpaired,
    'basicRooms', (select count(*) from public.exam_rooms where active and stage = any(bg)));
end $function$;
grant execute on function public.exam_generate_draft3() to authenticated;

create function public.exam_set_flag(p_ids bigint[], p_flag text, p_on boolean)
returns int language plpgsql security definer set search_path to 'public' as $function$
declare n int;
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  if p_flag = 'needs_support' then update public.exam_teachers set needs_support = p_on where id = any(p_ids);
  elsif p_flag = 'basic_only' then update public.exam_teachers set basic_only = p_on where id = any(p_ids);
  else raise exception 'خيار غير معروف'; end if;
  get diagnostics n = row_count;
  perform public.exam_log(case p_flag when 'needs_support' then 'يحتاج مسانداً' else 'أساسي فقط' end || case when p_on then '' else ' (إلغاء)' end,
    (select string_agg(name, '، ') from public.exam_teachers where id = any(p_ids)));
  return n;
end $function$;
grant execute on function public.exam_set_flag(bigint[], text, boolean) to authenticated;
alter table public.exam_schedule add column if not exists archived boolean not null default false;

-- v2.8 (2026-12-05): حساب لكل معلم (الرقم الوطني + كلمة سر)
alter table public.exam_teachers add column if not exists national_id text unique;
alter table public.exam_teachers add column if not exists user_id uuid unique;
-- الدالتان exam_my_teacher() و exam_create_teacher_account(bigint,text,text) مُنشأتان في القاعدة الحية (بريد الحساب: <الرقم الوطني>@t.jamil-shaker.school)

-- ===================== v2.9: مشرفو الطوابق، الاستثناء الدائم، الحذف من الكادر =====================
alter table public.exam_teachers add column if not exists exempt boolean not null default false;
alter table public.exam_teachers add column if not exists floor_sup boolean not null default false;
alter table public.exam_teachers add column if not exists removed boolean not null default false;

create function public.exam_get_teachers2()
returns table(id bigint, name text, status text, reason text, burden integer)
language plpgsql stable security definer set search_path to 'public' as $function$
begin
  if public.exam_role() is null then raise exception 'غير مصرح' using errcode = '42501'; end if;
  return query
    select t.id, t.name, t.status,
           case when public.exam_is_admin() or t.status <> 'معفى (حالة مرضية)' then t.reason else '' end,
           t.burden
    from public.exam_teachers t where not t.removed order by t.name;
end $function$;
grant execute on function public.exam_get_teachers2() to authenticated;

create function public.exam_generate_draft4()
returns json language plpgsql security definer set search_path to 'public' as $function$
declare avail bigint[]; sups bigint[]; weak bigint[]; basic bigint[]; used bigint[] := '{}'; rr record; need int := 0; filled int := 0;
        v1 bigint; v2 bigint; cap int; paired int := 0; unpaired int := 0; isbasic boolean; bg text[];
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  update public.exam_teachers set status = 'متاح', reason = '' where status in ('احتياط', 'استراحة');
  select coalesce(array_agg(id order by burden, random()), '{}') into avail from public.exam_teachers
    where status = 'متاح' and not exempt and not removed and not floor_sup;
  select coalesce(array_agg(id order by burden, random()), '{}') into sups from public.exam_teachers
    where status = 'متاح' and not exempt and not removed and floor_sup;
  select coalesce(array_agg(id), '{}') into weak from public.exam_teachers where needs_support;
  select coalesce(basic_grades, '{}') into bg from public.exam_settings where id = 1;
  select coalesce(array_agg(id), '{}') into basic from public.exam_teachers where basic_only;
  update public.exam_rooms set capacity = 1, support_auto = false where support_auto;
  update public.exam_rooms set p1 = null, p2 = null, emergency = false, emergency_reason = '' where p1 is not null or p2 is not null or emergency;
  for rr in select id, capacity, active, stage from public.exam_rooms order by (stage = any(bg)) desc, sort_order, id loop
    continue when not rr.active;
    isbasic := rr.stage = any(bg);
    cap := rr.capacity; v1 := null; v2 := null;
    select x into v1 from unnest(avail) with ordinality u(x, o)
      where not (x = any(used)) and (isbasic or not (x = any(basic))) order by o limit 1;
    if v1 is not null then used := used || v1; end if;
    if v1 is not null and v1 = any(weak) then
      -- مشرف الطابق أولاً، ثم أقل المعلمين عبئاً من غير الضعاف
      select x into v2 from unnest(sups) with ordinality u(x, o) where not (x = any(used)) order by o limit 1;
      if v2 is null then
        select x into v2 from unnest(avail) with ordinality u(x, o)
          where not (x = any(used)) and not (x = any(weak)) and (isbasic or not (x = any(basic))) order by o limit 1;
      end if;
      if v2 is not null then used := used || v2; paired := paired + 1; else unpaired := unpaired + 1; end if;
      if cap = 1 then cap := 2; update public.exam_rooms set capacity = 2, support_auto = true where id = rr.id; end if;
    elsif cap = 2 then
      select x into v2 from unnest(avail) with ordinality u(x, o)
        where not (x = any(used)) and (isbasic or not (x = any(basic))) and (v1 is not null or not (x = any(weak))) order by o limit 1;
      if v2 is not null then used := used || v2; end if;
    end if;
    need := need + cap;
    filled := filled + (v1 is not null)::int + (v2 is not null)::int;
    update public.exam_rooms set p1 = v1, p2 = v2 where id = rr.id;
  end loop;
  perform public.exam_log('توليد جدول مبدئي', 'توزيع آلي: ' || filled || ' من ' || need || ' مقعد مراقبة'
    || case when paired + unpaired > 0 then ' — مساند لـ ' || paired || ' معلم' || case when unpaired > 0 then ' (تعذر لـ ' || unpaired || ')' else '' end else '' end);
  return json_build_object('filled', filled, 'needed', need, 'available', coalesce(array_length(avail, 1), 0), 'paired', paired, 'unpaired', unpaired,
    'basicRooms', (select count(*) from public.exam_rooms where active and stage = any(bg)));
end $function$;
grant execute on function public.exam_generate_draft4() to authenticated;

create function public.exam_reset_day3(p_reset_status boolean default false, p_keep_absences boolean default true)
returns text language plpgsql security definer set search_path to 'public' as $function$
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  update public.exam_rooms set capacity = 1, support_auto = false where support_auto;
  update public.exam_rooms set p1 = null, p2 = null, emergency = false, emergency_reason = '' where p1 is not null or p2 is not null or emergency;
  if p_reset_status then
    update public.exam_teachers set status = 'متاح', reason = ''
    where status <> 'متاح' and not exempt and not removed and not (p_keep_absences and status in ('غائب', 'معفى (حالة مرضية)'));
  end if;
  perform public.exam_log(case when p_reset_status then 'يوم جديد' else 'تفريغ الجدول' end,
    'تفريغ أسماء المراقبين' || case when p_reset_status then ' وإرجاع الحالات إلى متاح' || case when p_keep_absences then ' (مع إبقاء الغياب والإعفاءات)' else '' end else '' end);
  return 'ok';
end $function$;
grant execute on function public.exam_reset_day3(boolean, boolean) to authenticated;

create function public.exam_set_flag2(p_ids bigint[], p_flag text, p_on boolean)
returns int language plpgsql security definer set search_path to 'public' as $function$
declare n int;
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  if p_flag = 'needs_support' then update public.exam_teachers set needs_support = p_on where id = any(p_ids);
  elsif p_flag = 'basic_only' then update public.exam_teachers set basic_only = p_on where id = any(p_ids);
  elsif p_flag = 'floor_sup' then update public.exam_teachers set floor_sup = p_on where id = any(p_ids);
  elsif p_flag = 'exempt' then update public.exam_teachers set exempt = p_on, status = case when p_on and status = 'متاح' then 'موكل بمهمة أخرى' when not p_on then 'متاح' else status end where id = any(p_ids);
  elsif p_flag = 'removed' then update public.exam_teachers set removed = p_on, status = case when p_on then 'موكل بمهمة أخرى' else 'متاح' end where id = any(p_ids);
    if p_on then update public.exam_rooms set p1 = null where p1 = any(p_ids); update public.exam_rooms set p2 = null where p2 = any(p_ids); end if;
  else raise exception 'خيار غير معروف'; end if;
  get diagnostics n = row_count;
  perform public.exam_log(case p_flag when 'needs_support' then 'يحتاج مسانداً' when 'basic_only' then 'أساسي فقط' when 'floor_sup' then 'مشرف طابق' when 'exempt' then 'مستثنى من المراقبة' else 'حذف من الكادر' end
    || case when p_on then '' else ' (إلغاء)' end, (select string_agg(name, '، ') from public.exam_teachers where id = any(p_ids)));
  return n;
end $function$;
grant execute on function public.exam_set_flag2(bigint[], text, boolean) to authenticated;

create function public.exam_finalize2(p_force boolean default false)
returns json language plpgsql security definer set search_path to 'public' as $function$
declare s public.exam_settings; k text; assigned bigint[]; standby_names jsonb; snap jsonb; arch_id bigint;
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  select * into s from public.exam_settings where id = 1 for update;
  k := coalesce(s.exam_date, current_date)::text || '|' || s.exam_start;
  if not p_force and s.last_final_key = k then
    return json_build_object('needConfirm', true, 'at', s.last_final_at);
  end if;
  select coalesce(array_agg(x), '{}') into assigned from (
    select p1 x from public.exam_rooms where active and p1 is not null
    union select p2 from public.exam_rooms where active and capacity = 2 and p2 is not null) q;
  update public.exam_teachers set burden = burden + 1, status = 'متاح',
    reason = case when reason like 'بديل%' then reason else '' end
  where id = any(assigned);
  with u as (
    select id, row_number() over (order by burden, random()) rn from public.exam_teachers
    where not (id = any(assigned)) and status in ('متاح', 'احتياط', 'استراحة') and not floor_sup and not exempt and not removed)
  update public.exam_teachers t set status = case when u.rn <= s.standby_count then 'احتياط' else 'استراحة' end, reason = ''
  from u where t.id = u.id;
  select coalesce(jsonb_agg(name order by burden, name), '[]') into standby_names from public.exam_teachers where status = 'احتياط';
  select coalesce(jsonb_agg(jsonb_build_object(
      'room', r.name, 'capacity', r.capacity, 'active', r.active,
      'p1', t1.name, 'p2', case when r.capacity = 2 then t2.name end,
      'emergency', r.emergency, 'reason', r.emergency_reason) order by r.sort_order, r.id), '[]')
    into snap
  from public.exam_rooms r left join public.exam_teachers t1 on t1.id = r.p1 left join public.exam_teachers t2 on t2.id = r.p2;
  insert into public.exam_archives (exam_date, exam_start, exam_end, period_name, rooms, standby, created_by)
  values (s.exam_date, s.exam_start, s.exam_end, s.period_name, snap, standby_names, public.exam_actor())
  returning id into arch_id;
  update public.exam_settings set last_final_key = k, last_final_at = now() where id = 1;
  perform public.exam_log('اعتماد ونشر', 'اعتماد ' || coalesce(array_length(assigned, 1), 0) || ' مراقب و' || jsonb_array_length(standby_names) || ' احتياط — أرشيف رقم ' || arch_id);
  return json_build_object('ok', true, 'assigned', coalesce(array_length(assigned, 1), 0), 'standby', jsonb_array_length(standby_names), 'archive', arch_id);
end $function$;
grant execute on function public.exam_finalize2(boolean) to authenticated;

create function public.exam_reset_day3(p_reset_status boolean default false, p_keep_absences boolean default true)
returns text language plpgsql security definer set search_path to 'public' as $function$
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  update public.exam_rooms set capacity = 1, support_auto = false where support_auto;
  update public.exam_rooms set p1 = null, p2 = null, emergency = false, emergency_reason = '' where p1 is not null or p2 is not null or emergency;
  if p_reset_status then
    update public.exam_teachers set status = 'متاح', reason = ''
    where status <> 'متاح' and not exempt and not removed and not (p_keep_absences and status in ('غائب', 'معفى (حالة مرضية)'));
  end if;
  perform public.exam_log(case when p_reset_status then 'يوم جديد' else 'تفريغ الجدول' end,
    'تفريغ أسماء المراقبين' || case when p_reset_status then ' وإرجاع الحالات إلى متاح' || case when p_keep_absences then ' (مع إبقاء الغياب والإعفاءات)' else '' end else '' end);
  return 'ok';
end $function$;
grant execute on function public.exam_reset_day3(boolean, boolean) to authenticated;

create function public.exam_set_flag2(p_ids bigint[], p_flag text, p_on boolean)
returns int language plpgsql security definer set search_path to 'public' as $function$
declare n int;
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  if p_flag = 'needs_support' then update public.exam_teachers set needs_support = p_on where id = any(p_ids);
  elsif p_flag = 'basic_only' then update public.exam_teachers set basic_only = p_on where id = any(p_ids);
  elsif p_flag = 'floor_sup' then update public.exam_teachers set floor_sup = p_on where id = any(p_ids);
  elsif p_flag = 'exempt' then update public.exam_teachers set exempt = p_on, status = case when p_on and status = 'متاح' then 'موكل بمهمة أخرى' when not p_on then 'متاح' else status end where id = any(p_ids);
  elsif p_flag = 'removed' then update public.exam_teachers set removed = p_on, status = case when p_on then 'موكل بمهمة أخرى' else 'متاح' end where id = any(p_ids);
    if p_on then update public.exam_rooms set p1 = null where p1 = any(p_ids); update public.exam_rooms set p2 = null where p2 = any(p_ids); end if;
  else raise exception 'خيار غير معروف'; end if;
  get diagnostics n = row_count;
  perform public.exam_log(case p_flag when 'needs_support' then 'يحتاج مسانداً' when 'basic_only' then 'أساسي فقط' when 'floor_sup' then 'مشرف طابق' when 'exempt' then 'مستثنى من المراقبة' else 'حذف من الكادر' end
    || case when p_on then '' else ' (إلغاء)' end, (select string_agg(name, '، ') from public.exam_teachers where id = any(p_ids)));
  return n;
end $function$;
grant execute on function public.exam_set_flag2(bigint[], text, boolean) to authenticated;

create function public.exam_finalize2(p_force boolean default false)
returns json language plpgsql security definer set search_path to 'public' as $function$
declare s public.exam_settings; k text; assigned bigint[]; standby_names jsonb; snap jsonb; arch_id bigint;
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  select * into s from public.exam_settings where id = 1 for update;
  k := coalesce(s.exam_date, current_date)::text || '|' || s.exam_start;
  if not p_force and s.last_final_key = k then
    return json_build_object('needConfirm', true, 'at', s.last_final_at);
  end if;
  select coalesce(array_agg(x), '{}') into assigned from (
    select p1 x from public.exam_rooms where active and p1 is not null
    union select p2 from public.exam_rooms where active and capacity = 2 and p2 is not null) q;
  update public.exam_teachers set burden = burden + 1, status = 'متاح',
    reason = case when reason like 'بديل%' then reason else '' end
  where id = any(assigned);
  with u as (
    select id, row_number() over (order by burden, random()) rn from public.exam_teachers
    where not (id = any(assigned)) and status in ('متاح', 'احتياط', 'استراحة') and not floor_sup and not exempt and not removed)
  update public.exam_teachers t set status = case when u.rn <= s.standby_count then 'احتياط' else 'استراحة' end, reason = ''
  from u where t.id = u.id;
  select coalesce(jsonb_agg(name order by burden, name), '[]') into standby_names from public.exam_teachers where status = 'احتياط';
  select coalesce(jsonb_agg(jsonb_build_object(
      'room', r.name, 'capacity', r.capacity, 'active', r.active,
      'p1', t1.name, 'p2', case when r.capacity = 2 then t2.name end,
      'emergency', r.emergency, 'reason', r.emergency_reason) order by r.sort_order, r.id), '[]')
    into snap
  from public.exam_rooms r left join public.exam_teachers t1 on t1.id = r.p1 left join public.exam_teachers t2 on t2.id = r.p2;
  insert into public.exam_archives (exam_date, exam_start, exam_end, period_name, rooms, standby, created_by)
  values (s.exam_date, s.exam_start, s.exam_end, s.period_name, snap, standby_names, public.exam_actor())
  returning id into arch_id;
  update public.exam_settings set last_final_key = k, last_final_at = now() where id = 1;
  perform public.exam_log('اعتماد ونشر', 'اعتماد ' || coalesce(array_length(assigned, 1), 0) || ' مراقب و' || jsonb_array_length(standby_names) || ' احتياط — أرشيف رقم ' || arch_id);
  return json_build_object('ok', true, 'assigned', coalesce(array_length(assigned, 1), 0), 'standby', jsonb_array_length(standby_names), 'archive', arch_id);
end $function$;
grant execute on function public.exam_finalize2(boolean) to authenticated;

-- ===================== v2.10: توزيع عادل (الضعاف يُقدَّمون في الأساسي، ومشرف الطابق يستريح إذا زاد عبؤه) =====================
create function public.exam_generate_draft5()
returns json language plpgsql security definer set search_path to 'public' as $function$
declare avail bigint[]; sups bigint[]; weak bigint[]; basic bigint[]; used bigint[] := '{}'; rr record; need int := 0; filled int := 0;
        v1 bigint; v2 bigint; s2 bigint; r2 bigint; cap int; paired int := 0; unpaired int := 0; isbasic boolean; bg text[];
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  update public.exam_teachers set status = 'متاح', reason = '' where status in ('احتياط', 'استراحة');
  select coalesce(array_agg(id order by burden, random()), '{}') into avail from public.exam_teachers
    where status = 'متاح' and not exempt and not removed and not floor_sup;
  select coalesce(array_agg(id order by burden, random()), '{}') into sups from public.exam_teachers
    where status = 'متاح' and not exempt and not removed and floor_sup;
  select coalesce(array_agg(id), '{}') into weak from public.exam_teachers where needs_support;
  select coalesce(basic_grades, '{}') into bg from public.exam_settings where id = 1;
  select coalesce(array_agg(id), '{}') into basic from public.exam_teachers where basic_only;
  update public.exam_rooms set capacity = 1, support_auto = false where support_auto;
  update public.exam_rooms set p1 = null, p2 = null, emergency = false, emergency_reason = '' where p1 is not null or p2 is not null or emergency;
  for rr in select id, capacity, active, stage from public.exam_rooms order by (stage = any(bg)) desc, sort_order, id loop
    continue when not rr.active;
    isbasic := rr.stage = any(bg);
    cap := rr.capacity; v1 := null; v2 := null;
    -- الضعاف لا يراقبون إلا الأساسي، فيُقدَّمون في قاعاته حتى لا يقل نصيبهم عن غيرهم
    select x into v1 from unnest(avail) with ordinality u(x, o) join public.exam_teachers t on t.id = x
      where not (x = any(used)) and (isbasic or not (x = any(basic)))
      order by t.burden - case when isbasic and x = any(basic) then 2 else 0 end, o limit 1;
    if v1 is not null then used := used || v1; end if;
    if v1 is not null and v1 = any(weak) then
      -- العدالة: مشرف الطابق يساند الضعيف ما لم يزد عبؤه عن أقل معلم عادي بأكثر من 1، وإلا يستريح ويساند معلم عادي
      select x into s2 from unnest(sups) with ordinality u(x, o) where not (x = any(used)) order by o limit 1;
      select x into r2 from unnest(avail) with ordinality u(x, o)
        where not (x = any(used)) and not (x = any(weak)) and (isbasic or not (x = any(basic))) order by o limit 1;
      if s2 is not null and (r2 is null or (select burden from public.exam_teachers where id = s2) <= (select burden from public.exam_teachers where id = r2) + 1) then
        v2 := s2; else v2 := r2; end if;
      if v2 is not null then used := used || v2; paired := paired + 1; else unpaired := unpaired + 1; end if;
      if cap = 1 then cap := 2; update public.exam_rooms set capacity = 2, support_auto = true where id = rr.id; end if;
    elsif cap = 2 then
      select x into v2 from unnest(avail) with ordinality u(x, o)
        where not (x = any(used)) and (isbasic or not (x = any(basic))) and (v1 is not null or not (x = any(weak))) order by o limit 1;
      if v2 is not null then used := used || v2; end if;
    end if;
    need := need + cap;
    filled := filled + (v1 is not null)::int + (v2 is not null)::int;
    update public.exam_rooms set p1 = v1, p2 = v2 where id = rr.id;
  end loop;
  perform public.exam_log('توليد جدول مبدئي', 'توزيع آلي: ' || filled || ' من ' || need || ' مقعد مراقبة'
    || case when paired + unpaired > 0 then ' — مساند لـ ' || paired || ' معلم' || case when unpaired > 0 then ' (تعذر لـ ' || unpaired || ')' else '' end else '' end);
  return json_build_object('filled', filled, 'needed', need, 'available', coalesce(array_length(avail, 1), 0), 'paired', paired, 'unpaired', unpaired,
    'basicRooms', (select count(*) from public.exam_rooms where active and stage = any(bg)));
end $function$;
grant execute on function public.exam_generate_draft5() to authenticated;

-- ===================== v2.11: تجهيز اليوم تلقائياً من جدول الامتحانات + تعويض الغياب تلقائياً =====================
create function public.exam_fix_absences()
returns json language plpgsql security definer set search_path to 'public' as $function$
declare rr record; bg text[]; used bigint[]; weak bigint[]; isbasic boolean; v1 bigint; v2 bigint; s2 bigint; r2 bigint;
        cap int; sa boolean; freed int := 0; repl int := 0; names text[] := '{}';
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  select coalesce(basic_grades, '{}') into bg from public.exam_settings where id = 1;
  select coalesce(array_agg(id), '{}') into weak from public.exam_teachers where needs_support;
  -- إخلاء مقاعد الغائبين ومن لم يعد متاحاً
  update public.exam_rooms r set p1 = null where p1 is not null and exists (select 1 from public.exam_teachers t where t.id = r.p1
    and (t.status not in ('متاح', 'احتياط', 'استراحة') or t.exempt or t.removed));
  get diagnostics freed = row_count;
  update public.exam_rooms r set p2 = null where p2 is not null and exists (select 1 from public.exam_teachers t where t.id = r.p2
    and (t.status not in ('متاح', 'احتياط', 'استراحة') or t.exempt or t.removed));
  get diagnostics repl = row_count; freed := freed + repl; repl := 0;
  select coalesce(array_agg(x), '{}') into used from (select p1 x from public.exam_rooms where active and p1 is not null
    union select p2 from public.exam_rooms where active and p2 is not null) q;
  for rr in select * from public.exam_rooms where active order by (stage = any(bg)) desc, sort_order, id loop
    isbasic := rr.stage = any(bg); v1 := rr.p1; v2 := rr.p2; cap := rr.capacity; sa := rr.support_auto;
    if v1 is null and v2 is not null and not (v2 = any(weak)) and not (select floor_sup from public.exam_teachers where id = v2) then
      v1 := v2; v2 := null;   -- المساند يصبح المراقب الأساسي
    end if;
    if v1 is null then
      if v2 is not null then used := array_remove(used, v2); v2 := null; end if;  -- تحرير مشرف الطابق
      select id into v1 from public.exam_teachers
        where status in ('احتياط', 'استراحة', 'متاح') and not floor_sup and not exempt and not removed and not needs_support
          and not (id = any(used)) and (isbasic or not basic_only)
        order by (status = 'احتياط') desc, burden, random() limit 1;
      if v1 is not null then used := used || v1; repl := repl + 1; names := names || (select name from public.exam_teachers where id = v1); end if;
    end if;
    if v1 is not null and v1 = any(weak) then
      if v2 is null then
        s2 := null; r2 := null;
        select id into s2 from public.exam_teachers where status = 'متاح' and floor_sup and not exempt and not removed and not (id = any(used))
          order by burden, random() limit 1;
        select id into r2 from public.exam_teachers where status in ('احتياط', 'استراحة', 'متاح') and not floor_sup and not exempt and not removed
          and not needs_support and not (id = any(used)) and (isbasic or not basic_only) order by (status = 'احتياط') desc, burden, random() limit 1;
        if s2 is not null and (r2 is null or (select burden from public.exam_teachers where id = s2) <= (select burden from public.exam_teachers where id = r2) + 1)
          then v2 := s2; else v2 := r2; end if;
        if v2 is not null then used := used || v2; repl := repl + 1; names := names || (select name from public.exam_teachers where id = v2); end if;
      end if;
      if cap = 1 then cap := 2; sa := true; end if;
    elsif sa then
      -- لم يعد في القاعة معلم يحتاج مسانداً
      if v2 is not null then used := array_remove(used, v2); end if;
      v2 := null; cap := 1; sa := false;
    end if;
    if v1 is distinct from rr.p1 or v2 is distinct from rr.p2 or cap <> rr.capacity or sa <> rr.support_auto then
      update public.exam_rooms set p1 = v1, p2 = v2, capacity = cap, support_auto = sa where id = rr.id;
    end if;
  end loop;
  update public.exam_teachers set status = 'متاح', reason = '' where status in ('احتياط', 'استراحة') and id = any(used);
  if freed > 0 or repl > 0 then
    perform public.exam_log('تعويض الغياب', 'تلقائياً: ' || repl || ' بديل' || case when array_length(names, 1) > 0 then ' (' || array_to_string(names, '، ') || ')' else '' end);
  end if;
  return json_build_object('freed', freed, 'replaced', repl, 'names', names,
    'empty', (select count(*) from public.exam_rooms where active and (p1 is null or (capacity = 2 and p2 is null))));
end $function$;
grant execute on function public.exam_fix_absences() to authenticated;

create function public.exam_auto_tick()
returns json language plpgsql security definer set search_path to 'public' as $function$
declare s public.exam_settings; now_l timestamp := now() at time zone 'Asia/Amman'; today date; target date; grades text[];
        assigned bigint[]; standby_names jsonb; snap jsonb; arch_id bigint; closed boolean := false; adm uuid;
        o_sub text; o_claims text; d json;
begin
  if auth.uid() is null or not exists (select 1 from public.exam_profiles where user_id = auth.uid()) then
    raise exception 'غير مسموح' using errcode = '42501';
  end if;
  today := now_l::date;
  -- اليوم الهدف: امتحان اليوم حتى الساعة 1 ظهراً، وبعدها أقرب يوم امتحان قادم
  select min(exam_date) into target from public.exam_schedule
    where not archived and (exam_date > today or (exam_date = today and now_l::time < time '13:00'));
  select * into s from public.exam_settings where id = 1 for update;
  if s.exam_date is not distinct from target then
    return json_build_object('changed', false, 'date', target);
  end if;
  perform set_config('exam.bulk', 'on', true);
  -- العمليات التلقائية تُنفَّذ وتُسجَّل باسم المدير داخل هذه العملية فقط
  o_sub := current_setting('request.jwt.claim.sub', true); o_claims := current_setting('request.jwt.claims', true);
  select p.user_id into adm from public.exam_profiles p where p.role = 'admin' order by (p.display_name = 'المدير') desc limit 1;
  perform set_config('request.jwt.claim.sub', adm::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', adm, 'role', 'authenticated')::text, true);
  -- 1) اعتماد اليوم السابق تلقائياً (احتساب العبء + الأرشفة) إن لم يُعتمد
  if s.exam_date is not null and s.exam_date < coalesce(target, today + 1)
     and coalesce(s.last_final_key, '') <> s.exam_date::text || '|' || s.exam_start then
    select coalesce(array_agg(x), '{}') into assigned from (
      select p1 x from public.exam_rooms where active and p1 is not null
      union select p2 from public.exam_rooms where active and capacity = 2 and p2 is not null) q;
    if coalesce(array_length(assigned, 1), 0) > 0 then
      update public.exam_teachers set burden = burden + 1 where id = any(assigned);
      select coalesce(jsonb_agg(name order by burden, name), '[]') into standby_names from public.exam_teachers where status = 'احتياط' and not removed;
      select coalesce(jsonb_agg(jsonb_build_object('room', r.name, 'capacity', r.capacity, 'active', r.active,
          'p1', t1.name, 'p2', case when r.capacity = 2 then t2.name end, 'emergency', r.emergency, 'reason', r.emergency_reason)
          order by r.sort_order, r.id), '[]') into snap
        from public.exam_rooms r left join public.exam_teachers t1 on t1.id = r.p1 left join public.exam_teachers t2 on t2.id = r.p2;
      insert into public.exam_archives (exam_date, exam_start, exam_end, period_name, rooms, standby, created_by)
        values (s.exam_date, s.exam_start, s.exam_end, s.period_name, snap, standby_names, 'النظام (اعتماد تلقائي)') returning id into arch_id;
      update public.exam_settings set last_final_key = s.exam_date::text || '|' || s.exam_start, last_final_at = now() where id = 1;
      perform public.exam_log('اعتماد تلقائي', 'اعتماد يوم ' || s.exam_date || ': ' || array_length(assigned, 1) || ' مراقب — أرشيف رقم ' || arch_id);
      closed := true;
    end if;
  end if;
  -- 2) تجهيز اليوم الهدف من جدول الامتحانات
  update public.exam_teachers set status = 'متاح', reason = '' where status <> 'متاح' and not exempt and not removed;
  update public.exam_rooms set p1 = null, p2 = null, emergency = false, emergency_reason = '' where p1 is not null or p2 is not null or emergency;
  if target is null then
    update public.exam_rooms set active = false, capacity = 1, support_auto = false where active or capacity <> 1 or support_auto;
    update public.exam_settings set exam_date = null where id = 1;
    perform set_config('request.jwt.claim.sub', coalesce(o_sub, ''), true);
    perform set_config('request.jwt.claims', coalesce(o_claims, ''), true);
    return json_build_object('changed', true, 'closed', closed, 'date', null);
  end if;
  select coalesce(array_agg(distinct grade), '{}') into grades from public.exam_schedule where not archived and exam_date = target;
  update public.exam_rooms set active = (stage <> '' and stage = any(grades)), capacity = 1, support_auto = false
    where active is distinct from (stage <> '' and stage = any(grades)) or capacity <> 1 or support_auto;
  update public.exam_settings set exam_date = target where id = 1;
  perform public.exam_log('تجهيز تلقائي', 'يوم ' || target || ': ' || (select count(*) from public.exam_rooms where active) || ' قاعة للصفوف: ' || array_to_string(grades, '، '));
  -- 3) التوزيع العادل
  d := public.exam_generate_draft5();
  -- 4) الاحتياط: الأقل عبئاً من غير الموزعين، والباقي استراحة (مشرفو الطوابق يبقون في الطوابق)
  with u as (
    select id, row_number() over (order by burden, random()) rn from public.exam_teachers
    where status = 'متاح' and not floor_sup and not exempt and not removed
      and not exists (select 1 from public.exam_rooms r where r.active and (r.p1 = exam_teachers.id or r.p2 = exam_teachers.id)))
  update public.exam_teachers t set status = case when u.rn <= s.standby_count then 'احتياط' else 'استراحة' end
  from u where t.id = u.id;
  perform set_config('request.jwt.claim.sub', coalesce(o_sub, ''), true);
  perform set_config('request.jwt.claims', coalesce(o_claims, ''), true);
  return json_build_object('changed', true, 'closed', closed, 'date', target, 'draft', d);
end $function$;
grant execute on function public.exam_auto_tick() to authenticated;

-- ===== v2.14 =====
create function public.exam_generate_draft6()
returns json language plpgsql security definer set search_path to 'public' as $function$
declare avail bigint[]; sups bigint[]; weak bigint[]; basic bigint[]; used bigint[] := '{}'; rr record; need int := 0; filled int := 0;
        v1 bigint; v2 bigint; s2 bigint; r2 bigint; cap int; paired int := 0; unpaired int := 0; isbasic boolean; bg text[];
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  update public.exam_teachers set status = 'متاح', reason = '' where status in ('احتياط', 'استراحة');
  update public.exam_teachers set sb_today = false where sb_today;
  select coalesce(array_agg(id order by burden, coalesce(last_proctored, date '2000-01-01'), random()), '{}') into avail from public.exam_teachers
    where status = 'متاح' and not exempt and not removed and not floor_sup;
  select coalesce(array_agg(id order by burden, coalesce(last_proctored, date '2000-01-01'), random()), '{}') into sups from public.exam_teachers
    where status = 'متاح' and not exempt and not removed and floor_sup;
  select coalesce(array_agg(id), '{}') into weak from public.exam_teachers where needs_support;
  select coalesce(basic_grades, '{}') into bg from public.exam_settings where id = 1;
  select coalesce(array_agg(id), '{}') into basic from public.exam_teachers where basic_only;
  update public.exam_rooms set capacity = 1, support_auto = false where support_auto;
  update public.exam_rooms set p1 = null, p2 = null, emergency = false, emergency_reason = '' where p1 is not null or p2 is not null or emergency;
  for rr in select id, capacity, active, stage from public.exam_rooms order by (stage = any(bg)) desc, sort_order, id loop
    continue when not rr.active;
    isbasic := rr.stage = any(bg);
    cap := rr.capacity; v1 := null; v2 := null;
    -- الضعاف لا يراقبون إلا الأساسي، فيُقدَّمون في قاعاته حتى لا يقل نصيبهم عن غيرهم
    select x into v1 from unnest(avail) with ordinality u(x, o) join public.exam_teachers t on t.id = x
      where not (x = any(used)) and (isbasic or not (x = any(basic)))
      order by t.burden - case when isbasic and x = any(basic) then 2 else 0 end, o limit 1;
    if v1 is not null then used := used || v1; end if;
    if v1 is not null and v1 = any(weak) then
      -- العدالة: مشرف الطابق يساند الضعيف ما لم يزد عبؤه عن أقل معلم عادي بأكثر من 1، وإلا يستريح ويساند معلم عادي
      select x into s2 from unnest(sups) with ordinality u(x, o) where not (x = any(used)) order by o limit 1;
      select x into r2 from unnest(avail) with ordinality u(x, o)
        where not (x = any(used)) and not (x = any(weak)) and (isbasic or not (x = any(basic))) order by o limit 1;
      if s2 is not null and (r2 is null or (select burden from public.exam_teachers where id = s2) <= (select burden from public.exam_teachers where id = r2) + 1) then
        v2 := s2; else v2 := r2; end if;
      if v2 is not null then used := used || v2; paired := paired + 1; else unpaired := unpaired + 1; end if;
      if cap = 1 then cap := 2; update public.exam_rooms set capacity = 2, support_auto = true where id = rr.id; end if;
    elsif cap = 2 then
      select x into v2 from unnest(avail) with ordinality u(x, o)
        where not (x = any(used)) and (isbasic or not (x = any(basic))) and (v1 is not null or not (x = any(weak))) order by o limit 1;
      if v2 is not null then used := used || v2; end if;
    end if;
    need := need + cap;
    filled := filled + (v1 is not null)::int + (v2 is not null)::int;
    update public.exam_rooms set p1 = v1, p2 = v2 where id = rr.id;
  end loop;
  perform public.exam_log('توليد جدول مبدئي', 'توزيع آلي: ' || filled || ' من ' || need || ' مقعد مراقبة'
    || case when paired + unpaired > 0 then ' — مساند لـ ' || paired || ' معلم' || case when unpaired > 0 then ' (تعذر لـ ' || unpaired || ')' else '' end else '' end);
  return json_build_object('filled', filled, 'needed', need, 'available', coalesce(array_length(avail, 1), 0), 'paired', paired, 'unpaired', unpaired,
    'basicRooms', (select count(*) from public.exam_rooms where active and stage = any(bg)));
end $function$;
grant execute on function public.exam_generate_draft6() to authenticated;
create function public.exam_fix_absences2()
returns json language plpgsql security definer set search_path to 'public' as $function$
declare rr record; bg text[]; used bigint[]; weak bigint[]; isbasic boolean; v1 bigint; v2 bigint; s2 bigint; r2 bigint;
        cap int; sa boolean; freed int := 0; repl int := 0; names text[] := '{}';
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  select coalesce(basic_grades, '{}') into bg from public.exam_settings where id = 1;
  select coalesce(array_agg(id), '{}') into weak from public.exam_teachers where needs_support;
  -- إخلاء مقاعد الغائبين ومن لم يعد متاحاً
  update public.exam_rooms r set p1 = null where p1 is not null and exists (select 1 from public.exam_teachers t where t.id = r.p1
    and (t.status not in ('متاح', 'احتياط', 'استراحة') or t.exempt or t.removed));
  get diagnostics freed = row_count;
  update public.exam_rooms r set p2 = null where p2 is not null and exists (select 1 from public.exam_teachers t where t.id = r.p2
    and (t.status not in ('متاح', 'احتياط', 'استراحة') or t.exempt or t.removed));
  get diagnostics repl = row_count; freed := freed + repl; repl := 0;
  select coalesce(array_agg(x), '{}') into used from (select p1 x from public.exam_rooms where active and p1 is not null
    union select p2 from public.exam_rooms where active and p2 is not null) q;
  for rr in select * from public.exam_rooms where active order by (stage = any(bg)) desc, sort_order, id loop
    isbasic := rr.stage = any(bg); v1 := rr.p1; v2 := rr.p2; cap := rr.capacity; sa := rr.support_auto;
    if v1 is null and v2 is not null and not (v2 = any(weak)) and not (select floor_sup from public.exam_teachers where id = v2) then
      v1 := v2; v2 := null;   -- المساند يصبح المراقب الأساسي
    end if;
    if v1 is null then
      if v2 is not null then used := array_remove(used, v2); v2 := null; end if;  -- تحرير مشرف الطابق
      select id into v1 from public.exam_teachers
        where status in ('احتياط', 'استراحة', 'متاح') and not floor_sup and not exempt and not removed and not needs_support
          and not (id = any(used)) and (isbasic or not basic_only)
        order by (status = 'احتياط') desc, burden, coalesce(last_proctored, date '2000-01-01'), random() limit 1;
      if v1 is not null then update public.exam_teachers set sb_today = true where id = v1 and status = 'احتياط'; used := used || v1; repl := repl + 1; names := names || (select name from public.exam_teachers where id = v1); end if;
    end if;
    if v1 is not null and v1 = any(weak) then
      if v2 is null then
        s2 := null; r2 := null;
        select id into s2 from public.exam_teachers where status = 'متاح' and floor_sup and not exempt and not removed and not (id = any(used))
          order by burden, coalesce(last_proctored, date '2000-01-01'), random() limit 1;
        select id into r2 from public.exam_teachers where status in ('احتياط', 'استراحة', 'متاح') and not floor_sup and not exempt and not removed
          and not needs_support and not (id = any(used)) and (isbasic or not basic_only) order by (status = 'احتياط') desc, burden, coalesce(last_proctored, date '2000-01-01'), random() limit 1;
        if s2 is not null and (r2 is null or (select burden from public.exam_teachers where id = s2) <= (select burden from public.exam_teachers where id = r2) + 1)
          then v2 := s2; else v2 := r2; end if;
        if v2 is not null then update public.exam_teachers set sb_today = true where id = v2 and status = 'احتياط'; used := used || v2; repl := repl + 1; names := names || (select name from public.exam_teachers where id = v2); end if;
      end if;
      if cap = 1 then cap := 2; sa := true; end if;
    elsif sa then
      -- لم يعد في القاعة معلم يحتاج مسانداً
      if v2 is not null then used := array_remove(used, v2); end if;
      v2 := null; cap := 1; sa := false;
    end if;
    if v1 is distinct from rr.p1 or v2 is distinct from rr.p2 or cap <> rr.capacity or sa <> rr.support_auto then
      update public.exam_rooms set p1 = v1, p2 = v2, capacity = cap, support_auto = sa where id = rr.id;
    end if;
  end loop;
  update public.exam_teachers set status = 'متاح', reason = '' where status in ('احتياط', 'استراحة') and id = any(used);
  if freed > 0 or repl > 0 then
    perform public.exam_log('تعويض الغياب', 'تلقائياً: ' || repl || ' بديل' || case when array_length(names, 1) > 0 then ' (' || array_to_string(names, '، ') || ')' else '' end);
  end if;
  return json_build_object('freed', freed, 'replaced', repl, 'names', names,
    'empty', (select count(*) from public.exam_rooms where active and (p1 is null or (capacity = 2 and p2 is null))));
end $function$;
grant execute on function public.exam_fix_absences2() to authenticated;

create function public.exam_auto_tick2()
returns json language plpgsql security definer set search_path to 'public' as $function$
declare s public.exam_settings; now_l timestamp := now() at time zone 'Asia/Amman'; today date; target date; grades text[];
        assigned bigint[]; standby_names jsonb; snap jsonb; arch_id bigint; closed boolean := false; adm uuid;
        o_sub text; o_claims text; d json;
begin
  if auth.uid() is null or not exists (select 1 from public.exam_profiles where user_id = auth.uid()) then
    raise exception 'غير مسموح' using errcode = '42501';
  end if;
  today := now_l::date;
  -- اليوم الهدف: امتحان اليوم حتى الساعة 8 مساءً، وبعدها أقرب يوم امتحان قادم
  select min(exam_date) into target from public.exam_schedule
    where not archived and (exam_date > today or (exam_date = today and now_l::time < time '20:00'));
  select * into s from public.exam_settings where id = 1 for update;
  if s.exam_date is not distinct from target or target < s.exam_date then  -- لا رجوع إلى يوم سابق
    return json_build_object('changed', false, 'date', target);
  end if;
  perform set_config('exam.bulk', 'on', true);
  -- العمليات التلقائية تُنفَّذ وتُسجَّل باسم المدير داخل هذه العملية فقط
  o_sub := current_setting('request.jwt.claim.sub', true); o_claims := current_setting('request.jwt.claims', true);
  select p.user_id into adm from public.exam_profiles p where p.role = 'admin' order by (p.display_name = 'المدير') desc limit 1;
  perform set_config('request.jwt.claim.sub', adm::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub', adm, 'role', 'authenticated')::text, true);
  -- 1) اعتماد اليوم السابق تلقائياً (احتساب العبء + الأرشفة) إن لم يُعتمد
  if s.exam_date is not null and s.exam_date < coalesce(target, today + 1)
     and coalesce(s.last_final_key, '') <> s.exam_date::text || '|' || s.exam_start then
    select coalesce(array_agg(x), '{}') into assigned from (
      select p1 x from public.exam_rooms where active and p1 is not null
      union select p2 from public.exam_rooms where active and capacity = 2 and p2 is not null) q;
    if coalesce(array_length(assigned, 1), 0) > 0 then
      update public.exam_teachers set burden = burden + 1, last_proctored = s.exam_date,
        standby_burden = standby_burden + case when sb_today then 1 else 0 end where id = any(assigned);
      select coalesce(jsonb_agg(name order by burden, name), '[]') into standby_names from public.exam_teachers where status = 'احتياط' and not removed;
      select coalesce(jsonb_agg(jsonb_build_object('room', r.name, 'capacity', r.capacity, 'active', r.active,
          'p1', t1.name, 'p2', case when r.capacity = 2 then t2.name end, 'emergency', r.emergency, 'reason', r.emergency_reason)
          order by r.sort_order, r.id), '[]') into snap
        from public.exam_rooms r left join public.exam_teachers t1 on t1.id = r.p1 left join public.exam_teachers t2 on t2.id = r.p2;
      insert into public.exam_archives (exam_date, exam_start, exam_end, period_name, rooms, standby, created_by, standby_used)
        values (s.exam_date, s.exam_start, s.exam_end, s.period_name, snap, standby_names, 'النظام (اعتماد تلقائي)',
          (select coalesce(jsonb_agg(name), '[]') from public.exam_teachers where sb_today and id = any(assigned))) returning id into arch_id;
      update public.exam_settings set last_final_key = s.exam_date::text || '|' || s.exam_start, last_final_at = now() where id = 1;
      perform public.exam_log('اعتماد تلقائي', 'اعتماد يوم ' || s.exam_date || ': ' || array_length(assigned, 1) || ' مراقب — أرشيف رقم ' || arch_id);
      closed := true;
    end if;
  end if;
  -- 2) تجهيز اليوم الهدف من جدول الامتحانات
  update public.exam_teachers set status = 'متاح', reason = '' where status <> 'متاح' and not exempt and not removed;
  update public.exam_teachers set sb_today = false where sb_today;
  update public.exam_rooms set p1 = null, p2 = null, emergency = false, emergency_reason = '' where p1 is not null or p2 is not null or emergency;
  if target is null then
    update public.exam_rooms set active = false, capacity = 1, support_auto = false where active or capacity <> 1 or support_auto;
    update public.exam_settings set exam_date = null where id = 1;
    perform set_config('request.jwt.claim.sub', coalesce(o_sub, ''), true);
    perform set_config('request.jwt.claims', coalesce(o_claims, ''), true);
    return json_build_object('changed', true, 'closed', closed, 'date', null);
  end if;
  select coalesce(array_agg(distinct grade), '{}') into grades from public.exam_schedule where not archived and exam_date = target;
  update public.exam_rooms set active = (stage <> '' and stage = any(grades)), capacity = 1, support_auto = false
    where active is distinct from (stage <> '' and stage = any(grades)) or capacity <> 1 or support_auto;
  update public.exam_settings set exam_date = target where id = 1;
  perform public.exam_log('تجهيز تلقائي', 'يوم ' || target || ': ' || (select count(*) from public.exam_rooms where active) || ' قاعة للصفوف: ' || array_to_string(grades, '، '));
  -- 3) التوزيع العادل
  d := public.exam_generate_draft6();
  -- 4) الاحتياط: الأقل عبئاً من غير الموزعين، والباقي استراحة (مشرفو الطوابق يبقون في الطوابق)
  with u as (
    select id, row_number() over (order by burden, coalesce(last_proctored, date '2000-01-01'), random()) rn from public.exam_teachers
    where status = 'متاح' and not floor_sup and not exempt and not removed
      and not exists (select 1 from public.exam_rooms r where r.active and (r.p1 = exam_teachers.id or r.p2 = exam_teachers.id)))
  update public.exam_teachers t set status = case when u.rn <= s.standby_count then 'احتياط' else 'استراحة' end
  from u where t.id = u.id;
  perform set_config('request.jwt.claim.sub', coalesce(o_sub, ''), true);
  perform set_config('request.jwt.claims', coalesce(o_claims, ''), true);
  return json_build_object('changed', true, 'closed', closed, 'date', target, 'draft', d);
end $function$;
grant execute on function public.exam_auto_tick2() to authenticated;
create function public.exam_finalize3(p_force boolean default false)
returns json language plpgsql security definer set search_path to 'public' as $function$
declare s public.exam_settings; k text; assigned bigint[]; standby_names jsonb; snap jsonb; arch_id bigint;
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  select * into s from public.exam_settings where id = 1 for update;
  k := coalesce(s.exam_date, current_date)::text || '|' || s.exam_start;
  if not p_force and s.last_final_key = k then
    return json_build_object('needConfirm', true, 'at', s.last_final_at);
  end if;
  select coalesce(array_agg(x), '{}') into assigned from (
    select p1 x from public.exam_rooms where active and p1 is not null
    union select p2 from public.exam_rooms where active and capacity = 2 and p2 is not null) q;
  update public.exam_teachers set burden = burden + 1, status = 'متاح', last_proctored = coalesce(s.exam_date, current_date),
    standby_burden = standby_burden + case when sb_today then 1 else 0 end,
    reason = case when reason like 'بديل%' then reason else '' end
  where id = any(assigned);
  with u as (
    select id, row_number() over (order by burden, coalesce(last_proctored, date '2000-01-01'), random()) rn from public.exam_teachers
    where not (id = any(assigned)) and status in ('متاح', 'احتياط', 'استراحة') and not floor_sup and not exempt and not removed)
  update public.exam_teachers t set status = case when u.rn <= s.standby_count then 'احتياط' else 'استراحة' end, reason = ''
  from u where t.id = u.id;
  select coalesce(jsonb_agg(name order by burden, name), '[]') into standby_names from public.exam_teachers where status = 'احتياط';
  select coalesce(jsonb_agg(jsonb_build_object(
      'room', r.name, 'capacity', r.capacity, 'active', r.active,
      'p1', t1.name, 'p2', case when r.capacity = 2 then t2.name end,
      'emergency', r.emergency, 'reason', r.emergency_reason) order by r.sort_order, r.id), '[]')
    into snap
  from public.exam_rooms r left join public.exam_teachers t1 on t1.id = r.p1 left join public.exam_teachers t2 on t2.id = r.p2;
  insert into public.exam_archives (exam_date, exam_start, exam_end, period_name, rooms, standby, created_by, standby_used)
  values (s.exam_date, s.exam_start, s.exam_end, s.period_name, snap, standby_names, public.exam_actor(),
    (select coalesce(jsonb_agg(name), '[]') from public.exam_teachers where sb_today and id = any(assigned)))
  returning id into arch_id;
  update public.exam_settings set last_final_key = k, last_final_at = now() where id = 1;
  perform public.exam_log('اعتماد ونشر', 'اعتماد ' || coalesce(array_length(assigned, 1), 0) || ' مراقب و' || jsonb_array_length(standby_names) || ' احتياط — أرشيف رقم ' || arch_id);
  return json_build_object('ok', true, 'assigned', coalesce(array_length(assigned, 1), 0), 'standby', jsonb_array_length(standby_names), 'archive', arch_id);
end $function$;
grant execute on function public.exam_finalize3(boolean) to authenticated;
create function public.exam_standby_proctored(p_archive bigint, p_names text[])
returns json language plpgsql security definer set search_path to 'public' as $function$
declare a public.exam_archives; newn text[]; n int;
begin
  perform public.exam_require_admin();
  perform set_config('exam.bulk', 'on', true);
  select * into a from public.exam_archives where id = p_archive for update;
  if a.id is null then raise exception 'الأرشيف غير موجود'; end if;
  -- لا يُحسب الاسم مرتين لنفس اليوم، ولا يُحسب لمن كان مراقباً أساسياً في ذلك اليوم
  select coalesce(array_agg(x), '{}') into newn from unnest(p_names) x
    where not (a.standby_used ? x)
      and not exists (select 1 from jsonb_array_elements(a.rooms) r where r->>'p1' = x or r->>'p2' = x);
  update public.exam_teachers set burden = burden + 1, standby_burden = standby_burden + 1,
    last_proctored = greatest(coalesce(last_proctored, a.exam_date), a.exam_date)
  where name = any(newn) and not removed;
  get diagnostics n = row_count;
  update public.exam_archives set standby_used = standby_used || to_jsonb(newn) where id = a.id;
  if n > 0 then
    perform public.exam_log('احتياط راقب', 'يوم ' || a.exam_date || ': ' || array_to_string(newn, '، ') || ' (+1 احتياط)');
  end if;
  return json_build_object('added', n, 'names', newn);
end $function$;
grant execute on function public.exam_standby_proctored(bigint, text[]) to authenticated;

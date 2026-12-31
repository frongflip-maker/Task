-- แจ้งเตือน (เฟส 2): วางทั้งไฟล์ใน Supabase > SQL Editor แล้วกด Run ครั้งเดียว · รันซ้ำได้ ข้อมูลไม่หาย
-- เสร็จแล้วผลลัพธ์จะโชว์ PUSH_SECRET ให้คัดลอกไปใส่ใน Vercel (อย่าส่งให้ใคร อย่าใส่ลงในไฟล์นี้)
-- ถ้าเว็บเปลี่ยนโดเมน แก้บรรทัด site ในขั้นที่ 5 แล้วรันใหม่

-- 1) ตัวตั้งเวลาและตัวเรียกเว็บ
create extension if not exists pg_cron with schema pg_catalog;
create extension if not exists pg_net with schema extensions;

-- 2) ตาราง
create table if not exists public.push_settings (
  user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
create table if not exists public.push_devices (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  endpoint text not null unique,
  p256dh text not null,
  auth text not null,
  created_at timestamptz not null default now()
);
create table if not exists public.push_queue (
  user_id uuid not null references auth.users(id) on delete cascade,
  key text not null,
  fire_at timestamptz not null,
  title text not null,
  body text not null default '',
  day text not null default '',
  sent_at timestamptz,
  tries int not null default 0,
  primary key (user_id, key)
);
create index if not exists push_queue_due on public.push_queue (fire_at) where sent_at is null;
create table if not exists public.push_calls (
  request_id bigint primary key,
  items jsonb not null,
  created_at timestamptz not null default now()
);

-- 3) สิทธิ์: แต่ละคนเห็นเฉพาะของตัวเอง คิวและการส่งแตะผ่านฟังก์ชันเท่านั้น
alter table public.push_settings enable row level security;
alter table public.push_devices enable row level security;
alter table public.push_queue enable row level security;
alter table public.push_calls enable row level security;
revoke all on public.push_settings, public.push_devices, public.push_queue, public.push_calls from anon, authenticated;
grant select, insert, update on public.push_settings to authenticated;
grant select (id, user_id, endpoint, created_at) on public.push_devices to authenticated;
drop policy if exists push_settings_own on public.push_settings;
create policy push_settings_own on public.push_settings for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
drop policy if exists push_devices_own on public.push_devices;
create policy push_devices_own on public.push_devices for select to authenticated using (user_id = (select auth.uid()));

-- 4) ฟังก์ชันที่แอปเรียก
create or replace function public.push_save_device(p_endpoint text, p_p256dh text, p_auth text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); new_id uuid;
begin
  if me is null then raise exception 'not signed in'; end if;
  if length(p_endpoint) > 1000 or length(p_p256dh) > 200 or length(p_auth) > 100
     or p_endpoint !~ '^https://([a-z0-9-]+\.)*(push\.apple\.com|fcm\.googleapis\.com|push\.services\.mozilla\.com|notify\.windows\.com)/' then
    raise exception 'unknown push service';
  end if;
  -- เครื่องเดียวกันแต่เปลี่ยนคนล็อกอิน: ย้ายเครื่องมาเป็นของคนปัจจุบัน คนเดิมจะไม่ได้รับที่เครื่องนี้อีก
  delete from public.push_devices where endpoint = p_endpoint;
  insert into public.push_devices (user_id, endpoint, p256dh, auth) values (me, p_endpoint, p_p256dh, p_auth) returning id into new_id;
  delete from public.push_devices d where d.user_id = me and d.id not in
    (select id from public.push_devices where user_id = me order by created_at desc, id limit 10) and d.id <> new_id;
  return new_id;
end $$;

create or replace function public.push_remove_device(p_endpoint text) returns void
language sql security definer set search_path = '' as $$
  delete from public.push_devices where endpoint = p_endpoint and user_id = auth.uid();
$$;

-- แอปส่งรายการที่ต้องเตือนทั้งชุด: ที่ไม่มีแล้วลบออก ที่ส่งไปแล้วไม่ส่งซ้ำ
create or replace function public.push_sync(p_rows jsonb) returns int
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid(); n int;
begin
  if me is null then raise exception 'not signed in'; end if;
  if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) > 300 then raise exception 'bad rows'; end if;
  delete from public.push_queue q where q.user_id = me and q.sent_at is null and q.fire_at > now() and q.key not like 'test|%'
    and not exists (select 1 from jsonb_array_elements(p_rows) r where r->>'key' = q.key);
  insert into public.push_queue (user_id, key, fire_at, title, body, day)
    select distinct on (r->>'key') me, left(r->>'key', 200), (r->>'at')::timestamptz, left(coalesce(r->>'title', ''), 120), left(coalesce(r->>'body', ''), 200), left(coalesce(r->>'day', ''), 10)
    from jsonb_array_elements(p_rows) r where coalesce(r->>'key', '') <> '' and (r->>'at')::timestamptz > now()
  on conflict (user_id, key) do update set fire_at = excluded.fire_at, title = excluded.title, body = excluded.body, day = excluded.day
    where push_queue.sent_at is null;
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.push_test() returns void
language plpgsql security definer set search_path = '' as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'not signed in'; end if;
  delete from public.push_queue where user_id = me and key like 'test|%' and sent_at is null;
  insert into public.push_queue (user_id, key, fire_at, title, body)
    values (me, 'test|' || extract(epoch from clock_timestamp())::text, now(), 'แจ้งเตือนใช้งานได้แล้ว', 'ต่อไปงานกับบิลจะเตือนแบบนี้');
end $$;

-- ทำทุกนาที: อ่านผลรอบก่อน แล้วส่งของที่ถึงเวลา (ไม่มีของถึงเวลา = ไม่เรียกเว็บเลย)
create or replace function public.push_tick() returns int
language plpgsql security definer set search_path = '' as $$
declare v_url text; v_secret text; v_items jsonb; v_keys jsonb; v_id bigint; c record;
begin
  for c in select k.request_id, k.items, r.status_code, r.content::text as content from public.push_calls k join net._http_response r on r.id = k.request_id loop
    if c.status_code = 200 and c.content like '{"sent":%' then
      delete from public.push_devices d where d.id::text in (select jsonb_array_elements_text(c.content::jsonb->'gone'));
    else
      update public.push_queue q set sent_at = null, tries = q.tries + 1
        from jsonb_array_elements(c.items) i where q.user_id = (i->>'u')::uuid and q.key = i->>'k' and q.tries < 3;
    end if;
    delete from public.push_calls where request_id = c.request_id;
  end loop;
  delete from public.push_calls where created_at < now() - interval '1 day';
  delete from public.push_queue where fire_at < now() - interval '3 days';

  select decrypted_secret into v_url from vault.decrypted_secrets where name = 'push_url';
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'push_secret';
  if v_url is null or v_secret is null then return 0; end if;

  with due as (
    update public.push_queue q set sent_at = now()
    where (q.user_id, q.key) in (select user_id, key from public.push_queue
      where sent_at is null and tries < 3 and fire_at <= now() and fire_at > now() - interval '20 minutes'
      order by fire_at limit 200 for update skip locked)
    returning q.user_id, q.key, q.title, q.body, q.day
  )
  select jsonb_agg(jsonb_build_object('device', d.id, 'endpoint', d.endpoint, 'p256dh', d.p256dh, 'auth', d.auth, 'title', due.title, 'body', due.body, 'day', due.day, 'tag', md5(due.key))),
         jsonb_agg(distinct jsonb_build_object('u', due.user_id, 'k', due.key))
    into v_items, v_keys from due join public.push_devices d on d.user_id = due.user_id;
  if v_items is null then return 0; end if;

  select net.http_post(url := v_url, body := jsonb_build_object('items', v_items),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-secret', v_secret), timeout_milliseconds := 25000) into v_id;
  insert into public.push_calls (request_id, items) values (v_id, v_keys);
  return jsonb_array_length(v_items);
end $$;

revoke all on function public.push_save_device(text, text, text), public.push_remove_device(text), public.push_sync(jsonb), public.push_test(), public.push_tick() from public, anon, authenticated;
grant execute on function public.push_save_device(text, text, text), public.push_remove_device(text), public.push_sync(jsonb), public.push_test() to authenticated;

-- 5) ที่อยู่เว็บและกุญแจ (กุญแจสุ่มในฐานข้อมูลนี้ครั้งแรกครั้งเดียว)
do $$
declare site text := 'https://taskroutine-phi.vercel.app'; v uuid;
begin
  select id into v from vault.secrets where name = 'push_url';
  if v is null then perform vault.create_secret(site || '/api/push', 'push_url'); else perform vault.update_secret(v, site || '/api/push'); end if;
  if not exists (select 1 from vault.secrets where name = 'push_secret') then
    perform vault.create_secret(replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''), 'push_secret');
  end if;
end $$;

-- 6) ตั้งเวลา: เช็กทุกนาที และล้างบันทึกการทำงานเก่าวันละครั้ง
select cron.schedule('push-tick', '* * * * *', 'select public.push_tick()');
select cron.schedule('push-clean', '17 20 * * *', $$delete from cron.job_run_details where end_time < now() - interval '3 days'$$);

select decrypted_secret as "PUSH_SECRET" from vault.decrypted_secrets where name = 'push_secret';

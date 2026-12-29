-- NAVI Media site editor: content table, passcode sign-in, photo bucket.
-- Lives in Chwispy Studio's Supabase project next to the client portal; touches none of its tables.

-- 1. What the site shows. Anyone can read it; nobody writes it directly.
create table if not exists public.navi_site (
  id text primary key default 'main' check (id = 'main'),
  content jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
alter table public.navi_site enable row level security;
drop policy if exists "Anyone can read the NAVI Media site content" on public.navi_site;
create policy "Anyone can read the NAVI Media site content" on public.navi_site
  for select to anon, authenticated using (true);
revoke all on public.navi_site from anon, authenticated;
grant select on public.navi_site to anon, authenticated;
insert into public.navi_site (id) values ('main') on conflict do nothing;

-- 2. Private bits: passcode hash, sign-in sessions, failed tries. Not reachable through the API.
create schema if not exists navi_private;
revoke all on schema navi_private from public, anon, authenticated;
create table if not exists navi_private.editor (
  id int primary key default 1 check (id = 1),
  passcode_hash text,
  set_at timestamptz
);
insert into navi_private.editor (id) values (1) on conflict do nothing;
create table if not exists navi_private.sessions (
  token_hash text primary key,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  last_used timestamptz
);
create table if not exists navi_private.attempts (
  id bigserial primary key,
  ip text,
  at timestamptz not null default now()
);
create index if not exists attempts_at on navi_private.attempts (at);

-- client address from the request, for the wrong-passcode limit
create or replace function navi_private.client_ip() returns text
language sql stable set search_path = '' as $$
  select coalesce(
    nullif(split_part(coalesce(current_setting('request.headers', true)::json->>'x-forwarded-for', ''), ',', 1), ''),
    current_setting('request.headers', true)::json->>'cf-connecting-ip',
    'unknown');
$$;

-- 3. Sign in with the passcode. 8 wrong tries from one address in 15 minutes, or 40 from anywhere in an hour, pauses sign-in.
create or replace function public.navi_editor_sign_in(p_passcode text)
returns json language plpgsql security definer set search_path = '' as $$
declare
  v_hash text; v_ip text := navi_private.client_ip(); v_token text;
begin
  delete from navi_private.attempts where at < now() - interval '1 day';
  delete from navi_private.sessions where expires_at < now();
  if (select count(*) from navi_private.attempts where ip = v_ip and at > now() - interval '15 minutes') >= 8
     or (select count(*) from navi_private.attempts where at > now() - interval '1 hour') >= 40 then
    return json_build_object('ok', false, 'error', 'locked');
  end if;
  select passcode_hash into v_hash from navi_private.editor where id = 1;
  if v_hash is null then
    return json_build_object('ok', false, 'error', 'not_set');
  end if;
  if p_passcode is null or extensions.crypt(p_passcode, v_hash) <> v_hash then
    insert into navi_private.attempts (ip) values (v_ip);
    return json_build_object('ok', false, 'error', 'wrong');
  end if;
  v_token := encode(extensions.gen_random_bytes(32), 'hex');
  insert into navi_private.sessions (token_hash, expires_at)
    values (encode(extensions.digest(v_token, 'sha256'), 'hex'), now() + interval '60 days');
  return json_build_object('ok', true, 'token', v_token);
end $$;

create or replace function public.navi_editor_check(p_token text)
returns boolean language plpgsql security definer set search_path = '' as $$
declare v_found boolean;
begin
  if p_token is null or length(p_token) <> 64 then return false; end if;
  update navi_private.sessions set last_used = now()
    where token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex') and expires_at > now()
    returning true into v_found;
  return coalesce(v_found, false);
end $$;

create or replace function public.navi_editor_sign_out(p_token text)
returns void language sql security definer set search_path = '' as $$
  delete from navi_private.sessions where token_hash = encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex');
$$;

-- 4. Save. Content is a flat list of short text values: {"fields": {"hero_title": "...", ...}}
create or replace function public.navi_editor_save(p_token text, p_content jsonb)
returns json language plpgsql security definer set search_path = '' as $$
declare k text; v jsonb; v_at timestamptz;
begin
  if not public.navi_editor_check(p_token) then
    return json_build_object('ok', false, 'error', 'signed_out');
  end if;
  if jsonb_typeof(p_content) <> 'object' or jsonb_typeof(p_content->'fields') <> 'object'
     or octet_length(p_content::text) > 200000 then
    return json_build_object('ok', false, 'error', 'bad_content');
  end if;
  for k, v in select * from jsonb_each(p_content->'fields') loop
    if k !~ '^[a-z0-9_]{1,40}$' or jsonb_typeof(v) <> 'string' or length(v #>> '{}') > 3000 then
      return json_build_object('ok', false, 'error', 'bad_content');
    end if;
  end loop;
  update public.navi_site
     set content = jsonb_build_object('v', 1, 'fields', p_content->'fields'), updated_at = now()
   where id = 'main' returning updated_at into v_at;
  return json_build_object('ok', true, 'updated_at', v_at);
end $$;

-- 5. Chwispy sets or changes the passcode from the SQL Editor. Changing it signs every phone out.
create or replace function public.navi_set_editor_passcode(p_new text)
returns text language plpgsql security definer set search_path = '' as $$
begin
  if p_new is null or length(p_new) < 8 then
    raise exception 'Use at least 8 characters.';
  end if;
  update navi_private.editor set passcode_hash = extensions.crypt(p_new, extensions.gen_salt('bf', 10)), set_at = now() where id = 1;
  delete from navi_private.sessions;
  delete from navi_private.attempts;
  return 'Passcode saved. Every signed-in phone was signed out.';
end $$;

revoke all on function public.navi_editor_sign_in(text), public.navi_editor_check(text),
  public.navi_editor_sign_out(text), public.navi_editor_save(text, jsonb),
  public.navi_set_editor_passcode(text), navi_private.client_ip() from public, anon, authenticated;
grant execute on function public.navi_editor_sign_in(text), public.navi_editor_check(text),
  public.navi_editor_sign_out(text), public.navi_editor_save(text, jsonb) to anon, authenticated;
grant usage on schema navi_private to service_role;

-- 6. Photo bucket: public to view, only the upload function (service role) can add files. 8 MB, images only.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('navi-media', 'navi-media', true, 8388608, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update set public = true, file_size_limit = 8388608,
  allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp'];

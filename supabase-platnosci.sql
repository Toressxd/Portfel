-- NKU: payments from phone notifications. Paste this whole file into
-- Supabase > SQL Editor > New query, and press Run once. Running it again is safe.
--
-- The phone holds a key that can only ADD a notification text to its owner's inbox (docs "platnosci/<id>").
-- It cannot read, change or delete anything. Only the key's hash is kept here.

create table if not exists public.platnosci_klucze (
  user_id      uuid        primary key references auth.users (id) on delete cascade,
  skrot        text        not null unique,
  utworzono    timestamptz not null default now(),
  ostatnio     timestamptz,
  ostatni_tekst text,
  dzien        date,
  ile          int         not null default 0
);
alter table public.platnosci_klucze enable row level security;
revoke all on public.platnosci_klucze from public, anon, authenticated;

-- a signed-in user makes a new key (the old one stops working); it is shown only this once
create or replace function public.platnosci_nowy_klucz() returns text
language plpgsql security definer set search_path = '' as $$
declare k text := 'nku_' || replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
begin
  if auth.uid() is null then raise exception 'brak logowania'; end if;
  insert into public.platnosci_klucze (user_id, skrot)
  values (auth.uid(), encode(sha256(convert_to(k, 'UTF8')), 'hex'))
  on conflict (user_id) do update set skrot = excluded.skrot, utworzono = now(), ostatnio = null, ostatni_tekst = null;
  return k;
end $$;

create or replace function public.platnosci_wylacz() returns void
language sql security definer set search_path = '' as $$
  delete from public.platnosci_klucze where user_id = auth.uid();
$$;

create or replace function public.platnosci_stan() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('utworzono', utworzono, 'ostatnio', ostatnio)
  from public.platnosci_klucze where user_id = auth.uid();
$$;

-- called by the phone: the notification text is the request body, the key is in the x-nku-klucz header
create or replace function public.dodaj_platnosc(text) returns text
language plpgsql security definer set search_path = '' as $$
declare
  k text := current_setting('request.headers', true)::json ->> 'x-nku-klucz';
  t text := left(btrim(regexp_replace(coalesce($1, ''), '\s+', ' ', 'g')), 400);
  r public.platnosci_klucze%rowtype;
  d date := (now() at time zone 'Europe/Warsaw')::date;
begin
  select * into r from public.platnosci_klucze
   where skrot = encode(sha256(convert_to(coalesce(k, ''), 'UTF8')), 'hex') for update;
  if not found then raise exception 'zly klucz' using errcode = '28000'; end if;
  -- codes and approval requests are never stored, nor is anything without an amount
  if t ~* '(\mkod\M|has[lł]o|autoryz|potwierd[zź] |zatwierd[zź] )' then return 'pominieto'; end if;
  if t !~* '[0-9]\s*(PLN|z[lł]|EUR|USD|GBP|CZK)' then return 'pominieto: brak kwoty'; end if;
  -- the same notification delivered twice
  if r.ostatni_tekst = t and r.ostatnio > now() - interval '60 seconds' then return 'powtorzone'; end if;
  if r.dzien = d and r.ile >= 100 then raise exception 'dzienny limit'; end if;
  insert into public.docs (user_id, path, data)
  values (r.user_id, 'platnosci/' || to_char(now() at time zone 'Europe/Warsaw', 'YYYYMMDDHH24MISS') || substr(md5(gen_random_uuid()::text), 1, 6),
          jsonb_build_object('tekst', t, 'czas', to_char(now() at time zone 'Europe/Warsaw', 'YYYY-MM-DD"T"HH24:MI:SS')));
  update public.platnosci_klucze set ostatnio = now(), ostatni_tekst = t,
         ile = case when dzien = d then ile + 1 else 1 end, dzien = d where user_id = r.user_id;
  return 'ok';
end $$;

revoke all on function public.platnosci_nowy_klucz() from public, anon;
revoke all on function public.platnosci_wylacz()     from public, anon;
revoke all on function public.platnosci_stan()       from public, anon;
revoke all on function public.dodaj_platnosc(text)   from public;
grant execute on function public.platnosci_nowy_klucz(), public.platnosci_wylacz(), public.platnosci_stan() to authenticated;
grant execute on function public.dodaj_platnosc(text) to anon, authenticated;

notify pgrst, 'reload schema';

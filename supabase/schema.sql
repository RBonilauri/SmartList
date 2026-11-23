-- SmartList : liste de courses partagée par code de foyer.
-- À coller une fois dans l'éditeur SQL de Supabase (SQL Editor → New query → Run).
--
-- La table n'a aucune règle d'accès direct : la clé publique ne peut ni la lire
-- ni l'écrire. Tout passe par sl_sync(), qui exige le code du foyer et ne
-- renvoie que les lignes de ce foyer.

create table if not exists public.sl_items (
  household  text        not null,
  id         text        not null,
  name       text        not null check (char_length(name) between 1 and 80),
  done       boolean     not null default false,
  updated_at timestamptz not null default now(),
  primary key (household, id)
);

-- Quantité facultative (6, 0.5, 500…) et unité (absente = à la pièce).
alter table public.sl_items add column if not exists qty numeric check (qty > 0 and qty < 100000);
alter table public.sl_items add column if not exists unit text check (unit in ('pièce', 'g', 'kg', 'L', 'paquet', 'boîte'));

alter table public.sl_items enable row level security;
revoke all on public.sl_items from anon, authenticated;

-- Nom et couleur de chaque foyer, modifiables par tous ses membres.
create table if not exists public.sl_households (
  code       text        primary key,
  name       text        check (char_length(name) between 1 and 40),
  color      text        check (color ~ '^[a-z]{1,20}$'),
  updated_at timestamptz not null default now()
);
-- Mise à niveau d'une base créée avec une version précédente de ce script.
alter table public.sl_households add column if not exists color text check (color ~ '^[a-z]{1,20}$');
alter table public.sl_households alter column name drop not null;

alter table public.sl_households enable row level security;
revoke all on public.sl_households from anon, authenticated;

-- Applique les modifications d'un téléphone (et un éventuel nouveau nom ou
-- une nouvelle couleur), puis renvoie le nom, la couleur et la liste du foyer.
drop function if exists public.sl_sync(text, jsonb, jsonb);
drop function if exists public.sl_sync(text, jsonb, jsonb, text);
create or replace function public.sl_sync(
  p_code    text,
  p_upserts jsonb default '[]'::jsonb,
  p_deletes jsonb default '[]'::jsonb,
  p_name    text  default null,
  p_color   text  default null
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  result jsonb;
begin
  if p_code is null or p_code !~ '^[a-z0-9-]{8,64}$' then
    raise exception 'code de foyer invalide';
  end if;
  if jsonb_array_length(p_upserts) > 500 or jsonb_array_length(p_deletes) > 500 then
    raise exception 'trop de modifications en une fois';
  end if;

  if coalesce(btrim(p_name), '') <> '' or coalesce(p_color, '') ~ '^[a-z]{1,20}$' then
    insert into sl_households (code, name, color)
    values (p_code,
            nullif(left(btrim(coalesce(p_name, '')), 40), ''),
            case when p_color ~ '^[a-z]{1,20}$' then p_color end)
    on conflict (code) do update
       set name  = coalesce(excluded.name,  sl_households.name),
           color = coalesce(excluded.color, sl_households.color),
           updated_at = now();
  end if;

  delete from sl_items
   where household = p_code
     and id in (select jsonb_array_elements_text(p_deletes));

  -- Une modification sans clé « qty » (ancienne version de l'appli) garde la quantité connue.
  with src as (
    select distinct on (x->>'id')
           x->>'id' as id,
           left(btrim(x->>'name'), 80) as name,
           coalesce((x->>'done')::boolean, false) as done,
           x ? 'qty' as has_qty,
           case when x->>'qty' ~ '^[0-9]{1,5}(\.[0-9]{1,3})?$' and (x->>'qty')::numeric > 0
                then (x->>'qty')::numeric end as qty,
           case when x->>'unit' in ('pièce', 'g', 'kg', 'L', 'paquet', 'boîte') then x->>'unit' end as unit
      from jsonb_array_elements(p_upserts) as x
     where coalesce(btrim(x->>'name'), '') <> ''
       and char_length(coalesce(x->>'id', '')) between 1 and 64
  ), upd as (
    update sl_items i
       set name = s.name, done = s.done,
           qty  = case when s.has_qty then s.qty  else i.qty  end,
           unit = case when s.has_qty then s.unit else i.unit end,
           updated_at = now()
      from src s
     where i.household = p_code and i.id = s.id
    returning i.id
  )
  insert into sl_items (household, id, name, done, qty, unit, updated_at)
  select p_code, s.id, s.name, s.done, s.qty, s.unit, now()
    from src s
   where s.id not in (select id from upd)
  on conflict (household, id) do nothing;

  if (select count(*) from sl_items where household = p_code) > 1000 then
    raise exception 'liste trop longue';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'done', done, 'qty', qty, 'unit', unit)), '[]'::jsonb)
    into result
    from sl_items
   where household = p_code;
  return jsonb_build_object(
    'name',  (select name  from sl_households where code = p_code),
    'color', (select color from sl_households where code = p_code),
    'items', result
  );
end;
$$;

revoke all on function public.sl_sync(text, jsonb, jsonb, text, text) from public;
grant execute on function public.sl_sync(text, jsonb, jsonb, text, text) to anon, authenticated;


-- ---------------------------------------------------------------------------
-- Notifications push
-- ---------------------------------------------------------------------------

alter table public.sl_households add column if not exists last_notified_at timestamptz;

-- Un abonnement push par téléphone et par liste partagée.
create table if not exists public.sl_push_subs (
  code       text        not null,
  endpoint   text        not null,
  p256dh     text        not null,
  auth       text        not null,
  updated_at timestamptz not null default now(),
  primary key (code, endpoint)
);

alter table public.sl_push_subs add column if not exists label text check (char_length(label) <= 30);

alter table public.sl_push_subs enable row level security;
revoke all on public.sl_push_subs from anon, authenticated;

-- Appelée par l'appli : ce téléphone (nommé p_label) veut être notifié pour exactement ces listes.
drop function if exists public.sl_push_register(text, text, text, text[]);
create or replace function public.sl_push_register(
  p_endpoint text,
  p_p256dh   text,
  p_auth     text,
  p_codes    text[],
  p_label    text default null
) returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  c text;
begin
  if p_endpoint is null or p_endpoint !~ '^https://' or char_length(p_endpoint) > 1000 then
    raise exception 'abonnement invalide';
  end if;
  if coalesce(p_p256dh, '') !~ '^[A-Za-z0-9_=-]{40,200}$' or coalesce(p_auth, '') !~ '^[A-Za-z0-9_=-]{10,100}$' then
    raise exception 'clés d''abonnement invalides';
  end if;
  p_codes := coalesce(p_codes, '{}');
  if cardinality(p_codes) > 50 then
    raise exception 'trop de listes';
  end if;
  foreach c in array p_codes loop
    if c is null or c !~ '^[a-z0-9-]{8,64}$' then
      raise exception 'code de foyer invalide';
    end if;
  end loop;

  delete from sl_push_subs where endpoint = p_endpoint and not (code = any (p_codes));

  p_label := nullif(left(btrim(coalesce(p_label, '')), 30), '');

  insert into sl_push_subs (code, endpoint, p256dh, auth, label)
  select distinct x, p_endpoint, p_p256dh, p_auth, p_label from unnest(p_codes) as x
  on conflict (code, endpoint) do update
     set p256dh = excluded.p256dh, auth = excluded.auth, label = excluded.label, updated_at = now();

  if exists (select 1 from sl_push_subs where code = any (p_codes) group by code having count(*) > 50) then
    raise exception 'trop de téléphones abonnés à cette liste';
  end if;
  return cardinality(p_codes);
end;
$$;

revoke all on function public.sl_push_register(text, text, text, text[], text) from public;
grant execute on function public.sl_push_register(text, text, text, text[], text) to anon, authenticated;

-- Identifiant court et stable d'un téléphone, sans révéler son adresse push.
create or replace function public.sl_push_id(p_endpoint text)
returns text
language sql
immutable
as $$ select left(encode(sha256(convert_to(p_endpoint, 'UTF8')), 'hex'), 16) $$;

-- Appelée par l'appli : les téléphones d'une liste qui peuvent recevoir une notification.
create or replace function public.sl_push_members(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_code is null or p_code !~ '^[a-z0-9-]{8,64}$' then
    raise exception 'code de foyer invalide';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', sl_push_id(endpoint), 'label', label) order by label nulls last)
                     from sl_push_subs where code = p_code), '[]'::jsonb);
end;
$$;

revoke all on function public.sl_push_members(text) from public;
grant execute on function public.sl_push_members(text) to anon, authenticated;

-- Appelée par la fonction sl-notify uniquement : limite à un envoi toutes les
-- 20 secondes par liste, puis renvoie le nom, les ingrédients à acheter et les abonnés.
create or replace function public.sl_notify_prepare(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  claimed timestamptz;
begin
  if p_code is null or p_code !~ '^[a-z0-9-]{8,64}$' then
    raise exception 'code de foyer invalide';
  end if;

  insert into sl_households (code, last_notified_at) values (p_code, now())
  on conflict (code) do update set last_notified_at = now()
   where sl_households.last_notified_at is null
      or sl_households.last_notified_at < now() - interval '20 seconds'
  returning last_notified_at into claimed;

  if claimed is null then
    return jsonb_build_object(
      'allowed', false,
      'retry_after', (select greatest(1, ceil(extract(epoch from last_notified_at + interval '20 seconds' - now())))::int
                        from sl_households where code = p_code)
    );
  end if;

  return jsonb_build_object(
    'allowed', true,
    'name',  (select name from sl_households where code = p_code),
    'items', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'qty', qty, 'unit', unit))
                         from sl_items where household = p_code and not done), '[]'::jsonb),
    'subs',  coalesce((select jsonb_agg(jsonb_build_object('id', sl_push_id(endpoint), 'endpoint', endpoint,
                                                           'keys', jsonb_build_object('p256dh', p256dh, 'auth', auth)))
                         from sl_push_subs where code = p_code), '[]'::jsonb)
  );
end;
$$;

-- Appelée par la fonction sl-notify : retire les abonnements que le service push déclare expirés.
create or replace function public.sl_push_forget(p_endpoints text[])
returns integer
language sql
security definer
set search_path = public
as $$
  with d as (delete from sl_push_subs where endpoint = any (p_endpoints) returning 1)
  select count(*)::int from d;
$$;

revoke all on function public.sl_notify_prepare(text) from public, anon, authenticated;
revoke all on function public.sl_push_forget(text[]) from public, anon, authenticated;
grant execute on function public.sl_notify_prepare(text) to service_role;
grant execute on function public.sl_push_forget(text[]) to service_role;

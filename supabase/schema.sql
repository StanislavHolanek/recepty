-- Martinčina kuchařka – databázové schéma pro Supabase
-- Vložte celé do Supabase → SQL Editor → New query a klikněte na Run.
-- Skript lze spustit opakovaně, nic nesmaže.

create extension if not exists pgcrypto;

-- Recepty --------------------------------------------------------------
create table if not exists public.recipes (
  id            uuid primary key default gen_random_uuid(),
  title         text not null,
  categories    text[] not null default '{}',  -- např. {Obědy,Večeře}
  tags          text[] not null default '{}',
  servings      numeric,
  time_minutes  integer,
  ingredients   jsonb not null default '[]',   -- [{qty, unit, name}] nebo {section}
  steps         jsonb not null default '[]',   -- ["krok 1", "krok 2", ...]
  notes         text,
  source        text,
  photos        text[] not null default '{}',  -- cesty v úložišti recipe-photos
  favorite      boolean not null default false,
  status        text not null default 'hotovo',  -- 'ceka' = nafoceno, čeká na přepis
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

-- Pro databáze založené před přidáním stavu receptu
alter table public.recipes add column if not exists status text not null default 'hotovo';

-- Překlady receptů (u Martinky se nepoužívají, sloupec zůstává kvůli starším verzím aplikace)
alter table public.recipes add column if not exists translations jsonb not null default '{}';

-- Nákupní seznam -------------------------------------------------------
create table if not exists public.shopping_items (
  id            uuid primary key default gen_random_uuid(),
  name          text not null,
  amount        text,
  recipe_id     uuid references public.recipes(id) on delete set null,
  recipe_title  text,
  checked       boolean not null default false,
  created_at    timestamptz not null default now()
);

-- Pro sčítání stejných surovin a řazení podle oddělení obchodu (přidáno při spojení s veřejnou edicí)
alter table public.shopping_items add column if not exists qty  numeric;
alter table public.shopping_items add column if not exists unit text;
alter table public.shopping_items add column if not exists dept text;

-- Automatická aktualizace updated_at
create or replace function public.touch_updated_at() returns trigger
language plpgsql as $$
begin
  new.updated_at = now();
  return new;
end $$;

drop trigger if exists recipes_touch on public.recipes;
create trigger recipes_touch before update on public.recipes
  for each row execute function public.touch_updated_at();

-- Přístup: jen přihlášení uživatelé (vy dva), nikdo jiný ------------------
grant select, insert, update, delete on public.recipes, public.shopping_items to authenticated;
revoke all on public.recipes, public.shopping_items from anon;

alter table public.recipes        enable row level security;
alter table public.shopping_items enable row level security;

drop policy if exists "prihlaseni_recepty" on public.recipes;
create policy "prihlaseni_recepty" on public.recipes
  for all to authenticated using (true) with check (true);

drop policy if exists "prihlaseni_nakup" on public.shopping_items;
create policy "prihlaseni_nakup" on public.shopping_items
  for all to authenticated using (true) with check (true);

-- Živá synchronizace nákupního seznamu mezi telefony
do $$
begin
  alter publication supabase_realtime add table public.shopping_items;
exception when duplicate_object then null;
end $$;

-- Úložiště fotek (soukromé) ------------------------------------------
insert into storage.buckets (id, name, public)
values ('recipe-photos', 'recipe-photos', false)
on conflict (id) do nothing;

drop policy if exists "prihlaseni_fotky" on storage.objects;
create policy "prihlaseni_fotky" on storage.objects
  for all to authenticated
  using (bucket_id = 'recipe-photos')
  with check (bucket_id = 'recipe-photos');

-- Jídelníček: co se kdy vaří (z receptu nebo jen nápad) a na kolik dní ----
create table if not exists public.meal_plan (
  id          uuid primary key default gen_random_uuid(),
  day         date not null,
  meal        text not null default 'obed',   -- 'obed' | 'vecere'
  days        integer not null default 1 check (days between 1 and 14),
  recipe_id   uuid references public.recipes(id) on delete set null,
  title       text not null,
  note        text,
  created_at  timestamptz not null default now()
);
create index if not exists meal_plan_day on public.meal_plan (day);

grant select, insert, update, delete on public.meal_plan to authenticated;
revoke all on public.meal_plan from anon;
alter table public.meal_plan enable row level security;
drop policy if exists "prihlaseni_jidelnicek" on public.meal_plan;
create policy "prihlaseni_jidelnicek" on public.meal_plan
  for all to authenticated using (true) with check (true);

do $$
begin
  alter publication supabase_realtime add table public.meal_plan;
exception when duplicate_object then null;
end $$;

-- Zásoby: co je v mrazáku, lednici, spíži a sklepě (přidáno 29. 11. 2026) ----
create table if not exists public.pantry_items (
  id           uuid primary key default gen_random_uuid(),
  name         text not null,
  place        text not null default 'mrazak',  -- 'mrazak' | 'lednice' | 'spiz' | 'sklep'
  spot         text,                            -- šuplík nebo polička, např. „Šuplík 1“
  qty          numeric,
  unit         text,                            -- ks, g, porce…
  stored_on    date not null default current_date,
  best_before  date,                            -- spotřebovat do (aplikace navrhne podle druhu)
  min_qty      numeric,                         -- „mít vždy doma“: pod tímto množstvím přidat do nákupu
  recipe_id    uuid references public.recipes(id) on delete set null,
  note         text,
  created_at   timestamptz not null default now()
);

grant select, insert, update, delete on public.pantry_items to authenticated;
revoke all on public.pantry_items from anon;
alter table public.pantry_items enable row level security;
drop policy if exists "prihlaseni_zasoby" on public.pantry_items;
create policy "prihlaseni_zasoby" on public.pantry_items
  for all to authenticated using (true) with check (true);

do $$
begin
  alter publication supabase_realtime add table public.pantry_items;
exception when duplicate_object then null;
end $$;

-- Místa zásob: vlastní názvy, ikony, pořadí a šuplíky (přidáno 29. 11. 2026) ----
-- id výchozích míst je 'mrazak', 'lednice', 'spiz', 'sklep' (aplikace je vloží sama, když tabulka je prázdná);
-- pantry_items.place odkazuje na id místa.
create table if not exists public.pantry_places (
  id          text primary key,
  name        text not null,
  emoji       text,
  kind        text not null default 'spiz',   -- jak se v místě jídlo uchovává: 'mrazak' | 'lednice' | 'spiz' | 'sklep'
  sort        integer not null default 0,
  spots       jsonb not null default '[]',    -- šuplíky a poličky v pořadí, např. ["Šuplík 1", "Šuplík 2"]
  created_at  timestamptz not null default now()
);

grant select, insert, update, delete on public.pantry_places to authenticated;
revoke all on public.pantry_places from anon;
alter table public.pantry_places enable row level security;
drop policy if exists "prihlaseni_mista" on public.pantry_places;
create policy "prihlaseni_mista" on public.pantry_places
  for all to authenticated using (true) with check (true);

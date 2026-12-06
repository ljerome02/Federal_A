-- Événements du club hors compétition (formations de cadres, stages…), affichés dans le planning.
create table if not exists public.evenements_club (
  id uuid primary key default gen_random_uuid(),
  club_id uuid not null references public.clubs(id) on delete cascade,
  saison text not null,
  nom text not null,
  type text not null default 'formation',
  debut date not null,
  fin date,
  lieu text,
  created_at timestamptz not null default now(),
  constraint evenements_club_fin_check check (fin is null or fin >= debut)
);
create index if not exists evenements_club_club_idx on public.evenements_club(club_id, saison);
alter table public.evenements_club enable row level security;
drop policy if exists evenements_club_lecture on public.evenements_club;
create policy evenements_club_lecture on public.evenements_club for select using (role_dans_club(club_id) is not null);
drop policy if exists evenements_club_ecriture on public.evenements_club;
create policy evenements_club_ecriture on public.evenements_club for all using (role_dans_club(club_id) = any (array['admin','entraineur'])) with check (role_dans_club(club_id) = any (array['admin','entraineur']));

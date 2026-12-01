-- ============================================================================
-- UFOLEP : programme GAM (agrès masculins) et programme de chaque gymnaste.
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- programme : GAF (agrès féminins), GAM (agrès masculins) ou MIXTE ; vide = d'après le sexe de la fiche.
-- ============================================================================
alter table public.ufolep_engagements add column if not exists programme text;
alter table public.ufolep_engagements drop constraint if exists ufolep_engagements_programme_check;
alter table public.ufolep_engagements add constraint ufolep_engagements_programme_check check (programme is null or programme in ('GAF','GAM','MIXTE'));
alter table public.ufolep_mouvements drop constraint if exists ufolep_mouvements_agres_check;
alter table public.ufolep_mouvements add constraint ufolep_mouvements_agres_check check (agres in ('barres','poutre','sol','saut','arcons','anneaux','parallele','fixe'));

-- Programme de l'équipe : GAF (agrès féminins), GAM (agrès masculins) ou MIXTE (les deux).
alter table public.ufolep_equipes add column if not exists programme text not null default 'GAF';
alter table public.ufolep_equipes drop constraint if exists ufolep_equipes_programme_check;
alter table public.ufolep_equipes add constraint ufolep_equipes_programme_check check (programme in ('GAF','GAM','MIXTE'));

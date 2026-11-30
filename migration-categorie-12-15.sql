-- ============================================================================
-- Équipes Fédéral A : la catégorie « 10-15 ans » n'existe pas, c'est « 12-15 ans ».
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- ============================================================================
update public.equipes set categorie = '12-15' where categorie = '10-15';
alter table public.equipes drop constraint if exists equipes_categorie_check;
alter table public.equipes add constraint equipes_categorie_check check (categorie is null or categorie in ('10+','14+','12-15','10-13','10-11'));

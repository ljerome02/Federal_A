-- Compétitions dont le jour n'est pas encore connu (« 12 ou 13 déc. ») : date_comp = le samedi,
-- date_incertaine = vrai → l'application affiche « samedi ou dimanche ». Script réexécutable.
alter table public.competitions add column if not exists date_incertaine boolean not null default false;

-- Compétitions sur plusieurs jours : date de fin.
alter table public.competitions add column if not exists date_fin date;
alter table public.competitions drop constraint if exists competitions_date_fin_check;
alter table public.competitions add constraint competitions_date_fin_check check (date_fin is null or date_comp is null or date_fin >= date_comp);

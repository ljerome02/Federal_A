-- ============================================================================
-- TOUTES LES MIGRATIONS DE L'APPLICATION, dans l'ordre (chacune peut être relancée sans risque)
-- À coller en une fois dans Supabase > SQL Editor, puis « Run query ».
-- ============================================================================


-- >>>>>>>>>> migration-licences.sql <<<<<<<<<<
-- ============================================================================
-- Migration : module « Licences et documents »  (version 2)
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
--
-- Important : la table « licences » existante (cotisations : montant, paiement,
-- statut…) n'est PAS modifiée. Les licences fédérales sont dans une nouvelle
-- table, « licences_federales ».
--
-- Ce que fait le script :
--   1. ajoute « parent_email » à la table « licencies » (les autres coordonnées,
--      « responsable_legal » et « telephone_urgence » existent déjà et sont
--      réutilisées pour le contact parent) ;
--   2. crée « licences_federales » : une ligne par licencié, saison et
--      fédération (FFG ou UFOLEP), avec le numéro de licence ;
--   3. crée « documents_licencie » : certificat médical, questionnaire de santé,
--      autorisation parentale, droit à l'image, avec dates ;
--   4. protège les deux nouvelles tables par rôle :
--        - admin et entraîneur : lecture et écriture ;
--        - trésorier : lecture des licences fédérales uniquement, aucun accès
--          aux documents (données de santé de mineurs) ;
--        - toute personne hors du club ou non connectée : aucun accès.
-- ============================================================================

-- 1) Contact parent : un seul champ à ajouter ---------------------------------
alter table public.licencies
  add column if not exists parent_email text;

-- 2) Rôle de la personne connectée dans un club ------------------------------
-- security definer : lit « membres_club » sans dépendre de ses propres règles
-- d'accès (évite les boucles de règles).
create or replace function public.role_dans_club(c uuid)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select m.role::text
  from public.membres_club m
  where m.club_id = c and m.user_id = auth.uid()
  limit 1
$$;

revoke all on function public.role_dans_club(uuid) from public, anon;
grant execute on function public.role_dans_club(uuid) to authenticated;

-- 3) Licences fédérales : une ligne par licencié, saison et fédération --------
create table if not exists public.licences_federales (
  id          uuid primary key default gen_random_uuid(),
  club_id     uuid not null references public.clubs(id)     on delete cascade,
  licencie_id uuid not null references public.licencies(id) on delete cascade,
  saison      text not null,
  federation  text not null check (federation in ('FFG', 'UFOLEP')),
  numero      text,
  created_at  timestamptz not null default now(),
  unique (licencie_id, saison, federation)
);
create index if not exists licences_fed_club_idx     on public.licences_federales (club_id, saison);
create index if not exists licences_fed_licencie_idx on public.licences_federales (licencie_id);

-- 4) Documents du dossier -----------------------------------------------------
create table if not exists public.documents_licencie (
  id            uuid primary key default gen_random_uuid(),
  club_id       uuid not null references public.clubs(id)     on delete cascade,
  licencie_id   uuid not null references public.licencies(id) on delete cascade,
  type          text not null check (type in
                  ('certificat_medical', 'questionnaire_sante',
                   'autorisation_parentale', 'droit_image')),
  date_remise   date,
  date_validite date,
  created_at    timestamptz not null default now(),
  unique (licencie_id, type)
);
create index if not exists documents_club_idx     on public.documents_licencie (club_id);
create index if not exists documents_licencie_idx on public.documents_licencie (licencie_id);

-- 5) Sécurité par rôle ---------------------------------------------------------
alter table public.licences_federales enable row level security;
alter table public.documents_licencie enable row level security;

-- Licences fédérales : tous les membres du club lisent ; admin et entraîneur écrivent.
drop policy if exists licences_fed_lecture  on public.licences_federales;
drop policy if exists licences_fed_ecriture on public.licences_federales;

create policy licences_fed_lecture on public.licences_federales
  for select to authenticated
  using (public.role_dans_club(club_id) is not null);

create policy licences_fed_ecriture on public.licences_federales
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select l.club_id from public.licencies l where l.id = licencie_id)
  );

-- Documents : admin et entraîneur uniquement (lecture et écriture).
drop policy if exists documents_acces on public.documents_licencie;

create policy documents_acces on public.documents_licencie
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select l.club_id from public.licencies l where l.id = licencie_id)
  );

-- Aucun accès sans connexion.
revoke all on public.licences_federales from anon;
revoke all on public.documents_licencie from anon;
grant select, insert, update, delete on public.licences_federales to authenticated;
grant select, insert, update, delete on public.documents_licencie to authenticated;

-- ----------------------------------------------------------------------------
-- Nettoyage facultatif : la première version du script, interrompue par une
-- erreur, a pu ajouter deux colonnes vides à « licencies ». Si la requête
-- suivante renvoie des lignes, décommentez les deux lignes d'après et exécutez-les.
--   select column_name from information_schema.columns
--   where table_schema='public' and table_name='licencies'
--     and column_name in ('parent_nom','parent_telephone');
--   -- alter table public.licencies drop column if exists parent_nom;
--   -- alter table public.licencies drop column if exists parent_telephone;
-- ----------------------------------------------------------------------------


-- >>>>>>>>>> migration-presences.sql <<<<<<<<<<
-- ============================================================================
-- Migration : module « Groupes et présences »
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
--
-- Crée trois nouvelles tables, aucune table existante n'est modifiée :
--   groupes_entrainement : un groupe = un créneau (jour, horaires, lieu) pour une saison ;
--   groupe_licencies     : quels licenciés font partie de quel groupe ;
--   presences_seances    : une ligne par licencié, groupe et date (présente,
--                          absente ou excusée). Pas de ligne = pas pointée.
--
-- Accès par rôle :
--   - admin et entraîneur : lecture et écriture (ils pointent les présences) ;
--   - trésorier : lecture seule ;
--   - toute personne hors du club ou non connectée : aucun accès.
-- ============================================================================

-- 0) Sécurité du script : s'arrêter proprement si un nom de table est déjà pris
--    par une table d'une autre structure (rien n'est alors modifié).
do $$
declare t text;
begin
  foreach t in array array['groupes_entrainement', 'groupe_licencies', 'presences_seances'] loop
    if exists (select 1 from information_schema.tables
               where table_schema = 'public' and table_name = t)
       and not exists (select 1 from information_schema.columns
                       where table_schema = 'public' and table_name = t and column_name = 'club_id') then
      raise exception 'La table % existe déjà avec une autre structure : script arrêté, rien n''a été modifié.', t;
    end if;
  end loop;
end $$;

-- 1) Rôle de la personne connectée dans un club (déjà créé par migration-licences.sql ;
--    recréé ici à l'identique pour que ce script fonctionne seul).
create or replace function public.role_dans_club(c uuid)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select m.role::text
  from public.membres_club m
  where m.club_id = c and m.user_id = auth.uid()
  limit 1
$$;

revoke all on function public.role_dans_club(uuid) from public, anon;
grant execute on function public.role_dans_club(uuid) to authenticated;

-- 2) Groupes (créneaux d'entraînement) ----------------------------------------
create table if not exists public.groupes_entrainement (
  id          uuid primary key default gen_random_uuid(),
  club_id     uuid not null references public.clubs(id) on delete cascade,
  saison      text not null,
  nom         text not null,
  jour        smallint check (jour between 1 and 7),   -- 1 = lundi … 7 = dimanche
  heure_debut time,
  heure_fin   time,
  lieu        text,
  created_at  timestamptz not null default now()
);
create index if not exists groupes_ent_club_idx on public.groupes_entrainement (club_id, saison);

-- 3) Membres des groupes ---------------------------------------------------------
create table if not exists public.groupe_licencies (
  groupe_id   uuid not null references public.groupes_entrainement(id) on delete cascade,
  licencie_id uuid not null references public.licencies(id)            on delete cascade,
  club_id     uuid not null references public.clubs(id)                on delete cascade,
  primary key (groupe_id, licencie_id)
);
create index if not exists groupe_lic_club_idx     on public.groupe_licencies (club_id);
create index if not exists groupe_lic_licencie_idx on public.groupe_licencies (licencie_id);

-- 4) Présences : une ligne par licencié, groupe et date -----------------------
create table if not exists public.presences_seances (
  groupe_id   uuid not null references public.groupes_entrainement(id) on delete cascade,
  licencie_id uuid not null references public.licencies(id)            on delete cascade,
  date        date not null,
  club_id     uuid not null references public.clubs(id)                on delete cascade,
  statut      text not null check (statut in ('present', 'absent', 'excuse')),
  updated_at  timestamptz not null default now(),
  primary key (groupe_id, licencie_id, date)
);
create index if not exists presences_club_date_idx on public.presences_seances (club_id, date);

-- 5) Sécurité par rôle -----------------------------------------------------------
alter table public.groupes_entrainement enable row level security;
alter table public.groupe_licencies     enable row level security;
alter table public.presences_seances    enable row level security;

drop policy if exists groupes_ent_lecture  on public.groupes_entrainement;
drop policy if exists groupes_ent_ecriture on public.groupes_entrainement;
create policy groupes_ent_lecture on public.groupes_entrainement
  for select to authenticated
  using (public.role_dans_club(club_id) is not null);
create policy groupes_ent_ecriture on public.groupes_entrainement
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (public.role_dans_club(club_id) in ('admin', 'entraineur'));

drop policy if exists groupe_lic_lecture  on public.groupe_licencies;
drop policy if exists groupe_lic_ecriture on public.groupe_licencies;
create policy groupe_lic_lecture on public.groupe_licencies
  for select to authenticated
  using (public.role_dans_club(club_id) is not null);
create policy groupe_lic_ecriture on public.groupe_licencies
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select g.club_id from public.groupes_entrainement g where g.id = groupe_id)
    and club_id = (select l.club_id from public.licencies l where l.id = licencie_id)
  );

drop policy if exists presences_lecture  on public.presences_seances;
drop policy if exists presences_ecriture on public.presences_seances;
create policy presences_lecture on public.presences_seances
  for select to authenticated
  using (public.role_dans_club(club_id) is not null);
create policy presences_ecriture on public.presences_seances
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select g.club_id from public.groupes_entrainement g where g.id = groupe_id)
    and club_id = (select l.club_id from public.licencies l where l.id = licencie_id)
  );

-- Aucun accès sans connexion.
revoke all on public.groupes_entrainement from anon;
revoke all on public.groupe_licencies     from anon;
revoke all on public.presences_seances    from anon;
grant select, insert, update, delete on public.groupes_entrainement to authenticated;
grant select, insert, update, delete on public.groupe_licencies     to authenticated;
grant select, insert, update, delete on public.presences_seances    to authenticated;


-- >>>>>>>>>> migration-inscriptions.sql <<<<<<<<<<
-- ============================================================================
-- Migration : « Dossier d'inscription » (annexes 1, 2 et 3 du club)
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- Prérequis : migration-licences.sql déjà exécuté.
--
-- Ce que fait le script :
--   1. Annexe 1 (inscription) : ajoute à « licencies » le lien du responsable
--      (père, mère, tuteur) et deux personnes à contacter en cas d'urgence.
--      Le sexe, l'adresse, le téléphone, « responsable_legal » et
--      « telephone_urgence » (téléphone du responsable) existent déjà.
--   2. Annexe 1 et 2 : crée « inscriptions » (une ligne par licencié et saison) :
--      renseignements médicaux, dossier MDPH, autorisations de l'annexe 2,
--      lieu et date de signature.
--   3. Annexe 3 (fiche comptable) : crée « cotisations_saison » (montant dû,
--      code Pass'Sport, reçu remis) et « paiements_licencie » (une ligne par
--      chèque, chèque vacances, Pass'Sport ou paiement en espèces).
--   4. Cadre « réservé au club » : ajoute les pièces « photo », « caution » et
--      « fiche d'inscription » aux documents du dossier.
--   5. Sécurité par rôle :
--        - inscriptions (santé de mineurs) : admin et entraîneur uniquement ;
--        - cotisations et paiements : admin et trésorier uniquement ;
--        - toute personne hors du club ou non connectée : aucun accès.
--
-- La table « licences » existante (ancienne table de cotisations, sans club_id)
-- n'est pas modifiée et n'est plus utilisée par l'application.
-- ============================================================================

-- 0) Rôle de la personne connectée dans un club (déjà créé par les scripts précédents)
create or replace function public.role_dans_club(c uuid)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select m.role::text
  from public.membres_club m
  where m.club_id = c and m.user_id = auth.uid()
  limit 1
$$;

revoke all on function public.role_dans_club(uuid) from public, anon;
grant execute on function public.role_dans_club(uuid) to authenticated;

-- 1) Annexe 1 : responsable et personnes à contacter --------------------------
alter table public.licencies
  add column if not exists responsable_lien text,
  add column if not exists urgence1_nom     text,
  add column if not exists urgence1_tel     text,
  add column if not exists urgence1_lien    text,
  add column if not exists urgence2_nom     text,
  add column if not exists urgence2_tel     text,
  add column if not exists urgence2_lien    text;

-- 2) Inscription de la saison : santé et autorisations ------------------------
create table if not exists public.inscriptions (
  id               uuid primary key default gen_random_uuid(),
  club_id          uuid not null references public.clubs(id)     on delete cascade,
  licencie_id      uuid not null references public.licencies(id) on delete cascade,
  saison           text not null,
  date_inscription date,
  infos_medicales  text,
  mdph             boolean not null default false,
  aut_urgence      boolean not null default false,
  aut_hopital      boolean not null default false,
  aut_droit_image  boolean not null default false,
  aut_depart_seul  boolean not null default false,
  reglement_lu     boolean not null default false,
  lieu_signature   text,
  date_signature   date,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  unique (licencie_id, saison)
);
create index if not exists inscriptions_club_idx on public.inscriptions (club_id, saison);

-- 3) Annexe 3 : cotisation et paiements ---------------------------------------
create table if not exists public.cotisations_saison (
  id            uuid primary key default gen_random_uuid(),
  club_id       uuid not null references public.clubs(id)     on delete cascade,
  licencie_id   uuid not null references public.licencies(id) on delete cascade,
  saison        text not null,
  montant_du    numeric(8,2) not null default 0,
  pass_sport    text,
  recu_remis    boolean not null default false,
  created_at    timestamptz not null default now(),
  unique (licencie_id, saison)
);
create index if not exists cotisations_club_idx on public.cotisations_saison (club_id, saison);

create table if not exists public.paiements_licencie (
  id           uuid primary key default gen_random_uuid(),
  club_id      uuid not null references public.clubs(id)     on delete cascade,
  licencie_id  uuid not null references public.licencies(id) on delete cascade,
  saison       text not null,
  mode         text not null check (mode in
                 ('cheque', 'cheques_vacances', 'pass_sport', 'especes', 'virement')),
  date_prevue  date,
  montant      numeric(8,2) not null default 0,
  banque       text,      -- banque du chèque, ou nature (ANCV, Sport…) pour les chèques vacances
  numero       text,      -- numéro du chèque
  encaisse_le  date,      -- vide tant que le règlement n'est pas encaissé
  created_at   timestamptz not null default now()
);
create index if not exists paiements_club_idx     on public.paiements_licencie (club_id, saison);
create index if not exists paiements_licencie_idx on public.paiements_licencie (licencie_id, saison);

-- 4) Cadre « réservé au club » : nouvelles pièces du dossier -------------------
-- Remplace la liste des types autorisés (l'ancienne liste reste valable).
do $$
declare c record;
begin
  -- déjà remplacée par un contrôle de format (migration-parametres.sql) : on n'y touche plus
  if exists (select 1 from pg_constraint where conrelid = 'public.documents_licencie'::regclass
             and conname = 'documents_licencie_type_check' and pg_get_constraintdef(oid) like '%~%') then return; end if;
  for c in
    select conname from pg_constraint
    where conrelid = 'public.documents_licencie'::regclass
      and contype = 'c'
      and pg_get_constraintdef(oid) like '%certificat_medical%'
  loop
    execute format('alter table public.documents_licencie drop constraint %I', c.conname);
  end loop;
  alter table public.documents_licencie
    add constraint documents_licencie_type_check check (type in
      ('certificat_medical', 'questionnaire_sante', 'autorisation_parentale',
       'droit_image', 'photo', 'caution', 'fiche_inscription'));
end $$;

-- 5) Sécurité par rôle ---------------------------------------------------------
alter table public.inscriptions        enable row level security;
alter table public.cotisations_saison  enable row level security;
alter table public.paiements_licencie  enable row level security;

drop policy if exists inscriptions_acces on public.inscriptions;
create policy inscriptions_acces on public.inscriptions
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select l.club_id from public.licencies l where l.id = licencie_id)
  );

drop policy if exists cotisations_acces on public.cotisations_saison;
create policy cotisations_acces on public.cotisations_saison
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'tresorier'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'tresorier')
    and club_id = (select l.club_id from public.licencies l where l.id = licencie_id)
  );

drop policy if exists paiements_acces on public.paiements_licencie;
create policy paiements_acces on public.paiements_licencie
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'tresorier'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'tresorier')
    and club_id = (select l.club_id from public.licencies l where l.id = licencie_id)
  );

revoke all on public.inscriptions       from anon;
revoke all on public.cotisations_saison from anon;
revoke all on public.paiements_licencie from anon;
grant select, insert, update, delete on public.inscriptions       to authenticated;
grant select, insert, update, delete on public.cotisations_saison to authenticated;
grant select, insert, update, delete on public.paiements_licencie to authenticated;


-- >>>>>>>>>> migration-communication.sql <<<<<<<<<<
-- ============================================================================
-- Migration : lien WhatsApp des groupes d'entraînement
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- Prérequis : migration-presences.sql déjà exécuté.
--
-- Ajoute à « groupes_entrainement » la colonne « lien_whatsapp » : le lien
-- d'invitation du groupe WhatsApp (https://chat.whatsapp.com/…). Il se saisit
-- dans Présences et groupes > Groupes, et s'ouvre en un clic depuis la page
-- Messages et WhatsApp et depuis la fiche des licenciés membres du groupe.
-- Les droits existants sur la table ne changent pas.
-- ============================================================================
alter table public.groupes_entrainement
  add column if not exists lien_whatsapp text;


-- >>>>>>>>>> migration-famille.sql <<<<<<<<<<
-- ============================================================================
-- Migration : liens de parenté entre adhérents (onglet « Famille » de la fiche)
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- Prérequis : migration-licences.sql déjà exécuté.
--
-- Une ligne = « autre_id est le/la <lien> de licencie_id ».
-- L'application affiche le lien dans les deux fiches (parent ↔ enfant inversés,
-- frère ou sœur, cousin, conjoint… identiques dans les deux sens).
-- Lecture : tous les membres du club. Modification : administrateur et entraîneur.
-- ============================================================================
create table if not exists public.liens_familiaux (
  id           uuid primary key default gen_random_uuid(),
  club_id      uuid not null references public.clubs(id)     on delete cascade,
  licencie_id  uuid not null references public.licencies(id) on delete cascade,
  autre_id     uuid not null references public.licencies(id) on delete cascade,
  lien         text not null default 'fratrie'
               check (lien in ('fratrie', 'parent', 'enfant', 'cousin', 'conjoint', 'autre')),
  created_at   timestamptz not null default now(),
  check (licencie_id <> autre_id),
  unique (licencie_id, autre_id)
);
create index if not exists liens_familiaux_club_idx on public.liens_familiaux (club_id);

alter table public.liens_familiaux enable row level security;

drop policy if exists liens_familiaux_lecture  on public.liens_familiaux;
drop policy if exists liens_familiaux_ecriture on public.liens_familiaux;

create policy liens_familiaux_lecture on public.liens_familiaux
  for select to authenticated
  using (public.role_dans_club(club_id) is not null);

create policy liens_familiaux_ecriture on public.liens_familiaux
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select l.club_id from public.licencies l where l.id = licencie_id)
    and club_id = (select l.club_id from public.licencies l where l.id = autre_id)
  );

revoke all on public.liens_familiaux from anon;
grant select, insert, update, delete on public.liens_familiaux to authenticated;


-- >>>>>>>>>> migration-roles.sql <<<<<<<<<<
-- ============================================================================
-- Migration : rôles des adhérents dans l'association
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- Prérequis : migration-licences.sql déjà exécuté.
--
-- Ajoute à « licencies » :
--   - fonctions       : liste des rôles, cumulables (gymnaste, président, trésorier,
--                       entraîneur, juge…) ;
--   - fonctions_note  : précisions libres (niveau de juge, diplôme d'entraîneur…).
-- Les adhérents déjà enregistrés reçoivent le rôle « gymnaste ».
-- Ces rôles décrivent l'association ; ils ne donnent aucun droit dans
-- l'application (les accès restent gérés dans « Membres »).
-- ============================================================================
alter table public.licencies
  add column if not exists fonctions      text[] not null default '{gymnaste}',
  add column if not exists fonctions_note text;

update public.licencies set fonctions = '{gymnaste}'
where fonctions is null or cardinality(fonctions) = 0;

create index if not exists licencies_fonctions_idx on public.licencies using gin (fonctions);


-- >>>>>>>>>> migration-creneaux.sql <<<<<<<<<<
-- ============================================================================
-- Migration : plusieurs entraînements par semaine, vacances scolaires,
--             noms de famille en majuscules
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- Prérequis : migration-presences.sql déjà exécuté.
--
-- 1. Noms de famille des adhérents mis en majuscules.
-- 2. « periodes_vacances » : les vacances scolaires de la saison (remplies
--    depuis l'application avec le calendrier officiel, modifiables).
-- 3. « groupe_creneaux » : les entraînements d'un groupe.
--      - type 'saison'   : jour et horaires hors vacances, au lieu fixe du groupe ;
--      - type 'vacances' : jour, horaires et lieu pendant les vacances
--                          (une période précise, ou toutes si vacance_id est vide).
--    Les jours et horaires déjà saisis sur les groupes sont repris comme
--    premier entraînement de la saison.
-- Lecture : membres du club. Modification : administrateur et entraîneur.
-- ============================================================================

-- 1) Noms de famille en majuscules
update public.licencies set nom = upper(nom) where nom is not null and nom <> upper(nom);

-- 2) Vacances scolaires
create table if not exists public.periodes_vacances (
  id          uuid primary key default gen_random_uuid(),
  club_id     uuid not null references public.clubs(id) on delete cascade,
  saison      text not null,
  nom         text not null,
  debut       date not null,   -- premier jour de vacances
  fin         date not null,   -- dernier jour de vacances (veille de la reprise)
  created_at  timestamptz not null default now(),
  check (fin >= debut)
);
create index if not exists periodes_vacances_club_idx on public.periodes_vacances (club_id, saison);

-- 3) Entraînements des groupes
create table if not exists public.groupe_creneaux (
  id           uuid primary key default gen_random_uuid(),
  club_id      uuid not null references public.clubs(id) on delete cascade,
  groupe_id    uuid not null references public.groupes_entrainement(id) on delete cascade,
  type         text not null default 'saison' check (type in ('saison', 'vacances')),
  vacance_id   uuid references public.periodes_vacances(id) on delete cascade,
  jour         smallint not null check (jour between 1 and 7),   -- 1 = lundi … 7 = dimanche
  heure_debut  time,
  heure_fin    time,
  lieu         text,      -- vacances : lieu du créneau (vide = lieu habituel du groupe)
  created_at   timestamptz not null default now()
);
create index if not exists groupe_creneaux_groupe_idx on public.groupe_creneaux (groupe_id);
create index if not exists groupe_creneaux_club_idx   on public.groupe_creneaux (club_id);

-- reprise de l'horaire unique déjà saisi sur chaque groupe
insert into public.groupe_creneaux (club_id, groupe_id, type, jour, heure_debut, heure_fin)
select g.club_id, g.id, 'saison', g.jour, g.heure_debut, g.heure_fin
from public.groupes_entrainement g
where g.jour is not null
  and not exists (select 1 from public.groupe_creneaux c where c.groupe_id = g.id);

-- 4) Sécurité
alter table public.periodes_vacances enable row level security;
alter table public.groupe_creneaux   enable row level security;

drop policy if exists periodes_vacances_lecture  on public.periodes_vacances;
drop policy if exists periodes_vacances_ecriture on public.periodes_vacances;
create policy periodes_vacances_lecture on public.periodes_vacances
  for select to authenticated
  using (public.role_dans_club(club_id) is not null);
create policy periodes_vacances_ecriture on public.periodes_vacances
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (public.role_dans_club(club_id) in ('admin', 'entraineur'));

drop policy if exists groupe_creneaux_lecture  on public.groupe_creneaux;
drop policy if exists groupe_creneaux_ecriture on public.groupe_creneaux;
create policy groupe_creneaux_lecture on public.groupe_creneaux
  for select to authenticated
  using (public.role_dans_club(club_id) is not null);
create policy groupe_creneaux_ecriture on public.groupe_creneaux
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select g.club_id from public.groupes_entrainement g where g.id = groupe_id)
    and (vacance_id is null or club_id = (select v.club_id from public.periodes_vacances v where v.id = vacance_id))
  );

revoke all on public.periodes_vacances from anon;
revoke all on public.groupe_creneaux   from anon;
grant select, insert, update, delete on public.periodes_vacances to authenticated;
grant select, insert, update, delete on public.groupe_creneaux   to authenticated;


-- >>>>>>>>>> migration-seances.sql <<<<<<<<<<
-- ============================================================================
-- Migration : séances ponctuelles et séances annulées
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- Prérequis : migration-creneaux.sql déjà exécuté.
--
-- 1. « groupe_creneaux » accepte un 3e type, 'ponctuel' : une séance à une date
--    précise (stage pendant les vacances, séance exceptionnelle…), colonne « date ».
--    Le lieu peut aussi être précisé pour les entraînements de la saison.
--    Colonne « libelle » : intitulé d'une séance ponctuelle (Stage, Fête du club…).
-- 2. « seances_annulees » : une séance prévue qui n'a pas lieu à une date donnée
--    (elle disparaît du planning et du pointage ce jour-là).
-- Lecture : membres du club. Modification : administrateur et entraîneur.
-- ============================================================================

-- 1) Séances ponctuelles
alter table public.groupe_creneaux add column if not exists date date;
alter table public.groupe_creneaux add column if not exists libelle text;

do $$
declare c record;
begin
  for c in
    select conname from pg_constraint
    where conrelid = 'public.groupe_creneaux'::regclass
      and contype = 'c'
      and pg_get_constraintdef(oid) like '%vacances%'
  loop
    execute format('alter table public.groupe_creneaux drop constraint %I', c.conname);
  end loop;
  alter table public.groupe_creneaux
    add constraint groupe_creneaux_type_check check (type in ('saison', 'vacances', 'ponctuel'));
  alter table public.groupe_creneaux drop constraint if exists groupe_creneaux_date_check;
  alter table public.groupe_creneaux
    add constraint groupe_creneaux_date_check check (type <> 'ponctuel' or date is not null);
end $$;

-- 2) Séances annulées
create table if not exists public.seances_annulees (
  id          uuid primary key default gen_random_uuid(),
  club_id     uuid not null references public.clubs(id) on delete cascade,
  groupe_id   uuid not null references public.groupes_entrainement(id) on delete cascade,
  creneau_id  uuid not null references public.groupe_creneaux(id) on delete cascade,
  date        date not null,
  created_at  timestamptz not null default now(),
  unique (creneau_id, date)
);
create index if not exists seances_annulees_club_idx on public.seances_annulees (club_id);

alter table public.seances_annulees enable row level security;

drop policy if exists seances_annulees_lecture  on public.seances_annulees;
drop policy if exists seances_annulees_ecriture on public.seances_annulees;
create policy seances_annulees_lecture on public.seances_annulees
  for select to authenticated
  using (public.role_dans_club(club_id) is not null);
create policy seances_annulees_ecriture on public.seances_annulees
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select g.club_id from public.groupes_entrainement g where g.id = groupe_id)
  );

revoke all on public.seances_annulees from anon;
grant select, insert, update, delete on public.seances_annulees to authenticated;


-- >>>>>>>>>> migration-entraineurs.sql <<<<<<<<<<
-- ============================================================================
-- Migration : entraîneurs des groupes d'entraînement
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- Prérequis : migration-presences.sql déjà exécuté.
--
-- « groupe_entraineurs » : un ou plusieurs adhérents encadrent chaque groupe.
-- Les entraîneurs ne sont pas des membres du groupe : ils n'apparaissent pas
-- dans le pointage des présences.
-- Lecture : membres du club. Modification : administrateur et entraîneur.
-- ============================================================================
create table if not exists public.groupe_entraineurs (
  groupe_id    uuid not null references public.groupes_entrainement(id) on delete cascade,
  licencie_id  uuid not null references public.licencies(id) on delete cascade,
  club_id      uuid not null references public.clubs(id) on delete cascade,
  created_at   timestamptz not null default now(),
  primary key (groupe_id, licencie_id)
);
create index if not exists groupe_entraineurs_club_idx on public.groupe_entraineurs (club_id);

alter table public.groupe_entraineurs enable row level security;

drop policy if exists groupe_entraineurs_lecture  on public.groupe_entraineurs;
drop policy if exists groupe_entraineurs_ecriture on public.groupe_entraineurs;
create policy groupe_entraineurs_lecture on public.groupe_entraineurs
  for select to authenticated
  using (public.role_dans_club(club_id) is not null);
create policy groupe_entraineurs_ecriture on public.groupe_entraineurs
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select g.club_id from public.groupes_entrainement g where g.id = groupe_id)
    and club_id = (select l.club_id from public.licencies l where l.id = licencie_id)
  );

revoke all on public.groupe_entraineurs from anon;
grant select, insert, update, delete on public.groupe_entraineurs to authenticated;


-- >>>>>>>>>> migration-rotations.sql <<<<<<<<<<
-- ============================================================================
-- Migration : rotations d'agrès
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- Prérequis : migration-presences.sql déjà exécuté.
--
-- « rotations_agres » : pour un groupe et une date d'entraînement, l'ordre des
-- agrès et le temps passé sur chacun, par exemple
--   [{"a":"saut","m":20},{"a":"barres","m":30},{"a":"poutre","m":30},{"a":"sol","m":40}]
-- Lecture : membres du club. Modification : administrateur et entraîneur.
-- ============================================================================
create table if not exists public.rotations_agres (
  id          uuid primary key default gen_random_uuid(),
  club_id     uuid not null references public.clubs(id) on delete cascade,
  groupe_id   uuid not null references public.groupes_entrainement(id) on delete cascade,
  date        date not null,
  agres       jsonb not null default '[]'::jsonb,
  updated_at  timestamptz not null default now(),
  unique (groupe_id, date)
);
create index if not exists rotations_agres_club_idx on public.rotations_agres (club_id, date);

alter table public.rotations_agres enable row level security;

drop policy if exists rotations_agres_lecture  on public.rotations_agres;
drop policy if exists rotations_agres_ecriture on public.rotations_agres;
create policy rotations_agres_lecture on public.rotations_agres
  for select to authenticated
  using (public.role_dans_club(club_id) is not null);
create policy rotations_agres_ecriture on public.rotations_agres
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select g.club_id from public.groupes_entrainement g where g.id = groupe_id)
  );

revoke all on public.rotations_agres from anon;
grant select, insert, update, delete on public.rotations_agres to authenticated;


-- >>>>>>>>>> migration-lieux.sql <<<<<<<<<<
-- ============================================================================
-- Migration : lieu modifié pour une seule séance
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- Prérequis : migration-creneaux.sql déjà exécuté.
--
-- « seances_exceptions » : pour un entraînement (créneau) et une date, un lieu
-- différent du lieu habituel (ex. séance à Saint-Quentin au lieu de Chauny).
-- Lecture : membres du club. Modification : administrateur et entraîneur.
-- ============================================================================
create table if not exists public.seances_exceptions (
  id          uuid primary key default gen_random_uuid(),
  club_id     uuid not null references public.clubs(id) on delete cascade,
  groupe_id   uuid not null references public.groupes_entrainement(id) on delete cascade,
  creneau_id  uuid not null references public.groupe_creneaux(id) on delete cascade,
  date        date not null,
  lieu        text not null,
  created_at  timestamptz not null default now(),
  unique (creneau_id, date)
);
create index if not exists seances_exceptions_club_idx on public.seances_exceptions (club_id);

alter table public.seances_exceptions enable row level security;

drop policy if exists seances_exceptions_lecture  on public.seances_exceptions;
drop policy if exists seances_exceptions_ecriture on public.seances_exceptions;
create policy seances_exceptions_lecture on public.seances_exceptions
  for select to authenticated
  using (public.role_dans_club(club_id) is not null);
create policy seances_exceptions_ecriture on public.seances_exceptions
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select g.club_id from public.groupes_entrainement g where g.id = groupe_id)
  );

revoke all on public.seances_exceptions from anon;
grant select, insert, update, delete on public.seances_exceptions to authenticated;

-- >>>>>>>>>> migration-parametres.sql <<<<<<<<<<
-- ============================================================================
-- Migration : paramètres du club (page « Paramètres »)
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- Prérequis : migration-licences.sql et migration-inscriptions.sql déjà exécutés.
--
-- « parametres_club » : une ligne par liste modifiable (lieux, rôles, agrès,
-- pièces du dossier, modes de règlement, modèles de messages, réglages…).
-- La valeur est du JSON ; sans ligne, l'application garde ses listes par défaut.
-- Lecture : membres du club. Modification : administrateur seulement.
--
-- Les pièces du dossier et les modes de règlement ajoutés depuis la page
-- Paramètres ont un code libre : la liste fermée des valeurs autorisées est
-- remplacée par un contrôle de format (lettres minuscules, chiffres, « _ »).
-- Aucune donnée existante n'est modifiée.
-- ============================================================================
create table if not exists public.parametres_club (
  club_id     uuid not null references public.clubs(id) on delete cascade,
  cle         text not null check (cle ~ '^[a-z0-9_]{1,40}$'),
  valeur      jsonb not null,
  updated_at  timestamptz not null default now(),
  primary key (club_id, cle)
);

alter table public.parametres_club enable row level security;

drop policy if exists parametres_club_lecture  on public.parametres_club;
drop policy if exists parametres_club_ecriture on public.parametres_club;
create policy parametres_club_lecture on public.parametres_club
  for select to authenticated
  using (public.role_dans_club(club_id) is not null);
create policy parametres_club_ecriture on public.parametres_club
  for all to authenticated
  using (public.role_dans_club(club_id) = 'admin')
  with check (public.role_dans_club(club_id) = 'admin');

revoke all on public.parametres_club from anon;
grant select, insert, update, delete on public.parametres_club to authenticated;

-- Pièces du dossier : code libre au lieu d'une liste fermée ---------------------
do $$
declare c record;
begin
  for c in
    select conname from pg_constraint
    where conrelid = 'public.documents_licencie'::regclass and contype = 'c'
      and (conname = 'documents_licencie_type_check' or pg_get_constraintdef(oid) like '%certificat_medical%')
  loop
    execute format('alter table public.documents_licencie drop constraint %I', c.conname);
  end loop;
  alter table public.documents_licencie
    add constraint documents_licencie_type_check check (type ~ '^[a-z0-9_]{1,40}$');
end $$;

-- Modes de règlement : code libre au lieu d'une liste fermée -------------------
do $$
declare c record;
begin
  if to_regclass('public.paiements_licencie') is null then return; end if;
  for c in
    select conname from pg_constraint
    where conrelid = 'public.paiements_licencie'::regclass and contype = 'c'
      and (conname = 'paiements_licencie_mode_check' or pg_get_constraintdef(oid) like '%cheques_vacances%')
  loop
    execute format('alter table public.paiements_licencie drop constraint %I', c.conname);
  end loop;
  alter table public.paiements_licencie
    add constraint paiements_licencie_mode_check check (mode ~ '^[a-z0-9_]{1,40}$');
end $$;


-- >>>>>>>>>> migration-ufolep.sql <<<<<<<<<<
-- ============================================================================
-- Migration : compétition UFOLEP (GAF, programme technique 2026-2030)
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- Prérequis : migration-licences.sql déjà exécuté (fonction role_dans_club).
--
-- Tables séparées de la compétition FFG (equipes, mouvements), qui ne change pas :
--   « ufolep_equipes »      : équipes UFOLEP d'une saison, avec leur évolution (A1 à C3) ;
--   « ufolep_engagements »  : une gymnaste engagée pour la saison, avec son équipe
--                             éventuelle, son engagement en individuel et son évolution ;
--   « ufolep_mouvements »   : un enchaînement par gymnaste, saison et agrès (JSON).
-- Lecture : membres du club. Modification : administrateur et entraîneur.
-- ============================================================================
create table if not exists public.ufolep_equipes (
  id          uuid primary key default gen_random_uuid(),
  club_id     uuid not null references public.clubs(id) on delete cascade,
  saison      text not null,
  nom         text not null,
  evolution   text not null default 'A1' check (evolution in ('A1','A2','B1','B2','B3','C1','C2','C3')),
  created_at  timestamptz not null default now()
);
create index if not exists ufolep_equipes_club_idx on public.ufolep_equipes (club_id, saison);

create table if not exists public.ufolep_engagements (
  club_id      uuid not null references public.clubs(id) on delete cascade,
  licencie_id  uuid not null references public.licencies(id) on delete cascade,
  saison       text not null,
  equipe_id    uuid references public.ufolep_equipes(id) on delete set null,
  individuel   boolean not null default false,
  evolution    text check (evolution is null or evolution in ('A1','A2','B1','B2','B3','C1','C2','C3')),
  updated_at   timestamptz not null default now(),
  primary key (licencie_id, saison)
);
create index if not exists ufolep_engagements_club_idx on public.ufolep_engagements (club_id, saison);

create table if not exists public.ufolep_mouvements (
  club_id      uuid not null references public.clubs(id) on delete cascade,
  licencie_id  uuid not null references public.licencies(id) on delete cascade,
  saison       text not null,
  agres        text not null check (agres in ('barres','poutre','sol','saut')),
  data         jsonb not null default '{}'::jsonb,
  updated_at   timestamptz not null default now(),
  primary key (licencie_id, saison, agres)
);
create index if not exists ufolep_mouvements_club_idx on public.ufolep_mouvements (club_id, saison);

alter table public.ufolep_equipes     enable row level security;
alter table public.ufolep_engagements enable row level security;
alter table public.ufolep_mouvements  enable row level security;

drop policy if exists ufolep_equipes_lecture      on public.ufolep_equipes;
drop policy if exists ufolep_equipes_ecriture     on public.ufolep_equipes;
drop policy if exists ufolep_engagements_lecture  on public.ufolep_engagements;
drop policy if exists ufolep_engagements_ecriture on public.ufolep_engagements;
drop policy if exists ufolep_mouvements_lecture   on public.ufolep_mouvements;
drop policy if exists ufolep_mouvements_ecriture  on public.ufolep_mouvements;

create policy ufolep_equipes_lecture on public.ufolep_equipes
  for select to authenticated using (public.role_dans_club(club_id) is not null);
create policy ufolep_equipes_ecriture on public.ufolep_equipes
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (public.role_dans_club(club_id) in ('admin', 'entraineur'));

create policy ufolep_engagements_lecture on public.ufolep_engagements
  for select to authenticated using (public.role_dans_club(club_id) is not null);
create policy ufolep_engagements_ecriture on public.ufolep_engagements
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select l.club_id from public.licencies l where l.id = licencie_id)
    and (equipe_id is null or club_id = (select e.club_id from public.ufolep_equipes e where e.id = equipe_id))
  );

create policy ufolep_mouvements_lecture on public.ufolep_mouvements
  for select to authenticated using (public.role_dans_club(club_id) is not null);
create policy ufolep_mouvements_ecriture on public.ufolep_mouvements
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select l.club_id from public.licencies l where l.id = licencie_id)
  );

revoke all on public.ufolep_equipes, public.ufolep_engagements, public.ufolep_mouvements from anon;
grant select, insert, update, delete on public.ufolep_equipes, public.ufolep_engagements, public.ufolep_mouvements to authenticated;


-- >>>>>>>>>> migration-competitions.sql <<<<<<<<<<
-- ============================================================================
-- Migration : résultats des compétitions (FFG et UFOLEP)
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- Prérequis : migration-licences.sql déjà exécuté (fonction role_dans_club).
--
--   « competitions »             : une compétition d'une saison (fédération, nom, date, lieu, niveau) ;
--   « competition_resultats »    : les notes d'une gymnaste (D / E / pénalités par agrès), son total,
--                                  sa catégorie et son classement (rang sur nombre de classées) ;
--   « competition_equipes »      : le total et le classement d'une équipe du club.
-- Lecture : membres du club. Modification : administrateur et entraîneur.
-- ============================================================================
create table if not exists public.competitions (
  id          uuid primary key default gen_random_uuid(),
  club_id     uuid not null references public.clubs(id) on delete cascade,
  saison      text not null,
  federation  text not null check (federation in ('FFG','UFOLEP')),
  nom         text not null,
  date_comp   date,
  lieu        text,
  niveau      text,
  created_at  timestamptz not null default now()
);
create index if not exists competitions_club_idx on public.competitions (club_id, saison, federation);

create table if not exists public.competition_resultats (
  competition_id uuid not null references public.competitions(id) on delete cascade,
  licencie_id    uuid not null references public.licencies(id) on delete cascade,
  club_id        uuid not null references public.clubs(id) on delete cascade,
  categorie      text,
  equipe         text,
  notes          jsonb not null default '{}'::jsonb,
  total          numeric(6,3),
  rang           integer check (rang is null or rang > 0),
  nb_classes     integer check (nb_classes is null or nb_classes > 0),
  updated_at     timestamptz not null default now(),
  primary key (competition_id, licencie_id)
);
create index if not exists competition_resultats_gym_idx on public.competition_resultats (licencie_id);

create table if not exists public.competition_equipes (
  competition_id uuid not null references public.competitions(id) on delete cascade,
  club_id        uuid not null references public.clubs(id) on delete cascade,
  equipe_ref     text not null,
  nom            text not null,
  categorie      text,
  total          numeric(7,3),
  rang           integer check (rang is null or rang > 0),
  nb_classes     integer check (nb_classes is null or nb_classes > 0),
  updated_at     timestamptz not null default now(),
  primary key (competition_id, equipe_ref)
);

alter table public.competitions          enable row level security;
alter table public.competition_resultats enable row level security;
alter table public.competition_equipes   enable row level security;

drop policy if exists competitions_lecture   on public.competitions;
drop policy if exists competitions_ecriture  on public.competitions;
drop policy if exists comp_resultats_lecture  on public.competition_resultats;
drop policy if exists comp_resultats_ecriture on public.competition_resultats;
drop policy if exists comp_equipes_lecture    on public.competition_equipes;
drop policy if exists comp_equipes_ecriture   on public.competition_equipes;

create policy competitions_lecture on public.competitions
  for select to authenticated using (public.role_dans_club(club_id) is not null);
create policy competitions_ecriture on public.competitions
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (public.role_dans_club(club_id) in ('admin', 'entraineur'));

create policy comp_resultats_lecture on public.competition_resultats
  for select to authenticated using (public.role_dans_club(club_id) is not null);
create policy comp_resultats_ecriture on public.competition_resultats
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select c.club_id from public.competitions c where c.id = competition_id)
    and club_id = (select l.club_id from public.licencies l where l.id = licencie_id)
  );

create policy comp_equipes_lecture on public.competition_equipes
  for select to authenticated using (public.role_dans_club(club_id) is not null);
create policy comp_equipes_ecriture on public.competition_equipes
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select c.club_id from public.competitions c where c.id = competition_id)
  );

revoke all on public.competitions, public.competition_resultats, public.competition_equipes from anon;
grant select, insert, update, delete on public.competitions, public.competition_resultats, public.competition_equipes to authenticated;

-- ===== migration-formule.sql =====
-- Résultats de compétitions : formule individuelle ou par équipe (FFG)
-- + catégorie équipe Fédéral A 10-15 ans (règlement technique FFGym 2026-2027).
-- Relançable sans risque. Aucune donnée supprimée.

alter table public.competitions add column if not exists formule text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'competitions_formule_check') then
    alter table public.competitions add constraint competitions_formule_check check (formule is null or formule in ('indiv','equipe'));
  end if;
end $$;

-- 10-15 ans ajouté ; 12-15 ans (saison 2025-2026) reste accepté pour les anciennes équipes
do $$ begin
  if to_regclass('public.equipes') is not null then
    alter table public.equipes drop constraint if exists equipes_categorie_check;
    alter table public.equipes add constraint equipes_categorie_check check (categorie is null or categorie in ('10+','14+','10-15','12-15','10-13','10-11'));
  end if;
end $$;

-- ===== migration-qualif.sql =====
-- Résultats de compétitions : qualification pour l'étape suivante (bouton « Q »)
-- Relançable sans risque. Aucune donnée supprimée.
alter table public.competition_resultats add column if not exists qualifie boolean not null default false;
alter table public.competition_equipes  add column if not exists qualifie boolean not null default false;

-- ===== migration-covoiturage.sql =====
-- ============================================================================
-- Migration : covoiturage des entraînements (suivi tenu par les entraîneurs)
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- Prérequis : migration-presences.sql déjà exécuté.
--
-- Les entraîneurs font un sondage (WhatsApp), puis saisissent eux-mêmes :
--   - les gyms qui viennent ou non à chaque déplacement ;
--   - les conducteurs disponibles à l'aller et au retour (parents, gyms qui ont
--     le permis, entraîneurs), chacun avec son nombre de places ;
--   - la répartition des gyms dans les voitures.
-- L'application en tire le suivi (qui a conduit, combien de fois, écart entre
-- deux covoiturages, alertes) et le message d'annonce des départs.
--
-- Tables :
--   cv_acces       : comptes autorisés à voir et gérer le covoiturage ;
--   cv_config      : groupes fusionnés, lieux de départ (et celui de chaque gym), seuils d'alerte ;
--   cv_conducteurs : conducteurs, places, enfants ou gym liée ;
--   cv_sorties     : déplacements (date, lieu, horaires, départ commun) ;
--   cv_reponses    : oui / non par gym, et sa voiture à l'aller et au retour ;
--   cv_dispos      : conducteurs disponibles pour un déplacement.
--
-- Accès : UNIQUEMENT les comptes inscrits dans cv_acces (quel que soit leur rôle).
-- Les autres membres du club, même administrateurs, ne voient rien.
-- Pour autoriser un compte (à faire ici, dans le SQL Editor) :
--   insert into public.cv_acces (club_id, user_id)
--   select m.club_id, m.user_id from public.membres_club m
--   join auth.users u on u.id = m.user_id where u.email = 'adresse@exemple.fr'
--   on conflict do nothing;
--
-- Cette version remplace l'essai précédent (lien pour les parents) : ses tables
-- covoit_* et ses fonctions accessibles sans compte sont supprimées.
-- ============================================================================

-- 0) Retrait de l'ancienne version (page des parents) ----------------------------
drop function if exists public.covoit_public_voir(text);
drop function if exists public.covoit_public_repondre(text, uuid, text, boolean, boolean, text);
drop function if exists public.covoit_public_voiture(text, uuid, text, text, text, int, text, text, text, text);
drop function if exists public.covoit_public_voiture_suppr(text, uuid, text);
drop function if exists public.covoit_public_place(text, uuid, uuid, boolean, boolean);
drop function if exists public.covoit_sortie_du_lien(text, boolean);
drop table if exists public.covoit_passagers;
drop table if exists public.covoit_voitures;
drop table if exists public.covoit_reponses;
drop table if exists public.covoit_sorties;
drop function if exists public.covoit_passager_verif();
drop function if exists public.covoit_voiture_verif();

-- 1) Tables --------------------------------------------------------------------
create table if not exists public.cv_acces (
  club_id    uuid not null references public.clubs(id) on delete cascade,
  user_id    uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (club_id, user_id)
);

create table if not exists public.cv_config (
  club_id     uuid primary key references public.clubs(id) on delete cascade,
  groupes     uuid[] not null default '{}',          -- groupes fusionnés pour le covoiturage
  rdv_lieu    text check (rdv_lieu is null or char_length(rdv_lieu) <= 120),  -- lieu de départ habituel
  seuil_sans  smallint not null default 3 check (seuil_sans between 1 and 20),   -- alerte : déplacements sans conduire
  seuil_jours smallint not null default 14 check (seuil_jours between 1 and 120), -- alerte : jours entre deux covoiturages
  lieux       text[] not null default '{}',              -- lieux de départ possibles
  depart_gyms jsonb not null default '{}'::jsonb,        -- lieu de départ de chaque gym { id : lieu }
  updated_at  timestamptz not null default now()
);
alter table public.cv_config add column if not exists lieux text[] not null default '{}';
alter table public.cv_config add column if not exists depart_gyms jsonb not null default '{}'::jsonb;
alter table public.cv_config add column if not exists exclus uuid[] not null default '{}';   -- gyms hors covoiturage
alter table public.cv_config add column if not exists exclus_lieux jsonb not null default '{}'::jsonb;  -- { id gym : [lieux d'entraînement sans covoiturage] }
alter table public.cv_config drop constraint if exists cv_config_exclus_lieux_obj;
alter table public.cv_config add constraint cv_config_exclus_lieux_obj check (jsonb_typeof(exclus_lieux) = 'object');

create table if not exists public.cv_conducteurs (
  id          uuid primary key default gen_random_uuid(),
  club_id     uuid not null references public.clubs(id) on delete cascade,
  nom         text not null check (char_length(nom) between 1 and 60),
  type        text not null default 'parent' check (type in ('parent', 'gym', 'entraineur')),
  places      smallint not null default 3 check (places between 1 and 8),   -- gyms transportées, conducteur non compté
  licencie_id uuid references public.licencies(id) on delete set null,      -- la gym qui conduit (type gym)
  enfants     uuid[] not null default '{}',                                 -- ses enfants (type parent)
  telephone   text check (telephone is null or char_length(telephone) <= 30),
  depart_lieu text check (depart_lieu is null or char_length(depart_lieu) <= 120),
  actif       boolean not null default true,
  auto        boolean not null default false,    -- part d'office : disponible à chaque nouveau déplacement
  created_at  timestamptz not null default now()
);
alter table public.cv_conducteurs add column if not exists auto boolean not null default false;
create index if not exists cv_conducteurs_club_idx on public.cv_conducteurs (club_id);

create table if not exists public.cv_sorties (
  id          uuid primary key default gen_random_uuid(),
  club_id     uuid not null references public.clubs(id) on delete cascade,
  date        date not null,
  lieu        text check (lieu is null or char_length(lieu) <= 120),
  heure_debut time,
  heure_fin   time,
  titre       text check (titre is null or char_length(titre) <= 80),
  rdv_lieu    text check (rdv_lieu is null or char_length(rdv_lieu) <= 120),  -- départ commun à l'aller
  rdv_heure   time,
  note        text check (note is null or char_length(note) <= 500),
  created_at  timestamptz not null default now()
);
create index if not exists cv_sorties_club_idx on public.cv_sorties (club_id, date);

create table if not exists public.cv_reponses (
  sortie_id   uuid not null references public.cv_sorties(id) on delete cascade,
  licencie_id uuid not null references public.licencies(id) on delete cascade,
  club_id     uuid not null references public.clubs(id) on delete cascade,
  statut      text not null check (statut in ('oui', 'non')),
  aller_cond  uuid references public.cv_conducteurs(id) on delete set null,   -- voiture à l'aller
  retour_cond uuid references public.cv_conducteurs(id) on delete set null,   -- voiture au retour
  updated_at  timestamptz not null default now(),
  primary key (sortie_id, licencie_id)
);
create index if not exists cv_reponses_club_idx on public.cv_reponses (club_id);
create index if not exists cv_reponses_aller_idx on public.cv_reponses (aller_cond);
create index if not exists cv_reponses_retour_idx on public.cv_reponses (retour_cond);

create table if not exists public.cv_dispos (
  sortie_id     uuid not null references public.cv_sorties(id) on delete cascade,
  conducteur_id uuid not null references public.cv_conducteurs(id) on delete cascade,
  club_id       uuid not null references public.clubs(id) on delete cascade,
  aller         boolean not null default false,
  retour        boolean not null default false,
  places        smallint check (places is null or places between 1 and 8),    -- si différent ce jour-là
  rdv_lieu      text check (rdv_lieu is null or char_length(rdv_lieu) <= 120), -- départ propre à cette voiture
  rdv_heure     time,
  retenu        boolean not null default true,                 -- décoché : disponible mais pas pris
  primary key (sortie_id, conducteur_id),
  check (aller or retour)
);
alter table public.cv_dispos add column if not exists retenu boolean not null default true;
create index if not exists cv_dispos_club_idx on public.cv_dispos (club_id);
create index if not exists cv_dispos_cond_idx on public.cv_dispos (conducteur_id);

-- 2) Qui a accès ? ---------------------------------------------------------------
create or replace function public.cv_ok(c uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.cv_acces a where a.club_id = c and a.user_id = auth.uid())
     and public.role_dans_club(c) is not null
$$;
revoke all on function public.cv_ok(uuid) from public, anon;
grant execute on function public.cv_ok(uuid) to authenticated;

-- 3) Règles d'accès --------------------------------------------------------------
alter table public.cv_acces       enable row level security;
alter table public.cv_config      enable row level security;
alter table public.cv_conducteurs enable row level security;
alter table public.cv_sorties     enable row level security;
alter table public.cv_reponses    enable row level security;
alter table public.cv_dispos      enable row level security;

drop policy if exists cv_acces_moi on public.cv_acces;
create policy cv_acces_moi on public.cv_acces
  for select to authenticated using (user_id = (select auth.uid()));

drop policy if exists cv_config_tout on public.cv_config;
create policy cv_config_tout on public.cv_config
  for all to authenticated using (public.cv_ok(club_id)) with check (public.cv_ok(club_id));

drop policy if exists cv_conducteurs_tout on public.cv_conducteurs;
create policy cv_conducteurs_tout on public.cv_conducteurs
  for all to authenticated using (public.cv_ok(club_id)) with check (public.cv_ok(club_id));

drop policy if exists cv_sorties_tout on public.cv_sorties;
create policy cv_sorties_tout on public.cv_sorties
  for all to authenticated using (public.cv_ok(club_id)) with check (public.cv_ok(club_id));

drop policy if exists cv_reponses_tout on public.cv_reponses;
create policy cv_reponses_tout on public.cv_reponses
  for all to authenticated using (public.cv_ok(club_id))
  with check (public.cv_ok(club_id)
    and club_id = (select s.club_id from public.cv_sorties s where s.id = sortie_id)
    and club_id = (select l.club_id from public.licencies l where l.id = licencie_id));

drop policy if exists cv_dispos_tout on public.cv_dispos;
create policy cv_dispos_tout on public.cv_dispos
  for all to authenticated using (public.cv_ok(club_id))
  with check (public.cv_ok(club_id)
    and club_id = (select s.club_id from public.cv_sorties s where s.id = sortie_id)
    and club_id = (select c.club_id from public.cv_conducteurs c where c.id = conducteur_id));

revoke all on public.cv_acces, public.cv_config, public.cv_conducteurs, public.cv_sorties, public.cv_reponses, public.cv_dispos from anon;
revoke all on public.cv_acces, public.cv_config, public.cv_conducteurs, public.cv_sorties, public.cv_reponses, public.cv_dispos from authenticated;
grant select on public.cv_acces to authenticated;
grant select, insert, update, delete
  on public.cv_config, public.cv_conducteurs, public.cv_sorties, public.cv_reponses, public.cv_dispos to authenticated;

-- ===== migration-fichiers.sql =====
-- Fichiers des adhérents (certificats médicaux, autorisations, fiches d'inscription…)
--   • espace de stockage PRIVÉ « documents-adherents » (10 Mo max par fichier, PDF et photos)
--   • table « fichiers_licencie » : la liste des fichiers de chaque adhérent
--   • accès réservé aux administrateurs et aux entraîneurs du club (comme documents_licencie)
-- Chemin d'un fichier : <club_id>/<licencie_id>/<type>/<horodatage>-<nom>
-- Relançable sans risque. Aucune donnée supprimée.

create table if not exists public.fichiers_licencie (
  id          uuid primary key default gen_random_uuid(),
  club_id     uuid not null references public.clubs(id)     on delete cascade,
  licencie_id uuid not null references public.licencies(id) on delete cascade,
  type        text not null check (type ~ '^[a-z0-9_]{1,40}$'),
  nom         text not null check (char_length(nom) between 1 and 200),
  chemin      text not null unique,
  taille      bigint not null default 0 check (taille >= 0),
  mime        text,
  created_at  timestamptz not null default now(),
  created_by  uuid default auth.uid()
);
create index if not exists fichiers_club_idx     on public.fichiers_licencie (club_id);
create index if not exists fichiers_licencie_idx on public.fichiers_licencie (licencie_id);

alter table public.fichiers_licencie enable row level security;
drop policy if exists fichiers_acces on public.fichiers_licencie;
create policy fichiers_acces on public.fichiers_licencie
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select l.club_id from public.licencies l where l.id = licencie_id)
    and chemin like club_id::text || '/' || licencie_id::text || '/%'
  );
revoke all on public.fichiers_licencie from anon;
grant select, insert, update, delete on public.fichiers_licencie to authenticated;

-- droit sur un chemin de fichier : admin ou entraîneur du club, et l'adhérent appartient bien au club
create or replace function public.fichier_droit(p text)
returns boolean language sql stable security definer set search_path = public as $$
  select case
    when split_part(p, '/', 1) ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     and split_part(p, '/', 2) ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    then coalesce(public.role_dans_club(split_part(p, '/', 1)::uuid) in ('admin', 'entraineur'), false)
     and exists (select 1 from public.licencies l
                 where l.id = split_part(p, '/', 2)::uuid and l.club_id = split_part(p, '/', 1)::uuid)
    else false end
$$;
revoke all on function public.fichier_droit(text) from public, anon;
grant execute on function public.fichier_droit(text) to authenticated;

-- espace de stockage privé
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('documents-adherents', 'documents-adherents', false, 10485760,
        array['application/pdf', 'image/jpeg', 'image/png', 'image/webp', 'image/heic', 'image/heif'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
                               allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists docs_adh_lecture     on storage.objects;
drop policy if exists docs_adh_ajout       on storage.objects;
drop policy if exists docs_adh_modif       on storage.objects;
drop policy if exists docs_adh_suppression on storage.objects;
create policy docs_adh_lecture on storage.objects for select to authenticated
  using (bucket_id = 'documents-adherents' and public.fichier_droit(name));
create policy docs_adh_ajout on storage.objects for insert to authenticated
  with check (bucket_id = 'documents-adherents' and public.fichier_droit(name));
create policy docs_adh_modif on storage.objects for update to authenticated
  using (bucket_id = 'documents-adherents' and public.fichier_droit(name))
  with check (bucket_id = 'documents-adherents' and public.fichier_droit(name));
create policy docs_adh_suppression on storage.objects for delete to authenticated
  using (bucket_id = 'documents-adherents' and public.fichier_droit(name));

-- ===== migration-musiques.sql =====
-- Musiques des gymnastes (musique de sol)
--   • espace de stockage PRIVÉ « musiques » (15 Mo max par fichier, formats audio)
--   • table « musiques_licencie » : versions de chaque gym, dont une « principale »
--   • écoute : tous les membres connectés du club ; ajout / suppression : administrateurs et entraîneurs
-- Chemin d'un fichier : <club_id>/<licencie_id>/<horodatage>-<nom>
-- Relançable sans risque. Aucune donnée supprimée.

create table if not exists public.musiques_licencie (
  id          uuid primary key default gen_random_uuid(),
  club_id     uuid not null references public.clubs(id)     on delete cascade,
  licencie_id uuid not null references public.licencies(id) on delete cascade,
  agres       text not null default 'sol' check (agres ~ '^[a-z_]{1,20}$'),
  nom         text not null check (char_length(nom) between 1 and 200),
  version     text check (version is null or char_length(version) <= 120),
  chemin      text not null unique,
  taille      bigint not null default 0 check (taille >= 0),
  mime        text,
  duree       numeric(6,1) check (duree is null or duree >= 0),
  principale  boolean not null default false,
  created_at  timestamptz not null default now(),
  created_by  uuid default auth.uid()
);
create index if not exists musiques_club_idx     on public.musiques_licencie (club_id);
create index if not exists musiques_licencie_idx on public.musiques_licencie (licencie_id);

alter table public.musiques_licencie enable row level security;
drop policy if exists musiques_lecture  on public.musiques_licencie;
drop policy if exists musiques_ecriture on public.musiques_licencie;
create policy musiques_lecture on public.musiques_licencie
  for select to authenticated using (public.role_dans_club(club_id) is not null);
create policy musiques_ecriture on public.musiques_licencie
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select l.club_id from public.licencies l where l.id = licencie_id)
    and chemin like club_id::text || '/' || licencie_id::text || '/%'
  );
revoke all on public.musiques_licencie from anon;
grant select, insert, update, delete on public.musiques_licencie to authenticated;

-- droit sur un chemin : membre du club (écoute) ou admin / entraîneur (écriture), adhérent du club
create or replace function public.musique_droit(p text, ecriture boolean)
returns boolean language sql stable security definer set search_path = public as $$
  select case
    when split_part(p, '/', 1) ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     and split_part(p, '/', 2) ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    then coalesce(case when ecriture
                       then public.role_dans_club(split_part(p, '/', 1)::uuid) in ('admin', 'entraineur')
                       else public.role_dans_club(split_part(p, '/', 1)::uuid) is not null end, false)
     and exists (select 1 from public.licencies l
                 where l.id = split_part(p, '/', 2)::uuid and l.club_id = split_part(p, '/', 1)::uuid)
    else false end
$$;
revoke all on function public.musique_droit(text, boolean) from public, anon;
grant execute on function public.musique_droit(text, boolean) to authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('musiques', 'musiques', false, 15728640,
        array['audio/mpeg', 'audio/mp3', 'audio/mp4', 'audio/x-m4a', 'audio/aac', 'audio/wav', 'audio/x-wav', 'audio/ogg', 'audio/webm', 'video/mp4', 'video/mpeg'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
                               allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists musiques_obj_lecture     on storage.objects;
drop policy if exists musiques_obj_ajout       on storage.objects;
drop policy if exists musiques_obj_modif       on storage.objects;
drop policy if exists musiques_obj_suppression on storage.objects;
create policy musiques_obj_lecture on storage.objects for select to authenticated
  using (bucket_id = 'musiques' and public.musique_droit(name, false));
create policy musiques_obj_ajout on storage.objects for insert to authenticated
  with check (bucket_id = 'musiques' and public.musique_droit(name, true));
create policy musiques_obj_modif on storage.objects for update to authenticated
  using (bucket_id = 'musiques' and public.musique_droit(name, true))
  with check (bucket_id = 'musiques' and public.musique_droit(name, true));
create policy musiques_obj_suppression on storage.objects for delete to authenticated
  using (bucket_id = 'musiques' and public.musique_droit(name, true));

-- fédération de la musique (durées différentes en FFG et en UFOLEP) ; « FFG+UFOLEP » = même musique pour les deux
alter table public.musiques_licencie add column if not exists federation text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'musiques_federation_check') then
    alter table public.musiques_licencie add constraint musiques_federation_check
      check (federation is null or federation in ('FFG', 'UFOLEP', 'FFG+UFOLEP'));
  end if;
end $$;

-- déclaration des musiques aux fédérations : titre original, compositeur, interprète
alter table public.musiques_licencie add column if not exists titre       text check (titre is null or char_length(titre) <= 200);
alter table public.musiques_licencie add column if not exists compositeur text check (compositeur is null or char_length(compositeur) <= 200);
alter table public.musiques_licencie add column if not exists interprete  text check (interprete is null or char_length(interprete) <= 200);
alter table public.musiques_licencie add column if not exists infos_source text check (infos_source is null or infos_source in ('fichier', 'nom', 'manuel'));

-- >>>>>>>>>> migration-dates-competitions.sql <<<<<<<<<<
-- Compétitions dont le jour n'est pas encore connu (« 12 ou 13 déc. ») : date_comp = le samedi,
-- date_incertaine = vrai → l'application affiche « samedi ou dimanche ». Script réexécutable.
alter table public.competitions add column if not exists date_incertaine boolean not null default false;


-- >>>>>>>>>> migration-documents-competitions.sql <<<<<<<<<<
-- ============================================================================
-- Migration : documents d'une compétition (organigramme, convocation, plan d'accès…)
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- Prérequis : migration-competitions.sql déjà exécuté.
--
-- « competition_documents » : un fichier PDF ou une photo (5 Mo maximum) rattaché à une
-- compétition. Le contenu est gardé dans la table (base64) : documents légers, pas d'espace
-- de stockage à gérer.
-- Lecture : membres du club. Ajout et suppression : administrateur et entraîneur.
-- ============================================================================
create table if not exists public.competition_documents (
  id             uuid primary key default gen_random_uuid(),
  competition_id uuid not null references public.competitions(id) on delete cascade,
  club_id        uuid not null references public.clubs(id) on delete cascade,
  nom            text not null check (char_length(nom) between 1 and 200),
  mime           text not null check (mime in ('application/pdf','image/jpeg','image/png','image/webp')),
  taille         integer not null check (taille between 1 and 5242880),
  contenu_b64    text not null check (char_length(contenu_b64) <= 7000000),
  created_at     timestamptz not null default now(),
  created_by     uuid default auth.uid()
);
create index if not exists competition_documents_comp_idx on public.competition_documents (competition_id);

alter table public.competition_documents enable row level security;
drop policy if exists comp_docs_lecture  on public.competition_documents;
drop policy if exists comp_docs_ecriture on public.competition_documents;
create policy comp_docs_lecture on public.competition_documents
  for select to authenticated using (public.role_dans_club(club_id) is not null);
create policy comp_docs_ecriture on public.competition_documents
  for all to authenticated
  using (public.role_dans_club(club_id) in ('admin', 'entraineur'))
  with check (
    public.role_dans_club(club_id) in ('admin', 'entraineur')
    and club_id = (select c.club_id from public.competitions c where c.id = competition_id)
  );

revoke all on public.competition_documents from anon;
grant select, insert, update, delete on public.competition_documents to authenticated;

-- >>>>>>>>>> migration-passages.sql <<<<<<<<<<
-- ============================================================================
-- Migration : ordre de passage d'une gym à une compétition (repris de l'organigramme).
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- passage = { "sub": 1, "debut": "10:00", "fin": "12:00", "presence": "09:15",
--             "agres": "sol", "ordre": 1, "palmares": "12:00" }
-- ============================================================================
alter table public.competition_resultats add column if not exists passage jsonb not null default '{}'::jsonb;
alter table public.competition_resultats drop constraint if exists competition_resultats_passage_obj;
alter table public.competition_resultats add constraint competition_resultats_passage_obj check (jsonb_typeof(passage) = 'object');

-- >>>>>>>>>> migration-categorie-12-15.sql <<<<<<<<<<
-- ============================================================================
-- Équipes Fédéral A : la catégorie « 10-15 ans » n'existe pas, c'est « 12-15 ans ».
-- À exécuter UNE fois dans Supabase > SQL Editor (peut être relancé sans risque).
-- ============================================================================
update public.equipes set categorie = '12-15' where categorie = '10-15';
alter table public.equipes drop constraint if exists equipes_categorie_check;
alter table public.equipes add constraint equipes_categorie_check check (categorie is null or categorie in ('10+','14+','12-15','10-13','10-11'));

-- >>>>>>>>>> migration-ufolep-gam.sql <<<<<<<<<<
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

-- Programme de l'équipe UFOLEP : GAF, GAM ou MIXTE.
alter table public.ufolep_equipes add column if not exists programme text not null default 'GAF';
alter table public.ufolep_equipes drop constraint if exists ufolep_equipes_programme_check;
alter table public.ufolep_equipes add constraint ufolep_equipes_programme_check check (programme in ('GAF','GAM','MIXTE'));

-- Compétitions sur plusieurs jours : date de fin.
alter table public.competitions add column if not exists date_fin date;
alter table public.competitions drop constraint if exists competitions_date_fin_check;
alter table public.competitions add constraint competitions_date_fin_check check (date_fin is null or date_comp is null or date_fin >= date_comp);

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

-- Nombre de juges par catégorie et par agrès : {"Fédéral A 12-13 ans": {"sol": 4, "poutre": 2}}
alter table public.competitions add column if not exists juges jsonb not null default '{}'::jsonb;

-- ============================================================
--  Parc & rotations — socle
-- ------------------------------------------------------------
--  Parc installé chez les clients de l'agence de Poitiers et
--  planning des rotations de contrats possibles.
--
--    * parc_contrats    : un contrat (loyers trimestriels, statut de
--                         suivi, note). Les machines dont le contrat
--                         n'est pas dans l'export des loyers forment un
--                         contrat sans loyer (client + date de début).
--    * parc_equipements : une machine sous contrat, rattachée à son
--                         contrat par le « groupe » client + date de début.
--    * parc_codes_rep   : correspondance code vendeur de l'export → compte.
--    * parc_contrats_v  : tous les calculs (trimestres réalisés, dates,
--                         VR, potentiel, mois de rotation), à la date du jour.
--
--  Droits : ceux de la feuille de route, via fdr_acces(commercial_id).
--  Un commercial ne voit que ses lignes ; le responsable voit tout, y
--  compris le secteur libre (commercial_id vide).
--
--  Les données ne sont JAMAIS dans le dépôt : elles arrivent par
--  parc_importer(), rejouable (mise à jour sur clé stable, archivage
--  des lignes disparues, statut et note conservés).
--
--  Ne modifie aucune table existante.
-- ============================================================

-- ------------------------------------------------------------
-- 1) Tables
-- ------------------------------------------------------------
create table if not exists public.parc_codes_rep (
  code           text primary key,                 -- « N° Rep » de l'export des machines
  commercial_id  uuid references public.profiles(id) on delete set null,   -- vide = secteur libre
  libelle        text not null
);

create table if not exists public.parc_contrats (
  id                uuid primary key default gen_random_uuid(),
  -- Clé stable de l'import : n° de contrat, sinon le groupe (client + date de début).
  cle               text not null unique,
  groupe            text not null,                 -- « code client|date de début » : relie les machines
  numero_contrat    text,
  commercial_id     uuid references public.profiles(id) on delete set null,  -- vide = secteur libre
  -- Réaffecté à la main par le responsable : l'import ne touche plus au commercial.
  commercial_force  boolean not null default false,
  client_code       text,
  client_nom        text not null,
  date_debut        date not null,
  duree_mois        integer not null check (duree_mois > 0),
  duree_estimee     boolean not null default false,   -- durée absente de l'export (63 mois, 60 en téléphonie)
  loyer_machine     numeric(12,2) check (loyer_machine >= 0),   -- € HT par trimestre
  loyer_sav         numeric(12,2) check (loyer_sav >= 0),       -- € HT par trimestre
  statut            text not null default 'a_traiter'
                      check (statut in ('a_traiter', 'rdv_pris', 'propose', 'tourne', 'pas_interet')),
  note              text,
  importe_le        timestamptz not null default now(),
  archive_le        timestamptz                      -- ligne disparue de l'export
);
create index if not exists parc_contrats_commercial_idx on public.parc_contrats (commercial_id) where archive_le is null;
create index if not exists parc_contrats_groupe_idx on public.parc_contrats (groupe);

create table if not exists public.parc_equipements (
  id          uuid primary key default gen_random_uuid(),
  matricule   text not null unique,                -- n° de série : clé stable de l'import
  groupe      text not null,
  libelle     text not null,
  famille     text,
  ville       text,
  importe_le  timestamptz not null default now(),
  archive_le  timestamptz
);
create index if not exists parc_equipements_groupe_idx on public.parc_equipements (groupe) where archive_le is null;

-- ------------------------------------------------------------
-- 2) Calcul d'un contrat à une date donnée
-- ------------------------------------------------------------
--  Trimestres réalisés : trimestres complets écoulés depuis le début.
--  Tournable dès 7 trimestres (début + 21 mois), rotation normale à 8.
--  Potentiel = loyer machine / 0,058 − VR ; VR = loyer × trimestres restants ;
--  restants = durée en trimestres − max(8, trimestres réalisés).
--  Contrat pas encore tournable : calculé au mois où il atteint 7
--  trimestres (donc sur 8). Contrat déjà tournable : calculé à la date _jour.
--  Planning : douze mois à partir du mois de _jour.
create or replace function public.parc_calcul(_debut date, _duree_mois integer, _loyer_machine numeric, _jour date)
returns table (
  trimestres_realises integer, duree_trimestres numeric,
  date_7t date, date_8t date, date_fin date,
  categorie text, mois_rotation date,
  trimestres_restants numeric, vr numeric, potentiel numeric
)
language sql immutable as $$
  with b as (
    select greatest(0, ((extract(year from age(_jour, _debut)) * 12 + extract(month from age(_jour, _debut)))::integer) / 3) as realises,
           round(_duree_mois / 3.0, 2)                                as duree_t,
           (_debut + interval '21 months')::date                      as d7,
           (_debut + interval '24 months')::date                      as d8,
           (_debut + make_interval(months => _duree_mois))::date      as fin,
           (date_trunc('month', _jour) + interval '12 months')::date  as fin_periode
  ), c as (
    select b.*,
           case when b.fin < b.fin_periode then 'renouvellement'      -- fin de durée dans la période (ou dépassée)
                when b.d7 <= _jour         then 'maintenant'
                when b.d7 < b.fin_periode  then 'periode'
                else 'plus_tard' end as cat
    from b
  ), r as (
    select c.*,
           greatest(0, _duree_mois / 3.0 - case when c.cat in ('maintenant', 'renouvellement')
                                                then greatest(8, c.realises) else 8 end) as restants
    from c
  )
  select r.realises, r.duree_t, r.d7, r.d8, r.fin, r.cat,
         case when r.cat = 'periode' then date_trunc('month', r.d7)::date end,
         round(r.restants, 2),
         round(_loyer_machine * r.restants, 2),
         round(_loyer_machine / 0.058 - _loyer_machine * r.restants, 2)
  from r;
$$;

-- ------------------------------------------------------------
-- 3) Vue : chaque contrat en cours, calculé à la date du jour (Paris)
-- ------------------------------------------------------------
create or replace view public.parc_contrats_v
with (security_invoker = true) as
select c.id, c.cle, c.numero_contrat, c.commercial_id, c.client_code, c.client_nom,
       c.date_debut, c.duree_mois, c.duree_estimee, c.loyer_machine, c.loyer_sav,
       c.statut, c.note, c.importe_le,
       k.trimestres_realises, k.duree_trimestres, k.date_7t, k.date_8t, k.date_fin,
       k.trimestres_restants, k.vr, k.potentiel, k.categorie, k.mois_rotation,
       coalesce(e.familles, '{}')        as familles,
       coalesce(e.nb, 0)                 as nb_equipements,
       coalesce(e.equipements, '[]'::jsonb) as equipements
from public.parc_contrats c
cross join lateral public.parc_calcul(c.date_debut, c.duree_mois, c.loyer_machine,
                                      (now() at time zone 'Europe/Paris')::date) k
left join lateral (
  select array_agg(distinct q.famille order by q.famille) filter (where q.famille is not null) as familles,
         count(*)::integer as nb,
         jsonb_agg(jsonb_build_object('matricule', q.matricule, 'libelle', q.libelle, 'famille', q.famille, 'ville', q.ville)
                   order by q.famille, q.libelle, q.matricule) as equipements
  from public.parc_equipements q
  where q.groupe = c.groupe and q.archive_le is null
) e on true
where c.archive_le is null;

-- ------------------------------------------------------------
-- 4) Droits (RLS)
-- ------------------------------------------------------------
alter table public.parc_contrats    enable row level security;
alter table public.parc_equipements enable row level security;
alter table public.parc_codes_rep   enable row level security;

revoke all on public.parc_contrats, public.parc_equipements, public.parc_codes_rep, public.parc_contrats_v from anon, authenticated;
grant select on public.parc_contrats, public.parc_equipements, public.parc_codes_rep, public.parc_contrats_v to authenticated;
-- Un commercial ne modifie que le suivi : statut et note.
grant update (statut, note) on public.parc_contrats to authenticated;

drop policy if exists parc_contrats_select on public.parc_contrats;
create policy parc_contrats_select on public.parc_contrats for select to authenticated
  using (public.fdr_acces(commercial_id));
drop policy if exists parc_contrats_update on public.parc_contrats;
create policy parc_contrats_update on public.parc_contrats for update to authenticated
  using (public.fdr_acces(commercial_id)) with check (public.fdr_acces(commercial_id));

-- Une machine se voit si l'on voit un contrat de son groupe.
drop policy if exists parc_equipements_select on public.parc_equipements;
create policy parc_equipements_select on public.parc_equipements for select to authenticated
  using (exists (select 1 from public.parc_contrats c where c.groupe = parc_equipements.groupe));

drop policy if exists parc_codes_rep_select on public.parc_codes_rep;
create policy parc_codes_rep_select on public.parc_codes_rep for select to authenticated
  using (public.fdr_est_manager());

-- Rôle de l'utilisateur dans l'onglet : 'responsable', 'commercial' ou rien.
create or replace function public.parc_mon_acces()
returns text
language sql stable security definer set search_path = public as $$
  select case when public.commando_est_responsable(auth.uid()) then 'responsable'
              when public.commando_est_membre(auth.uid())      then 'commercial' end;
$$;
revoke all on function public.parc_mon_acces() from public, anon;
grant execute on function public.parc_mon_acces() to authenticated;

-- ------------------------------------------------------------
-- 5) Réaffectation (responsable) : un client ou tout un portefeuille
-- ------------------------------------------------------------
--  _vers vide = secteur libre. Avec _portefeuille, tous les clients
--  de _de (vide = secteur libre) passent à _vers.
create or replace function public.parc_reaffecter(
  _client_code text default null, _vers uuid default null,
  _de uuid default null, _portefeuille boolean default false)
returns integer
language plpgsql security definer set search_path = public as $$
declare n integer;
begin
  if auth.uid() is null or not public.commando_est_responsable(auth.uid()) then
    raise exception 'Réaffectation réservée au responsable';
  end if;
  if _vers is not null and not exists (select 1 from public.profiles where id = _vers) then
    raise exception 'Commercial inconnu';
  end if;
  if _portefeuille then
    update public.parc_contrats set commercial_id = _vers, commercial_force = true
     where commercial_id is not distinct from _de and archive_le is null;
    get diagnostics n = row_count;
    -- Les prochains imports suivent : le code vendeur change de titulaire.
    update public.parc_codes_rep set commercial_id = _vers where commercial_id is not distinct from _de;
  else
    if _client_code is null then raise exception 'Client manquant'; end if;
    update public.parc_contrats set commercial_id = _vers, commercial_force = true
     where client_code = _client_code;
    get diagnostics n = row_count;
  end if;
  return n;
end $$;
revoke all on function public.parc_reaffecter(text, uuid, uuid, boolean) from public, anon;
grant execute on function public.parc_reaffecter(text, uuid, uuid, boolean) to authenticated;

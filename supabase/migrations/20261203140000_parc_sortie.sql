-- ============================================================
--  Parc & rotations — motif de sortie du planning
-- ------------------------------------------------------------
--  Au-delà du courrier de résiliation : un client perdu ou qui ne
--  prolongera pas sort lui aussi du planning et des totaux de
--  contrats tournables, tout en restant dans le parc.
--    sortie : vide (dans le planning), 'resilie', 'perdu', 'sans_suite'.
--  Mêmes droits que le statut ; l'import n'y touche pas.
--  L'ancienne coche « resilie » reste lue (elle vaut sortie = 'resilie').
-- ============================================================
alter table public.parc_contrats add column if not exists sortie text
  check (sortie in ('resilie', 'perdu', 'sans_suite'));
grant update (sortie) on public.parc_contrats to authenticated;

update public.parc_contrats set sortie = 'resilie' where resilie and sortie is null;

create or replace view public.parc_contrats_v
with (security_invoker = true) as
select c.id, c.cle, c.numero_contrat, c.commercial_id, c.client_code, c.client_nom,
       c.date_debut, c.duree_mois, c.duree_estimee, c.loyer_machine, c.loyer_sav,
       c.statut, c.note, c.importe_le,
       k.trimestres_realises, k.duree_trimestres, k.date_7t, k.date_8t, k.date_fin,
       k.trimestres_restants, k.vr, k.potentiel, k.categorie, k.mois_rotation,
       coalesce(e.familles, '{}')        as familles,
       coalesce(e.nb, 0)                 as nb_equipements,
       coalesce(e.equipements, '[]'::jsonb) as equipements,
       (c.sortie is not null or c.resilie) as resilie,
       coalesce(c.sortie, case when c.resilie then 'resilie' end) as sortie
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

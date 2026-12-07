-- ============================================================
--  Parc & rotations — la téléphonie va au commercial téléphonie
-- ------------------------------------------------------------
--  Un contrat qui contient au moins un équipement de la famille
--  « Téléphonie » revient au commercial téléphonie (Alexandre
--  LEGER), quel que soit le code postal ou le code vendeur.
--    * Le commercial téléphonie est désigné en base par la coche
--      parc_codes_rep.telephonie (pas d'identifiant dans le dépôt).
--    * Un client réaffecté à la main garde son commercial.
--    * Les contrats déjà importés sont réattribués ; l'ancien
--      commercial est gardé dans _backup_parc_tel_20261207.
-- ============================================================

alter table public.parc_codes_rep add column if not exists telephonie boolean not null default false;

-- Commercial d'un contrat : la téléphonie d'abord, sinon le découpage.
create or replace function public.parc_commercial_pour(_code_rep text, _client_cp text, _telephonie boolean)
returns uuid
language sql stable security definer set search_path = public as $$
  select coalesce(
    case when _telephonie then (select r.commercial_id from public.parc_codes_rep r
                                 where r.telephonie and r.commercial_id is not null
                                 order by r.code limit 1) end,
    public.parc_commercial_de(_code_rep, _client_cp));
$$;
revoke all on function public.parc_commercial_pour(text, text, boolean) from public, anon, authenticated;

-- Premier réglage : le code vendeur déjà hors découpage est celui de la téléphonie.
update public.parc_codes_rep set telephonie = true
 where hors_decoupage and not exists (select 1 from public.parc_codes_rep where telephonie);

create or replace function public.parc_importer(_jeton text, _contrats jsonb, _equipements jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  inconnus text;
  n_contrats integer; n_equip integer; n_arch_c integer; n_arch_e integer;
begin
  update public.parc_import_jetons set utilise_le = now()
   where empreinte = encode(sha256(convert_to(coalesce(_jeton, ''), 'UTF8')), 'hex')
     and utilise_le is null and expire_le > now();
  if not found then raise exception 'Jeton d''import invalide ou expiré'; end if;

  if coalesce(jsonb_array_length(_contrats), 0) = 0 or coalesce(jsonb_array_length(_equipements), 0) = 0 then
    raise exception 'Import vide : rien n''est modifié';
  end if;

  select string_agg(distinct x.code_rep, ', ') into inconnus
    from jsonb_to_recordset(_contrats) as x(code_rep text)
   where not exists (select 1 from public.parc_codes_rep r where r.code = x.code_rep);
  if inconnus is not null then
    raise exception 'Code vendeur inconnu de parc_codes_rep : %', inconnus;
  end if;

  -- Contrats : création ou mise à jour. Un contrat qui reçoit enfin son
  -- n° reprend le suivi (statut, note) de l'ancien contrat sans loyer du même groupe.
  insert into public.parc_contrats as c
    (cle, groupe, numero_contrat, commercial_id, code_rep, client_code, client_nom, client_cp, date_debut,
     duree_mois, duree_estimee, loyer_machine, loyer_sav, statut, note, importe_le, archive_le)
  select x.cle, x.groupe, x.numero_contrat,
         public.parc_commercial_pour(x.code_rep, x.client_cp,
           exists (select 1 from jsonb_to_recordset(_equipements) as q(groupe text, famille text)
                    where q.groupe = x.groupe and q.famille = 'Téléphonie')),
         x.code_rep,
         x.client_code, x.client_nom, x.client_cp, x.date_debut,
         x.duree_mois, coalesce(x.duree_estimee, false), x.loyer_machine, x.loyer_sav,
         coalesce(p.statut, 'a_traiter'), p.note, now(), null
    from jsonb_to_recordset(_contrats) as x(
           cle text, groupe text, numero_contrat text, code_rep text, client_code text, client_nom text, client_cp text,
           date_debut date, duree_mois integer, duree_estimee boolean, loyer_machine numeric, loyer_sav numeric)
    left join public.parc_contrats p
           on x.numero_contrat is not null and p.cle = x.groupe and p.numero_contrat is null
  on conflict (cle) do update set
    groupe = excluded.groupe, numero_contrat = excluded.numero_contrat,
    commercial_id = case when c.commercial_force then c.commercial_id else excluded.commercial_id end,
    code_rep = excluded.code_rep, client_cp = excluded.client_cp,
    client_code = excluded.client_code, client_nom = excluded.client_nom, date_debut = excluded.date_debut,
    duree_mois = excluded.duree_mois, duree_estimee = excluded.duree_estimee,
    loyer_machine = excluded.loyer_machine, loyer_sav = excluded.loyer_sav,
    importe_le = now(), archive_le = null;
  n_contrats := jsonb_array_length(_contrats);

  -- Un nouveau contrat d'un client réaffecté à la main suit ce client.
  update public.parc_contrats c set commercial_id = f.commercial_id, commercial_force = true
    from (select distinct on (client_code) client_code, commercial_id
            from public.parc_contrats
           where commercial_force and client_code is not null and archive_le is null
           order by client_code, importe_le desc) f
   where c.client_code = f.client_code and not c.commercial_force;

  -- Lignes absentes de l'export : archivées, jamais supprimées.
  update public.parc_contrats c set archive_le = now()
   where c.archive_le is null
     and not exists (select 1 from jsonb_to_recordset(_contrats) as x(cle text) where x.cle = c.cle);
  get diagnostics n_arch_c = row_count;

  insert into public.parc_equipements as e (matricule, groupe, libelle, famille, ville, importe_le, archive_le)
  select x.matricule, x.groupe, x.libelle, x.famille, x.ville, now(), null
    from jsonb_to_recordset(_equipements) as x(matricule text, groupe text, libelle text, famille text, ville text)
  on conflict (matricule) do update set
    groupe = excluded.groupe, libelle = excluded.libelle, famille = excluded.famille, ville = excluded.ville,
    importe_le = now(), archive_le = null;
  n_equip := jsonb_array_length(_equipements);

  update public.parc_equipements e set archive_le = now()
   where e.archive_le is null
     and not exists (select 1 from jsonb_to_recordset(_equipements) as x(matricule text) where x.matricule = e.matricule);
  get diagnostics n_arch_e = row_count;

  return jsonb_build_object('contrats', n_contrats, 'equipements', n_equip,
                            'contrats_archives', n_arch_c, 'equipements_archives', n_arch_e);
end $$;
revoke all on function public.parc_importer(text, jsonb, jsonb) from public;
grant execute on function public.parc_importer(text, jsonb, jsonb) to anon, authenticated;

-- ------------------------------------------------------------
-- Contrats déjà en base : sauvegarde puis réattribution
-- ------------------------------------------------------------
create table if not exists public._backup_parc_tel_20261207 as
  select c.id, c.commercial_id, now() as sauvegarde_le
    from public.parc_contrats c where false;
alter table public._backup_parc_tel_20261207 enable row level security;
revoke all on public._backup_parc_tel_20261207 from anon, authenticated;

with tel as (
  select c.id, c.commercial_id,
         public.parc_commercial_pour(c.code_rep, c.client_cp, true) as cible
    from public.parc_contrats c
   where c.archive_le is null and not c.commercial_force
     and exists (select 1 from public.parc_equipements e
                  where e.groupe = c.groupe and e.archive_le is null and e.famille = 'Téléphonie')
), sauve as (
  insert into public._backup_parc_tel_20261207 (id, commercial_id, sauvegarde_le)
  select id, commercial_id, now() from tel where cible is distinct from commercial_id
  returning id
)
update public.parc_contrats c set commercial_id = t.cible
  from tel t where t.id = c.id and t.cible is distinct from c.commercial_id;

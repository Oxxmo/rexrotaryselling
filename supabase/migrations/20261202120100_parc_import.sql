-- ============================================================
--  Parc & rotations — import rejouable
-- ------------------------------------------------------------
--  L'outil tools/parc_import.py lit les deux exports (machines,
--  loyers) et appelle parc_importer() avec un jeton à usage unique.
--
--    * mise à jour sur clé stable : n° de contrat (ou groupe client +
--      date de début) pour les contrats, n° de série pour les machines ;
--    * aucune suppression : une ligne absente de l'export est archivée ;
--    * le statut et la note saisis par les commerciaux sont conservés ;
--    * un client réaffecté à la main garde son commercial.
--
--  Le jeton se crée depuis l'éditeur SQL de Supabase (jamais depuis
--  l'application) :  select public.parc_import_jeton();
--  Il vaut 15 minutes et ne sert qu'une fois ; seule son empreinte
--  est gardée en base.
-- ============================================================

create table if not exists public.parc_import_jetons (
  empreinte   text primary key,
  expire_le   timestamptz not null,
  utilise_le  timestamptz
);
alter table public.parc_import_jetons enable row level security;
revoke all on public.parc_import_jetons from anon, authenticated;

create or replace function public.parc_import_jeton()
returns text
language plpgsql set search_path = public as $$
declare j text := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
begin
  delete from public.parc_import_jetons where expire_le < now() - interval '1 day';
  insert into public.parc_import_jetons (empreinte, expire_le)
  values (encode(sha256(convert_to(j, 'UTF8')), 'hex'), now() + interval '15 minutes');
  return j;
end $$;
revoke all on function public.parc_import_jeton() from public, anon, authenticated;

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
    (cle, groupe, numero_contrat, commercial_id, client_code, client_nom, date_debut,
     duree_mois, duree_estimee, loyer_machine, loyer_sav, statut, note, importe_le, archive_le)
  select x.cle, x.groupe, x.numero_contrat, r.commercial_id, x.client_code, x.client_nom, x.date_debut,
         x.duree_mois, coalesce(x.duree_estimee, false), x.loyer_machine, x.loyer_sav,
         coalesce(p.statut, 'a_traiter'), p.note, now(), null
    from jsonb_to_recordset(_contrats) as x(
           cle text, groupe text, numero_contrat text, code_rep text, client_code text, client_nom text,
           date_debut date, duree_mois integer, duree_estimee boolean, loyer_machine numeric, loyer_sav numeric)
    join public.parc_codes_rep r on r.code = x.code_rep
    left join public.parc_contrats p
           on x.numero_contrat is not null and p.cle = x.groupe and p.numero_contrat is null
  on conflict (cle) do update set
    groupe = excluded.groupe, numero_contrat = excluded.numero_contrat,
    commercial_id = case when c.commercial_force then c.commercial_id else excluded.commercial_id end,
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
-- Appelable sans compte : c'est le jeton à usage unique qui autorise l'import.
revoke all on function public.parc_importer(text, jsonb, jsonb) from public;
grant execute on function public.parc_importer(text, jsonb, jsonb) to anon, authenticated;

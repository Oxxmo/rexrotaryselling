-- ============================================================
--  Parc & rotations — tests des calculs et des droits (RLS)
-- ------------------------------------------------------------
--  Tout se passe dans une transaction annulée (rollback final) :
--  aucune donnée n'est laissée en base. Les lignes de test portent
--  des clés « TEST-… » et des clients fictifs.
--
--    psql … -f supabase/tests/parc.sql
--  (s'exécute aussi tel quel depuis l'éditeur SQL de Supabase)
-- ============================================================
begin;

create or replace function pg_temp.uid(_email text) returns uuid language sql stable as $$
  select id from public.profiles where email = _email;
$$;
create or replace function pg_temp.devenir(_uid uuid) returns void language plpgsql as $$
begin
  perform set_config('role', 'authenticated', true);
  perform set_config('request.jwt.claims', json_build_object('sub', _uid, 'role', 'authenticated')::text, true);
  perform set_config('request.jwt.claim.sub', _uid::text, true);
end $$;
create or replace function pg_temp.redevenir_admin() returns void language plpgsql as $$
begin
  perform set_config('role', 'postgres', true);
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', '', true);
end $$;
select set_config('parc.scott', pg_temp.uid('scott.heitgen@rex-rotary.fr')::text, true),
       set_config('parc.sarah', pg_temp.uid('sarah.leveque@rex-rotary.fr')::text, true),
       set_config('parc.teo',   pg_temp.uid('teo.caron@rex-rotary.fr')::text, true),
       set_config('parc.autre', (select p.id from public.profiles p
                                  where not exists (select 1 from public.commando_membres m where m.user_id = p.id)
                                  limit 1)::text, true);

-- ------------------------------------------------------------
-- 1) Les quatre exemples de calcul du brief
-- ------------------------------------------------------------
do $$
declare k record;
begin
  -- 300 € / trimestre, 63 mois, à 7 trimestres : 5 172,41 − 300 × 13 = 1 272,41 €
  select * into k from public.parc_calcul(date '2025-03-15', 63, 300, date '2026-12-15');
  assert k.trimestres_realises = 7 and k.categorie = 'maintenant', 'ex. 1 : 7 trimestres, tournable';
  assert k.vr = 3900.00 and k.potentiel = 1272.41, format('ex. 1 : potentiel %s', k.potentiel);

  -- Le même contrat à 12 trimestres : 5 172,41 − 300 × 9 = 2 472,41 €
  select * into k from public.parc_calcul(date '2025-03-15', 63, 300, date '2028-03-15');
  assert k.trimestres_realises = 12, 'ex. 2 : 12 trimestres';
  assert k.vr = 2700.00 and k.potentiel = 2472.41, format('ex. 2 : potentiel %s', k.potentiel);

  -- Téléphonie (60 mois) à 8 trimestres : 5 172,41 − 300 × 12 = 1 572,41 €
  select * into k from public.parc_calcul(date '2025-03-15', 60, 300, date '2027-03-15');
  assert k.trimestres_realises = 8, 'ex. 3 : 8 trimestres';
  assert k.vr = 3600.00 and k.potentiel = 1572.41, format('ex. 3 : potentiel %s', k.potentiel);

  -- Début le 15/03/2025 : tournable le 15/12/2026, rotation le 15/03/2027, fin le 15/06/2030
  select * into k from public.parc_calcul(date '2025-03-15', 63, 300, date '2026-12-02');
  assert k.date_7t = date '2026-12-15' and k.date_8t = date '2027-03-15' and k.date_fin = date '2030-06-15', 'ex. 4 : dates';
  -- Pas encore tournable le 02/12/2026 : rangé en décembre 2026, potentiel calculé à 7 trimestres.
  assert k.trimestres_realises = 6 and k.categorie = 'periode' and k.mois_rotation = date '2026-12-01', 'ex. 4 : mois de rotation';
  assert k.potentiel = 1272.41, 'ex. 4 : potentiel au mois des 7 trimestres';

  -- Le calcul ne descend jamais sous 8 trimestres ; hors planning au-delà de douze mois.
  select * into k from public.parc_calcul(date '2026-06-01', 63, 300, date '2026-12-02');
  assert k.categorie = 'plus_tard' and k.mois_rotation is null and k.trimestres_restants = 13, 'plus tard';
  -- Fin de durée dans la période : renouvellement, VR sur les trimestres réellement restants.
  select * into k from public.parc_calcul(date '2022-03-01', 63, 300, date '2026-12-02');
  assert k.categorie = 'renouvellement' and k.trimestres_realises = 19 and k.vr = 600.00, 'renouvellement';
  -- Sans loyer machine : pas de potentiel, mais les dates restent calculées.
  select * into k from public.parc_calcul(date '2024-01-10', 63, null, date '2026-12-02');
  assert k.potentiel is null and k.categorie = 'maintenant', 'sans loyer';
  raise notice 'Calculs : OK';
end $$;

-- ------------------------------------------------------------
-- 2) Droits : chacun ses lignes, le responsable voit tout
-- ------------------------------------------------------------
insert into public.parc_contrats (cle, groupe, commercial_id, client_code, client_nom, date_debut, duree_mois, loyer_machine)
values ('TEST-SARAH', 'TEST1|2025-03-15', current_setting('parc.sarah')::uuid, 'TEST1', 'Client test Sarah', '2025-03-15', 63, 300),
       ('TEST-TEO',   'TEST2|2025-03-15', current_setting('parc.teo')::uuid,   'TEST2', 'Client test Téo',   '2025-03-15', 63, 300),
       ('TEST-LIBRE', 'TEST3|2025-03-15', null,                                'TEST3', 'Client test libre', '2025-03-15', 60, 300);
insert into public.parc_equipements (matricule, groupe, libelle, famille)
values ('TEST-M1', 'TEST1|2025-03-15', 'Machine test', 'Copieurs Couleur'),
       ('TEST-M2', 'TEST2|2025-03-15', 'Machine test', 'Téléphonie');

select pg_temp.devenir(current_setting('parc.sarah')::uuid);
do $$
declare n integer;
begin
  assert public.parc_mon_acces() = 'commercial', 'Sarah : rôle commercial';
  select count(*) into n from public.parc_contrats_v where cle like 'TEST-%';
  assert n = 1, format('Sarah ne voit que sa ligne de test (vu %s)', n);
  assert (select count(*) from public.parc_contrats_v where commercial_id is distinct from current_setting('parc.sarah')::uuid) = 0,
         'Sarah ne voit aucune ligne d''un autre';
  assert (select count(*) from public.parc_equipements where matricule like 'TEST-%') = 1, 'Sarah ne voit que sa machine';
  assert (select nb_equipements from public.parc_contrats_v where cle = 'TEST-SARAH') = 1, 'machine rattachée';
  -- Statut et note modifiables sur sa ligne…
  update public.parc_contrats set statut = 'rdv_pris', note = 'test' where cle = 'TEST-SARAH';
  assert (select statut from public.parc_contrats where cle = 'TEST-SARAH') = 'rdv_pris', 'Sarah modifie son statut';
  -- Le motif de sortie du planning suit les mêmes droits et se lit dans la vue.
  update public.parc_contrats set sortie = 'perdu' where cle = 'TEST-SARAH';
  assert (select sortie from public.parc_contrats_v where cle = 'TEST-SARAH') = 'perdu', 'Sarah sort son contrat du planning';
  assert (select resilie from public.parc_contrats_v where cle = 'TEST-SARAH'), 'contrat sorti : lu comme résilié par l''ancien écran';
  update public.parc_contrats set sortie = null where cle = 'TEST-SARAH';
  assert (select sortie from public.parc_contrats_v where cle = 'TEST-SARAH') is null, 'Sarah le remet dans le planning';
  -- L'ancienne coche vaut sortie = 'resilie'.
  update public.parc_contrats set resilie = true where cle = 'TEST-SARAH';
  assert (select sortie from public.parc_contrats_v where cle = 'TEST-SARAH') = 'resilie', 'ancienne coche lue comme résilié';
  update public.parc_contrats set resilie = false where cle = 'TEST-SARAH';
  begin
    update public.parc_contrats set sortie = 'autre' where cle = 'TEST-SARAH';
    raise exception 'motif inconnu accepté';
  exception when check_violation then null;
  end;
  -- … pas sur celle d'un autre (ligne invisible : aucune ligne touchée).
  update public.parc_contrats set statut = 'tourne' where cle = 'TEST-TEO';
  get diagnostics n = row_count;
  assert n = 0, 'Sarah ne modifie pas la ligne de Téo';
  -- Ni le loyer, ni le commercial.
  begin
    update public.parc_contrats set loyer_machine = 1 where cle = 'TEST-SARAH';
    raise exception 'Sarah a pu modifier un loyer';
  exception when insufficient_privilege then null; end;
  begin
    perform public.parc_reaffecter('TEST2', current_setting('parc.sarah')::uuid);
    raise exception 'Sarah a pu réaffecter un client';
  exception when others then
    if sqlerrm not like 'Réaffectation réservée%' then raise; end if;
  end;
  begin
    perform public.parc_import_jeton();
    raise exception 'Sarah a pu créer un jeton d''import';
  exception when insufficient_privilege then null; end;
end $$;

select pg_temp.devenir(current_setting('parc.autre')::uuid);
do $$
begin
  assert public.parc_mon_acces() is null, 'non-membre : pas d''accès';
  assert (select count(*) from public.parc_contrats_v) = 0, 'non-membre : aucune ligne';
  assert (select count(*) from public.parc_equipements) = 0, 'non-membre : aucune machine';
end $$;

select pg_temp.devenir(current_setting('parc.scott')::uuid);
do $$
declare n integer;
begin
  assert public.parc_mon_acces() = 'responsable', 'Scott : responsable';
  assert (select count(*) from public.parc_contrats_v where cle like 'TEST-%') = 3, 'Scott voit tout, secteur libre compris';
  -- Réaffecter un client, puis tout un portefeuille.
  n := public.parc_reaffecter('TEST3', current_setting('parc.sarah')::uuid);
  assert n = 1 and (select commercial_id from public.parc_contrats where cle = 'TEST-LIBRE') = current_setting('parc.sarah')::uuid, 'client réaffecté';
end $$;
select pg_temp.redevenir_admin();
-- Portefeuille : on isole les lignes de test pour ne compter qu'elles.
update public.parc_contrats set archive_le = now() where cle not like 'TEST-%' and archive_le is null;
select pg_temp.devenir(current_setting('parc.scott')::uuid);
do $$
declare n integer;
begin
  n := public.parc_reaffecter(null, current_setting('parc.sarah')::uuid, current_setting('parc.teo')::uuid, true);
  assert n = 1 and (select commercial_id from public.parc_contrats where cle = 'TEST-TEO') = current_setting('parc.sarah')::uuid, 'portefeuille réaffecté';
end $$;
select pg_temp.redevenir_admin();

-- ------------------------------------------------------------
-- 3) Import rejouable : statut et note conservés, archivage, jeton à usage unique
-- ------------------------------------------------------------
insert into public.parc_codes_rep (code, commercial_id, libelle)
values ('T1', current_setting('parc.teo')::uuid, 'test') on conflict (code) do nothing;
do $$
declare j text; r jsonb;
begin
  j := public.parc_import_jeton();
  r := public.parc_importer(j,
    '[{"cle":"TEST-SARAH","groupe":"TEST1|2025-03-15","numero_contrat":"TEST-SARAH","code_rep":"T1","client_code":"TEST1","client_nom":"Client test Sarah","date_debut":"2025-03-15","duree_mois":63,"loyer_machine":450,"loyer_sav":50},
      {"cle":"TEST-NEUF","groupe":"TEST9|2026-01-01","numero_contrat":"TEST-NEUF","code_rep":"T1","client_code":"TEST9","client_nom":"Client test neuf","date_debut":"2026-01-01","duree_mois":60,"loyer_machine":100,"loyer_sav":null}]'::jsonb,
    '[{"matricule":"TEST-M1","groupe":"TEST1|2025-03-15","libelle":"Machine test","famille":"Copieurs Couleur","ville":null}]'::jsonb);
  assert (r->>'contrats')::int = 2 and (r->>'equipements')::int = 1, 'import : comptes';
  -- Mis à jour sur la clé, suivi conservé.
  assert (select (loyer_machine, statut, note) = (450.00, 'rdv_pris', 'test') from public.parc_contrats where cle = 'TEST-SARAH'), 'statut et note conservés';
  assert (select commercial_id from public.parc_contrats where cle = 'TEST-NEUF') = current_setting('parc.teo')::uuid, 'nouveau contrat : commercial du code vendeur';
  -- Disparu de l'export : archivé, pas supprimé.
  assert (select archive_le is not null from public.parc_contrats where cle = 'TEST-TEO'), 'contrat disparu archivé';
  assert (select archive_le is not null from public.parc_equipements where matricule = 'TEST-M2'), 'machine disparue archivée';
  assert (select count(*) from public.parc_contrats_v where cle = 'TEST-TEO') = 0, 'archivé : hors de la vue';
  -- Le jeton ne sert qu'une fois.
  begin
    perform public.parc_importer(j, '[]'::jsonb, '[]'::jsonb);
    raise exception 'jeton réutilisé';
  exception when others then
    if sqlerrm not like 'Jeton d''import invalide%' then raise; end if;
  end;
  raise notice 'Droits et import : OK';
end $$;

-- ------------------------------------------------------------
-- 4) Découpage : le code postal du client désigne le commercial
-- ------------------------------------------------------------
insert into public.parc_secteurs (code_postal, commercial_id, secteur)
values ('99001', current_setting('parc.sarah')::uuid, 'test'), ('99002', null, 'test libre');
insert into public.parc_codes_rep (code, commercial_id, libelle, hors_decoupage)
values ('T2', current_setting('parc.scott')::uuid, 'test hors découpage', true);
do $$
begin
  assert public.parc_commercial_de('T1', '99001') = current_setting('parc.sarah')::uuid, 'code postal du secteur de Sarah';
  assert public.parc_commercial_de('T1', '99002') is null, 'code postal du secteur libre';
  assert public.parc_commercial_de('T1', '99999') = current_setting('parc.teo')::uuid, 'hors découpage : commercial du code vendeur';
  assert public.parc_commercial_de('T1', null) = current_setting('parc.teo')::uuid, 'sans code postal : commercial du code vendeur';
  assert public.parc_commercial_de('T2', '99001') = current_setting('parc.scott')::uuid, 'code vendeur hors découpage : garde ses clients';
  raise notice 'Découpage : OK';
end $$;

-- ------------------------------------------------------------
-- 5) Téléphonie : toujours au commercial téléphonie
-- ------------------------------------------------------------
update public.parc_codes_rep set telephonie = false;
insert into public.parc_codes_rep (code, commercial_id, libelle, telephonie)
values ('T3', current_setting('parc.scott')::uuid, 'test téléphonie', true);
do $$
begin
  assert public.parc_commercial_pour('T1', '99001', true) = current_setting('parc.scott')::uuid, 'téléphonie : commercial téléphonie, même dans le secteur de Sarah';
  assert public.parc_commercial_pour('T1', '99002', true) = current_setting('parc.scott')::uuid, 'téléphonie : même en secteur libre';
  assert public.parc_commercial_pour('T1', '99001', false) = current_setting('parc.sarah')::uuid, 'hors téléphonie : découpage habituel';
  raise notice 'Téléphonie : OK';
end $$;

rollback;

#!/usr/bin/env python3
"""Parc & rotations — import des deux exports dans Supabase.

    python3 tools/parc_import.py MACHINES.xlsx LOYERS.xlsx            # contrôle seul
    python3 tools/parc_import.py MACHINES.xlsx LOYERS.xlsx --jeton J  # import

Les exports doivent être de vrais classeurs .xlsx (pas l'export « page web »).
Ils ne doivent JAMAIS être posés dans le dépôt : il est public.
Le jeton se crée dans l'éditeur SQL de Supabase : select public.parc_import_jeton();

Règles :
  * le commercial est déduit en base du code postal du client (table parc_secteurs),
    à défaut du code vendeur ;
  * loyers trimestriels, pris tels quels ; « - » = loyer non communiqué ;
  * une machine rejoint le contrat du même client démarré le même jour ;
  * les machines sans contrat connu forment un contrat sans loyer par client
    et date de début, de durée estimée (63 mois, 60 s'il n'y a que de la téléphonie).
"""
import argparse, datetime as dt, json, sys, urllib.request
import pandas as pd

URL = "https://chryjpudxhfboutymyvf.supabase.co/rest/v1/rpc/parc_importer"
CLE_PUBLIQUE = "sb_publishable_KC1Jf8f95JRMNDxDZVjQNw_wF3-mu1X"   # publique par conception (voir js/config.js)
TELEPHONIE = "Téléphonie"


def nombre(v):
    return round(float(v), 2) if isinstance(v, (int, float)) and not pd.isna(v) else None


def texte(v):
    if v is None or (isinstance(v, float) and pd.isna(v)):
        return None
    if isinstance(v, float) and v.is_integer():
        v = int(v)
    return str(v).strip() or None


def lire(machines, loyers):
    m = pd.read_excel(machines, header=0, skiprows=[1])
    c = pd.read_excel(loyers, header=1)
    c = c[c["CMD"].notna()]                      # retire la ligne de total
    for col in ("Matricule", "Nocli", "N° Rep", "Annee debut contrat"):
        if col not in m.columns:
            sys.exit(f"Colonne « {col} » absente de l'export des machines.")
    for col in ("CMD", "Nocli", "Debut", "Durée", "Loyer Machine", "Loyer SAV"):
        if col not in c.columns:
            sys.exit(f"Colonne « {col} » absente de l'export des loyers.")
    m["debut"] = [dt.date(int(a), int(b), int(j)) for a, b, j in
                  zip(m["Annee debut contrat"], m["Mois debut contrat"], m["Jour debut contrat"])]
    m["code"] = m["Nocli"].map(texte)
    m["rep"] = m["N° Rep"].map(texte)
    # Sans client : regroupé par code vendeur et date de début.
    m["groupe"] = [f"{k}|{d}" if k else f"SC{r}|{d}" for k, d, r in zip(m["code"], m["debut"], m["rep"])]
    rep = m[m["code"].notna()].groupby("code")["rep"].first().to_dict()
    nom = m[m["code"].notna()].groupby("code")["Raison Sociale"].first().to_dict()
    cp = {k: texte(v) for k, v in m[m["code"].notna()].groupby("code")["CP Client"].first().items()}

    contrats = []
    for _, r in c.iterrows():
        code = texte(r["Nocli"])
        if code not in rep:
            sys.exit(f"Client {code} présent dans les loyers mais absent des machines : commercial inconnu.")
        debut = r["Debut"].date()
        contrats.append(dict(cle=texte(r["CMD"]), groupe=f"{code}|{debut}", numero_contrat=texte(r["CMD"]),
                             code_rep=rep[code], client_code=code, client_nom=texte(nom[code]), client_cp=cp.get(code),
                             date_debut=str(debut), duree_mois=int(r["Durée"]), duree_estimee=False,
                             loyer_machine=nombre(r["Loyer Machine"]), loyer_sav=nombre(r["Loyer SAV"])))
    connus = {x["groupe"] for x in contrats}
    for groupe, g in m[~m["groupe"].isin(connus)].groupby("groupe"):
        p = g.iloc[0]
        contrats.append(dict(cle=groupe, groupe=groupe, numero_contrat=None, code_rep=p["rep"],
                             client_code=texte(p["code"]), client_cp=texte(p["CP Client"]), client_nom=texte(p["Raison Sociale"]) or "Client non renseigné",
                             date_debut=str(p["debut"]), duree_estimee=True,
                             duree_mois=60 if (g["Famille"] == TELEPHONIE).all() else 63,
                             loyer_machine=None, loyer_sav=None))
    equipements = [dict(matricule=texte(r["Matricule"]), groupe=r["groupe"], libelle=texte(r["Libelle"]),
                        famille=texte(r["Famille"]), ville=texte(r["Ville Machine"])) for _, r in m.iterrows()]
    return m, contrats, equipements


def main():
    a = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    a.add_argument("machines"); a.add_argument("loyers"); a.add_argument("--jeton")
    o = a.parse_args()
    m, contrats, equipements = lire(o.machines, o.loyers)

    for nomc, lignes, cle in (("contrats", contrats, "cle"), ("équipements", equipements, "matricule")):
        cles = [x[cle] for x in lignes]
        if len(cles) != len(set(cles)):
            sys.exit(f"Doublons de clé dans les {nomc} : import refusé.")
    lm = round(sum(x["loyer_machine"] or 0 for x in contrats), 2)
    sav = round(sum(x["loyer_sav"] or 0 for x in contrats), 2)
    print(f"Clients : {m['code'].nunique()} · équipements : {len(equipements)} · contrats : {len(contrats)} "
          f"(dont {sum(1 for x in contrats if x['numero_contrat'])} avec n°)")
    print(f"Loyer machine : {lm:.2f} € · loyer SAV : {sav:.2f} € (par trimestre)")
    print("Par code vendeur (clients, équipements, contrats, loyer machine, loyer SAV) :")
    for code in sorted({x["code_rep"] for x in contrats}):
        cs = [x for x in contrats if x["code_rep"] == code]
        print(f"  {code} : {len({x['client_code'] for x in cs if x['client_code']})}, {(m['rep'] == code).sum()}, {len(cs)}, "
              f"{sum(x['loyer_machine'] or 0 for x in cs):.2f}, {sum(x['loyer_sav'] or 0 for x in cs):.2f}")
    if not o.jeton:
        print("Contrôle seul : rien n'a été envoyé (ajoutez --jeton pour importer).")
        return
    corps = json.dumps({"_jeton": o.jeton, "_contrats": contrats, "_equipements": equipements}, allow_nan=False).encode()
    req = urllib.request.Request(URL, data=corps, method="POST", headers={
        "Content-Type": "application/json", "apikey": CLE_PUBLIQUE, "Authorization": f"Bearer {CLE_PUBLIQUE}"})
    try:
        with urllib.request.urlopen(req, timeout=120) as rep:
            print("Import terminé :", rep.read().decode())
    except urllib.error.HTTPError as e:
        sys.exit(f"Import refusé ({e.code}) : {e.read().decode()}")


if __name__ == "__main__":
    main()

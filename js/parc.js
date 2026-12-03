/* ============================================================
   Parc & rotations — onglet de l'équipe de Poitiers
   ------------------------------------------------------------
   - Parc installé par commercial (contrats, loyers, équipements)
     et planning sur douze mois des rotations possibles.
   - Tous les calculs (trimestres réalisés, dates, VR, potentiel,
     mois de rotation) viennent de la vue parc_contrats_v : l'écran
     ne fait qu'additionner et filtrer.
   - La sécurité réelle est en base (RLS) ; l'écran ne fait que
     refléter les droits.
   ============================================================ */
(function () {
  "use strict";

  const $ = (s, r = document) => r.querySelector(s);
  const $$ = (s, r = document) => Array.from(r.querySelectorAll(s));
  const esc = (s) => String(s == null ? "" : s).replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));

  const STATUTS = [["a_traiter", "À traiter"], ["rdv_pris", "RDV pris"], ["propose", "Proposé"], ["tourne", "Tourné"], ["pas_interet", "Pas d'intérêt"]];
  // Un contrat tourné ou sans intérêt ne compte plus dans le potentiel à aller chercher.
  const HORS_POTENTIEL = ["tourne", "pas_interet"];
  // Motifs de sortie du planning : le contrat reste dans le parc mais ne compte plus.
  const SORTIES = [["resilie", "Résilié"], ["perdu", "Client perdu"], ["sans_suite", "Ne prolongera pas"]];
  const LIBRE = "libre";
  const PAR_PAGE = 30;

  let acces = null;           // { role } ou null
  let wired = false;
  let onglet = "planning";    // planning | parc | equipe
  let lignes = [];            // lignes de la vue parc_contrats_v
  let filtre = { commercial: "tous", famille: "", q: "" };
  let ouverts = new Set();    // sections du planning dépliées
  let pages = 1;

  function sb() { return window.rexSupa; }
  function moi() { return window.RexDB && window.RexDB.me(); }
  function estManager() { return !!acces && acces.role === "responsable"; }
  function toast(m) { const t = $("#toast"); if (!t) return; t.textContent = m; t.hidden = false; clearTimeout(t._h); t._h = setTimeout(() => t.hidden = true, 2600); }
  function erreur(e) { return (e && e.message) ? e.message : String(e); }
  async function q(promesse) {
    const { data: d, error } = await promesse;
    if (error) throw new Error(error.message || String(error));
    return d;
  }

  /* ---------- Formats français ---------- */
  function eur(v) {
    if (v == null || v === "") return "—";
    return Number(v).toLocaleString("fr-FR", { style: "currency", currency: "EUR" });
  }
  function jjmmaaaa(iso) { if (!iso) return "—"; const [a, m, j] = iso.split("-"); return `${j}/${m}/${a}`; }
  function libMois(iso, court) {
    const d = new Date(iso + "T12:00:00Z");
    return d.toLocaleDateString("fr-FR", { month: court ? "short" : "long", year: "numeric", timeZone: "UTC" });
  }
  function trim(n) { return String(Math.round(Number(n) * 100) / 100).replace(".", ","); }
  function nomDe(id) {
    if (!id) return "Secteur libre";
    const p = ((window.RexDB && window.RexDB.profiles && window.RexDB.profiles()) || []).find(x => x.id === id);
    if (p) return p.full_name || p.email;
    const me = moi(); return me && me.id === id ? (me.full_name || me.email) : "—";
  }
  function prenom(id) { return id ? (String(nomDe(id)).split(/\s+/)[0] || "—") : "Secteur libre"; }
  function etat(txt, err) {
    const el = $("#parcSave"); if (!el) return;
    el.textContent = txt; el.classList.toggle("fdr__save--err", !!err);
  }

  /* ============================================================
     Données
     ============================================================ */
  async function charger() {
    lignes = await q(sb().from("parc_contrats_v").select("*").order("client_nom").order("date_debut")) || [];
  }
  function commerciaux() {
    const ids = Array.from(new Set(lignes.map(l => l.commercial_id || LIBRE)));
    return ids.map(id => ({ id, nom: id === LIBRE ? "Secteur libre" : nomDe(id) }))
      .sort((a, b) => (a.id === LIBRE) - (b.id === LIBRE) || a.nom.localeCompare(b.nom));
  }
  function familles() {
    return Array.from(new Set(lignes.flatMap(l => l.familles || []))).sort((a, b) => a.localeCompare(b));
  }
  function filtrees() {
    const t = filtre.q.trim().toLowerCase();
    return lignes.filter(l =>
      (filtre.commercial === "tous" || (l.commercial_id || LIBRE) === filtre.commercial)
      && (!filtre.famille || (l.familles || []).includes(filtre.famille))
      && (!t || String(l.client_nom || "").toLowerCase().includes(t) || String(l.client_code || "").includes(t)));
  }
  // Mois du planning : douze mois glissants à partir du mois en cours (vue).
  function moisPlanning() {
    const base = new Date().toLocaleDateString("en-CA", { timeZone: "Europe/Paris" }).slice(0, 7);
    let [a, m] = base.split("-").map(Number);
    const out = [];
    for (let i = 0; i < 12; i++) { out.push(`${a}-${String(m).padStart(2, "0")}-01`); m++; if (m > 12) { m = 1; a++; } }
    return out;
  }
  // Un contrat sorti (résilié, client perdu, ne prolongera pas) quitte le planning et les totaux.
  function actif(l) { return !l.sortie; }
  function libSortie(k) { return (SORTIES.find(x => x[0] === k) || [k, k])[1]; }
  function compte(l) { return actif(l) && !HORS_POTENTIEL.includes(l.statut); }
  function somme(liste, champ) { return liste.reduce((s, l) => s + (compte(l) && l[champ] != null ? Number(l[champ]) : 0), 0); }
  function nbEquip(liste) { return new Set(liste.flatMap(l => (l.equipements || []).map(e => e.matricule))).size; }

  /* ============================================================
     Rendu — carte d'un contrat
     ============================================================ */
  function quand(l) {
    if (l.sortie) return `<span class="parc-tag parc-tag--sortie">${esc(libSortie(l.sortie))}</span>`;
    if (l.categorie === "renouvellement") return `<span class="parc-tag parc-tag--rnv">Fin le ${jjmmaaaa(l.date_fin)}</span>`;
    if (l.categorie === "maintenant") return `<span class="parc-tag parc-tag--ok">Tournable depuis le ${jjmmaaaa(l.date_7t)}</span>`;
    return `<span class="parc-tag">Tournable le ${jjmmaaaa(l.date_7t)}</span>`;
  }
  function carte(l, sansClient) {
    const eq = l.equipements || [];
    const tous = filtre.commercial === "tous" && estManager();
    return `<article class="parc-ct parc-ct--${esc(l.statut)} ${l.sortie ? "parc-ct--resilie" : ""}" data-ct="${esc(l.id)}">
      <div class="parc-ct__head">
        <div class="parc-ct__qui">
          ${sansClient ? "" : `<b>${esc(l.client_nom)}</b>`}
          <span class="parc-ct__sous">${tous ? esc(prenom(l.commercial_id)) + " · " : ""}${esc((l.familles || []).join(", ") || "Équipement non détaillé")}${l.numero_contrat ? " · n° " + esc(l.numero_contrat) : ""}</span>
        </div>
        <div class="parc-ct__pot">${l.potentiel != null ? `<b>${eur(l.potentiel)}</b><small>potentiel HT</small>` : `<small>Loyer non communiqué</small>`}</div>
      </div>
      <div class="parc-ct__faits">
        <span><small>Loyer machine</small>${eur(l.loyer_machine)}${l.loyer_machine != null ? "<i> / trim.</i>" : ""}</span>
        <span><small>Loyer SAV</small>${eur(l.loyer_sav)}${l.loyer_sav != null ? "<i> / trim.</i>" : ""}</span>
        <span><small>Début</small>${jjmmaaaa(l.date_debut)}</span>
        <span><small>Trimestres réalisés</small>${l.trimestres_realises} sur ${trim(l.duree_trimestres)}${l.duree_estimee ? "<i> (durée estimée)</i>" : ""}</span>
      </div>
      <div class="parc-ct__quand">${quand(l)}<span class="parc-ct__8">Rotation normale le ${jjmmaaaa(l.date_8t)}</span></div>
      <div class="parc-ct__suivi">
        <select class="fdr-in parc-statut" data-statut="${esc(l.id)}" aria-label="Statut de suivi">
          ${STATUTS.map(([k, lib]) => `<option value="${k}" ${l.statut === k ? "selected" : ""}>${lib}</option>`).join("")}
        </select>
        <input class="fdr-in" data-note="${esc(l.id)}" value="${esc(l.note)}" placeholder="Note" aria-label="Note">
        <select class="fdr-in parc-sortie ${l.sortie ? "parc-sortie--on" : ""}" data-sortie="${esc(l.id)}" aria-label="Sortir du planning" title="Résilié, client perdu ou qui ne prolongera pas : le contrat sort du planning">
          <option value="">Dans le planning</option>
          ${SORTIES.map(([k, lib]) => `<option value="${k}" ${l.sortie === k ? "selected" : ""}>${lib}</option>`).join("")}
        </select>
      </div>
      ${eq.length ? `<details class="parc-eq"><summary>${eq.length} équipement${eq.length > 1 ? "s" : ""}</summary>
        <ul>${eq.map(e => `<li><span>${esc(e.libelle)}</span><em>${esc(e.famille)} · n° ${esc(e.matricule)}${e.ville ? " · " + esc(e.ville) : ""}</em></li>`).join("")}</ul></details>` : ""}
    </article>`;
  }

  /* ============================================================
     Onglet Planning
     ============================================================ */
  function section(cle, titre, liste, classe) {
    const pot = somme(liste, "potentiel");
    const ouvert = ouverts.has(cle);
    return `<section class="fdr-bloc parc-sec ${classe || ""}" id="parcSec-${cle}">
      <button type="button" class="parc-sec__h" data-sec="${cle}" aria-expanded="${ouvert}">
        <span class="parc-sec__t">${esc(titre)}</span>
        <span class="parc-sec__n">${liste.length} contrat${liste.length > 1 ? "s" : ""}</span>
        <span class="parc-sec__p">${pot ? eur(pot) : "—"}</span>
        <span class="parc-sec__c">${ouvert ? "▾" : "▸"}</span>
      </button>
      ${ouvert ? `<div class="parc-liste">${liste.map(l => carte(l)).join("") || `<div class="fdr-vide">Aucun contrat.</div>`}</div>` : ""}
    </section>`;
  }
  function vuePlanning() {
    const tout = filtrees();
    const L = tout.filter(actif);
    const resilies = tout.filter(l => l.sortie).sort((a, b) => String(a.client_nom).localeCompare(String(b.client_nom)));
    const mois = moisPlanning();
    const maintenant = L.filter(l => l.categorie === "maintenant").sort((a, b) => a.date_7t.localeCompare(b.date_7t));
    const periode = L.filter(l => l.categorie === "periode");
    const rnv = L.filter(l => l.categorie === "renouvellement").sort((a, b) => a.date_fin.localeCompare(b.date_fin));
    const parMois = mois.map(m => ({ m, liste: periode.filter(l => l.mois_rotation === m).sort((a, b) => a.date_7t.localeCompare(b.date_7t)) }));
    const max = Math.max(1, ...parMois.map(x => somme(x.liste, "potentiel")));
    const potPeriode = somme(periode, "potentiel") + somme(maintenant, "potentiel");
    return `
      <div class="fdr-kpis parc-kpis">
        <div class="fdr-kpi"><div class="fdr-kpi__v">${maintenant.length}</div><div class="fdr-kpi__l">Tournables dès maintenant</div></div>
        <div class="fdr-kpi"><div class="fdr-kpi__v">${periode.length}</div><div class="fdr-kpi__l">Deviennent tournables sur 12 mois</div></div>
        <div class="fdr-kpi"><div class="fdr-kpi__v">${eur(potPeriode)}</div><div class="fdr-kpi__l">Potentiel total HT (loyers connus)</div></div>
      </div>
      <section class="fdr-bloc">
        <div class="fdr-bloc__h"><h3>Calendrier des rotations</h3><span class="muted" style="margin:0">potentiel HT par mois</span></div>
        <div class="parc-cal">
          <button type="button" class="parc-cal__m parc-cal__m--now" data-aller="maintenant"><b>Maintenant</b><span>${maintenant.length}</span><small>${somme(maintenant, "potentiel") ? eur(somme(maintenant, "potentiel")) : "—"}</small></button>
          ${parMois.map(x => { const p = somme(x.liste, "potentiel"); return `
          <button type="button" class="parc-cal__m" data-aller="${x.m}">
            <b>${esc(libMois(x.m, true))}</b><span>${x.liste.length}</span>
            <i class="parc-cal__bar"><i style="height:${Math.round(p / max * 100)}%"></i></i>
            <small>${p ? eur(p) : "—"}</small></button>`; }).join("")}
        </div>
      </section>
      ${section("maintenant", "Tournable dès maintenant", maintenant, "parc-sec--now")}
      ${parMois.map(x => section(x.m, libMois(x.m).replace(/^./, c => c.toUpperCase()), x.liste)).join("")}
      ${section("rnv", "Renouvellements : fin de durée dans la période", rnv, "parc-sec--rnv")}
      ${resilies.length ? section("resilies", "Sortis du planning : résiliés, perdus, sans suite", resilies, "parc-sec--resilie") : ""}`;
  }

  /* ============================================================
     Onglet Parc (par client)
     ============================================================ */
  function vueParc() {
    const L = filtrees();
    const parClient = new Map();
    L.forEach(l => { const k = l.client_code || l.client_nom; if (!parClient.has(k)) parClient.set(k, []); parClient.get(k).push(l); });
    const clients = Array.from(parClient.values());
    const visibles = clients.slice(0, pages * PAR_PAGE);
    const options = commerciaux().filter(c => c.id !== LIBRE);
    return `
      <div class="fdr-kpis parc-kpis">
        <div class="fdr-kpi"><div class="fdr-kpi__v">${new Set(L.filter(l => l.client_code).map(l => l.client_code)).size}</div><div class="fdr-kpi__l">Clients · ${nbEquip(L)} équipements</div></div>
        <div class="fdr-kpi"><div class="fdr-kpi__v">${eur(L.reduce((s, l) => s + Number(l.loyer_machine || 0), 0))}</div><div class="fdr-kpi__l">Loyers machine HT / trimestre</div></div>
        <div class="fdr-kpi"><div class="fdr-kpi__v">${eur(L.reduce((s, l) => s + Number(l.loyer_sav || 0), 0))}</div><div class="fdr-kpi__l">Loyers SAV HT / trimestre</div></div>
      </div>
      ${visibles.map(cts => {
        const c = cts[0];
        return `<section class="fdr-bloc parc-client">
          <div class="parc-client__h">
            <div><h3>${esc(c.client_nom)}</h3>
              <span class="muted" style="margin:0">${c.client_code ? "Client n° " + esc(c.client_code) + " · " : ""}${esc(prenom(c.commercial_id))} · ${nbEquip(cts)} équipement${nbEquip(cts) > 1 ? "s" : ""}</span></div>
            ${estManager() && c.client_code ? `<label class="parc-reaff">Commercial
              <select class="fdr-in" data-reaff="${esc(c.client_code)}">
                ${options.map(o => `<option value="${o.id}" ${o.id === c.commercial_id ? "selected" : ""}>${esc(o.nom)}</option>`).join("")}
                <option value="${LIBRE}" ${c.commercial_id ? "" : "selected"}>Secteur libre</option>
              </select></label>` : ""}
          </div>
          <div class="parc-liste">${cts.map(l => carte(l, true)).join("")}</div>
        </section>`;
      }).join("") || `<div class="fdr-vide">Aucun client ne correspond.</div>`}
      ${clients.length > visibles.length ? `<button type="button" class="fdr-btn parc-plus" id="parcPlus">Afficher la suite (${clients.length - visibles.length} clients)</button>` : ""}`;
  }

  /* ============================================================
     Onglet Équipe (responsable) : totaux par commercial et par mois
     ============================================================ */
  function vueEquipe() {
    const mois = moisPlanning();
    const t = filtre.famille ? lignes.filter(l => (l.familles || []).includes(filtre.famille)) : lignes;
    const rangs = commerciaux().map(c => ({ c, L: t.filter(l => (l.commercial_id || LIBRE) === c.id) }));
    rangs.push({ c: { id: "total", nom: "Total agence" }, L: t });
    const cell = (L, m) => { const p = somme(L.filter(l => l.categorie === "periode" && l.mois_rotation === m), "potentiel"); return p ? eur(p) : "—"; };
    const options = commerciaux().filter(c => c.id !== LIBRE);
    return `
      <section class="fdr-bloc">
        <div class="fdr-bloc__h"><h3>Totaux par commercial</h3></div>
        <div class="parc-table"><table>
          <thead><tr><th>Commercial</th><th>Clients</th><th>Équip.</th><th>Loyer machine</th><th>Loyer SAV</th><th>Tournables maintenant</th><th>Tournables sur 12 mois</th><th>Sortis du planning</th><th>Potentiel 12 mois</th></tr></thead>
          <tbody>${rangs.map(r => `<tr class="${r.c.id === "total" ? "parc-total" : ""}">
            <th>${esc(r.c.nom)}</th>
            <td>${new Set(r.L.filter(l => l.client_code).map(l => l.client_code)).size}</td>
            <td>${nbEquip(r.L)}</td>
            <td>${eur(r.L.reduce((s, l) => s + Number(l.loyer_machine || 0), 0))}</td>
            <td>${eur(r.L.reduce((s, l) => s + Number(l.loyer_sav || 0), 0))}</td>
            <td>${r.L.filter(l => actif(l) && l.categorie === "maintenant").length}</td>
            <td>${r.L.filter(l => actif(l) && l.categorie === "periode").length}</td>
            <td>${r.L.filter(l => l.sortie).length}</td>
            <td><b>${eur(somme(r.L.filter(l => l.categorie === "periode" || l.categorie === "maintenant"), "potentiel"))}</b></td>
          </tr>`).join("")}</tbody></table></div>
      </section>
      <section class="fdr-bloc">
        <div class="fdr-bloc__h"><h3>Potentiel HT par mois</h3></div>
        <div class="parc-table"><table>
          <thead><tr><th>Commercial</th>${mois.map(m => `<th>${esc(libMois(m, true))}</th>`).join("")}</tr></thead>
          <tbody>${rangs.map(r => `<tr class="${r.c.id === "total" ? "parc-total" : ""}"><th>${esc(r.c.nom)}</th>${mois.map(m => `<td>${cell(r.L, m)}</td>`).join("")}</tr>`).join("")}</tbody>
        </table></div>
      </section>
      <section class="fdr-bloc">
        <div class="fdr-bloc__h"><h3>Réaffecter un portefeuille</h3></div>
        <p class="muted">Tous les clients d'un commercial passent à un autre. Pour un seul client, utilisez la liste « Commercial » dans l'onglet Parc.</p>
        <form class="fdr-ajout" id="parcPortefeuille">
          <select class="fdr-in grow" name="de" aria-label="Portefeuille de">${commerciaux().map(o => `<option value="${o.id}">De : ${esc(o.nom)}</option>`).join("")}</select>
          <select class="fdr-in grow" name="vers" aria-label="Vers">${options.map(o => `<option value="${o.id}">Vers : ${esc(o.nom)}</option>`).join("")}<option value="${LIBRE}">Vers : Secteur libre</option></select>
          <button class="fdr-btn fdr-btn--primaire" type="submit">Réaffecter</button>
        </form>
      </section>`;
  }

  /* ============================================================
     Barre, filtres et dessin
     ============================================================ */
  function onglets() {
    const o = [["planning", "📅 Planning"], ["parc", "🖨️ Parc"]];
    if (estManager()) o.push(["equipe", "👥 Équipe"]);
    return o;
  }
  function dessinerBarre() {
    const nav = $("#parcTabs"); if (!nav) return;
    nav.innerHTML = onglets().map(([id, l]) => `<button class="tab ${id === onglet ? "tab--active" : ""}" data-parc-tab="${id}">${esc(l)}</button>`).join("");
    $$("[data-parc-tab]", nav).forEach(b => b.addEventListener("click", () => montrer(b.dataset.parcTab)));
    const who = $("#parcWho"); if (who) who.hidden = !estManager() || onglet === "equipe";
    const sel = $("#parcWhoSel");
    if (sel && estManager()) {
      sel.innerHTML = `<option value="tous">Tous</option>` + commerciaux().map(c => `<option value="${c.id}">${esc(c.nom)}</option>`).join("");
      sel.value = filtre.commercial;
    }
    const fam = $("#parcFamille");
    if (fam) { fam.innerHTML = `<option value="">Toutes les familles</option>` + familles().map(f => `<option>${esc(f)}</option>`).join(""); fam.value = filtre.famille; }
    const rech = $("#parcRecherche"); if (rech) rech.hidden = onglet === "equipe";
  }
  function dessiner() {
    const el = $("#parcBody"); if (!el) return;
    el.innerHTML = onglet === "equipe" && estManager() ? vueEquipe() : onglet === "parc" ? vueParc() : vuePlanning();
  }
  function montrer(id) {
    onglet = id; pages = 1;
    dessinerBarre(); dessiner();
    try { history.replaceState(null, "", location.pathname + location.search + "#parc/" + id); } catch (e) { /* ignoré */ }
  }

  /* ============================================================
     Écritures : statut, note, réaffectation
     ============================================================ */
  async function enregistrer(id, patch) {
    etat("Enregistrement…");
    try {
      await q(sb().from("parc_contrats").update(patch).eq("id", id));
      const l = lignes.find(x => x.id === id); if (l) Object.assign(l, patch);
      etat("Enregistré ✓");
      return true;
    } catch (e) { etat("Non enregistré ✕", true); toast(erreur(e)); return false; }
  }
  async function reaffecter(params, message) {
    etat("Enregistrement…");
    try {
      await q(sb().rpc("parc_reaffecter", params));
      await charger();
      etat("Enregistré ✓"); toast(message);
      dessinerBarre(); dessiner();
    } catch (e) { etat("Non enregistré ✕", true); toast(erreur(e)); dessiner(); }
  }
  async function surChangement(ev) {
    const el = ev.target;
    if (el.dataset.statut) {
      if (await enregistrer(el.dataset.statut, { statut: el.value })) {
        const y = window.scrollY; dessiner(); window.scrollTo({ top: y });
      } else dessiner();
    } else if (el.dataset.sortie) {
      await enregistrer(el.dataset.sortie, { sortie: el.value || null, resilie: false });
      const y = window.scrollY; dessiner(); window.scrollTo({ top: y });
    } else if (el.dataset.note) {
      await enregistrer(el.dataset.note, { note: el.value.trim() || null });
    } else if (el.dataset.reaff) {
      const vers = el.value === LIBRE ? null : el.value;
      const nom = el.closest(".parc-client").querySelector("h3").textContent;
      if (!confirm(`Passer ${nom} à ${vers ? nomDe(vers) : "Secteur libre"} ?`)) return dessiner();
      reaffecter({ _client_code: el.dataset.reaff, _vers: vers }, "Client réaffecté");
    }
  }
  function surClic(ev) {
    const sec = ev.target.closest("[data-sec]");
    if (sec) {
      const k = sec.dataset.sec; ouverts.has(k) ? ouverts.delete(k) : ouverts.add(k);
      const y = window.scrollY; dessiner(); window.scrollTo({ top: y });
      return;
    }
    const aller = ev.target.closest("[data-aller]");
    if (aller) {
      ouverts.add(aller.dataset.aller); dessiner();
      const cible = document.getElementById("parcSec-" + aller.dataset.aller);
      if (cible) cible.scrollIntoView({ behavior: "smooth", block: "start" });
      return;
    }
    if (ev.target.id === "parcPlus") { pages++; const y = window.scrollY; dessiner(); window.scrollTo({ top: y }); }
  }
  function surEnvoi(ev) {
    if (ev.target.id !== "parcPortefeuille") return;
    ev.preventDefault();
    const fd = new FormData(ev.target);
    const de = fd.get("de"), vers = fd.get("vers");
    if (de === vers) { toast("Choisissez deux commerciaux différents"); return; }
    const n = new Set(lignes.filter(l => (l.commercial_id || LIBRE) === de).map(l => l.client_code)).size;
    const nom = id => id === LIBRE ? "Secteur libre" : nomDe(id);
    if (!confirm(`Passer les ${n} clients de ${nom(de)} à ${nom(vers)} ?`)) return;
    reaffecter({ _de: de === LIBRE ? null : de, _vers: vers === LIBRE ? null : vers, _portefeuille: true }, "Portefeuille réaffecté");
  }

  /* ============================================================
     Navigation : vue plein écran
     ============================================================ */
  async function ouvrir(id) {
    if (window.RexCommando && document.body.classList.contains("cmd-mode")) window.RexCommando.close();
    if (window.RexFdr && document.body.classList.contains("fdr-mode")) window.RexFdr.fermer();
    document.body.classList.add("parc-mode");
    $("#parcView").hidden = false;
    window.scrollTo({ top: 0 });
    $("#parcBody").innerHTML = `<div class="fdr-vide">Chargement…</div>`;
    try {
      await charger();
      if (!ouverts.size) {
        // Par défaut, le premier mois du planning qui contient des contrats est déplié.
        const premier = moisPlanning().find(m => lignes.some(l => l.mois_rotation === m));
        if (premier) ouverts.add(premier);
      }
      montrer(id && onglets().some(o => o[0] === id) ? id : onglet);
    } catch (e) {
      $("#parcBody").innerHTML = `<div class="fdr-note" style="background:var(--danger-bg);color:var(--danger)">Erreur de chargement : ${esc(erreur(e))}</div>`;
    }
  }
  function fermer() {
    document.body.classList.remove("parc-mode");
    const v = $("#parcView"); if (v) v.hidden = true;
    try { history.replaceState(null, "", location.pathname + location.search); } catch (e) { /* ignoré */ }
  }
  function wire() {
    if (wired) return; wired = true;
    const b = $("#btnParc"); if (b) b.addEventListener("click", () => document.body.classList.contains("parc-mode") ? fermer() : ouvrir());
    const back = $("#parcBack"); if (back) back.addEventListener("click", fermer);
    // Ouvrir un autre onglet plein écran referme celui-ci.
    ["#btnCommando", "#btnFdr"].forEach(s => { const x = $(s); if (x) x.addEventListener("click", () => { if (document.body.classList.contains("parc-mode")) fermer(); }, true); });
    const sel = $("#parcWhoSel"); if (sel) sel.addEventListener("change", () => { filtre.commercial = sel.value; pages = 1; dessiner(); });
    const fam = $("#parcFamille"); if (fam) fam.addEventListener("change", () => { filtre.famille = fam.value; pages = 1; dessiner(); });
    const rech = $("#parcRecherche"); if (rech) rech.addEventListener("input", () => { filtre.q = rech.value; pages = 1; dessiner(); });
    const body = $("#parcBody");
    body.addEventListener("change", surChangement);
    body.addEventListener("click", surClic);
    body.addEventListener("submit", surEnvoi);
  }

  /* ---------- Démarrage (appelé par app.js après connexion) ---------- */
  async function onBoot() {
    const me = moi();
    const btn = $("#btnParc");
    if (!me || !sb()) { if (btn) btn.hidden = true; return; }
    try {
      const { data: r } = await sb().rpc("parc_mon_acces");
      acces = r ? { role: r } : null;
    } catch (e) { acces = null; }
    if (btn) btn.hidden = !acces;
    if (!acces) return;
    wire();
    const h = /^#parc(?:\/([\w-]+))?/.exec(location.hash || "");
    if (h) ouvrir(h[1] || null);
  }

  window.RexParc = { onBoot, ouvrir, fermer };
})();

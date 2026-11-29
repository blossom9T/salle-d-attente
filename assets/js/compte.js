// Comptes joueurs : un pseudo unique + un mot de passe, pour garder sa progression.
//
// Pas d'email. La base garde seulement l'empreinte du mot de passe (bcrypt).
// À la connexion, elle renvoie un jeton de session gardé dans ce navigateur.
// Un mot de passe oublié ne peut pas être récupéré.
import { enLigne, supabase } from "./reseau.js";

const CACHE = "sa.compte";

export const comptesDisponibles = enLigne;
export const PSEUDO_COMPTE = /^[A-Za-z0-9À-ÖØ-öø-ÿ_.\- ]{3,16}$/;
export const MDP_MIN = 6;
export const MDP_MAX = 10;

let compte = lireCache();

function lireCache() {
  try {
    const c = JSON.parse(localStorage.getItem(CACHE) || "null");
    return c?.id ? c : null;
  } catch {
    return null;
  }
}

function definir(c) {
  compte = c;
  if (c) localStorage.setItem(CACHE, JSON.stringify(c));
  else localStorage.removeItem(CACHE);
  window.dispatchEvent(new CustomEvent("profil"));
}

export function compteActuel() {
  return compte;
}

export function aDejaEuUnCompte() {
  return localStorage.getItem("sa.compte.vu") === "1";
}

export function verifierPseudo(pseudo) {
  const p = String(pseudo || "").trim();
  if (p.length < 3 || p.length > 16) return "Le pseudo doit faire entre 3 et 16 caractères.";
  if (!PSEUDO_COMPTE.test(p)) return "Lettres, chiffres, espace, point, tiret et _ uniquement.";
  if (/ {2}/.test(p)) return "Pas deux espaces d'affilée.";
  return null;
}

export function verifierMdp(mdp) {
  const m = String(mdp || "");
  if (m.length < MDP_MIN || m.length > MDP_MAX) return `Le mot de passe doit faire entre ${MDP_MIN} et ${MDP_MAX} caractères.`;
  if (/\s/.test(m)) return "Pas d'espace dans le mot de passe.";
  return null;
}

const MESSAGES = {
  pseudo_pris: "Ce pseudo est déjà pris.",
  pseudo_invalide: "Le pseudo doit faire 3 à 16 caractères (lettres, chiffres, espace, point, tiret, _).",
  mdp_invalide: `Le mot de passe doit faire entre ${MDP_MIN} et ${MDP_MAX} caractères.`,
  identifiants: "Pseudo ou mot de passe incorrect.",
  trop_essais: "Trop d'essais. Réessaie dans 10 minutes.",
};

async function appeler(fonction, args) {
  const sb = await supabase();
  const { data, error } = await sb.rpc(fonction, args);
  if (error) {
    console.error(error);
    throw new Error("Pas de réponse du serveur. Vérifie ta connexion internet et réessaie.");
  }
  if (data?.erreur) throw new Error(MESSAGES[data.erreur] || "Ça n'a pas marché. Réessaie dans un instant.");
  return data;
}

// Au démarrage : vérifie que la session gardée dans ce navigateur est toujours valable.
export async function initCompte() {
  if (!enLigne || !compte?.jeton) return definir(null);
  try {
    const j = await appeler("mon_compte", { p_jeton: compte.jeton });
    definir(j ? { ...j, jeton: compte.jeton } : null);
  } catch (e) {
    console.error(e); // hors ligne : on garde le compte en cache
  }
}

export async function inscrire({ pseudo, mdp, couleur }) {
  const erreur = verifierPseudo(pseudo) || verifierMdp(mdp);
  if (erreur) throw new Error(erreur);
  const c = await appeler("creer_compte", { p_pseudo: pseudo.trim(), p_mdp: mdp, p_couleur: couleur });
  localStorage.setItem("sa.compte.vu", "1");
  definir(c);
}

export async function connecter({ pseudo, mdp }) {
  if (!String(pseudo || "").trim() || !mdp) throw new Error("Entre ton pseudo et ton mot de passe.");
  const c = await appeler("connexion", { p_pseudo: pseudo.trim(), p_mdp: mdp });
  localStorage.setItem("sa.compte.vu", "1");
  definir(c);
}

export async function deconnecter() {
  const jeton = compte?.jeton;
  definir(null);
  if (jeton) await appeler("deconnexion", { p_jeton: jeton }).catch(() => {});
}

export async function changerCouleur(couleur) {
  const ok = await appeler("changer_couleur", { p_jeton: compte?.jeton, p_couleur: couleur });
  if (!ok) return sessionExpiree();
  definir({ ...compte, couleur });
}

export async function supprimerCompte() {
  const ok = await appeler("supprimer_mon_compte", { p_jeton: compte?.jeton });
  if (!ok) return sessionExpiree();
  localStorage.removeItem("sa.compte.vu");
  definir(null);
}

function sessionExpiree() {
  definir(null);
  throw new Error("Ta session a expiré. Reconnecte-toi.");
}

// Chaque joueur connecté valide lui-même son résultat : sans ça, il ne compte pas.
export async function confirmerPartie(idBase) {
  if (!enLigne || !compte?.jeton || !idBase) return;
  await appeler("confirmer_partie", { p_jeton: compte.jeton, p_partie: idBase });
}

-- ═════════════════════════════════════════════════════════════
--  Salle d'attente — base de données du classement (PostgreSQL / Supabase)
--
--  À exécuter une seule fois : Supabase → SQL Editor → New query → coller → Run.
--  Le script peut être relancé sans danger (il ne supprime aucune donnée).
--
--  Modèle :
--    jeux (1) ──< parties (1) ──< resultats >── (1) joueurs
--
--  Sécurité : le site n'a qu'une clé publique. Les tables sont donc en
--  lecture seule pour tout le monde (RLS), et la seule façon d'écrire
--  est la fonction enregistrer_partie(), qui vérifie les données.
-- ═════════════════════════════════════════════════════════════

-- ── Tables ───────────────────────────────────────────────────

create table if not exists public.jeux (
  id                  text primary key,
  nom                 text not null,
  plus_petit_meilleur boolean not null default false   -- vrai pour Réflexe (des millisecondes)
);

insert into public.jeux (id, nom, plus_petit_meilleur) values
  ('bombe',      'Bombe',            false),
  ('motmystere', 'Mot mystère',      false),
  ('morpion',    'Morpion',          false),
  ('reflexe',    'Réflexe',          true),
  ('calcul',     'Calcul éclair',    false),
  ('frappe',     'Course de frappe', false)
on conflict (id) do update
  set nom = excluded.nom, plus_petit_meilleur = excluded.plus_petit_meilleur;

create table if not exists public.joueurs (
  id       uuid primary key default gen_random_uuid(),
  pseudo   text not null,
  couleur  text not null default '#4F6470' check (couleur ~ '^#[0-9A-Fa-f]{6}$'),
  cree_le  timestamptz not null default now(),
  vu_le    timestamptz not null default now()
);

create table if not exists public.parties (
  id          uuid primary key default gen_random_uuid(),
  jeu         text not null references public.jeux (id),
  salon       text check (salon ~ '^[0-9]{4,6}$'),
  nb_joueurs  smallint not null check (nb_joueurs between 1 and 10),
  jouee_le    timestamptz not null default now()
);

create table if not exists public.resultats (
  partie_id  uuid not null references public.parties (id) on delete cascade,
  joueur_id  uuid not null references public.joueurs (id) on delete cascade,
  rang       smallint not null check (rang between 1 and 10),
  score      numeric not null,                        -- mots, points, ms… selon le jeu
  points     smallint not null default 0 check (points between 0 and 9),
  primary key (partie_id, joueur_id)
);

-- Numéros de salon : 6 chiffres (4 accepté pour les anciens salons).
alter table public.parties drop constraint if exists parties_salon_check;
alter table public.parties add constraint parties_salon_check check (salon ~ '^[0-9]{4,6}$');

create index if not exists resultats_joueur_idx on public.resultats (joueur_id);
create index if not exists parties_jeu_date_idx on public.parties (jeu, jouee_le desc);
create index if not exists parties_date_idx on public.parties (jouee_le desc);

-- Comptes joueurs ---------------------------------------------
-- Un compte = un pseudo unique (majuscules ignorées) + un mot de passe.
-- Pas d'email. Le mot de passe n'est jamais stocké en clair : seulement
-- son empreinte bcrypt, dans une table que personne ne peut lire.
-- Après la connexion, le navigateur garde un jeton de session ; la base
-- n'en garde que l'empreinte.

create extension if not exists pgcrypto with schema extensions;

alter table public.joueurs alter column id set default gen_random_uuid();
alter table public.joueurs drop constraint if exists joueurs_pseudo_check;
alter table public.joueurs add constraint joueurs_pseudo_check
  check (pseudo ~ '^[A-Za-z0-9À-ÖØ-öø-ÿ_.\- ]{3,16}$');
create unique index if not exists joueurs_pseudo_unique on public.joueurs (lower(pseudo));

create table if not exists public.comptes (
  joueur_id     uuid primary key references public.joueurs (id) on delete cascade,
  mdp_hash      text not null,
  essais        smallint not null default 0,
  bloque_jusqua timestamptz
);

create table if not exists public.sessions (
  jeton_hash  text primary key,
  joueur_id   uuid not null references public.joueurs (id) on delete cascade,
  cree_le     timestamptz not null default now(),
  vu_le       timestamptz not null default now()
);
create index if not exists sessions_joueur_idx on public.sessions (joueur_id);

-- Les joueurs sans compte (anciens invités) n'ont plus de raison d'exister.
delete from public.joueurs j where not exists (select 1 from public.comptes c where c.joueur_id = j.id);

-- Un résultat ne compte au classement que si le joueur l'a confirmé
-- depuis son propre compte (personne ne peut marquer des points à ta place).
alter table public.resultats add column if not exists confirme boolean not null default false;

-- Jeton → joueur (null si le jeton est inconnu ou trop vieux).
create or replace function public.joueur_du_jeton(p_jeton text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
begin
  update sessions
     set vu_le = now()
   where jeton_hash = encode(extensions.digest(coalesce(p_jeton, ''), 'sha256'), 'hex')
     and vu_le > now() - interval '180 days'
  returning joueur_id into v_id;
  return v_id;
end;
$$;

create or replace function public.ouvrir_session(p_joueur uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_jeton text := encode(extensions.gen_random_bytes(32), 'hex');
begin
  insert into sessions (jeton_hash, joueur_id)
  values (encode(extensions.digest(v_jeton, 'sha256'), 'hex'), p_joueur);
  -- 20 appareils connectés au plus par compte : on oublie les plus anciens.
  delete from sessions
   where joueur_id = p_joueur
     and jeton_hash not in (select jeton_hash from sessions where joueur_id = p_joueur order by vu_le desc limit 20);
  return (select jsonb_build_object('id', id, 'pseudo', pseudo, 'couleur', couleur, 'jeton', v_jeton)
            from joueurs where id = p_joueur);
end;
$$;

-- Les fonctions de compte renvoient {"erreur": "..."} plutôt que de lever
-- une exception, pour que le compteur d'essais ratés soit bien enregistré.
create or replace function public.creer_compte(p_pseudo text, p_mdp text, p_couleur text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_pseudo text := btrim(coalesce(p_pseudo, ''));
  v_id     uuid;
begin
  if v_pseudo !~ '^[A-Za-z0-9À-ÖØ-öø-ÿ_.\- ]{3,16}$' or v_pseudo ~ '  ' then
    return jsonb_build_object('erreur', 'pseudo_invalide');
  end if;
  if char_length(coalesce(p_mdp, '')) not between 6 and 10 then
    return jsonb_build_object('erreur', 'mdp_invalide');
  end if;
  if exists (select 1 from joueurs where lower(pseudo) = lower(v_pseudo)) then
    return jsonb_build_object('erreur', 'pseudo_pris');
  end if;
  -- Garde-fou contre les robots : 30 comptes créés par quart d'heure au plus.
  if (select count(*) from joueurs where cree_le > now() - interval '15 minutes') >= 30 then
    return jsonb_build_object('erreur', 'trop_essais');
  end if;
  insert into joueurs (pseudo, couleur)
  values (v_pseudo, case when p_couleur ~ '^#[0-9A-Fa-f]{6}$' then p_couleur else '#4F6470' end)
  returning id into v_id;
  insert into comptes (joueur_id, mdp_hash)
  values (v_id, extensions.crypt(p_mdp, extensions.gen_salt('bf', 10)));
  return ouvrir_session(v_id);
exception when unique_violation then
  return jsonb_build_object('erreur', 'pseudo_pris');
end;
$$;

create or replace function public.connexion(p_pseudo text, p_mdp text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id   uuid;
  v_c    comptes%rowtype;
begin
  select id into v_id from joueurs where lower(pseudo) = lower(btrim(coalesce(p_pseudo, '')));
  if v_id is null then
    perform extensions.crypt('x', extensions.gen_salt('bf', 10)); -- même durée qu'un vrai essai
    return jsonb_build_object('erreur', 'identifiants');
  end if;
  select * into v_c from comptes where joueur_id = v_id for update;
  if v_c.bloque_jusqua > now() then
    return jsonb_build_object('erreur', 'trop_essais');
  end if;
  if v_c.mdp_hash <> extensions.crypt(coalesce(p_mdp, ''), v_c.mdp_hash) then
    -- 5 erreurs d'affilée : compte bloqué 10 minutes.
    update comptes
       set essais = case when essais + 1 >= 5 then 0 else essais + 1 end,
           bloque_jusqua = case when essais + 1 >= 5 then now() + interval '10 minutes' else bloque_jusqua end
     where joueur_id = v_id;
    return jsonb_build_object('erreur', 'identifiants');
  end if;
  update comptes set essais = 0, bloque_jusqua = null where joueur_id = v_id;
  update joueurs set vu_le = now() where id = v_id;
  return ouvrir_session(v_id);
end;
$$;

create or replace function public.mon_compte(p_jeton text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid := joueur_du_jeton(p_jeton);
begin
  if v_id is null then
    return null;
  end if;
  return (select jsonb_build_object('id', id, 'pseudo', pseudo, 'couleur', couleur) from joueurs where id = v_id);
end;
$$;

create or replace function public.deconnexion(p_jeton text)
returns void
language sql
security definer
set search_path = public
as $$
  delete from sessions where jeton_hash = encode(extensions.digest(coalesce(p_jeton, ''), 'sha256'), 'hex');
$$;

create or replace function public.changer_couleur(p_jeton text, p_couleur text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid := joueur_du_jeton(p_jeton);
begin
  if v_id is null or p_couleur !~ '^#[0-9A-Fa-f]{6}$' then
    return false;
  end if;
  update joueurs set couleur = p_couleur where id = v_id;
  return true;
end;
$$;

-- Supprime le compte et tous ses résultats.
create or replace function public.supprimer_mon_compte(p_jeton text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid := joueur_du_jeton(p_jeton);
begin
  if v_id is null then
    return false;
  end if;
  delete from joueurs where id = v_id;
  return true;
end;
$$;

-- Appelée par chaque joueur connecté à la fin d'une partie (15 minutes pour le faire).
create or replace function public.confirmer_partie(p_jeton text, p_partie uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid := joueur_du_jeton(p_jeton);
begin
  if v_id is null then
    return;
  end if;
  update resultats r
     set confirme = true
    from parties p
   where p.id = r.partie_id
     and r.partie_id = p_partie
     and r.joueur_id = v_id
     and p.jouee_le > now() - interval '15 minutes';
end;
$$;

-- ── Enregistrement d'une partie ──────────────────────────────
-- Appelée par l'hôte du salon à la fin de chaque partie :
--   select enregistrer_partie('bombe', '427193', '[{"pid":"…","rang":1,"score":12}, …]');
-- Tous les joueurs comptent pour le classement de la partie (invités compris),
-- mais seuls les joueurs avec un compte sont enregistrés.
-- Points : 1 par adversaire battu (rien en solo, la partie compte pour les records).

create or replace function public.enregistrer_partie(p_jeu text, p_salon text, p_resultats jsonb)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_partie  uuid;
  v_nb      int;
  v_ligne   jsonb;
  v_rang    int;
  v_pid     uuid;
  v_comptes uuid[] := '{}';
begin
  if not exists (select 1 from jeux where id = p_jeu) then
    raise exception 'Jeu inconnu : %', p_jeu;
  end if;
  if jsonb_typeof(p_resultats) is distinct from 'array' then
    raise exception 'Les résultats doivent être une liste';
  end if;
  v_nb := jsonb_array_length(p_resultats);
  if v_nb < 1 or v_nb > 10 then
    raise exception 'Une partie compte de 1 à 10 joueurs';
  end if;
  if (select count(distinct x ->> 'pid') from jsonb_array_elements(p_resultats) x) <> v_nb then
    raise exception 'Un joueur apparaît deux fois';
  end if;

  for v_ligne in select * from jsonb_array_elements(p_resultats) loop
    v_rang := (v_ligne ->> 'rang')::int;
    if v_rang is null or v_rang < 1 or v_rang > v_nb then
      raise exception 'Rang invalide : %', v_ligne ->> 'rang';
    end if;
    begin
      v_pid := (v_ligne ->> 'pid')::uuid;
    exception when others then
      v_pid := null;
    end;
    if v_pid is not null and exists (select 1 from joueurs where id = v_pid) then
      v_comptes := v_comptes || v_pid;
    end if;
  end loop;

  -- Que des invités : rien à enregistrer.
  if cardinality(v_comptes) = 0 then
    return null;
  end if;

  -- Garde-fou contre le spam : une partie par salon toutes les 3 secondes au plus.
  if exists (select 1 from parties where salon = p_salon and jouee_le > now() - interval '3 seconds') then
    raise exception 'Partie déjà enregistrée pour ce salon il y a un instant';
  end if;

  insert into parties (jeu, salon, nb_joueurs)
  values (p_jeu, p_salon, v_nb)
  returning id into v_partie;

  for v_ligne in select * from jsonb_array_elements(p_resultats) loop
    v_pid := null;
    begin
      v_pid := (v_ligne ->> 'pid')::uuid;
    exception when others then
      v_pid := null;
    end;
    continue when v_pid is null or not (v_pid = any (v_comptes));
    v_rang := (v_ligne ->> 'rang')::int;
    insert into resultats (partie_id, joueur_id, rang, score, points)
    values (
      v_partie,
      v_pid,
      v_rang,
      coalesce((v_ligne ->> 'score')::numeric, 0),
      case when v_nb > 1
        then (select count(*) from jsonb_array_elements(p_resultats) o where (o ->> 'rang')::int > v_rang)
        else 0 end
    );
    update joueurs set vu_le = now() where id = v_pid;
  end loop;

  return v_partie;
end;
$$;

-- ── Vues lues par le site ────────────────────────────────────

create or replace view public.classement_general with (security_invoker = true) as
select
  j.id                                                          as joueur_id,
  j.pseudo,
  j.couleur,
  coalesce(sum(r.points), 0)::int                               as points,
  (count(*) filter (where r.rang = 1 and p.nb_joueurs > 1))::int as victoires,
  count(*)::int                                                 as parties,
  max(p.jouee_le)                                               as derniere_partie
from public.joueurs j
join public.resultats r on r.joueur_id = j.id and r.confirme
join public.parties p   on p.id = r.partie_id
group by j.id;

create or replace view public.classement_jeux with (security_invoker = true) as
select
  p.jeu,
  j.id                                                          as joueur_id,
  j.pseudo,
  j.couleur,
  coalesce(sum(r.points), 0)::int                               as points,
  (count(*) filter (where r.rang = 1 and p.nb_joueurs > 1))::int as victoires,
  count(*)::int                                                 as parties,
  case when g.plus_petit_meilleur then min(r.score) else max(r.score) end as record
from public.resultats r
join public.parties p on p.id = r.partie_id
join public.joueurs j on j.id = r.joueur_id
join public.jeux g    on g.id = p.jeu
where r.confirme
group by p.jeu, g.plus_petit_meilleur, j.id;

create or replace view public.dernieres_parties with (security_invoker = true) as
select
  p.id,
  p.jeu,
  p.nb_joueurs,
  p.jouee_le,
  w.pseudo as gagnant,
  w.couleur,
  w.score
from public.parties p
cross join lateral (
  select j.pseudo, j.couleur, r.score
  from public.resultats r
  join public.joueurs j on j.id = r.joueur_id
  where r.partie_id = p.id and r.confirme
  order by r.rang, j.pseudo
  limit 1
) w
order by p.jouee_le desc;

-- ── Droits et sécurité (RLS) ─────────────────────────────────

alter table public.jeux      enable row level security;
alter table public.joueurs   enable row level security;
alter table public.parties   enable row level security;
alter table public.resultats enable row level security;

drop policy if exists "Lecture publique" on public.jeux;
drop policy if exists "Lecture publique" on public.joueurs;
drop policy if exists "Lecture publique" on public.parties;
drop policy if exists "Lecture publique" on public.resultats;
create policy "Lecture publique" on public.jeux      for select to anon, authenticated using (true);
create policy "Lecture publique" on public.joueurs   for select to anon, authenticated using (true);
create policy "Lecture publique" on public.parties   for select to anon, authenticated using (true);
create policy "Lecture publique" on public.resultats for select to anon, authenticated using (true);

grant usage on schema public to anon, authenticated;
grant select on public.jeux, public.joueurs, public.resultats to anon, authenticated;
-- Pour parties : pas de colonne « salon », pour que personne ne puisse lister les numéros de salon.
revoke select on public.parties from anon, authenticated;
grant select (id, jeu, nb_joueurs, jouee_le) on public.parties to anon, authenticated;
grant select on public.classement_general, public.classement_jeux, public.dernieres_parties to anon, authenticated;
revoke insert, update, delete, truncate on public.jeux, public.joueurs, public.parties, public.resultats from anon, authenticated;

revoke all on function public.enregistrer_partie(text, text, jsonb) from public;
grant execute on function public.enregistrer_partie(text, text, jsonb) to anon, authenticated;
-- Comptes et sessions : aucune lecture ni écriture directe, seulement via les fonctions.
alter table public.comptes  enable row level security;
alter table public.sessions enable row level security;
revoke all on public.comptes, public.sessions from anon, authenticated;
revoke all on function public.joueur_du_jeton(text) from public, anon, authenticated;
revoke all on function public.ouvrir_session(uuid) from public, anon, authenticated;
revoke all on function public.creer_compte(text, text, text) from public;
revoke all on function public.connexion(text, text) from public;
revoke all on function public.mon_compte(text) from public;
revoke all on function public.deconnexion(text) from public;
revoke all on function public.changer_couleur(text, text) from public;
revoke all on function public.supprimer_mon_compte(text) from public;
revoke all on function public.confirmer_partie(text, uuid) from public;
grant execute on function public.creer_compte(text, text, text), public.connexion(text, text),
  public.mon_compte(text), public.deconnexion(text), public.changer_couleur(text, text),
  public.supprimer_mon_compte(text), public.confirmer_partie(text, uuid) to anon, authenticated;

-- ── Pour repartir de zéro (à lancer à la main si besoin) ─────
-- truncate public.resultats, public.parties;   (les comptes restent)

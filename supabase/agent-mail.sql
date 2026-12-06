-- Agent Mail : validation des brouillons depuis le tableau de bord.
-- À coller une seule fois dans Supabase → SQL Editor → Run, après relecture (après schema.sql).
-- Principes :
--   * L'agent (GitHub Actions) n'a PAS la clé secrète : il appelle deux fonctions avec un jeton à lui,
--     dont seule l'empreinte SHA-256 est rangée ici. Ce jeton ne donne accès qu'à cette table.
--   * L'admin lit les courriers et ne peut écrire que sa décision (ok / non) et un texte corrigé,
--     seulement sur un brouillon, et seulement pour le brouillon qu'il a sous les yeux (code).

create table public.courriers (
  cle text primary key check (cle = lower(cle) and char_length(cle) between 3 and 200),
  code text not null check (code ~ '^AM-[0-9a-f]{4}$'),
  nom text not null check (char_length(nom) <= 200),
  metier text check (char_length(metier) <= 120),
  telephone text check (char_length(telephone) <= 40),
  demo text check (char_length(demo) <= 300),
  objet text not null check (char_length(objet) <= 1000),
  texte text not null check (char_length(texte) <= 20000),
  statut text not null check (statut in ('brouillon', 'approuve', 'envoye', 'annule', 'repondu', 'stop')),
  suite boolean not null default false,              -- vrai : brouillon de réponse à une entreprise qui a répondu
  reponses jsonb not null default '[]'::jsonb check (jsonb_typeof(reponses) = 'array' and pg_column_size(reponses) <= 30000),
  envoye_le timestamptz,
  maj_le timestamptz not null default now(),
  -- Écrit par l'admin depuis le tableau de bord :
  decision text check (decision in ('ok', 'non')),
  decision_code text check (decision_code ~ '^AM-[0-9a-f]{4}$'),
  texte_modifie text check (char_length(texte_modifie) between 20 and 20000),
  decide_le timestamptz
);
alter table public.courriers enable row level security;
revoke all on public.courriers from anon, authenticated;
grant select on public.courriers to authenticated;
grant update (decision, decision_code, texte_modifie, decide_le) on public.courriers to authenticated;
create policy "admin lit les courriers" on public.courriers
  for select to authenticated using (public.est_admin());
-- Décision possible seulement sur un brouillon, et liée au brouillon affiché (même code).
create policy "admin decide des brouillons" on public.courriers
  for update to authenticated
  using (public.est_admin() and statut = 'brouillon')
  with check (public.est_admin() and statut = 'brouillon' and (decision is null or decision_code = code));

-- ---------------------------------------------------------------- Jeton de l'agent
create table public.agent_jetons (
  empreinte text primary key check (empreinte ~ '^[0-9a-f]{64}$'),
  cree_le timestamptz not null default now()
);
alter table public.agent_jetons enable row level security;
revoke all on public.agent_jetons from anon, authenticated;

create or replace function public.agent_autorise(p_jeton text)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select p_jeton is not null and char_length(p_jeton) between 40 and 200 and exists (
    select 1 from public.agent_jetons
    where empreinte = encode(extensions.digest(p_jeton, 'sha256'), 'hex')
  );
$$;
revoke execute on function public.agent_autorise(text) from public, anon, authenticated;

-- Décisions en attente, lues par l'agent au début de chaque passage.
create or replace function public.agent_decisions(p_jeton text)
returns table (cle text, code text, decision text, texte_modifie text)
language plpgsql stable security definer set search_path = ''
as $$
begin
  if not public.agent_autorise(p_jeton) then
    raise exception 'jeton refuse' using errcode = '42501';
  end if;
  return query
    select c.cle, c.code, c.decision, c.texte_modifie
    from public.courriers c
    where c.decision is not null and c.decision_code = c.code and c.statut = 'brouillon';
end;
$$;

-- État complet envoyé par l'agent à la fin de chaque passage. Ne touche jamais aux colonnes de décision,
-- sauf pour les effacer quand le brouillon a changé (nouveau code) : une vieille décision ne s'applique pas
-- à un nouveau brouillon.
create or replace function public.agent_etat(p_jeton text, p_lignes jsonb)
returns integer
language plpgsql security definer set search_path = ''
as $$
declare n integer;
begin
  if not public.agent_autorise(p_jeton) then
    raise exception 'jeton refuse' using errcode = '42501';
  end if;
  if jsonb_typeof(p_lignes) <> 'array' or jsonb_array_length(p_lignes) > 5000 then
    raise exception 'format refuse' using errcode = '22023';
  end if;
  insert into public.courriers as c (cle, code, nom, metier, telephone, demo, objet, texte, statut, suite, reponses, envoye_le, maj_le)
  select lower(l->>'cle'), l->>'code', coalesce(l->>'nom', l->>'cle'), l->>'metier', l->>'telephone', l->>'demo',
         l->>'objet', l->>'texte', l->>'statut', coalesce((l->>'suite')::boolean, false),
         coalesce(l->'reponses', '[]'::jsonb), nullif(l->>'envoye_le', '')::timestamptz, now()
  from jsonb_array_elements(p_lignes) l
  on conflict (cle) do update set
    code = excluded.code, nom = excluded.nom, metier = excluded.metier, telephone = excluded.telephone,
    demo = excluded.demo, objet = excluded.objet, texte = excluded.texte, statut = excluded.statut,
    suite = excluded.suite, reponses = excluded.reponses, envoye_le = excluded.envoye_le,
    -- la date ne bouge que si quelque chose a changé (sinon chaque passage la remettrait à maintenant)
    maj_le = case when c.statut is distinct from excluded.statut or c.code <> excluded.code
                    or c.reponses is distinct from excluded.reponses then now() else c.maj_le end,
    decision      = case when c.code = excluded.code then c.decision      end,
    decision_code = case when c.code = excluded.code then c.decision_code end,
    texte_modifie = case when c.code = excluded.code then c.texte_modifie end,
    decide_le     = case when c.code = excluded.code then c.decide_le     end;
  get diagnostics n = row_count;
  -- Ce que l'agent ne publie plus (échanges de plus de 12 mois) est effacé ici aussi.
  delete from public.courriers c
  where not exists (select 1 from jsonb_array_elements(p_lignes) l where lower(l->>'cle') = c.cle);
  return n;
end;
$$;

-- L'agent appelle avec la clé publique (rôle anon) + son jeton ; personne d'autre n'a de raison de les appeler.
revoke execute on function public.agent_decisions(text) from public, authenticated;
revoke execute on function public.agent_etat(text, jsonb) from public, authenticated;
grant execute on function public.agent_decisions(text) to anon;
grant execute on function public.agent_etat(text, jsonb) to anon;

-- Empreinte du jeton de l'agent (le jeton lui-même va seulement dans le secret GitHub AGENT_JETON) :
-- insert into public.agent_jetons (empreinte) values ('<empreinte sha256 en hexadécimal>');

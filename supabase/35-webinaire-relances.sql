-- =====================================================================
--  Sirius — 35. Webinaire : les relances des follow-up, le classement
--  À lancer APRÈS 32, 33 et 34. Rejouable.
--
--  Relances : quand un sales met un appel en « Follow Up », il choisit
--  quand relancer le prospect (date et heure) et comment : par message
--  ou en le rappelant. Le CRM le lui rappelle à l'heure dite, dans son
--  onglet Relances. Dès que l'appel a un autre résultat (vente, pas
--  intéressé…) ou qu'il est recalé, la relance disparaît d'elle-même.
--
--  Classement : chaque sales voit où il en est par rapport à l'équipe
--  (ventes et taux de closing), sans voir les prospects des autres.
-- =====================================================================

alter table public.webi_rdv
  add column if not exists relance_at   timestamptz,
  add column if not exists relance_type text;
alter table public.webi_rdv drop constraint if exists webi_rdv_relance_type_check;
alter table public.webi_rdv add constraint webi_rdv_relance_type_check
  check (relance_type is null or relance_type in ('message', 'appel'));
create index if not exists webi_rdv_relance on public.webi_rdv (relance_at) where relance_at is not null;

-- Un sales pose la relance de ses propres rendez-vous
-- (la règle « l'issue de ses rendez-vous » s'applique).
grant update (relance_at, relance_type) on public.webi_rdv to authenticated;

-- Le modèle du message de relance, modifiable par un admin.
alter table public.webi_reglages
  add column if not exists msg_relance text not null default
    'Salut {prenom}, c''est {sales} de l''équipe d''Anthony Sirius. Je reviens vers toi suite à notre appel : tu as pu y réfléchir ? Dis-moi si tu as des questions, je suis là.';
grant update (msg_relance) on public.webi_reglages to authenticated;

-- L'heure de l'issue, posée par la base (version de 32), et la relance
-- qui s'efface quand l'appel n'est plus un follow-up.
create or replace function public.webi_rdv_maj()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  if new.issue is distinct from old.issue then
    new.issue_at := case when new.issue = 'a_venir' then null else now() end;
  end if;
  if new.issue <> 'base44' then new.formule := null; end if;
  if new.issue <> 'a_rappeler' then
    new.relance_at := null;
    new.relance_type := null;
  end if;
  return new;
end;
$$;

-- ---------------------------------------------------------------------
--  Le classement de l'équipe : ventes, présents, closing. Aucune donnée
--  de prospect ne sort d'ici.
-- ---------------------------------------------------------------------
create or replace function public.webi_classement()
returns table (user_id uuid, prenom text, nom text, presents bigint, ventes bigint, skool bigint)
language sql stable security definer set search_path = public
as $$
  select w.user_id, w.prenom, w.nom,
         count(*) filter (where v.issue not in ('a_venir', 'pas_venu', 'annule')) as presents,
         count(*) filter (where v.issue = 'base44') as ventes,
         count(*) filter (where v.issue = 'skool') as skool
  from public.webi_sales w
  left join public.webi_rdv v on v.sales_id = w.user_id
  where public.webi_membre()
  group by w.user_id, w.prenom, w.nom;
$$;
revoke all on function public.webi_classement() from public, anon;
grant execute on function public.webi_classement() to authenticated;

notify pgrst, 'reload schema';

-- Vérification
select column_name from information_schema.columns
 where table_schema = 'public' and table_name = 'webi_rdv' and column_name like 'relance%'
 order by 1;

-- =====================================================================
--  Sirius — 32. Le CRM du webinaire (challenge 3 jours)
--  À coller dans Supabase → SQL Editor → New query → Run. Rejouable.
--
--  À la fin du live, Anthony pousse un lien de réservation. Les gens
--  choisissent un créneau entre le dimanche 6 décembre 21 h et le mardi
--  8 décembre 21 h (heure de Paris). L'appel va au sales libre à cette
--  heure-là qui a le MOINS d'appels sur toute la campagne (puis le moins
--  ce jour-là, puis au hasard) : la répartition reste équitable.
--
--  Tout est à part du CRM habituel (tables webi_*) : rien ne se mélange
--  avec les leads Base44 et Skool. Un sales du webinaire est un compte
--  ajouté à webi_sales : soit un membre du CRM (staff), soit un compte
--  « webinaire seul » qui n'est PAS dans staff et ne voit donc aucun lead
--  du CRM habituel.
--
--  Durées : un créneau toutes les 30 min (duree_min), pour un appel
--  annoncé de 20 min (appel_min) : les 10 min qui restent servent de
--  marge si l'appel déborde. pause_min ajoute, si on le veut, un écart
--  minimum entre deux appels d'un même sales (0 = créneaux enchaînés).
--
--  Chaque sales : ses dispos, ses rendez-vous, l'issue de chaque appel.
--  Les administrateurs voient tout.
-- =====================================================================

-- ---------------------------------------------------------------------
--  Réglages de la campagne (une seule ligne)
-- ---------------------------------------------------------------------
create table if not exists public.webi_reglages (
  id          int primary key default 1 check (id = 1),
  debut       timestamptz not null,               -- premier créneau possible
  fin         timestamptz not null,               -- plus aucun appel ne commence après
  duree_min   int not null default 30 check (duree_min between 10 and 120), -- un créneau toutes les…
  appel_min   int not null default 20 check (appel_min between 5 and 120),  -- durée annoncée de l'appel
  preavis_min int not null default 10 check (preavis_min between 0 and 240),
  pause_min   int not null default 0  check (pause_min between 0 and 120), -- écart en plus entre deux appels d'un même sales
  heure_min   int not null default 8  check (heure_min between 0 and 23),   -- grille des dispos (Paris)
  heure_max   int not null default 26 check (heure_max between 1 and 30)    -- 26 = jusqu'à 2 h du matin
);
insert into public.webi_reglages (id, debut, fin)
values (1, '2026-12-06 21:00 Europe/Paris', '2026-12-08 21:00 Europe/Paris')
on conflict (id) do nothing;
-- Pour une base installée avant l'ajout de la durée annoncée.
alter table public.webi_reglages add column if not exists appel_min int not null default 20
  check (appel_min between 5 and 120);

-- ---------------------------------------------------------------------
--  Les sales de la campagne, leurs dispos, les rendez-vous
-- ---------------------------------------------------------------------
create table if not exists public.webi_sales (
  user_id   uuid primary key references auth.users (id) on delete cascade,
  prenom    text not null default '',
  nom       text,
  ajoute_at timestamptz not null default now()
);

-- Membre du webinaire : quelqu'un du CRM, ou un sales du webinaire.
create or replace function public.webi_membre()
returns boolean
language sql stable security definer set search_path = public
as $$
  select public.is_staff()
      or exists (select 1 from public.webi_sales where user_id = auth.uid());
$$;
revoke all on function public.webi_membre() from public, anon;
grant execute on function public.webi_membre() to authenticated;

create table if not exists public.webi_dispos (
  user_id uuid not null references public.webi_sales (user_id) on delete cascade,
  debut   timestamptz not null,
  primary key (user_id, debut)
);

create table if not exists public.webi_rdv (
  id          uuid primary key default gen_random_uuid(),
  created_at  timestamptz not null default now(),
  debut       timestamptz not null,
  fin         timestamptz not null,
  sales_id    uuid references auth.users (id) on delete set null,
  prenom      text not null,
  nom         text,
  email       text,
  telephone   text not null,
  budget      text check (budget in ('oui', 'plus_tard', 'non')),
  page_url    text,
  source      text,
  utm         jsonb,
  issue       text not null default 'a_venir'
              check (issue in ('a_venir', 'pas_venu', 'a_rappeler', 'base44', 'skool', 'refus', 'annule')),
  formule     text check (formule in ('monthly', 'yearly', 'yearly_builder')),
  note        text,
  issue_at    timestamptz,
  updated_at  timestamptz not null default now()
);

-- Un sales n'a qu'un appel par créneau (les annulés libèrent la place).
create unique index if not exists webi_rdv_un_par_creneau
  on public.webi_rdv (sales_id, debut) where issue <> 'annule';
create index if not exists webi_rdv_debut on public.webi_rdv (debut);
create index if not exists webi_rdv_tel on public.webi_rdv (telephone);

-- L'heure de l'issue, posée par la base.
create or replace function public.webi_rdv_maj()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  if new.issue is distinct from old.issue then
    new.issue_at := case when new.issue = 'a_venir' then null else now() end;
  end if;
  if new.issue <> 'base44' then new.formule := null; end if;
  return new;
end;
$$;
drop trigger if exists webi_rdv_maj on public.webi_rdv;
create trigger webi_rdv_maj before update on public.webi_rdv
  for each row execute function public.webi_rdv_maj();

-- ---------------------------------------------------------------------
--  Droits
-- ---------------------------------------------------------------------
alter table public.webi_reglages enable row level security;
alter table public.webi_sales    enable row level security;
alter table public.webi_dispos   enable row level security;
alter table public.webi_rdv      enable row level security;

drop policy if exists "equipe lit les reglages" on public.webi_reglages;
create policy "equipe lit les reglages" on public.webi_reglages
  for select to authenticated using (public.webi_membre());
drop policy if exists "admin regle" on public.webi_reglages;
create policy "admin regle" on public.webi_reglages
  for update to authenticated using (public.is_admin()) with check (public.is_admin());

drop policy if exists "equipe lit les sales" on public.webi_sales;
create policy "equipe lit les sales" on public.webi_sales
  for select to authenticated using (public.webi_membre());
drop policy if exists "admin gere les sales" on public.webi_sales;
create policy "admin gere les sales" on public.webi_sales
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

drop policy if exists "ses dispos" on public.webi_dispos;
create policy "ses dispos" on public.webi_dispos
  for all to authenticated
  using (user_id = auth.uid() or public.is_admin())
  with check (user_id = auth.uid() or public.is_admin());

drop policy if exists "ses rendez-vous" on public.webi_rdv;
create policy "ses rendez-vous" on public.webi_rdv
  for select to authenticated using (sales_id = auth.uid() or public.is_admin());
drop policy if exists "l'issue de ses rendez-vous" on public.webi_rdv;
create policy "l'issue de ses rendez-vous" on public.webi_rdv
  for update to authenticated
  using (sales_id = auth.uid() or public.is_admin())
  with check (sales_id = auth.uid() or public.is_admin());

revoke all on public.webi_reglages, public.webi_sales, public.webi_dispos, public.webi_rdv from anon;
grant select on public.webi_reglages to authenticated;
grant update (debut, fin, duree_min, appel_min, preavis_min, pause_min, heure_min, heure_max) on public.webi_reglages to authenticated;
grant select, insert, delete on public.webi_sales to authenticated;
grant select, insert, delete on public.webi_dispos to authenticated;
grant select on public.webi_rdv to authenticated;
-- Un sales ne change que l'issue, la formule et la note. La réattribution
-- (sales_id) passe par webi_reattribuer, réservée aux administrateurs.
grant update (issue, formule, note) on public.webi_rdv to authenticated;

-- ---------------------------------------------------------------------
--  Les créneaux libres d'un sales
-- ---------------------------------------------------------------------
create or replace function public.webi_libres(p_user uuid)
returns setof timestamptz
language sql stable security definer set search_path = public
as $$
  select d.debut
  from public.webi_dispos d
  join public.webi_sales w on w.user_id = d.user_id
  left join public.staff s on s.user_id = d.user_id
  cross join public.webi_reglages r
  where d.user_id = p_user
    and s.actif is distinct from false          -- un membre du CRM désactivé ne prend plus d'appels
    and d.debut >= r.debut and d.debut < r.fin
    and d.debut >= now() + make_interval(mins => r.preavis_min)
    -- ni le même créneau, ni un appel trop proche : durée + pause de part et d'autre
    and not exists (select 1 from public.webi_rdv v
                    where v.sales_id = d.user_id and v.issue <> 'annule'
                      and v.debut > d.debut - make_interval(mins => r.duree_min + r.pause_min)
                      and v.debut < d.debut + make_interval(mins => r.duree_min + r.pause_min));
$$;
revoke all on function public.webi_libres(uuid) from public, anon, authenticated;

-- Ce que voit le public : les créneaux où au moins un sales est libre.
create or replace function public.webi_creneaux()
returns jsonb
language sql stable security definer set search_path = public
as $$
  select jsonb_build_object(
    'duree',    r.appel_min,
    'creneau',  r.duree_min,
    'debut',    r.debut,
    'fin',      r.fin,
    'creneaux', coalesce((
      select jsonb_agg(x.d order by x.d) from (
        select distinct l as d
        from public.webi_sales w, lateral public.webi_libres(w.user_id) l
      ) x), '[]'::jsonb))
  from public.webi_reglages r where r.id = 1;
$$;

-- ---------------------------------------------------------------------
--  Réserver : le sales est choisi ici
-- ---------------------------------------------------------------------
create or replace function public.webi_reserver(
  p_debut     timestamptz,
  p_prenom    text,
  p_nom       text,
  p_email     text,
  p_telephone text,
  p_budget    text default null,
  p_page_url  text default null,
  p_source    text default null,
  p_utm       jsonb default null
)
returns jsonb
language plpgsql volatile security definer set search_path = public
as $$
declare
  r     public.webi_reglages;
  qui   uuid;
  deja  timestamptz;
  tel   text := regexp_replace(coalesce(p_telephone, ''), '[^0-9+]', '', 'g');
  jour0 timestamptz := date_trunc('day', p_debut at time zone 'Europe/Paris') at time zone 'Europe/Paris';
begin
  if coalesce(btrim(p_prenom), '') = '' or length(p_prenom) > 80 then
    raise exception 'Indique ton prénom.' using errcode = 'P0001';
  end if;
  if length(regexp_replace(tel, '\D', '', 'g')) not between 8 and 15 then
    raise exception 'Ce numéro de téléphone n''est pas valide.' using errcode = 'P0001';
  end if;
  if p_email is not null and btrim(p_email) <> '' and btrim(p_email) !~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception 'Cette adresse e-mail n''est pas valide.' using errcode = 'P0001';
  end if;
  if p_budget is not null and p_budget not in ('oui', 'plus_tard', 'non') then
    p_budget := null;
  end if;

  -- Une réservation à la fois : vérification, choix du sales et
  -- insertion ne se croisent jamais.
  perform pg_advisory_xact_lock(hashtext('rdv:webinaire'));

  -- Un même numéro n'a qu'un appel à venir.
  select v.debut into deja from public.webi_rdv v
   where v.telephone = tel and v.issue = 'a_venir' and v.debut > now() - interval '1 hour'
   limit 1;
  if deja is not null then
    raise exception 'Tu as déjà un appel réservé le % à %. On t''appelle à l''heure prévue.',
      to_char(deja at time zone 'Europe/Paris', 'DD/MM'),
      replace(to_char(deja at time zone 'Europe/Paris', 'HH24:MI'), ':', ' h ')
      using errcode = 'P0001';
  end if;

  select w.user_id into qui
  from public.webi_sales w
  where exists (select 1 from public.webi_libres(w.user_id) l where l = p_debut)
  order by
    -- 1. le moins d'appels sur toute la campagne
    (select count(*) from public.webi_rdv v where v.sales_id = w.user_id and v.issue <> 'annule'),
    -- 2. puis le moins d'appels ce jour-là (heure de Paris)
    (select count(*) from public.webi_rdv v where v.sales_id = w.user_id and v.issue <> 'annule'
       and v.debut >= jour0 and v.debut < jour0 + interval '1 day'),
    random()
  limit 1;

  if qui is null then
    raise exception 'Ce créneau vient d''être pris. Choisis-en un autre.' using errcode = 'P0001';
  end if;

  select * into r from public.webi_reglages where id = 1;

  insert into public.webi_rdv (debut, fin, sales_id, prenom, nom, email, telephone, budget, page_url, source, utm)
  values (p_debut, p_debut + make_interval(mins => r.appel_min), qui,
          left(btrim(p_prenom), 80), left(nullif(btrim(p_nom), ''), 80),
          left(nullif(lower(btrim(p_email)), ''), 160), tel, p_budget,
          left(p_page_url, 500), left(p_source, 200),
          case when jsonb_typeof(p_utm) = 'object' then p_utm end);

  return jsonb_build_object('ok', true, 'debut', p_debut, 'duree', r.appel_min);
end;
$$;

revoke all on function public.webi_creneaux() from public;
revoke all on function public.webi_reserver(timestamptz, text, text, text, text, text, text, text, jsonb) from public;
grant execute on function public.webi_creneaux() to anon, authenticated;
grant execute on function public.webi_reserver(timestamptz, text, text, text, text, text, text, text, jsonb) to anon, authenticated;

-- ---------------------------------------------------------------------
--  Administrateurs : réattribuer un appel à un autre sales
-- ---------------------------------------------------------------------
create or replace function public.webi_reattribuer(p_rdv uuid, p_sales uuid)
returns void
language plpgsql volatile security definer set search_path = public
as $$
begin
  if not public.is_admin() then
    raise exception 'Réservé aux administrateurs.' using errcode = '42501';
  end if;
  if not exists (select 1 from public.webi_sales where user_id = p_sales) then
    raise exception 'Ce sales ne fait pas partie du webinaire.' using errcode = 'P0001';
  end if;
  update public.webi_rdv set sales_id = p_sales where id = p_rdv;
end;
$$;
revoke all on function public.webi_reattribuer(uuid, uuid) from public, anon;
grant execute on function public.webi_reattribuer(uuid, uuid) to authenticated;

notify pgrst, 'reload schema';

-- Vérification : les réglages de la campagne, à l'heure de Paris.
select debut at time zone 'Europe/Paris' as premier_creneau_paris,
       fin   at time zone 'Europe/Paris' as fin_paris,
       duree_min as creneau_min, appel_min, pause_min, preavis_min
  from public.webi_reglages;

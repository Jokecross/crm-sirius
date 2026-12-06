-- Webinaire : les visites de la page de réservation /challenge (06/12).
-- Un visiteur = un identifiant aléatoire gardé dans son navigateur, sans
-- nom ni cookie publicitaire : il n'est compté qu'une fois. Lecture réservée
-- aux administrateurs, par webi_stats_visites().

create table if not exists public.webi_visites (
  id         bigserial primary key,
  visiteur   text not null,
  page       text not null default 'challenge',
  source     text,
  created_at timestamptz not null default now(),
  unique (visiteur, page)
);
alter table public.webi_visites enable row level security;
drop policy if exists "admin lit les visites" on public.webi_visites;
create policy "admin lit les visites" on public.webi_visites for select to authenticated using (is_admin());

create or replace function public.webi_visite(p_visiteur text, p_page text default 'challenge', p_source text default null)
returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if p_visiteur is null or p_visiteur !~ '^[A-Za-z0-9_-]{8,64}$' then return; end if;
  if p_page not in ('challenge') then return; end if;
  insert into public.webi_visites (visiteur, page, source)
  values (p_visiteur, p_page, left(p_source, 200))
  on conflict (visiteur, page) do nothing;
end $$;
revoke all on function public.webi_visite(text, text, text) from public;
grant execute on function public.webi_visite(text, text, text) to anon, authenticated;

-- Les chiffres pour le tableau de bord : total, par heure, par source.
create or replace function public.webi_stats_visites()
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not is_admin() then raise exception 'Réservé aux administrateurs.'; end if;
  return jsonb_build_object(
    'total', (select count(*) from public.webi_visites where page = 'challenge'),
    -- par heure (début d'heure en UTC) : le CRM range lui-même les nuits avec la veille
    'par_heure', coalesce((select jsonb_object_agg(h, n) from (
        select to_char(date_trunc('hour', created_at) at time zone 'UTC', 'YYYY-MM-DD"T"HH24:00:00"Z"') h, count(*) n
        from public.webi_visites where page = 'challenge' group by 1) x), '{}'::jsonb),
    'par_source', coalesce((select jsonb_object_agg(s, n) from (
        select coalesce(source, 'direct') s, count(*) n
        from public.webi_visites where page = 'challenge' group by 1) y), '{}'::jsonb));
end $$;
revoke all on function public.webi_stats_visites() from public;
grant execute on function public.webi_stats_visites() to authenticated;

-- Les droits par défaut de Supabase ouvrent tout à anon : on referme.
revoke execute on function public.webi_stats_visites() from anon;
revoke all on table public.webi_visites from anon;
revoke insert, update, delete on table public.webi_visites from authenticated;

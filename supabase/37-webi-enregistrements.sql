-- =====================================================================
--  Webinaire : « Enregistrer l'appel », comme dans le CRM de base.
--  Le sales lance l'enregistrement depuis la fiche du prospect : le
--  navigateur capte le micro (téléphone en haut-parleur), le fichier part
--  dans un seau privé et une ligne le rattache au rendez-vous.
--  Le sales voit ses enregistrements, l'admin les voit tous.
--  Rejouable.
-- =====================================================================

-- 1. Le seau : privé, lu par lien signé. Premier dossier = le sales.
insert into storage.buckets (id, name, public, file_size_limit)
values ('appels-webinaire', 'appels-webinaire', false, 52428800)   -- 50 Mo
on conflict (id) do update set public = false, file_size_limit = 52428800;

drop policy if exists "webi appel depose" on storage.objects;
create policy "webi appel depose" on storage.objects
  for insert to authenticated with check (
    bucket_id = 'appels-webinaire'
    and (public.webi_est_sales() or public.is_admin())
    and (storage.foldername(name))[1] = auth.uid()::text
  );

drop policy if exists "webi appel ecoute" on storage.objects;
create policy "webi appel ecoute" on storage.objects
  for select to authenticated using (
    bucket_id = 'appels-webinaire'
    and (public.is_admin() or (storage.foldername(name))[1] = auth.uid()::text)
  );

drop policy if exists "webi appel efface" on storage.objects;
create policy "webi appel efface" on storage.objects
  for delete to authenticated using (
    bucket_id = 'appels-webinaire'
    and (public.is_admin() or (storage.foldername(name))[1] = auth.uid()::text)
  );

-- 2. La table
create table if not exists public.webi_enregistrements (
  id         bigint generated always as identity primary key,
  rdv_id     uuid not null references public.webi_rdv (id) on delete cascade,
  sales_id   uuid not null references auth.users (id) on delete cascade default auth.uid(),
  file_path  text not null,
  duree_s    int,
  taille     bigint,
  created_at timestamptz not null default now()
);
create index if not exists webi_enregistrements_rdv on public.webi_enregistrements (rdv_id);

alter table public.webi_enregistrements enable row level security;

drop policy if exists "webi enr lu" on public.webi_enregistrements;
create policy "webi enr lu" on public.webi_enregistrements
  for select to authenticated using (sales_id = auth.uid() or public.is_admin());

-- On n'enregistre que ses propres appels, sur un rendez-vous qu'on voit.
drop policy if exists "webi enr ajoute" on public.webi_enregistrements;
create policy "webi enr ajoute" on public.webi_enregistrements
  for insert to authenticated with check (
    sales_id = auth.uid()
    and (public.is_admin()
         or (public.webi_est_sales()
             and exists (select 1 from public.webi_rdv v where v.id = rdv_id and v.sales_id = auth.uid())))
  );

drop policy if exists "webi enr supprime" on public.webi_enregistrements;
create policy "webi enr supprime" on public.webi_enregistrements
  for delete to authenticated using (sales_id = auth.uid() or public.is_admin());

revoke all on public.webi_enregistrements from anon;
revoke update on public.webi_enregistrements from authenticated;
grant select, insert, delete on public.webi_enregistrements to authenticated;
grant usage on sequence public.webi_enregistrements_id_seq to authenticated;

-- =====================================================================
--  MESP ADMIN — v126 : module ARCHIVES NUMÉRIQUES
--  À exécuter dans Supabase > SQL Editor, APRÈS adm_courrier.sql (il réutilise adm_niveau()).
--  Ré-exécutable sans risque.
--
--  Tables (une par sujet) :
--    adm_categories   plan de classement (catégorie + durée de conservation en années)
--    adm_archives     les documents archivés (1 ligne par document)
--    adm_archives_log historique d'un document (enregistré, consulté, modifié…) — jamais modifiable
--  Stockage : dépôt privé « archives » (PDF, JPG, PNG — 20 Mo maximum par fichier)
--
--  Niveaux (identiques au courrier) : responsable / gestionnaire / lecture.
-- =====================================================================

create table if not exists public.adm_categories (
  id text primary key default replace(gen_random_uuid()::text, '-', ''),
  libelle text not null unique,
  conservation_ans integer not null default 10 check (conservation_ans >= 0 and conservation_ans <= 100),  -- 0 = conservation illimitée
  actif boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.adm_archives (
  id text primary key default replace(gen_random_uuid()::text, '-', ''),
  numero text unique,
  annee integer not null default extract(year from now())::integer,
  titre text not null,
  categorie_id text references public.adm_categories(id),
  date_document date not null default current_date,
  reference text,                         -- référence du document d'origine
  service text,                           -- service producteur
  mots_cles text,
  confidentialite text not null default 'normale' check (confidentialite in ('normale','confidentielle')),
  conservation_ans integer,               -- copie de la durée de la catégorie (modifiable pour ce document)
  emplacement text,                       -- cote / boîte / rayon du dossier papier
  courrier_numero text,                   -- n° du courrier d'origine, s'il y en a un
  observations text,
  fichier_path text, fichier_nom text, fichier_taille integer, fichier_type text,
  created_by text, created_at timestamptz not null default now(),
  updated_by text, updated_at timestamptz not null default now()
);
create index if not exists adm_archives_cat on public.adm_archives (categorie_id, date_document desc);
create index if not exists adm_archives_annee on public.adm_archives (annee);

create table if not exists public.adm_archives_log (
  id bigint generated always as identity primary key,
  archive_id text not null references public.adm_archives(id) on delete cascade,
  action text not null,                   -- enregistre, consulte, modifie, fichier
  note text,
  par text, par_nom text,
  at timestamptz not null default now()
);
create index if not exists adm_archives_log_a on public.adm_archives_log (archive_id, at);

-- numéro automatique : ARC/2026/0001
create or replace function public.adm_archive_numero() returns trigger
language plpgsql security definer set search_path = public as $$
declare k text; v integer; d integer;
begin
  new.annee := extract(year from new.date_document)::integer;
  k := 'archive' || new.annee;
  insert into public.adm_compteurs(cle, n) values (k, 1)
    on conflict (cle) do update set n = public.adm_compteurs.n + 1 returning n into v;
  new.numero := 'ARC/' || new.annee || '/' || lpad(v::text, 4, '0');
  if new.conservation_ans is null and new.categorie_id is not null then
    select conservation_ans into d from public.adm_categories where id = new.categorie_id;
    new.conservation_ans := d;
  end if;
  return new;
end $$;
drop trigger if exists adm_archives_numero on public.adm_archives;
create trigger adm_archives_numero before insert on public.adm_archives for each row execute function public.adm_archive_numero();

drop trigger if exists adm_archives_maj on public.adm_archives;
create trigger adm_archives_maj before update on public.adm_archives for each row execute function public.adm_maj();

-- ---------- sécurité ----------
alter table public.adm_categories enable row level security;
alter table public.adm_archives enable row level security;
alter table public.adm_archives_log enable row level security;
grant select, insert, update, delete on public.adm_categories, public.adm_archives to authenticated;
grant select, insert on public.adm_archives_log to authenticated;

drop policy if exists adm_cat_r on public.adm_categories; drop policy if exists adm_cat_w on public.adm_categories;
create policy adm_cat_r on public.adm_categories for select to authenticated using (public.adm_niveau() is not null);
create policy adm_cat_w on public.adm_categories for all to authenticated
  using (public.adm_niveau() in ('responsable','gestionnaire')) with check (public.adm_niveau() in ('responsable','gestionnaire'));

drop policy if exists adm_arch_r on public.adm_archives; drop policy if exists adm_arch_i on public.adm_archives;
drop policy if exists adm_arch_u on public.adm_archives; drop policy if exists adm_arch_d on public.adm_archives;
create policy adm_arch_r on public.adm_archives for select to authenticated using (public.adm_niveau() is not null);
create policy adm_arch_i on public.adm_archives for insert to authenticated with check (public.adm_niveau() in ('responsable','gestionnaire'));
create policy adm_arch_u on public.adm_archives for update to authenticated
  using (public.adm_niveau() in ('responsable','gestionnaire')) with check (public.adm_niveau() in ('responsable','gestionnaire'));
create policy adm_arch_d on public.adm_archives for delete to authenticated using (public.adm_niveau() = 'responsable');

drop policy if exists adm_alog_r on public.adm_archives_log; drop policy if exists adm_alog_i on public.adm_archives_log;
create policy adm_alog_r on public.adm_archives_log for select to authenticated using (public.adm_niveau() is not null);
create policy adm_alog_i on public.adm_archives_log for insert to authenticated with check (public.adm_niveau() is not null);  -- la consultation est tracée même en lecture seule

-- ---------- stockage ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('archives', 'archives', false, 20971520, array['application/pdf','image/jpeg','image/png'])
on conflict (id) do update set public = false, file_size_limit = 20971520, allowed_mime_types = array['application/pdf','image/jpeg','image/png'];

drop policy if exists archives_lire on storage.objects; drop policy if exists archives_ajouter on storage.objects;
drop policy if exists archives_modifier on storage.objects; drop policy if exists archives_supprimer on storage.objects;
create policy archives_lire on storage.objects for select to authenticated
  using (bucket_id = 'archives' and public.adm_niveau() is not null);
create policy archives_ajouter on storage.objects for insert to authenticated
  with check (bucket_id = 'archives' and public.adm_niveau() in ('responsable','gestionnaire'));
create policy archives_modifier on storage.objects for update to authenticated
  using (bucket_id = 'archives' and public.adm_niveau() in ('responsable','gestionnaire'))
  with check (bucket_id = 'archives' and public.adm_niveau() in ('responsable','gestionnaire'));
create policy archives_supprimer on storage.objects for delete to authenticated
  using (bucket_id = 'archives' and public.adm_niveau() = 'responsable');

-- ---------- plan de classement de départ (modifiable dans l'application) ----------
insert into public.adm_categories(libelle, conservation_ans) values
  ('Administratif', 10), ('Financier et comptable', 10), ('Ressources humaines', 30),
  ('Juridique et contrats', 30), ('Technique et santé', 10), ('Correspondance', 5), ('Autres', 5)
on conflict (libelle) do nothing;

select 'adm_categories' t, count(*) from public.adm_categories union all select 'adm_archives', count(*) from public.adm_archives;

-- Parc & rotations — parc_calcul : chemin de recherche figé (recommandation de sécurité Supabase).
alter function public.parc_calcul(date, integer, numeric, date) set search_path = public;

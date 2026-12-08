-- Agent Mail : nouveau statut « invalide » (mail revenu en erreur, plus rien n'est envoyé à cette adresse).
-- À coller une fois dans Supabase → SQL Editor → Run, après agent-mail.sql. Ne touche à aucune donnée.
alter table public.courriers drop constraint courriers_statut_check;
alter table public.courriers add constraint courriers_statut_check
  check (statut in ('brouillon', 'approuve', 'envoye', 'annule', 'repondu', 'stop', 'invalide'));

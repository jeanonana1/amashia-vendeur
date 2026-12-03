-- Droits des pages admin « Produits indisponibles » et « Remboursements mobiles » (équipe avec permissions par section).
insert into public.admin_fn_sections (fn, sections) values
  ('admin_reassign_list', array['commandes']), ('admin_reassign_detail', array['commandes']),
  ('admin_call_result', array['commandes']), ('admin_reassign_action', array['commandes']),
  ('admin_reassign_settings', array['commandes']), ('admin_refunds', array['commandes', 'finance']),
  ('admin_refund_update', array['commandes', 'finance']), ('admin_catalog_review', array['produits']),
  ('admin_catalog_link', array['produits'])
on conflict (fn) do update set sections = excluded.sections;

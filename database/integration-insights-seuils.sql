-- Amachia Insights opérationnel dès maintenant, avec les données actuelles (demande du propriétaire) :
-- seuils minimum ramenés à 1 (vendeurs, ventes, visites, recherches, tendances). Réglables à tout moment dans
-- Admin -> Insights -> Réglages (le minimum de vendeurs peut désormais descendre à 1). Aucune donnée supprimée.
update public.insights_settings set min_sellers = 1, min_sales = 1, min_views = 1, min_searches = 1, trend_min_volume = 1, updated_at = now() where id = 1;
CREATE OR REPLACE FUNCTION public.admin_save_insights_config(_settings jsonb DEFAULT NULL::jsonb, _plan jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform admin_guard('admin_save_insights_config');
  if _settings is not null then
    update insights_settings set
      min_sellers = greatest(1, coalesce((_settings->>'min_sellers')::int, min_sellers)),
      min_sales = greatest(1, coalesce((_settings->>'min_sales')::int, min_sales)),
      min_views = greatest(1, coalesce((_settings->>'min_views')::int, min_views)),
      min_searches = greatest(1, coalesce((_settings->>'min_searches')::int, min_searches)),
      trend_min_volume = greatest(1, coalesce((_settings->>'trend_min_volume')::int, trend_min_volume)),
      comp_low = greatest(1, coalesce((_settings->>'comp_low')::int, comp_low)),
      comp_high = greatest(2, coalesce((_settings->>'comp_high')::int, comp_high)),
      weights = coalesce(_settings->'weights', weights),
      paid_enabled = coalesce((_settings->>'paid_enabled')::boolean, paid_enabled),
      claim_days = greatest(0, coalesce((_settings->>'claim_days')::int, claim_days)),
      ai_quota = greatest(0, coalesce((_settings->>'ai_quota')::int, ai_quota)),
      ai_rate_per_min = greatest(1, coalesce((_settings->>'ai_rate_per_min')::int, ai_rate_per_min)),
      ai_price_in_per_m = greatest(0, coalesce((_settings->>'ai_price_in_per_m')::numeric, ai_price_in_per_m)),
      ai_price_out_per_m = greatest(0, coalesce((_settings->>'ai_price_out_per_m')::numeric, ai_price_out_per_m)),
      ai_cost_alert_pct = greatest(1, coalesce((_settings->>'ai_cost_alert_pct')::int, ai_cost_alert_pct)),
      updated_at = now() where id = 1;
  end if;
  if _plan is not null then
    update insights_plans set name = coalesce(_plan->>'name', name), price_fcfa = greatest(0, coalesce((_plan->>'price_fcfa')::int, price_fcfa)),
      history_days = case when _plan ? 'history_days' then nullif((_plan->>'history_days'), '')::int else history_days end,
      description = coalesce(_plan->>'description', description), updated_at = now()
    where code = _plan->>'code';
  end if;
  return admin_insights_overview();
end $function$;

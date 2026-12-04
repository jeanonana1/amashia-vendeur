-- Données de TEST : un prix différent pour chaque boutique (copies des produits de J.store).
-- Écarts fixes par boutique, certains moins chers, d'autres plus chers que J.store, arrondis à « …9 » / « …99 ».
do $$
declare c record; pct numeric; newp int; base int;
begin
  for c in
    select tc.product_id, tc.seller_id, src.price_fcfa src_price, sp.id spid,
           dense_rank() over (order by s.name) rk
    from test_product_copies tc join products src on src.id = tc.source_product_id
    join sellers s on s.id = tc.seller_id left join seller_products sp on sp.marketplace_product_id = tc.product_id
  loop
    pct := (array[-0.12, -0.06, 0.05, 0.10, 0.18, -0.03])[((c.rk - 1) % 6) + 1];
    base := round(c.src_price * (1 + pct));
    newp := case when base >= 100000 then (round(base / 1000.0) * 1000)::int - 1     -- 1 055 999
                 when base >= 1000 then (round(base / 100.0) * 100)::int - 1         -- 5 299
                 else base end;
    if c.spid is not null then update seller_products set price = newp where id = c.spid; end if;
    update products set price_fcfa = newp where id = c.product_id;
  end loop;
end $$;

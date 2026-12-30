// Included only in the temporary copy of Services #5493's solvable_orders module.
#[cfg(test)]
#[test]
fn watchtower_fork_order() {
    let input: serde_json::Value = serde_json::from_reader(std::io::stdin()).unwrap();
    let request: model::order::OrderCreation =
        serde_json::from_value(input["order"].clone()).unwrap();
    assert!(request.full_balance_check && request.partially_fillable);
    assert_eq!(request.kind, OrderKind::Buy);
    assert!(matches!(request.signature, Signature::Eip1271(_)));
    let data = request.data();
    let owner = request.from.unwrap();
    let settlement = input["settlement"].as_str().unwrap().parse().unwrap();
    let uid = data.uid(&model::DomainSeparator::new(1, settlement), owner);
    assert_eq!(uid, input["uid"].as_str().unwrap().parse::<OrderUid>().unwrap());
    let document = input["order"]["appData"].as_str().unwrap();
    assert_eq!(data.app_data.0, app_data::hash_full_app_data(document.as_bytes()));
    let bought = input["filled"].as_u64().unwrap();
    let complete = U256::from(bought) == data.buy_amount;
    let order = Order {
        data,
        signature: request.signature,
        metadata: model::order::OrderMetadata {
            owner,
            uid,
            full_app_data: Some(document.to_owned()),
            executed_buy_amount: bought.into(),
            ..Default::default()
        },
        ..Default::default()
    };
    let query = Query::from_order(&order);
    let balance = U256::from(input["balance"].as_u64().unwrap());
    assert_eq!(balance, U256::ZERO);
    let balances = Balances::from([(query, balance)]);
    let (active, _) = orders_with_balance(vec![&order], &balances, settlement, &HashSet::new());
    assert_eq!(active, [&order]);
    let cache = app_data::WrapperCache::new(10);
    let (kept, removed) = filter_dust_orders(active, &balances, &cache);
    if complete {
        assert!(kept.is_empty());
        assert_eq!(removed, [uid]);
    } else {
        assert_eq!(kept, [&order]);
        assert!(removed.is_empty());
    }
}

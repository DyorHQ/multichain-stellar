//! disperse as it is deployed: the WASM in dist/, metered by the host, against a Stellar Asset Contract.
//!
//! The unit tests (contracts/disperse) run the contract natively; this runs the bytes build.sh writes, so the costs
//! are the ones a transaction pays.
use soroban_sdk::testutils::Address as _;
use soroban_sdk::token::{StellarAssetClient, TokenClient};
use soroban_sdk::{Address, Env, Vec};

mod disperse {
    soroban_sdk::contractimport!(file = "../dist/dyor_disperse.wasm");
}

const ONE: i128 = 10_000_000;
/// The lowest instruction limit a transaction has had on the network (this SDK's test host default; it is 400M
/// today).
const TX_INSTRUCTIONS: u64 = 100_000_000;

struct World {
    e: Env,
    id: Address,
    token: Address,
    from: Address,
}

fn world(balance: i128) -> World {
    let e = Env::default();
    let id = e.register(disperse::WASM, ());
    let admin = Address::generate(&e);
    let token = e.register_stellar_asset_contract_v2(admin).address();
    let from = Address::generate(&e);
    e.mock_all_auths();
    StellarAssetClient::new(&e, &token).mint(&from, &balance);
    World { e, id, token, from }
}

fn payouts(w: &World, n: u32, amount: i128) -> (std::vec::Vec<Address>, Vec<disperse::Payout>) {
    let recipients: std::vec::Vec<Address> = (0..n).map(|_| Address::generate(&w.e)).collect();
    let mut list = Vec::new(&w.e);
    for to in &recipients {
        list.push_back(disperse::Payout { to: to.into(), amount });
    }
    (recipients, list)
}

#[test]
fn the_built_wasm_pays_every_recipient() {
    let w = world(1_000 * ONE);
    let (recipients, list) = payouts(&w, 12, 3 * ONE);

    let total = disperse::Client::new(&w.e, &w.id).disperse(&w.from, &w.token, &list);

    assert_eq!(total, 36 * ONE);
    let token = TokenClient::new(&w.e, &w.token);
    for r in &recipients {
        assert_eq!(token.balance(r), 3 * ONE);
    }
    assert_eq!(token.balance(&w.from), 964 * ONE);
    assert_eq!(token.balance(&w.id), 0);
}

#[test]
fn the_built_wasm_refuses_a_bad_list() {
    let w = world(1_000 * ONE);
    let client = disperse::Client::new(&w.e, &w.id);
    let none: Vec<disperse::Payout> = Vec::new(&w.e);
    assert_eq!(client.try_disperse(&w.from, &w.token, &none), Err(Ok(disperse::Error::NoPayouts)));
    let (_, mut list) = payouts(&w, 2, ONE);
    list.push_back(disperse::Payout { to: Address::generate(&w.e).into(), amount: 0 });
    assert_eq!(client.try_disperse(&w.from, &w.token, &list), Err(Ok(disperse::Error::InvalidAmount)));
    assert_eq!(TokenClient::new(&w.e, &w.token).balance(&w.from), 1_000 * ONE);
}

/// A batch of 45 payouts costs a fraction of a transaction's instructions: the size of a transaction's events
/// binds first (16,384 bytes, about 65 payouts of a classic asset), never the CPU.
#[test]
fn a_full_batch_is_far_below_the_instruction_limit() {
    let mut last = 0;
    for n in [1u32, 15, 45] {
        let w = world(1_000_000 * ONE);
        let (_, list) = payouts(&w, n, ONE);
        // Unlimited lifts the test harness's own observation budget; the costs are still counted.
        w.e.cost_estimate().budget().reset_unlimited();
        disperse::Client::new(&w.e, &w.id).disperse(&w.from, &w.token, &list);
        let cpu = w.e.cost_estimate().budget().cpu_instruction_cost();
        let mem = w.e.cost_estimate().budget().memory_bytes_cost();
        std::println!("disperse.wasm, {n} payouts: {cpu} instructions, {mem} bytes");
        assert!(cpu > last);
        last = cpu;
    }
    assert!(last < TX_INSTRUCTIONS / 4, "45 payouts: {last} instructions");
}

//! disperse against a Stellar Asset Contract. Auth is enforced in every call that matters: `mock_all_auths` is on
//! only where a test funds an account or reads the tree a wallet would sign.
extern crate std;

use super::*;
use soroban_sdk::testutils::{
    Address as _, AuthorizedFunction, AuthorizedInvocation, Events as _, MockAuth, MockAuthInvoke, MuxedAddress as _,
};
use soroban_sdk::token::StellarAssetClient;
use soroban_sdk::{vec, Event as _, IntoVal, Symbol, Val};
use std::vec::Vec as StdVec;

const ONE: i128 = 10_000_000; // 7 decimals

struct T {
    e: Env,
    id: Address,
    token: Address,
    from: Address,
}

impl T {
    fn client(&self) -> DisperseClient<'_> {
        DisperseClient::new(&self.e, &self.id)
    }

    fn balance(&self, of: &Address) -> i128 {
        TokenClient::new(&self.e, &self.token).balance(of)
    }

    fn payouts(&self, list: &[(&Address, i128)]) -> Vec<Payout> {
        let mut out = Vec::new(&self.e);
        for (to, amount) in list {
            out.push_back(Payout {
                to: (*to).into(),
                amount: *amount,
            });
        }
        out
    }

    /// What `from` signs for `payouts`: the call, and one transfer beneath it per payout.
    fn signed(&self, payouts: &Vec<Payout>) -> AuthorizedInvocation {
        let sub_invocations: StdVec<AuthorizedInvocation> = payouts
            .iter()
            .map(|p| AuthorizedInvocation {
                function: AuthorizedFunction::Contract((
                    self.token.clone(),
                    Symbol::new(&self.e, "transfer"),
                    (self.from.clone(), p.to.clone(), p.amount).into_val(&self.e),
                )),
                sub_invocations: std::vec![],
            })
            .collect();
        AuthorizedInvocation {
            function: AuthorizedFunction::Contract((
                self.id.clone(),
                Symbol::new(&self.e, "disperse"),
                (self.from.clone(), self.token.clone(), payouts.clone()).into_val(&self.e),
            )),
            sub_invocations,
        }
    }

    /// Runs `disperse` with exactly the authorization a wallet would produce for `signer` and `authorized`.
    fn disperse_signed_by(
        &self,
        signer: &Address,
        authorized: &Vec<Payout>,
        sent: &Vec<Payout>,
    ) -> Result<i128, Result<Error, soroban_sdk::InvokeError>> {
        let transfers: StdVec<(Address, Vec<Val>)> = authorized
            .iter()
            .map(|p| {
                (
                    self.token.clone(),
                    (signer.clone(), p.to.clone(), p.amount).into_val(&self.e),
                )
            })
            .collect();
        let sub_invokes: StdVec<MockAuthInvoke> = transfers
            .iter()
            .map(|(token, args)| MockAuthInvoke {
                contract: token,
                fn_name: "transfer",
                args: args.clone(),
                sub_invokes: &[],
            })
            .collect();
        self.e.mock_auths(&[MockAuth {
            address: signer,
            invoke: &MockAuthInvoke {
                contract: &self.id,
                fn_name: "disperse",
                args: (self.from.clone(), self.token.clone(), authorized.clone()).into_val(&self.e),
                sub_invokes: &sub_invokes,
            },
        }]);
        let result = self
            .client()
            .try_disperse(&self.from, &self.token, sent)
            .map(|total| total.expect("the total converts"));
        self.e.set_auths(&[]);
        result
    }
}

fn setup(balance: i128) -> T {
    let e = Env::default();
    let id = e.register(Disperse, ());
    let admin = Address::generate(&e);
    let token = e.register_stellar_asset_contract_v2(admin).address();
    let from = Address::generate(&e);
    e.mock_all_auths();
    StellarAssetClient::new(&e, &token).mint(&from, &balance);
    e.set_auths(&[]);
    T { e, id, token, from }
}

#[test]
fn pays_every_payout_and_returns_the_total() {
    let t = setup(1_000 * ONE);
    let (a, b, c) = (
        Address::generate(&t.e),
        Address::generate(&t.e),
        Address::generate(&t.e),
    );
    let payouts = t.payouts(&[(&a, 100 * ONE), (&b, 250 * ONE), (&c, 1)]);

    let total = t.disperse_signed_by(&t.from, &payouts, &payouts).unwrap();

    assert_eq!(total, 350 * ONE + 1);
    assert_eq!(t.balance(&a), 100 * ONE);
    assert_eq!(t.balance(&b), 250 * ONE);
    assert_eq!(t.balance(&c), 1);
    assert_eq!(t.balance(&t.from), 650 * ONE - 1);
    // The contract held nothing on the way.
    assert_eq!(t.balance(&t.id), 0);
}

#[test]
fn emits_one_dispersed_event() {
    let t = setup(1_000 * ONE);
    let (a, b) = (Address::generate(&t.e), Address::generate(&t.e));
    let payouts = t.payouts(&[(&a, 40 * ONE), (&b, 2 * ONE)]);

    t.disperse_signed_by(&t.from, &payouts, &payouts).unwrap();

    let event = Dispersed {
        from: t.from.clone(),
        token: t.token.clone(),
        total: 42 * ONE,
        count: 2,
    };
    assert_eq!(
        t.e.events().all().filter_by_contract(&t.id),
        [event.to_xdr(&t.e, &t.id)]
    );
}

#[test]
fn the_sender_signs_the_call_and_one_transfer_per_payout() {
    let t = setup(1_000 * ONE);
    let (a, b) = (Address::generate(&t.e), Address::generate(&t.e));
    let payouts = t.payouts(&[(&a, 5 * ONE), (&b, 7 * ONE)]);

    t.e.mock_all_auths();
    t.client().disperse(&t.from, &t.token, &payouts);

    assert_eq!(t.e.auths(), [(t.from.clone(), t.signed(&payouts))]);
}

#[test]
fn nothing_moves_without_the_senders_signature() {
    let t = setup(1_000 * ONE);
    let a = Address::generate(&t.e);
    let payouts = t.payouts(&[(&a, 5 * ONE)]);

    assert!(t.client().try_disperse(&t.from, &t.token, &payouts).is_err());
    assert_eq!(t.balance(&a), 0);
    assert_eq!(t.balance(&t.from), 1_000 * ONE);
}

#[test]
fn someone_elses_signature_does_not_spend_the_senders_tokens() {
    let t = setup(1_000 * ONE);
    let (a, thief) = (Address::generate(&t.e), Address::generate(&t.e));
    let payouts = t.payouts(&[(&a, 5 * ONE)]);

    assert!(t.disperse_signed_by(&thief, &payouts, &payouts).is_err());
    assert_eq!(t.balance(&a), 0);
    assert_eq!(t.balance(&t.from), 1_000 * ONE);
}

#[test]
fn a_signature_covers_only_the_payouts_it_lists() {
    let t = setup(1_000 * ONE);
    let (a, b) = (Address::generate(&t.e), Address::generate(&t.e));
    let signed = t.payouts(&[(&a, 5 * ONE)]);

    // A different amount, a different recipient and an extra payout are all refused.
    for sent in [
        t.payouts(&[(&a, 6 * ONE)]),
        t.payouts(&[(&b, 5 * ONE)]),
        t.payouts(&[(&a, 5 * ONE), (&b, 5 * ONE)]),
    ] {
        assert!(t.disperse_signed_by(&t.from, &signed, &sent).is_err());
    }
    assert_eq!(t.balance(&a), 0);
    assert_eq!(t.balance(&b), 0);
    assert_eq!(t.balance(&t.from), 1_000 * ONE);
}

#[test]
fn an_empty_list_is_refused() {
    let t = setup(1_000 * ONE);
    let none = t.payouts(&[]);
    assert_eq!(t.disperse_signed_by(&t.from, &none, &none), Err(Ok(Error::NoPayouts)));
}

#[test]
fn zero_and_negative_amounts_are_refused_before_any_transfer() {
    let t = setup(1_000 * ONE);
    let (a, b) = (Address::generate(&t.e), Address::generate(&t.e));
    for bad in [0, -1, i128::MIN] {
        let payouts = t.payouts(&[(&a, 5 * ONE), (&b, bad)]);
        assert_eq!(
            t.disperse_signed_by(&t.from, &payouts, &payouts),
            Err(Ok(Error::InvalidAmount))
        );
    }
    assert_eq!(t.balance(&a), 0);
    assert_eq!(t.balance(&t.from), 1_000 * ONE);
}

#[test]
fn a_total_beyond_i128_is_refused() {
    let t = setup(1_000 * ONE);
    let (a, b) = (Address::generate(&t.e), Address::generate(&t.e));
    let payouts = t.payouts(&[(&a, i128::MAX), (&b, 1)]);
    assert_eq!(
        t.disperse_signed_by(&t.from, &payouts, &payouts),
        Err(Ok(Error::Overflow))
    );
}

#[test]
fn one_failed_transfer_fails_them_all() {
    let t = setup(10 * ONE);
    let (a, b) = (Address::generate(&t.e), Address::generate(&t.e));
    // The second transfer needs more than is left after the first.
    let payouts = t.payouts(&[(&a, 6 * ONE), (&b, 5 * ONE)]);

    assert!(t.disperse_signed_by(&t.from, &payouts, &payouts).is_err());
    assert_eq!(t.balance(&a), 0);
    assert_eq!(t.balance(&b), 0);
    assert_eq!(t.balance(&t.from), 10 * ONE);
    assert_eq!(t.e.events().all().filter_by_contract(&t.id), []);
}

#[test]
fn a_recipient_listed_twice_is_paid_twice() {
    let t = setup(1_000 * ONE);
    let a = Address::generate(&t.e);
    let payouts = t.payouts(&[(&a, 100 * ONE), (&a, 5 * ONE)]);

    assert_eq!(t.disperse_signed_by(&t.from, &payouts, &payouts), Ok(105 * ONE));
    assert_eq!(t.balance(&a), 105 * ONE);
}

/// A token that records what `transfer` was handed: the account credited and the muxed id, if any.
#[contract]
pub struct RecordingToken;

#[contracttype]
enum Recorded {
    Balance(Address),
    Id(Address),
}

#[contractimpl]
impl RecordingToken {
    pub fn transfer(e: Env, from: Address, to: MuxedAddress, amount: i128) {
        from.require_auth();
        let account = to.address();
        let key = Recorded::Balance(account.clone());
        let held: i128 = e.storage().persistent().get(&key).unwrap_or(0);
        e.storage().persistent().set(&key, &(held + amount));
        if let Some(id) = to.id() {
            e.storage().persistent().set(&Recorded::Id(account), &id);
        }
    }

    pub fn balance(e: Env, of: Address) -> i128 {
        e.storage().persistent().get(&Recorded::Balance(of)).unwrap_or(0)
    }

    pub fn id(e: Env, of: Address) -> Option<u64> {
        e.storage().persistent().get(&Recorded::Id(of))
    }
}

#[test]
fn a_muxed_recipient_reaches_the_token_with_its_id() {
    let t = setup(0);
    let token = t.e.register(RecordingToken, ());
    let muxed = MuxedAddress::generate(&t.e);
    let plain = Address::generate(&t.e);
    let payouts = vec![
        &t.e,
        Payout {
            to: (&plain).into(),
            amount: 2 * ONE,
        },
        Payout {
            to: muxed.clone(),
            amount: 7 * ONE,
        },
    ];

    t.e.mock_all_auths();
    assert_eq!(t.client().disperse(&t.from, &token, &payouts), 9 * ONE);

    let recorded = RecordingTokenClient::new(&t.e, &token);
    assert_eq!(recorded.balance(&muxed.address()), 7 * ONE);
    assert_eq!(recorded.id(&muxed.address()), muxed.id());
    assert!(muxed.id().is_some());
    assert_eq!(recorded.balance(&plain), 2 * ONE);
    assert_eq!(recorded.id(&plain), None);
}

/// A classic asset reaches an account only through its trustline: the asset contract refuses (its error 13), and
/// the payouts before it are undone with it.
#[test]
fn an_account_without_the_assets_trustline_fails_the_whole_call() {
    let t = setup(1_000 * ONE);
    let ready = Address::generate(&t.e);
    let no_trustline = MuxedAddress::generate(&t.e);
    let mut payouts = t.payouts(&[(&ready, 2 * ONE)]);
    payouts.push_back(Payout {
        to: no_trustline,
        amount: 7 * ONE,
    });

    let refused = t.disperse_signed_by(&t.from, &payouts, &payouts);

    assert_eq!(refused, Err(Err(soroban_sdk::InvokeError::Contract(13))));
    assert_eq!(t.balance(&ready), 0);
    assert_eq!(t.balance(&t.from), 1_000 * ONE);
}

#[test]
fn the_whole_balance_can_be_dispersed() {
    let t = setup(9 * ONE);
    let (a, b, c) = (
        Address::generate(&t.e),
        Address::generate(&t.e),
        Address::generate(&t.e),
    );
    let payouts = t.payouts(&[(&a, 3 * ONE), (&b, 3 * ONE), (&c, 3 * ONE)]);

    assert_eq!(t.disperse_signed_by(&t.from, &payouts, &payouts), Ok(9 * ONE));
    assert_eq!(t.balance(&t.from), 0);
}

/// What the host meters for a call with `n` payouts: CPU instructions and memory bytes. The contract itself runs
/// natively here, so this is the host's share (the asset contract's transfers and the auth checks), not the WASM's.
fn metered(n: usize) -> (u64, u64) {
    let t = setup(1_000_000 * ONE);
    let recipients: StdVec<Address> = (0..n).map(|_| Address::generate(&t.e)).collect();
    let list: StdVec<(&Address, i128)> = recipients.iter().map(|r| (r, ONE)).collect();
    let payouts = t.payouts(&list);
    t.e.mock_all_auths();
    // Unlimited lifts the test harness's own observation budget; the costs are still counted.
    t.e.cost_estimate().budget().reset_unlimited();
    assert_eq!(t.client().disperse(&t.from, &t.token, &payouts), n as i128 * ONE);
    let budget = t.e.cost_estimate().budget();
    let used = (budget.cpu_instruction_cost(), budget.memory_bytes_cost());
    for r in &recipients {
        assert_eq!(t.balance(r), ONE);
    }
    used
}

/// This SDK's test host allows 50 written ledger entries in a call (the network allowed that once; it allows 200
/// today, and its events limit binds first, at about 65 payouts of a classic asset). 45 fit the host, and cost a
/// small part of a transaction's instructions.
#[test]
fn forty_five_payouts_fit_one_transaction() {
    let mut last = 0;
    for n in [1usize, 25, 45] {
        let (cpu, mem) = metered(n);
        std::println!("payouts {n}: cpu {cpu}, mem {mem}");
        assert!(cpu > last, "more payouts cost more");
        last = cpu;
    }
    assert!(
        last < 20_000_000,
        "45 payouts stay far below the 100M instruction limit: {last}"
    );
}

#[test]
fn error_codes_are_in_the_disperse_namespace() {
    assert_eq!(Error::NoPayouts as u32, 10_000 + 11 * 100 + 1);
    assert_eq!(Error::InvalidAmount as u32, 10_000 + 11 * 100 + 2);
    assert_eq!(Error::Overflow as u32, 10_000 + 11 * 100 + 3);
}

#[test]
fn works_for_any_token_contract_address() {
    // A second asset through the same contract instance: nothing is tied to one token.
    let t = setup(1_000 * ONE);
    let admin = Address::generate(&t.e);
    let other = t.e.register_stellar_asset_contract_v2(admin).address();
    t.e.mock_all_auths();
    StellarAssetClient::new(&t.e, &other).mint(&t.from, &(20 * ONE));
    let a = Address::generate(&t.e);
    let payouts = vec![
        &t.e,
        Payout {
            to: (&a).into(),
            amount: 20 * ONE,
        },
    ];
    assert_eq!(t.client().disperse(&t.from, &other, &payouts), 20 * ONE);
    assert_eq!(TokenClient::new(&t.e, &other).balance(&a), 20 * ONE);
    // The first asset is untouched.
    assert_eq!(t.balance(&t.from), 1_000 * ONE);
}

//! DyorHQ disperse: one account pays many recipients in one transaction.
//!
//! A Soroban transaction carries a single contract call, so paying many recipients in a token needs a contract to
//! make the transfers. This one does only that:
//!
//! - **disperse** (`from` signs) transfers `token` from `from` straight to every payout's `to`, in order, and
//!   returns the total. The contract never holds a balance: each transfer is `token.transfer(from, to, amount)`,
//!   authorized by `from` as a sub-invocation of this call, so the one signature covers exactly the transfers it
//!   lists and nothing else.
//! - **All or nothing.** If one transfer fails (a recipient that can't receive the asset, a balance that runs out),
//!   the call fails and nobody is paid.
//! - **No state.** There is no admin, no setter, no upgrade, no fee and no storage entry. The instance and its code
//!   are kept alive by the keeper, never in a user's call (DECISIONS #10).
//!
//! Duplicates are paid as listed: the same recipient twice receives both amounts. Merging them is the app's job.
//!
//! A recipient may be a muxed address (an account plus an id, as exchanges hand out): the token credits the account
//! and reports the id in its `transfer` event. A plain address is passed the same way.
//!
//! How many payouts fit one transaction is the network's limit, not this contract's: each transfer emits the token's
//! event, and a transaction's events may total 16,384 bytes (about 65 payouts of a classic asset). The caller splits
//! longer lists.
//!
//! Errors are namespaced like the v2 contracts' (`ERR_BASE + tag·100 + n`, tag 11), without the shared crate.
#![no_std]

use soroban_sdk::{
    contract, contracterror, contractevent, contractimpl, contracttype, token::TokenClient, Address, Env, MuxedAddress,
    Vec,
};

/// One recipient and what it receives, in the token's smallest unit.
#[contracttype]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Payout {
    /// An account or contract address, or a muxed account.
    pub to: MuxedAddress,
    pub amount: i128,
}

/// On chain `10_000 + 11·100 + n`.
#[contracterror]
#[derive(Copy, Clone, Debug, Eq, PartialEq, PartialOrd, Ord)]
#[repr(u32)]
pub enum Error {
    /// `payouts` is empty.
    NoPayouts = 11_101,
    /// A payout's amount is zero or negative.
    InvalidAmount = 11_102,
    /// The payouts don't add up within an `i128`.
    Overflow = 11_103,
}

/// One dispersal: `from` paid `count` payouts of `token`, `total` in all. Each payout also has the token's own
/// `transfer` event, in the same transaction.
#[contractevent(topics = ["disperse"])]
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Dispersed {
    #[topic]
    pub from: Address,
    #[topic]
    pub token: Address,
    pub total: i128,
    pub count: u32,
}

#[contract]
pub struct Disperse;

#[contractimpl]
impl Disperse {
    /// Transfers `token` from `from` to every payout, in order, and returns the total sent.
    ///
    /// `from` must authorize the call. Every amount must be positive. The call fails as a whole if any transfer
    /// fails.
    pub fn disperse(e: Env, from: Address, token: Address, payouts: Vec<Payout>) -> Result<i128, Error> {
        from.require_auth();
        if payouts.is_empty() {
            return Err(Error::NoPayouts);
        }
        // Every amount is checked before the first transfer, so a bad list costs no transfers.
        let mut total: i128 = 0;
        for payout in payouts.iter() {
            if payout.amount <= 0 {
                return Err(Error::InvalidAmount);
            }
            total = total.checked_add(payout.amount).ok_or(Error::Overflow)?;
        }
        let client = TokenClient::new(&e, &token);
        for payout in payouts.iter() {
            client.transfer(&from, &payout.to, &payout.amount);
        }
        Dispersed {
            from,
            token,
            total,
            count: payouts.len(),
        }
        .publish(&e);
        Ok(total)
    }
}

#[cfg(test)]
mod test;

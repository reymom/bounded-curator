//! The retry rules, without I/O: given what the keeper read from the chain about one pending
//! intent, what it does next.

use alloy::primitives::U256;
use serde::{Deserialize, Serialize};

use crate::refusal::{Outlook, Refusal, Revert};

/// How transactions reach a block.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Route {
    /// One-transaction bundles to Titan's builder, one per block. A transaction that would
    /// revert keeps its bundle out of the block, so an attempt that fails costs nothing.
    Titan,
    /// The public mempool, calling `tryRebalance`. A refusal is mined and pays gas.
    Public,
    /// `eth_sendRawTransaction` to the configured RPC, only when a simulation executes.
    /// For a local anvil; the configuration refuses it on any other chain id.
    Direct,
}

/// The function a submitted transaction calls.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Call {
    /// `vault.tryRebalance`: records a refusal found after the reference was read.
    TryRebalance,
    /// The call the intent's `via` names (a plain `rebalance`, a helper call): reverts when the
    /// vault refuses.
    Own,
}

/// An `eth_call` of the intent's `rebalance` (or of the helper call) from the keeper's address.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Simulation {
    Executes,
    Reverts(Revert),
    /// The RPC did not answer.
    Unavailable(String),
}

/// What the chain says before anything is simulated.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Precheck {
    Proceed,
    /// The vault's nonce is past the intent's: it executed, or another intent or the curator spent it.
    NonceSpent,
    /// No later block has a timestamp the deadline allows.
    Expired,
}

/// `head_timestamp` is the latest block's; the next block's is larger, and the vault refuses
/// `block.timestamp > deadline`.
pub fn precheck(
    intent_nonce: U256,
    deadline: u64,
    vault_nonce: U256,
    head_timestamp: u64,
) -> Precheck {
    if vault_nonce > intent_nonce {
        Precheck::NonceSpent
    } else if head_timestamp >= deadline {
        Precheck::Expired
    } else {
        Precheck::Proceed
    }
}

/// What the keeper knows when it decides about one intent in one tick.
#[derive(Debug, Clone)]
pub struct View {
    pub route: Route,
    pub intent_nonce: U256,
    /// The intent goes through the helper, which has no non-reverting variant.
    pub uses_helper: bool,
    pub simulation: Simulation,
    /// The next block's base fee is above the configured max fee.
    pub fee_too_low: bool,
    /// `Public` and `Direct`: a transaction of the keeper is still unmined.
    pub in_flight: bool,
    /// `Public`: the last attempt is more recent than the configured spacing.
    pub throttled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    /// Sign and send a transaction for the next block.
    Submit(Call),
    /// Nothing now; the reason is shown as the intent's `waitingOn`.
    Wait(String),
    /// Stop: no later block executes this intent.
    Refuse(String),
    /// Stop: the deadline passed.
    Expire,
}

pub fn decide(view: &View) -> Step {
    if let Simulation::Reverts(revert) = &view.simulation {
        // The pass read the vault's nonce before simulating and found it unspent, so a block
        // arrived in between. Whether this intent executed in it or another one took its nonce is
        // for the next pass to tell, from the receipts and the vault's logs.
        if let Revert::InvalidNonce { expected } = revert {
            if *expected > view.intent_nonce {
                return Step::Wait(format!(
                    "the vault's nonce moved to {expected} during this pass"
                ));
            }
        }
        match revert.outlook(view.intent_nonce) {
            Outlook::Final => return Step::Refuse(revert.to_string()),
            Outlook::Expired => return Step::Expire,
            Outlook::NotYet => return Step::Wait(revert.to_string()),
            Outlook::NextBlock => {}
        }
    }
    if view.fee_too_low {
        return Step::Wait("the base fee is above the configured max fee".into());
    }
    let call = Call::Own;
    match (view.route, &view.simulation) {
        // A bundle is free when it fails, and the builder's state is not the mined one: the
        // makers' quotes for the next block are not in it. Whatever the simulation says, offer.
        (Route::Titan, _) => Step::Submit(call),

        (Route::Direct | Route::Public, Simulation::Unavailable(error)) => {
            Step::Wait(format!("simulation unavailable: {error}"))
        }
        (Route::Direct | Route::Public, _) if view.in_flight => {
            Step::Wait("a transaction of the keeper is still unmined".into())
        }
        (Route::Direct, Simulation::Executes) => Step::Submit(call),
        (Route::Direct, Simulation::Reverts(revert)) => Step::Wait(revert.to_string()),

        // The helper has no non-reverting variant: only send what a simulation executes.
        (Route::Public, Simulation::Reverts(revert)) if view.uses_helper => {
            Step::Wait(revert.to_string())
        }
        (Route::Public, Simulation::Executes) if view.uses_helper => Step::Submit(Call::Own),
        // `tryRebalance` reverts for what the vault finds before reading the reference.
        (Route::Public, Simulation::Reverts(revert)) if !matches!(revert, Revert::Refused(reason) if reason.read_the_reference()) => {
            Step::Wait(revert.to_string())
        }
        (Route::Public, _) if view.throttled => Step::Wait(match &view.simulation {
            Simulation::Reverts(revert) => format!("{revert}; next public attempt is spaced out"),
            _ => "next public attempt is spaced out".into(),
        }),
        (Route::Public, _) => Step::Submit(Call::TryRebalance),
    }
}

/// The note kept on a pending intent after an attempt was sent.
pub fn waiting_note(simulation: &Simulation, head: u64) -> Option<String> {
    match simulation {
        Simulation::Executes => None,
        Simulation::Reverts(Revert::Refused(Refusal::NoReference))
        | Simulation::Reverts(Revert::HelperNoReference) => Some(format!(
            "NoReference on the state of block {head}: waiting for a block with the makers' quotes"
        )),
        Simulation::Reverts(revert) => Some(format!("{revert} on the state of block {head}")),
        Simulation::Unavailable(error) => Some(format!("simulation unavailable: {error}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn view(route: Route, simulation: Simulation) -> View {
        View {
            route,
            intent_nonce: U256::from(3),
            uses_helper: false,
            simulation,
            fee_too_low: false,
            in_flight: false,
            throttled: false,
        }
    }

    fn refused(reason: Refusal) -> Simulation {
        Simulation::Reverts(Revert::Refused(reason))
    }

    #[test]
    fn precheck_orders_nonce_before_deadline() {
        let n = U256::from(3);
        assert_eq!(precheck(n, 100, U256::from(3), 99), Precheck::Proceed);
        // A block at the deadline itself still executes, but the next block is later than the head.
        assert_eq!(precheck(n, 100, U256::from(3), 100), Precheck::Expired);
        assert_eq!(precheck(n, 100, U256::from(4), 99), Precheck::NonceSpent);
        // Executed in the last block before the deadline: the nonce tells, not the clock.
        assert_eq!(precheck(n, 100, U256::from(4), 500), Precheck::NonceSpent);
        // A nonce the vault has not reached yet is not spent.
        assert_eq!(precheck(n, 100, U256::from(2), 99), Precheck::Proceed);
    }

    #[test]
    fn final_reverts_stop_on_every_route() {
        for route in [Route::Titan, Route::Public, Route::Direct] {
            for revert in [
                Revert::InvalidSignature,
                Revert::Refused(Refusal::InvalidRange),
                Revert::Refused(Refusal::RangeTooNarrow),
            ] {
                let step = decide(&view(route, Simulation::Reverts(revert.clone())));
                assert_eq!(step, Step::Refuse(revert.to_string()), "{route:?}");
            }
            assert_eq!(
                decide(&view(route, refused(Refusal::Expired))),
                Step::Expire
            );
        }
    }

    /// A simulation that finds the nonce spent does not settle the intent: it may be this very
    /// intent that executed, in a block that arrived after the pass read the vault's nonce.
    #[test]
    fn a_nonce_spent_mid_pass_is_left_to_the_next_pass() {
        for route in [Route::Titan, Route::Public, Route::Direct] {
            let spent = Simulation::Reverts(Revert::InvalidNonce {
                expected: U256::from(4),
            });
            assert!(
                matches!(decide(&view(route, spent)), Step::Wait(_)),
                "{route:?}"
            );
        }
        // The next pass reads the nonce again, and the precheck stops there.
        assert_eq!(
            precheck(U256::from(3), 1_000, U256::from(4), 10),
            Precheck::NonceSpent
        );
    }

    #[test]
    fn queued_and_inventory_reverts_wait_without_sending() {
        for route in [Route::Titan, Route::Public, Route::Direct] {
            let queued = Simulation::Reverts(Revert::InvalidNonce {
                expected: U256::from(2),
            });
            assert!(matches!(decide(&view(route, queued)), Step::Wait(_)));
            assert!(matches!(
                decide(&view(route, refused(Refusal::SwapExceedsInventory))),
                Step::Wait(_)
            ));
        }
    }

    #[test]
    fn titan_offers_every_block_whatever_the_mined_state_says() {
        for simulation in [
            Simulation::Executes,
            refused(Refusal::NoReference),
            refused(Refusal::RangeOffReference),
            refused(Refusal::PoolOffReference),
            refused(Refusal::RateLimited),
            Simulation::Reverts(Revert::Other("0x".into())),
            Simulation::Unavailable("timeout".into()),
        ] {
            assert_eq!(
                decide(&view(Route::Titan, simulation)),
                Step::Submit(Call::Own)
            );
        }
        let mut with_helper = view(Route::Titan, Simulation::Reverts(Revert::HelperNoReference));
        with_helper.uses_helper = true;
        assert_eq!(decide(&with_helper), Step::Submit(Call::Own));
    }

    /// A wake cannot be seen on mined state: the makers' quotes it brings exist only in the
    /// builder's block. So on the Titan route nothing a simulation says about the block holds a
    /// helper call back, and only what no block changes stops it.
    #[test]
    fn titan_sends_a_wake_every_block_until_something_permanent() {
        let wake = |simulation| View {
            uses_helper: true,
            ..view(Route::Titan, simulation)
        };
        for simulation in [
            refused(Refusal::NoReference),
            Simulation::Reverts(Revert::HelperNoReference),
            refused(Refusal::RangeOffReference),
            refused(Refusal::PoolOffReference),
            refused(Refusal::NoSwapQuote),
            refused(Refusal::QuoteOffReference),
            refused(Refusal::SwapBelowFloor),
            refused(Refusal::SwapFailed),
            refused(Refusal::PoolPriceMoved),
            refused(Refusal::RateLimited),
            Simulation::Reverts(Revert::Other("0x".into())),
            Simulation::Unavailable("timeout".into()),
            Simulation::Executes,
        ] {
            assert_eq!(
                decide(&wake(simulation.clone())),
                Step::Submit(Call::Own),
                "{simulation:?}"
            );
        }
        assert_eq!(
            decide(&wake(Simulation::Reverts(Revert::InvalidSignature))),
            Step::Refuse("InvalidSignature".into())
        );
        for reason in [Refusal::InvalidRange, Refusal::RangeTooNarrow] {
            assert!(matches!(decide(&wake(refused(reason))), Step::Refuse(_)));
        }
        assert_eq!(decide(&wake(refused(Refusal::Expired))), Step::Expire);
        // A spent nonce is settled by the next pass's precheck, which stops the sending.
        let spent = Simulation::Reverts(Revert::InvalidNonce {
            expected: U256::from(4),
        });
        assert!(matches!(decide(&wake(spent)), Step::Wait(_)));
        assert_eq!(
            precheck(U256::from(3), 1_000, U256::from(4), 10),
            Precheck::NonceSpent
        );
    }

    #[test]
    fn no_route_sends_under_the_base_fee() {
        for route in [Route::Titan, Route::Public, Route::Direct] {
            let mut v = view(route, Simulation::Executes);
            v.fee_too_low = true;
            assert!(matches!(decide(&v), Step::Wait(_)));
        }
    }

    #[test]
    fn direct_sends_only_what_executes() {
        assert_eq!(
            decide(&view(Route::Direct, Simulation::Executes)),
            Step::Submit(Call::Own)
        );
        assert_eq!(
            decide(&view(Route::Direct, refused(Refusal::NoReference))),
            Step::Wait("RebalanceRefused(NoReference)".into())
        );
        assert!(matches!(
            decide(&view(Route::Direct, Simulation::Unavailable("x".into()))),
            Step::Wait(_)
        ));
        let mut busy = view(Route::Direct, Simulation::Executes);
        busy.in_flight = true;
        assert!(matches!(decide(&busy), Step::Wait(_)));
    }

    #[test]
    fn public_pays_only_for_refusals_the_vault_records() {
        // Executes, or refused after the reference was read: tryRebalance does not revert.
        assert_eq!(
            decide(&view(Route::Public, Simulation::Executes)),
            Step::Submit(Call::TryRebalance)
        );
        assert_eq!(
            decide(&view(Route::Public, refused(Refusal::NoReference))),
            Step::Submit(Call::TryRebalance)
        );
        assert_eq!(
            decide(&view(Route::Public, refused(Refusal::PoolOffReference))),
            Step::Submit(Call::TryRebalance)
        );
        // Refused before it: tryRebalance reverts, so nothing is sent.
        assert!(matches!(
            decide(&view(Route::Public, refused(Refusal::RateLimited))),
            Step::Wait(_)
        ));
        assert!(matches!(
            decide(&view(
                Route::Public,
                Simulation::Reverts(Revert::Other("0x".into()))
            )),
            Step::Wait(_)
        ));

        let mut throttled = view(Route::Public, refused(Refusal::NoReference));
        throttled.throttled = true;
        assert!(matches!(decide(&throttled), Step::Wait(_)));
        let mut busy = view(Route::Public, Simulation::Executes);
        busy.in_flight = true;
        assert!(matches!(decide(&busy), Step::Wait(_)));

        let mut helper = view(Route::Public, Simulation::Executes);
        helper.uses_helper = true;
        assert_eq!(decide(&helper), Step::Submit(Call::Own));
        helper.simulation = refused(Refusal::NoReference);
        assert!(matches!(decide(&helper), Step::Wait(_)));
    }

    /// One intent over several blocks on the Titan route, as the loop drives it.
    #[test]
    fn an_intent_waits_through_empty_blocks_then_stops() {
        let nonce = U256::from(3);
        let deadline = 1_000;
        let mut offered = 0;
        // Blocks 1..=4: the mined state has no reference, the vault's nonce does not move.
        for block in 1..=4u64 {
            assert_eq!(
                precheck(nonce, deadline, nonce, 100 + 12 * block),
                Precheck::Proceed
            );
            if decide(&view(Route::Titan, refused(Refusal::NoReference))) == Step::Submit(Call::Own)
            {
                offered += 1;
            }
        }
        assert_eq!(offered, 4);
        // Block 5 included the bundle: the vault's nonce moved, and nothing more is decided.
        assert_eq!(
            precheck(nonce, deadline, U256::from(4), 160),
            Precheck::NonceSpent
        );

        // The same intent never included: the clock ends it.
        assert_eq!(precheck(nonce, deadline, nonce, 1_000), Precheck::Expired);
    }

    #[test]
    fn waiting_note_names_the_block_it_was_read_on() {
        assert_eq!(waiting_note(&Simulation::Executes, 7), None);
        assert_eq!(
            waiting_note(&refused(Refusal::PoolOffReference), 7).unwrap(),
            "RebalanceRefused(PoolOffReference) on the state of block 7"
        );
        assert!(waiting_note(&refused(Refusal::NoReference), 7)
            .unwrap()
            .starts_with("NoReference"));
    }
}

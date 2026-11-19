//! The wake: small sales to the makers ahead of a rebalance, so that the transaction is a taker
//! of each and a builder places their quotes before it.
//!
//! What is sold, to whom and for how little is the keeper's configuration: the keeper pays. A
//! request may narrow it and never widen it.

use alloy::primitives::{Address, U256};
use serde::Serialize;

/// The keeper's wake: the most it does for any intent.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WakeLimits {
    /// The makers the keeper is willing to sell to.
    pub venues: Vec<Address>,
    /// True to sell the reference's base token (WETH), false its quote token (USDC).
    pub sell_base: bool,
    /// What each maker is sold, in the sold token's smallest unit.
    pub amount: U256,
    /// The least the keeper accepts from each maker for `amount`.
    pub min_amount_out: U256,
}

/// What a request asks of the wake. Every field is optional and falls back to the keeper's.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct WakeRequest<'a> {
    pub venues: Option<&'a [Address]>,
    pub amount: Option<U256>,
    pub min_amount_out: Option<U256>,
}

/// The `Wake` struct of one transaction.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Wake {
    pub venues: Vec<Address>,
    pub sell_base: bool,
    pub amount: U256,
    pub min_amount_out: U256,
}

impl WakeLimits {
    pub fn enabled(&self) -> bool {
        !self.venues.is_empty() && !self.amount.is_zero()
    }

    /// The least the keeper accepts for `amount`: its configured price, rounded up.
    fn floor_for(&self, amount: U256) -> U256 {
        // min_amount_out / self.amount is the price floor; amount <= self.amount, so no overflow
        // beyond what the configured values already allow.
        let scaled = self.min_amount_out.saturating_mul(amount);
        let (quotient, remainder) = scaled.div_rem(self.amount);
        if remainder.is_zero() {
            quotient
        } else {
            quotient + U256::from(1)
        }
    }

    /// The wake for one request, or why the request asks for more than the keeper gives:
    /// venues outside the configured ones, a larger amount, or a lower price per unit sold.
    pub fn resolve(&self, request: &WakeRequest<'_>) -> Result<Wake, String> {
        if !self.enabled() {
            return Err("this keeper has no wake configured".into());
        }
        let venues = match request.venues {
            None => self.venues.clone(),
            Some([]) => return Err("a wake needs at least one venue".into()),
            Some(asked) => {
                for (i, venue) in asked.iter().enumerate() {
                    if !self.venues.contains(venue) {
                        return Err(format!("the keeper does not sell to the venue {venue}"));
                    }
                    if asked[..i].contains(venue) {
                        return Err(format!("the venue {venue} is named twice"));
                    }
                }
                asked.to_vec()
            }
        };
        let amount = request.amount.unwrap_or(self.amount);
        if amount.is_zero() {
            return Err("a wake sells a positive amount".into());
        }
        if amount > self.amount {
            return Err(format!(
                "the keeper sells at most {} to a venue",
                self.amount
            ));
        }
        let floor = self.floor_for(amount);
        let min_amount_out = request.min_amount_out.unwrap_or(floor);
        if min_amount_out < floor {
            return Err(format!(
                "the keeper accepts no less than {floor} for {amount}"
            ));
        }
        Ok(Wake {
            venues,
            sell_base: self.sell_base,
            amount,
            min_amount_out,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn venue(byte: u8) -> Address {
        Address::repeat_byte(byte)
    }

    /// 0.00005 WETH for at least 0.085 USDC, to three makers.
    fn limits() -> WakeLimits {
        WakeLimits {
            venues: vec![venue(1), venue(2), venue(3)],
            sell_base: true,
            amount: U256::from(50_000_000_000_000u64),
            min_amount_out: U256::from(85_000u64),
        }
    }

    #[test]
    fn an_empty_request_gets_the_keepers_wake() {
        let wake = limits().resolve(&WakeRequest::default()).unwrap();
        assert_eq!(wake.venues, limits().venues);
        assert!(wake.sell_base);
        assert_eq!(wake.amount, limits().amount);
        assert_eq!(wake.min_amount_out, limits().min_amount_out);
    }

    #[test]
    fn venues_can_be_fewer_and_reordered_never_others() {
        let asked = [venue(3), venue(1)];
        let wake = limits()
            .resolve(&WakeRequest {
                venues: Some(&asked),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(wake.venues, asked);

        let other = [venue(1), venue(9)];
        assert!(limits()
            .resolve(&WakeRequest {
                venues: Some(&other),
                ..Default::default()
            })
            .is_err());
        let twice = [venue(1), venue(1)];
        assert!(limits()
            .resolve(&WakeRequest {
                venues: Some(&twice),
                ..Default::default()
            })
            .is_err());
        assert!(limits()
            .resolve(&WakeRequest {
                venues: Some(&[]),
                ..Default::default()
            })
            .is_err());
    }

    #[test]
    fn the_amount_can_be_lowered_never_raised() {
        let half = U256::from(25_000_000_000_000u64);
        let wake = limits()
            .resolve(&WakeRequest {
                amount: Some(half),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(wake.amount, half);
        // The floor follows the amount: the same price per unit.
        assert_eq!(wake.min_amount_out, U256::from(42_500u64));

        let more = limits().amount + U256::from(1);
        assert!(limits()
            .resolve(&WakeRequest {
                amount: Some(more),
                ..Default::default()
            })
            .is_err());
        assert!(limits()
            .resolve(&WakeRequest {
                amount: Some(U256::ZERO),
                ..Default::default()
            })
            .is_err());
    }

    #[test]
    fn the_floor_can_be_raised_never_lowered() {
        let higher = U256::from(90_000u64);
        let wake = limits()
            .resolve(&WakeRequest {
                min_amount_out: Some(higher),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(wake.min_amount_out, higher);
        let lower = U256::from(84_999u64);
        assert!(limits()
            .resolve(&WakeRequest {
                min_amount_out: Some(lower),
                ..Default::default()
            })
            .is_err());

        // With a smaller amount the floor is the configured price for that amount, rounded up.
        let third = U256::from(16_666_666_666_667u64);
        let request = |min: u64| WakeRequest {
            amount: Some(third),
            min_amount_out: Some(U256::from(min)),
            ..Default::default()
        };
        assert_eq!(
            limits()
                .resolve(&WakeRequest {
                    amount: Some(third),
                    ..Default::default()
                })
                .unwrap()
                .min_amount_out,
            U256::from(28_334u64)
        );
        assert!(limits().resolve(&request(28_334)).is_ok());
        assert!(limits().resolve(&request(28_333)).is_err());
    }

    #[test]
    fn no_venues_or_no_amount_is_no_wake() {
        let mut none = limits();
        none.venues.clear();
        assert!(!none.enabled());
        assert!(none.resolve(&WakeRequest::default()).is_err());
        let mut zero = limits();
        zero.amount = U256::ZERO;
        assert!(zero.resolve(&WakeRequest::default()).is_err());
    }
}

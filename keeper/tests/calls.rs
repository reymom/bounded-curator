//! The transaction each kind of `via` becomes: target, selector, arguments and gas limit.
//! Selectors are the ones `cast sig` computes from `src/periphery/RebalanceHelper.sol`.

use alloy::{
    primitives::{address, hex, Address, Bytes, B256, U256},
    signers::local::PrivateKeySigner,
    sol_types::SolCall,
};
use keeper::{
    abi::{ICuratedVaultHook, IRebalanceHelper},
    chain::Chain,
    config::Config,
    intent::{Intent, Record, Submission, Via},
    machine::Call,
};

const VAULT: Address = address!("e5ABae01875D8Ad08336C09371E3A77d8D912800");
const HELPER: Address = address!("19f33b95aefb7cac5888f5a5cc9edf96ed73a6d4");
const STELAXIS: Address = address!("77047Af6CD8f7f84d96A020a2833d24916b75FDE");
const TEMPEST: Address = address!("00000003f1ec2379e79F58E12EC6C4F51Ee92149");

fn config(extra: &str) -> Config {
    let text = format!(
        r#"
        rpc_url = "http://127.0.0.1:1"
        chain_id = 1
        vault = "{VAULT}"
        helper = "{HELPER}"
        keystore = "/nowhere"
        password_file = "/nowhere"
        helper_max_amount0_in = "1000000000"
        helper_max_amount1_in = "500000000000000000"
        {extra}
        "#
    );
    Config::parse(&text, |_| None).unwrap()
}

/// No request leaves this: the providers connect on first use.
fn chain(extra: &str) -> Chain {
    Chain::new(&config(extra), PrivateKeySigner::random()).unwrap()
}

fn record(via: Via) -> Record {
    let submission = Submission {
        vault: VAULT,
        intent: Intent {
            tick_lower: 200_960,
            tick_upper: 201_560,
            bound_mode: 0,
            max_deviation_bps: 30,
            swap_zero_for_one: false,
            swap_amount_in: U256::ZERO,
            max_shortfall_bps: 0,
            deadline: 1_794_874_319,
            nonce: U256::from(3),
        },
        signature: Bytes::from(vec![7u8; 65]),
        via,
    };
    Record::new(B256::repeat_byte(1), submission, 0, 0)
}

fn wake(venues: Option<Vec<Address>>, amount: Option<u64>, min_amount_out: Option<u64>) -> Via {
    Via::Wake {
        venues,
        amount: amount.map(U256::from),
        min_amount_out: min_amount_out.map(U256::from),
    }
}

#[test]
fn rebalance_and_try_rebalance_go_to_the_vault() {
    let chain = chain("");
    let record = record(Via::Rebalance);
    let (to, data) = chain.call_data(&record, Call::Own).unwrap();
    assert_eq!((to, &data[..4]), (VAULT, &hex!("82e5340d")[..]));
    let call = ICuratedVaultHook::rebalanceCall::abi_decode(&data).unwrap();
    assert_eq!(call.intent, record.intent.to_sol().unwrap());
    assert_eq!(call.signature, record.signature);

    let (to, data) = chain.call_data(&record, Call::TryRebalance).unwrap();
    assert_eq!((to, &data[..4]), (VAULT, &hex!("e12a6d6c")[..]));
}

#[test]
fn trade_back_carries_the_capped_amounts() {
    let chain = chain("");
    let via = Via::TradeBack {
        target_deviation_bps: 2,
        max_amount0_in: Some(U256::MAX),
        max_amount1_in: Some(U256::from(7)),
    };
    let (to, data) = chain.call_data(&record(via), Call::Own).unwrap();
    assert_eq!((to, &data[..4]), (HELPER, &hex!("7a8d6b1c")[..]));
    let call = IRebalanceHelper::tradeBackAndRebalanceCall::abi_decode(&data).unwrap();
    assert_eq!(call.targetDeviationBps, U256::from(2));
    // Asked for everything: the keeper's cap. Asked for less: that.
    assert_eq!(call.maxAmount0In, U256::from(1_000_000_000u64));
    assert_eq!(call.maxAmount1In, U256::from(7));
}

#[test]
fn wake_carries_the_keepers_wake_by_default() {
    let chain = chain("");
    let (to, data) = chain
        .call_data(&record(wake(None, None, None)), Call::Own)
        .unwrap();
    assert_eq!((to, &data[..4]), (HELPER, &hex!("d401797d")[..]));
    let call = IRebalanceHelper::wakeAndRebalanceCall::abi_decode(&data).unwrap();
    assert_eq!(call.intent.nonce, U256::from(3));
    assert_eq!(call.wake.venues.len(), 7);
    assert_eq!(
        (call.wake.venues[0], call.wake.venues[6]),
        (STELAXIS, TEMPEST)
    );
    assert!(call.wake.sellBase);
    assert_eq!(call.wake.amount, U256::from(50_000_000_000_000u64));
    assert_eq!(call.wake.minAmountOut, U256::from(85_000u64));
}

#[test]
fn a_request_narrows_the_wake_and_cannot_widen_it() {
    let chain = chain("");
    let narrowed = wake(
        Some(vec![TEMPEST, STELAXIS]),
        Some(10_000_000_000_000),
        Some(20_000),
    );
    let (_, data) = chain.call_data(&record(narrowed), Call::Own).unwrap();
    let call = IRebalanceHelper::wakeAndRebalanceCall::abi_decode(&data).unwrap();
    assert_eq!(call.wake.venues, vec![TEMPEST, STELAXIS]);
    assert_eq!(call.wake.amount, U256::from(10_000_000_000_000u64));
    assert_eq!(call.wake.minAmountOut, U256::from(20_000u64));

    // A venue the keeper does not sell to, a larger amount, a lower price: no call is built.
    assert!(chain
        .call_data(&record(wake(Some(vec![HELPER]), None, None)), Call::Own)
        .is_err());
    assert!(chain
        .call_data(
            &record(wake(None, Some(50_000_000_000_001), None)),
            Call::Own
        )
        .is_err());
    assert!(chain
        .call_data(&record(wake(None, None, Some(84_999))), Call::Own)
        .is_err());
    assert!(chain
        .call_data(
            &record(wake(None, Some(10_000_000_000_000), Some(16_999))),
            Call::Own
        )
        .is_err());
}

#[test]
fn wake_trade_back_carries_both() {
    let chain = chain("wake_sell_base = false\nwake_amount = \"100000\"\nwake_min_amount_out = \"50000000000000\"");
    let via = Via::WakeTradeBack {
        venues: Some(vec![STELAXIS]),
        amount: None,
        min_amount_out: None,
        target_deviation_bps: 1,
        max_amount0_in: None,
        max_amount1_in: Some(U256::from(9)),
    };
    let (to, data) = chain.call_data(&record(via), Call::Own).unwrap();
    assert_eq!((to, &data[..4]), (HELPER, &hex!("1511fce3")[..]));
    let call = IRebalanceHelper::wakeTradeBackAndRebalanceCall::abi_decode(&data).unwrap();
    assert_eq!(call.wake.venues, vec![STELAXIS]);
    assert!(!call.wake.sellBase);
    assert_eq!(call.wake.amount, U256::from(100_000u64));
    assert_eq!(call.wake.minAmountOut, U256::from(50_000_000_000_000u64));
    assert_eq!(call.targetDeviationBps, U256::from(1));
    assert_eq!(call.maxAmount0In, U256::from(1_000_000_000u64));
    assert_eq!(call.maxAmount1In, U256::from(9));
}

#[test]
fn without_venues_or_a_helper_there_is_no_wake() {
    let no_venues = chain("wake_venues = []");
    assert!(no_venues
        .call_data(&record(wake(None, None, None)), Call::Own)
        .is_err());

    let text = format!(
        "rpc_url = \"http://127.0.0.1:1\"\nchain_id = 1\nvault = \"{VAULT}\"\nkeystore = \"/k\"\npassword_file = \"/p\""
    );
    let no_helper = Chain::new(
        &Config::parse(&text, |_| None).unwrap(),
        PrivateKeySigner::random(),
    )
    .unwrap();
    assert!(no_helper
        .call_data(&record(wake(None, None, None)), Call::Own)
        .is_err());
    assert!(no_helper
        .call_data(&record(Via::Rebalance), Call::Own)
        .is_ok());
}

#[test]
fn each_kind_has_its_gas_limit() {
    let chain = chain("gas_limit = 1000000\ngas_limit_trade_back = 2000000");
    assert_eq!(chain.gas_limit_for(&Via::Rebalance), 1_000_000);
    let trade_back = Via::TradeBack {
        target_deviation_bps: 0,
        max_amount0_in: None,
        max_amount1_in: None,
    };
    assert_eq!(chain.gas_limit_for(&trade_back), 2_000_000);
    assert_eq!(chain.gas_limit_for(&wake(None, None, None)), 4_500_000);
}

#[tokio::test]
async fn the_signed_transaction_carries_the_limit_and_its_hash_is_keccak_of_the_raw_bytes() {
    use alloy::{
        consensus::{Transaction, TxEnvelope},
        eips::eip2718::Decodable2718,
        primitives::keccak256,
    };
    let chain = chain("max_fee_gwei = 2.0\npriority_fee_gwei = 0.5");
    let record = record(wake(None, None, None));
    let (to, data) = chain.call_data(&record, Call::Own).unwrap();
    let signed = chain
        .sign(to, data.clone(), 41, chain.gas_limit_for(&record.via))
        .await
        .unwrap();
    assert_eq!(signed.hash, keccak256(&signed.raw));
    let envelope = TxEnvelope::decode_2718(&mut signed.raw.as_ref()).unwrap();
    assert_eq!(*envelope.tx_hash(), signed.hash);
    assert_eq!(envelope.to(), Some(HELPER));
    assert_eq!(envelope.gas_limit(), 4_500_000);
    assert_eq!(envelope.nonce(), 41);
    assert_eq!(envelope.chain_id(), Some(1));
    assert_eq!(envelope.max_fee_per_gas(), 2_000_000_000);
    assert_eq!(envelope.max_priority_fee_per_gas(), Some(500_000_000));
    assert_eq!(envelope.input(), &data);
}

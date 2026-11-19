//! The keeper's EIP-712 hashing against values computed outside it.
//!
//! The vectors were produced with Foundry against a vault deployed by `script/Deploy.s.sol` on a
//! local fork (chain id 31337, vault 0xe5ABae01875D8Ad08336C09371E3A77d8D912800):
//!
//! ```text
//! cast call $VAULT "REBALANCE_INTENT_TYPEHASH()(bytes32)"
//! cast call $VAULT "hashIntent((int24,int24,uint8,uint16,bool,uint256,uint16,uint48,uint256))(bytes32)" "(…)"
//! cast keccak $(cast abi-encode -- "f(bytes32,int24,…,uint256)" $TYPEHASH …)      # the struct hashes
//! cast wallet sign --no-hash $DIGEST --private-key <anvil's first key>
//! ```
//!
//! `test/KeeperVectors.t.sol` asserts the same struct hashes and the digest's construction in Solidity.

use alloy::{
    primitives::{address, b256, hex, keccak256, Address, B256, U256},
    signers::{local::PrivateKeySigner, SignerSync},
    sol_types::{SolCall, SolStruct},
};
use keeper::{
    abi::{ICuratedVaultHook, IRebalanceHelper, RebalanceIntent},
    intent::{domain, recover, Intent, IntentError},
};

const VAULT: Address = address!("e5ABae01875D8Ad08336C09371E3A77d8D912800");
const CHAIN_ID: u64 = 31337;
/// Anvil's first development key, which is public.
const ANVIL_KEY_0: B256 = b256!("ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80");

fn plain() -> Intent {
    Intent {
        tick_lower: 200_960,
        tick_upper: 201_560,
        bound_mode: 0,
        max_deviation_bps: 30,
        swap_zero_for_one: false,
        swap_amount_in: U256::ZERO,
        max_shortfall_bps: 0,
        deadline: 1_794_874_319,
        nonce: U256::ZERO,
    }
}

/// Negative ticks, `Inside` mode, a swap, the largest uint48 deadline.
fn with_everything() -> Intent {
    Intent {
        tick_lower: -887_270,
        tick_upper: -120,
        bound_mode: 1,
        max_deviation_bps: 25,
        swap_zero_for_one: true,
        swap_amount_in: U256::from(5_000_000_000_000_000_000u64),
        max_shortfall_bps: 7,
        deadline: 281_474_976_710_655,
        nonce: U256::from(42),
    }
}

#[test]
fn typehash_is_the_vaults() {
    let type_string = "RebalanceIntent(int24 tickLower,int24 tickUpper,uint8 boundMode,uint16 maxDeviationBps,\
                       bool swapZeroForOne,uint256 swapAmountIn,uint16 maxShortfallBps,uint48 deadline,uint256 nonce)";
    assert_eq!(RebalanceIntent::eip712_encode_type(), type_string);
    let typehash = b256!("7fed765014e77d1302f6041c61ad67c5cbb42cd1dd38763b5b819b2dfadae8a6");
    assert_eq!(keccak256(type_string), typehash);
    assert_eq!(plain().to_sol().unwrap().eip712_type_hash(), typehash);
}

#[test]
fn struct_hashes_match_abi_encode_in_solidity() {
    assert_eq!(
        plain().struct_hash().unwrap(),
        b256!("ea2bd77941d3b8c0b5fee11a59c0ad9e2d17a33c0f1d9a1694929b2fde1878b4")
    );
    assert_eq!(
        with_everything().struct_hash().unwrap(),
        b256!("091d2dcc6ddfcaa4bbcdacf05308b3f61831eed7e5b35116b55dd0fda8e2eb90")
    );
}

#[test]
fn domain_separator_is_name_version_chain_and_vault() {
    assert_eq!(
        domain(CHAIN_ID, VAULT).separator(),
        b256!("e3efd5afc9ae3b32f3554b484a08575e1b6e496f6385a2b9cfbf33b866e15180")
    );
}

#[test]
fn digests_match_the_deployed_vaults_hash_intent() {
    assert_eq!(
        plain().digest(CHAIN_ID, VAULT).unwrap(),
        b256!("19ab5647b7c385791372e2363c749a782dab5b8b043b460c92512acc02f19848")
    );
    assert_eq!(
        with_everything().digest(CHAIN_ID, VAULT).unwrap(),
        b256!("da3ca3c53cebc1ecd9a8eb2546130a4797a1df0a020e6b921ec47053901eb781")
    );
    // The domain binds both: another chain or another vault is another digest.
    assert_ne!(
        plain().digest(1, VAULT).unwrap(),
        plain().digest(CHAIN_ID, VAULT).unwrap()
    );
    assert_ne!(
        plain().digest(CHAIN_ID, Address::ZERO).unwrap(),
        plain().digest(CHAIN_ID, VAULT).unwrap()
    );
}

#[test]
fn signature_is_the_one_cast_produces_and_recovers_to_the_signer() {
    let signer = PrivateKeySigner::from_bytes(&ANVIL_KEY_0).unwrap();
    let digest = plain().digest(CHAIN_ID, VAULT).unwrap();
    let signature = signer.sign_hash_sync(&digest).unwrap().as_bytes();
    assert_eq!(
        signature,
        hex!(
            "0c669bf30e0c596d9dc9cb745a6b6cde7985a3bdf18bd208603a6dc062003f36"
            "65712fdad34c846f61a28aed210fbadb616e9c10218074f1f1ef7a7b81ee175d1c"
        )
    );
    assert_eq!(recover(digest, &signature), Some(signer.address()));
    assert_eq!(
        signer.address(),
        address!("f39Fd6e51aad88F6F4ce6aB8827279cffFb92266")
    );

    // Over another intent the same bytes recover to somebody else.
    let other = with_everything().digest(CHAIN_ID, VAULT).unwrap();
    assert_ne!(recover(other, &signature), Some(signer.address()));
}

#[test]
fn recover_takes_what_openzeppelin_takes() {
    let signer = PrivateKeySigner::from_bytes(&ANVIL_KEY_0).unwrap();
    let digest = plain().digest(CHAIN_ID, VAULT).unwrap();
    let signature = signer.sign_hash_sync(&digest).unwrap().as_bytes();

    // 64 bytes (EIP-2098) and a v of 0 or 1 are refused by the vault's ECDSA.
    assert_eq!(recover(digest, &signature[..64]), None);
    let mut parity = signature;
    parity[64] -= 27;
    assert_eq!(recover(digest, &parity), None);

    // The mirrored signature (n - s, the other v) is valid on the curve and refused too.
    let n = U256::from_be_bytes(hex!(
        "fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141"
    ));
    let s = U256::from_be_slice(&signature[32..64]);
    let mut mirrored = signature;
    mirrored[32..64].copy_from_slice(&(n - s).to_be_bytes::<32>());
    mirrored[64] = if signature[64] == 27 { 28 } else { 27 };
    assert_eq!(recover(digest, &mirrored), None);
    assert_eq!(recover(digest, &[]), None);
}

#[test]
fn fields_outside_their_solidity_types_are_refused() {
    let mut intent = plain();
    intent.bound_mode = 2;
    assert_eq!(intent.to_sol().unwrap_err(), IntentError::BoundMode(2));
    let mut intent = plain();
    intent.tick_upper = 8_388_608;
    assert_eq!(intent.to_sol().unwrap_err(), IntentError::Tick(8_388_608));
    let mut intent = plain();
    intent.tick_lower = -8_388_609;
    assert!(intent.to_sol().is_err());
    let mut intent = plain();
    intent.deadline = 1 << 48;
    assert_eq!(intent.to_sol().unwrap_err(), IntentError::Deadline(1 << 48));
    // The edges fit.
    let mut intent = plain();
    (intent.tick_lower, intent.tick_upper, intent.deadline) =
        (-8_388_608, 8_388_607, (1 << 48) - 1);
    assert!(intent.to_sol().is_ok());
}

#[test]
fn function_selectors_are_the_ones_cast_computes() {
    // cast sig "rebalance((int24,int24,uint8,uint16,bool,uint256,uint16,uint48,uint256),bytes)" and so on.
    assert_eq!(ICuratedVaultHook::rebalanceCall::SELECTOR, hex!("82e5340d"));
    assert_eq!(
        ICuratedVaultHook::tryRebalanceCall::SELECTOR,
        hex!("e12a6d6c")
    );
    assert_eq!(
        IRebalanceHelper::tradeBackAndRebalanceCall::SELECTOR,
        hex!("7a8d6b1c")
    );
}

#[test]
fn json_uses_the_solidity_field_names() {
    let json = r#"{"tickLower":-887270,"tickUpper":-120,"boundMode":1,"maxDeviationBps":25,"swapZeroForOne":true,
                   "swapAmountIn":"5000000000000000000","maxShortfallBps":7,"deadline":281474976710655,"nonce":"0x2a"}"#;
    let intent: Intent = serde_json::from_str(json).unwrap();
    assert_eq!(intent, with_everything());
    let back: Intent = serde_json::from_str(&serde_json::to_string(&intent).unwrap()).unwrap();
    assert_eq!(back, intent);
    assert!(serde_json::from_str::<Intent>(&json.replace("\"nonce\"", "\"nonse\"")).is_err());
}

#[test]
fn a_submission_names_how_it_is_sent() {
    use keeper::intent::{Submission, Via};
    let body = |via: &str| {
        format!(
            r#"{{"vault":"0xe5ABae01875D8Ad08336C09371E3A77d8D912800","signature":"0x00",{via}
                "intent":{{"tickLower":1,"tickUpper":2,"boundMode":0,"maxDeviationBps":30,"swapZeroForOne":false,
                           "swapAmountIn":"0","maxShortfallBps":0,"deadline":5,"nonce":"0"}}}}"#
        )
    };
    let plain: Submission = serde_json::from_str(&body("")).unwrap();
    assert_eq!(plain.via, Via::Rebalance);
    let plain: Submission = serde_json::from_str(&body(r#""via":{"kind":"rebalance"},"#)).unwrap();
    assert_eq!(plain.via, Via::Rebalance);

    let traded: Submission = serde_json::from_str(&body(
        r#""via":{"kind":"tradeBack","targetDeviationBps":2,"maxAmount1In":"7"},"#,
    ))
    .unwrap();
    let expected = Via::TradeBack {
        target_deviation_bps: 2,
        max_amount0_in: None,
        max_amount1_in: Some(U256::from(7)),
    };
    assert_eq!(traded.via, expected);
    assert!(traded.via.uses_helper());
    let back: Via = serde_json::from_str(&serde_json::to_string(&traded.via).unwrap()).unwrap();
    assert_eq!(back, expected);

    let wake: Submission = serde_json::from_str(&body(r#""via":{"kind":"wake"},"#)).unwrap();
    assert_eq!(
        wake.via,
        Via::Wake {
            venues: None,
            amount: None,
            min_amount_out: None
        }
    );
    assert!(wake.via.wake().is_some() && wake.via.trade_back().is_none());
    let both: Submission = serde_json::from_str(&body(
        r#""via":{"kind":"wakeTradeBack","venues":["0x77047Af6CD8f7f84d96A020a2833d24916b75FDE"],"amount":"25000000000000",
            "minAmountOut":"50000","targetDeviationBps":1,"maxAmount0In":"9"},"#,
    ))
    .unwrap();
    let request = both.via.wake().unwrap();
    assert_eq!(request.venues.unwrap().len(), 1);
    assert_eq!(request.amount, Some(U256::from(25_000_000_000_000u64)));
    assert_eq!(request.min_amount_out, Some(U256::from(50_000u64)));
    assert_eq!(both.via.trade_back(), Some((1, Some(U256::from(9)), None)));
    assert_eq!(
        (wake.via.name(), both.via.name()),
        ("wake", "wakeTradeBack")
    );

    // A way of sending this build does not know is refused, not sent as something else.
    assert!(serde_json::from_str::<Submission>(&body(r#""via":{"kind":"flash"},"#)).is_err());
    assert!(serde_json::from_str::<Submission>(&body(
        r#""via":{"kind":"wake","sellBase":false},"#
    ))
    .is_err());
    assert!(serde_json::from_str::<Submission>(&body(
        r#""via":{"kind":"tradeBack","maxAmountIn":"7"},"#
    ))
    .is_err());
}

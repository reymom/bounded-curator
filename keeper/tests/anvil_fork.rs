//! The keeper against a vault deployed by `script/Deploy.s.sol` on a local anvil fork of mainnet.
//!
//! Ignored by default: it needs `anvil` and `forge` on the PATH and an archive RPC for the pinned
//! block (`MAINNET_RPC_URL`, or the default of `foundry.toml`). Nothing is sent anywhere but to
//! the anvil this test starts.
//!
//! ```text
//! cargo test --test anvil_fork -- --ignored --nocapture
//! ```
//!
//! The fork is the parent of block 26,431,093 with Titan's state overrides for that block
//! replayed on it (`test/fixtures/titan_26431093.json`), as in the Solidity fork tests. The
//! makers' quotes are valid at that block's timestamp only, which lets the test decide when a
//! reference exists: it holds the chain's clock before it, then moves it there.

use std::{
    net::TcpListener,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex, RwLock,
    },
    time::Duration,
};

use alloy::{
    eips::BlockNumberOrTag,
    network::EthereumWallet,
    primitives::{address, b256, keccak256, Address, Bytes, B256, U256},
    providers::{DynProvider, Provider, ProviderBuilder},
    signers::{local::PrivateKeySigner, SignerSync},
    sol,
    sol_types::SolValue,
};
use keeper::{
    api::{self, AppState},
    chain::Chain,
    config::Config,
    intent::{Intent, Record, Status, Submission, Via},
    keeper::Keeper,
    signer,
    store::Store,
};
use serde_json::{json, Value};

sol! {
    #[sol(rpc)]
    interface IVault {
        function deposit(uint256 shares, uint256 amount0Max, uint256 amount1Max, address recipient)
            external returns (uint256 amount0, uint256 amount1);
        function hashIntent((int24,int24,uint8,uint16,bool,uint256,uint16,uint48,uint256) calldata intent)
            external view returns (bytes32);
        function nonce() external view returns (uint256);
        function tickLower() external view returns (int24);
        function tickUpper() external view returns (int24);
        function positionLiquidity() external view returns (uint128);
    }

    #[sol(rpc)]
    interface IERC20 {
        function approve(address spender, uint256 amount) external returns (bool);
        function balanceOf(address account) external view returns (uint256);
    }
}

const WETH: Address = address!("C02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2");
const USDC: Address = address!("A0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48");
/// Storage slots of the two tokens' balance mappings.
const USDC_BALANCES_SLOT: u64 = 9;
const WETH_BALANCES_SLOT: u64 = 3;
/// Anvil's first two development keys, which are public. The first deploys and deposits; the
/// second is the keeper's, read from the keystore in `tests/data`.
const ANVIL_KEY_0: B256 = b256!("ac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80");
const ANVIL_KEY_1: B256 = b256!("59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d");
/// What the five venues give on the fixture, in USDC (6 decimals) per WETH. On anvil the block
/// number is past the fixture's and one venue drops out, which moves the mid by a fraction of a bp.
const FIXTURE_MID: u64 = 1_816_993_500;

struct Anvil {
    child: Child,
    url: String,
}

impl Drop for Anvil {
    fn drop(&mut self) {
        // Asked to stop, anvil writes what it fetched from the fork endpoint to Foundry's cache,
        // and the next run needs the endpoint for little more than the block header.
        let _ = Command::new("kill")
            .args(["-TERM", &self.child.id().to_string()])
            .status();
        for _ in 0..50 {
            if self.child.try_wait().ok().flatten().is_some() {
                return;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn repo() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .to_path_buf()
}

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

fn run(command: &mut Command) -> String {
    let output = command
        .current_dir(repo())
        .output()
        .expect("running a Foundry tool");
    let stdout = String::from_utf8_lossy(&output.stdout).to_string();
    assert!(
        output.status.success(),
        "{command:?} failed:\n{stdout}\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    stdout
}

async fn rpc(provider: &DynProvider, method: &'static str, params: Value) -> Value {
    // Anvil fetches what it has not seen from the fork endpoint, and a public one rate-limits.
    for attempt in 0.. {
        match provider
            .raw_request::<_, Value>(method.into(), params.clone())
            .await
        {
            Ok(value) => return value,
            Err(error) if attempt < 20 && error.to_string().contains("429") => {
                tokio::time::sleep(Duration::from_secs(3)).await;
            }
            Err(error) => panic!("{method}: {error}"),
        }
    }
    unreachable!()
}

/// Writes `amount` into a token's balance mapping.
async fn set_balance(
    provider: &DynProvider,
    token: Address,
    slot: u64,
    account: Address,
    amount: U256,
) {
    let key = keccak256((account, U256::from(slot)).abi_encode());
    rpc(
        provider,
        "anvil_setStorageAt",
        json!([token, key, B256::from(amount)]),
    )
    .await;
}

/// The pool sqrt price (WETH per USDC, Q96) of a mid in USDC per WETH, `bps_off` above it.
fn sqrt_price_x96(mid: u64, bps_off: u64) -> U256 {
    let ratio: U256 = (U256::from(10).pow(U256::from(18)) << 192usize) / U256::from(mid);
    ratio.root(2) * U256::from(2_000_000 + 100 * bps_off) / U256::from(2_000_000)
}

/// The tick of a mid, rounded down to the pool's spacing of 10.
fn ref_tick(mid: u64) -> i32 {
    let price = 1e18 / mid as f64;
    let tick = (price.ln() / 1.0001f64.ln()).floor() as i32;
    tick.div_euclid(10) * 10
}

fn sign(curator: &PrivateKeySigner, intent: &Intent, chain_id: u64, vault: Address) -> Bytes {
    curator
        .sign_hash_sync(&intent.digest(chain_id, vault).unwrap())
        .unwrap()
        .as_bytes()
        .into()
}

/// A running keeper: its loop and its API, over one store file.
struct Running {
    api: String,
    tasks: Vec<tokio::task::JoinHandle<()>>,
}

impl Running {
    async fn start(config: Config) -> Self {
        let config = Arc::new(config);
        let chain = Chain::new(
            &config,
            signer::load(&config.keystore, &config.password_file).unwrap(),
        )
        .unwrap();
        chain.check_deployment().await.unwrap();
        let store = Arc::new(Store::open(&config.store).unwrap());
        let health = Arc::new(RwLock::new(Default::default()));
        let state = AppState {
            config: config.clone(),
            chain: chain.clone(),
            store: store.clone(),
            health: health.clone(),
        };
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let api = format!("http://{}", listener.local_addr().unwrap());
        let serving =
            tokio::spawn(async move { axum::serve(listener, api::router(state)).await.unwrap() });
        let looping = tokio::spawn(
            Keeper {
                config,
                chain,
                store,
                health,
            }
            .run(),
        );
        Self {
            api,
            tasks: vec![looping, serving],
        }
    }

    fn stop_loop(&self) {
        self.tasks[0].abort();
    }

    async fn stop(self) {
        for task in self.tasks {
            task.abort();
            let _ = task.await;
        }
    }

    async fn post(&self, submission: &Submission) -> (u16, Value) {
        let response = reqwest::Client::new()
            .post(format!("{}/intents", self.api))
            .json(submission)
            .send()
            .await
            .unwrap();
        (response.status().as_u16(), response.json().await.unwrap())
    }

    async fn get(&self, hash: B256) -> Record {
        reqwest::get(format!("{}/intents/{hash}", self.api))
            .await
            .unwrap()
            .json()
            .await
            .unwrap()
    }

    /// Polls the intent until `done` holds for it.
    async fn wait_for(&self, hash: B256, what: &str, done: impl Fn(&Record) -> bool) -> Record {
        for _ in 0..1200 {
            let record = self.get(hash).await;
            if done(&record) {
                return record;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        panic!("timed out waiting for {what}: {:?}", self.get(hash).await);
    }
}

/// A stand-in for Titan's RPC: takes `eth_sendBundle`, keeps what it was sent, and while
/// `include` is set mines the bundle's transaction on anvil, as a builder winning the block would.
#[derive(Clone)]
struct MockBuilder {
    bundles: Arc<Mutex<Vec<Value>>>,
    include: Arc<AtomicBool>,
    anvil: DynProvider,
}

async fn mock_builder(
    axum::extract::State(builder): axum::extract::State<MockBuilder>,
    axum::Json(request): axum::Json<Value>,
) -> axum::Json<Value> {
    assert_eq!(request["method"], "eth_sendBundle");
    let bundle = request["params"][0].clone();
    builder.bundles.lock().unwrap().push(bundle.clone());
    if builder.include.load(Ordering::SeqCst) {
        rpc(
            &builder.anvil,
            "eth_sendRawTransaction",
            json!([bundle["txs"][0]]),
        )
        .await;
    }
    axum::Json(
        json!({ "jsonrpc": "2.0", "id": request["id"], "result": { "bundleHash": B256::ZERO } }),
    )
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs anvil, forge and an archive RPC; see the module comment"]
async fn keeper_executes_intents_on_a_forked_vault() {
    let fixture: Value = serde_json::from_str(
        &std::fs::read_to_string(repo().join("test/fixtures/titan_26431093.json")).unwrap(),
    )
    .unwrap();
    let fork_block = fixture["forkBlock"].as_u64().unwrap();
    let target_time = fixture["targetTime"].as_u64().unwrap();

    //------------------------------------------------------------------//
    // A fork, the repo's deployment on it, a deposit, Titan's overrides //
    //------------------------------------------------------------------//
    let port = free_port();
    let fork_url =
        std::env::var("MAINNET_RPC_URL").unwrap_or_else(|_| "https://eth.drpc.org".into());
    let child = Command::new("anvil")
        .args([
            "--fork-url",
            &fork_url,
            "--fork-block-number",
            &fork_block.to_string(),
        ])
        .args(["--chain-id", "31337", "--port", &port.to_string()])
        // A public endpoint rate-limits; what it served once is cached under ~/.foundry/cache.
        .args(["--retries", "12", "--fork-retry-backoff", "1500"])
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .expect("anvil not found");
    let mut anvil = Anvil {
        child,
        url: format!("http://127.0.0.1:{port}"),
    };

    let deployer = PrivateKeySigner::from_bytes(&ANVIL_KEY_0).unwrap();
    let keeper_key = PrivateKeySigner::from_bytes(&ANVIL_KEY_1).unwrap();
    let (owner, keeper_address) = (deployer.address(), keeper_key.address());
    let curator = PrivateKeySigner::random();
    let provider = ProviderBuilder::new()
        .wallet(EthereumWallet::from(deployer))
        .connect_http(anvil.url.parse().unwrap())
        .erased();
    let as_keeper = ProviderBuilder::new()
        .wallet(EthereumWallet::from(keeper_key))
        .connect_http(anvil.url.parse().unwrap())
        .erased();
    // Anvil answers once it has the fork block from the endpoint, which a public one can delay.
    for _ in 0..600 {
        if provider.get_chain_id().await.is_ok() {
            break;
        }
        if anvil.child.try_wait().unwrap().is_some() {
            let mut said = String::new();
            let _ = std::io::Read::read_to_string(anvil.child.stderr.as_mut().unwrap(), &mut said);
            panic!("anvil exited (the fork endpoint must be an archive node and answer):\n{said}");
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    assert_eq!(
        provider
            .get_chain_id()
            .await
            .expect("anvil did not come up"),
        31337
    );
    // Every block keeps its parent's timestamp until the test says otherwise.
    rpc(&provider, "anvil_setBlockTimestampInterval", json!([0])).await;

    // The pool starts 8 bps above the makers' price: further than the vault's 5 bps ceiling.
    run(Command::new("forge")
        .args([
            "script",
            "script/Deploy.s.sol",
            "--rpc-url",
            &anvil.url,
            "--broadcast",
            "--unlocked",
        ])
        .args(["--sender", &owner.to_string()])
        .env("CURATOR", curator.address().to_string())
        .env(
            "INIT_SQRT_PRICE_X96",
            sqrt_price_x96(FIXTURE_MID, 8).to_string(),
        ));
    let broadcast: Value = serde_json::from_str(
        &std::fs::read_to_string(repo().join("broadcast/Deploy.s.sol/31337/run-latest.json"))
            .unwrap(),
    )
    .unwrap();
    let vault: Address = broadcast["returns"]["hook"]["value"]
        .as_str()
        .unwrap()
        .parse()
        .unwrap();
    let created = run(Command::new("forge")
        .args([
            "create",
            "src/periphery/RebalanceHelper.sol:RebalanceHelper",
            "--rpc-url",
            &anvil.url,
        ])
        .args(["--broadcast", "--unlocked", "--from", &owner.to_string()])
        .args(["--constructor-args", &vault.to_string()]));
    let helper: Address = created
        .lines()
        .find_map(|line| line.strip_prefix("Deployed to: "))
        .expect("helper address")
        .trim()
        .parse()
        .unwrap();

    let usdc = |n: u64| U256::from(n) * U256::from(1_000_000u64);
    let weth = |n: u64| U256::from(n) * U256::from(10).pow(U256::from(18));
    for account in [owner, keeper_address] {
        set_balance(
            &provider,
            USDC,
            USDC_BALANCES_SLOT,
            account,
            usdc(10_000_000),
        )
        .await;
        set_balance(&provider, WETH, WETH_BALANCES_SLOT, account, weth(5_000)).await;
    }
    for token in [USDC, WETH] {
        IERC20::new(token, &provider)
            .approve(vault, U256::MAX)
            .send()
            .await
            .unwrap()
            .get_receipt()
            .await
            .unwrap();
        // The keeper pays for the helper's trade back, in whichever token the pool has to be sold.
        IERC20::new(token, &as_keeper)
            .approve(helper, U256::MAX)
            .send()
            .await
            .unwrap()
            .get_receipt()
            .await
            .unwrap();
    }
    // Shares are liquidity: about 70 WETH and 127,000 USDC in the initial range.
    let liquidity = U256::from(10).pow(U256::from(17));
    let deposited = IVault::new(vault, &provider)
        .deposit(liquidity, U256::MAX, U256::MAX, owner)
        .send()
        .await
        .unwrap()
        .get_receipt()
        .await
        .unwrap();
    assert!(deposited.status());

    // Titan's state for the target block. The clock stays on the parent's time, where the
    // makers' quotes are not valid yet.
    let storage = &fixture["storage"];
    for i in 0..storage["accounts"].as_array().unwrap().len() {
        rpc(
            &provider,
            "anvil_setStorageAt",
            json!([
                storage["accounts"][i],
                storage["slots"][i],
                storage["values"][i]
            ]),
        )
        .await;
    }
    for (kind, method) in [
        ("balances", "anvil_setBalance"),
        ("nonces", "anvil_setNonce"),
    ] {
        let entries = &fixture[kind];
        for i in 0..entries["accounts"].as_array().unwrap().len() {
            let value = &entries["values"][i];
            let value: U256 = match value.as_str() {
                Some(text) => text.parse().unwrap(),
                None => U256::from(value.as_u64().unwrap()),
            };
            rpc(&provider, method, json!([entries["accounts"][i], value])).await;
        }
    }

    //-----------------------------//
    // The keeper, on the direct route //
    //-----------------------------//
    let dir = tempfile::tempdir().unwrap();
    let keystore = dir.path().join("keeper.keystore");
    let password = dir.path().join("keystore.pass");
    std::fs::copy(
        Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/data/anvil1.keystore.json"),
        &keystore,
    )
    .unwrap();
    std::fs::write(&password, "keeper-test\n").unwrap();
    let store_path = dir.path().join("intents.jsonl");
    let config = |route: &str, titan_url: &str| {
        let text = format!(
            r#"
            rpc_url = "{}"
            titan_url = "{titan_url}"
            chain_id = 31337
            vault = "{vault}"
            helper = "{helper}"
            route = "{route}"
            keystore = "{}"
            password_file = "{}"
            store = "{}"
            max_fee_gwei = 5.0
            priority_fee_gwei = 0.3
            gas_limit = 6000000
            poll_interval_ms = 150
            helper_max_amount0_in = "{}"
            helper_max_amount1_in = "{}"
            "#,
            anvil.url,
            keystore.display(),
            password.display(),
            store_path.display(),
            usdc(1_000_000),
            weth(500),
        );
        Config::parse(&text, |_| None).unwrap()
    };
    let running = Running::start(config("direct", "http://127.0.0.1:1")).await;
    let health: Value = reqwest::get(format!("{}/health", running.api))
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(health["keeper"], json!(keeper_address));
    assert_eq!(health["route"], "direct");

    let on_chain = IVault::new(vault, &provider);
    let centre = ref_tick(FIXTURE_MID);
    let intent = |half_width: i32, nonce: u64, deadline: u64| Intent {
        tick_lower: centre - half_width,
        tick_upper: centre + half_width,
        bound_mode: 0,
        max_deviation_bps: 30,
        swap_zero_for_one: false,
        swap_amount_in: U256::ZERO,
        max_shortfall_bps: 0,
        deadline,
        nonce: U256::from(nonce),
    };
    let submission = |intent: Intent, via: Via| Submission {
        vault,
        signature: sign(&curator, &intent, 31337, vault),
        intent,
        via,
    };

    // A plain intent is accepted, and its hash is the vault's own.
    let plain = intent(300, 0, target_time + 3_600);
    let (code, body) = running
        .post(&submission(plain.clone(), Via::Rebalance))
        .await;
    assert_eq!(code, 201, "{body}");
    let plain_hash: B256 = body["hash"].as_str().unwrap().parse().unwrap();
    let sol = plain.to_sol().unwrap();
    let vault_hash = on_chain
        .hashIntent((
            sol.tickLower,
            sol.tickUpper,
            sol.boundMode,
            sol.maxDeviationBps,
            sol.swapZeroForOne,
            sol.swapAmountIn,
            sol.maxShortfallBps,
            sol.deadline,
            sol.nonce,
        ))
        .call()
        .await
        .unwrap();
    assert_eq!(plain_hash, vault_hash);
    // Handing the same intent in again changes nothing.
    let (code, body) = running
        .post(&submission(plain.clone(), Via::Rebalance))
        .await;
    assert_eq!(
        (
            code,
            body["hash"].as_str().unwrap().parse::<B256>().unwrap()
        ),
        (200, plain_hash)
    );

    // What the vault would not take is refused at the door.
    let mut forged = submission(intent(300, 0, target_time + 7_200), Via::Rebalance);
    forged.signature = sign(&PrivateKeySigner::random(), &forged.intent, 31337, vault);
    let (code, body) = running.post(&forged).await;
    assert_eq!(code, 400);
    assert!(
        body["error"]
            .as_str()
            .unwrap()
            .starts_with("InvalidSignature"),
        "{body}"
    );
    let (code, body) = running
        .post(&submission(
            intent(300, 0, target_time - 60),
            Via::Rebalance,
        ))
        .await;
    assert_eq!(code, 400);
    assert!(
        body["error"].as_str().unwrap().starts_with("Expired"),
        "{body}"
    );
    let mut elsewhere = submission(intent(300, 0, target_time + 3_600), Via::Rebalance);
    elsewhere.vault = helper;
    assert_eq!(running.post(&elsewhere).await.0, 400);
    let missing = reqwest::get(format!("{}/intents/{}", running.api, B256::repeat_byte(7)))
        .await
        .unwrap();
    assert_eq!(missing.status().as_u16(), 404);

    // No reference at this timestamp: the intent waits, and nothing is sent.
    let waiting = running
        .wait_for(plain_hash, "the NoReference note", |r| {
            r.waiting_on
                .as_deref()
                .is_some_and(|w| w.contains("NoReference"))
        })
        .await;
    assert_eq!(
        (waiting.status.clone(), waiting.attempts),
        (Status::Pending, 0)
    );

    // The makers' block arrives. The reference forms, and now the pool is what is off.
    rpc(&provider, "evm_setNextBlockTimestamp", json!([target_time])).await;
    let waiting = running
        .wait_for(plain_hash, "the PoolOffReference note", |r| {
            r.waiting_on
                .as_deref()
                .is_some_and(|w| w.contains("PoolOffReference"))
        })
        .await;
    assert_eq!(
        (waiting.status.clone(), waiting.attempts),
        (Status::Pending, 0)
    );

    // The same nonce with the helper's trade back: one transaction trades the pool to the
    // reference and rebalances.
    let keeper_usdc = IERC20::new(USDC, &provider)
        .balanceOf(keeper_address)
        .call()
        .await
        .unwrap();
    let keeper_weth = IERC20::new(WETH, &provider)
        .balanceOf(keeper_address)
        .call()
        .await
        .unwrap();
    let with_helper = intent(300, 0, target_time + 1_800);
    let options = Via::TradeBack {
        target_deviation_bps: 0,
        max_amount0_in: None,
        max_amount1_in: Some(weth(50)),
    };
    let (code, body) = running
        .post(&submission(with_helper.clone(), options))
        .await;
    assert_eq!(code, 201, "{body}");
    let helper_hash: B256 = body["hash"].as_str().unwrap().parse().unwrap();
    let executed = running
        .wait_for(helper_hash, "the helper intent to execute", |r| {
            !r.status.is_pending()
        })
        .await;
    let Status::Executed {
        tx_hash,
        block,
        by_keeper,
        gas_used,
        effective_gas_price,
        woken_mask,
    } = executed.status
    else {
        panic!("{:?}", executed.status)
    };
    assert!(by_keeper);
    assert_eq!(woken_mask, None);
    assert_eq!(executed.attempts, 1);
    let receipt = provider
        .get_transaction_receipt(tx_hash)
        .await
        .unwrap()
        .unwrap();
    assert!(receipt.status());
    assert_eq!(
        (receipt.block_number, receipt.from, receipt.to),
        (Some(block), keeper_address, Some(helper))
    );
    assert_eq!(gas_used, Some(receipt.gas_used));
    assert_eq!(
        effective_gas_price.map(u128::from),
        Some(receipt.effective_gas_price)
    );
    println!(
        "helper trade back and rebalance: gas used {}",
        receipt.gas_used
    );
    assert_eq!(on_chain.nonce().call().await.unwrap(), U256::from(1));
    assert_eq!(
        on_chain.tickLower().call().await.unwrap().as_i32(),
        with_helper.tick_lower
    );
    assert_eq!(
        on_chain.tickUpper().call().await.unwrap().as_i32(),
        with_helper.tick_upper
    );
    assert!(on_chain.positionLiquidity().call().await.unwrap() > 0);
    // The keeper paid one token and received the other.
    let usdc_after = IERC20::new(USDC, &provider)
        .balanceOf(keeper_address)
        .call()
        .await
        .unwrap();
    let weth_after = IERC20::new(WETH, &provider)
        .balanceOf(keeper_address)
        .call()
        .await
        .unwrap();
    assert!(
        (usdc_after < keeper_usdc) != (weth_after < keeper_weth),
        "one side paid, the other received"
    );
    println!(
        "keeper's trade: USDC {} -> {}, WETH {} -> {}",
        keeper_usdc, usdc_after, keeper_weth, weth_after
    );

    // The plain intent carried the nonce that just executed: nothing can execute it any more.
    let spent = running
        .wait_for(plain_hash, "the plain intent to be refused", |r| {
            !r.status.is_pending()
        })
        .await;
    let Status::Refused { reason } = spent.status else {
        panic!("{:?}", spent.status)
    };
    assert!(reason.starts_with("InvalidNonce"), "{reason}");
    // And a new one signed for it is refused at the door.
    let (code, body) = running
        .post(&submission(
            intent(200, 0, target_time + 900),
            Via::Rebalance,
        ))
        .await;
    assert_eq!(code, 400);
    assert!(
        body["error"].as_str().unwrap().starts_with("InvalidNonce"),
        "{body}"
    );

    //---------------------------------------------//
    // A restart resumes what was pending          //
    //---------------------------------------------//
    running.stop_loop();
    let second = intent(400, 1, target_time + 3_600);
    let (code, body) = running
        .post(&submission(second.clone(), Via::Rebalance))
        .await;
    assert_eq!(code, 201, "{body}");
    let second_hash: B256 = body["hash"].as_str().unwrap().parse().unwrap();
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(running.get(second_hash).await.status, Status::Pending);
    running.stop().await;

    let running = Running::start(config("direct", "http://127.0.0.1:1")).await;
    let listed: Vec<Record> = reqwest::get(format!("{}/intents", running.api))
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(
        listed.iter().map(|r| r.hash).collect::<Vec<_>>(),
        [plain_hash, helper_hash, second_hash]
    );
    let executed = running
        .wait_for(second_hash, "the resumed intent to execute", |r| {
            !r.status.is_pending()
        })
        .await;
    let Status::Executed {
        tx_hash,
        by_keeper: true,
        ..
    } = executed.status
    else {
        panic!("{:?}", executed.status)
    };
    let receipt = provider
        .get_transaction_receipt(tx_hash)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(receipt.to, Some(vault));
    println!("plain rebalance: gas used {}", receipt.gas_used);
    assert_eq!(on_chain.nonce().call().await.unwrap(), U256::from(2));
    assert_eq!(
        on_chain.tickLower().call().await.unwrap().as_i32(),
        second.tick_lower
    );
    let pending: Vec<Record> = reqwest::get(format!("{}/intents?status=pending", running.api))
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert!(pending.is_empty());
    running.stop().await;

    //----------------------------------------------------------//
    // The Titan route, against a stand-in for the builder's RPC //
    //----------------------------------------------------------//
    let builder = MockBuilder {
        bundles: Default::default(),
        include: Default::default(),
        anvil: provider.clone(),
    };
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let titan_url = format!("http://{}", listener.local_addr().unwrap());
    let app = axum::Router::new()
        .route("/", axum::routing::post(mock_builder))
        .with_state(builder.clone());
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });

    let running = Running::start(config("titan", &titan_url)).await;
    let third = intent(500, 2, target_time + 3_600);
    let (code, body) = running
        .post(&submission(third.clone(), Via::Rebalance))
        .await;
    assert_eq!(code, 201, "{body}");
    let third_hash: B256 = body["hash"].as_str().unwrap().parse().unwrap();

    // The builder does not include it: one bundle per block, each for the next block, each the
    // same single transaction, none allowed to revert.
    let head = provider.get_block_number().await.unwrap();
    let offered = running
        .wait_for(third_hash, "the first bundle", |r| r.attempts == 1)
        .await;
    tokio::time::sleep(Duration::from_millis(600)).await;
    assert_eq!(
        running.get(third_hash).await.attempts,
        1,
        "one bundle per block"
    );
    rpc(&provider, "anvil_mine", json!([1])).await;
    let offered_again = running
        .wait_for(third_hash, "the second bundle", |r| r.attempts == 2)
        .await;
    assert_eq!(offered_again.status, Status::Pending);
    assert_eq!(offered_again.tx_hashes, offered.tx_hashes);
    {
        let bundles = builder.bundles.lock().unwrap();
        assert_eq!(bundles.len(), 2);
        for (i, bundle) in bundles.iter().enumerate() {
            assert_eq!(
                bundle["blockNumber"],
                format!("0x{:x}", head + 1 + i as u64)
            );
            assert_eq!(bundle["txs"].as_array().unwrap().len(), 1);
            assert!(bundle.get("revertingTxHashes").is_none());
            let raw: Bytes = bundle["txs"][0].as_str().unwrap().parse().unwrap();
            assert_eq!(
                vec![keccak256(&raw)],
                offered.tx_hashes,
                "the hash is keccak of the raw transaction"
            );
        }
    }
    assert_eq!(on_chain.nonce().call().await.unwrap(), U256::from(2));

    // The next block is the builder's: the bundle lands in the block it targeted.
    builder.include.store(true, Ordering::SeqCst);
    rpc(&provider, "anvil_mine", json!([1])).await;
    let executed = running
        .wait_for(third_hash, "the bundle to land", |r| !r.status.is_pending())
        .await;
    let Status::Executed {
        tx_hash,
        block,
        by_keeper: true,
        ..
    } = executed.status
    else {
        panic!("{:?}", executed.status)
    };
    assert_eq!(vec![tx_hash], offered.tx_hashes);
    assert_eq!(block, head + 3);
    assert_eq!(executed.attempts, 3);
    assert_eq!(executed.last_target_block, Some(block));
    assert_eq!(on_chain.nonce().call().await.unwrap(), U256::from(3));
    assert_eq!(
        on_chain.tickUpper().call().await.unwrap().as_i32(),
        third.tick_upper
    );
    let latest = provider
        .get_block_by_number(BlockNumberOrTag::Latest)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(latest.header.timestamp, target_time);

    //------------------------------------------------------------------//
    // The wake: sales to the makers first, through the same Titan route //
    //------------------------------------------------------------------//
    // On this fork the makers' quotes are already fresh (the fixture's overrides and the clock
    // make them so), so the sales are not what forms the reference here. What is tested is the
    // call path: the keeper's configured wake goes out, the helper emits `Woken`, each sale that
    // fills is paid by the keeper, and the rebalance executes behind them.
    let wake_amount = U256::from(50_000_000_000_000u64);
    let outside = Via::Wake {
        venues: Some(vec![vault]),
        amount: None,
        min_amount_out: None,
    };
    let (code, body) = running
        .post(&submission(intent(350, 3, target_time + 3_600), outside))
        .await;
    assert_eq!(code, 400, "{body}");
    let larger = Via::Wake {
        venues: None,
        amount: Some(wake_amount + U256::from(1)),
        min_amount_out: None,
    };
    assert_eq!(
        running
            .post(&submission(intent(350, 3, target_time + 3_600), larger))
            .await
            .0,
        400
    );

    let kinds = [
        (
            "wake",
            Via::Wake {
                venues: None,
                amount: None,
                min_amount_out: None,
            },
        ),
        (
            "wakeTradeBack",
            Via::WakeTradeBack {
                venues: None,
                amount: None,
                min_amount_out: None,
                target_deviation_bps: 0,
                max_amount0_in: None,
                max_amount1_in: None,
            },
        ),
    ];
    for (i, (kind, via)) in kinds.into_iter().enumerate() {
        let nonce = 3 + i as u64;
        let weth_before = IERC20::new(WETH, &provider)
            .balanceOf(keeper_address)
            .call()
            .await
            .unwrap();
        let usdc_before = IERC20::new(USDC, &provider)
            .balanceOf(keeper_address)
            .call()
            .await
            .unwrap();
        let woken = intent(350 + 50 * i as i32, nonce, target_time + 3_600);
        let (code, body) = running.post(&submission(woken.clone(), via)).await;
        assert_eq!(code, 201, "{body}");
        let hash: B256 = body["hash"].as_str().unwrap().parse().unwrap();
        let executed = running
            .wait_for(hash, "the wake intent to execute", |r| {
                !r.status.is_pending()
            })
            .await;
        let Status::Executed {
            tx_hash,
            by_keeper: true,
            gas_used,
            effective_gas_price,
            woken_mask,
            ..
        } = executed.status
        else {
            panic!("{:?}", executed.status)
        };
        let receipt = provider
            .get_transaction_receipt(tx_hash)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(receipt.to, Some(helper));
        let sent = provider
            .get_transaction_by_hash(tx_hash)
            .await
            .unwrap()
            .unwrap();
        use alloy::consensus::Transaction as _;
        let selector: [u8; 4] = if i == 0 {
            [0xd4, 0x01, 0x79, 0x7d]
        } else {
            [0x15, 0x11, 0xfc, 0xe3]
        };
        assert_eq!(sent.input()[..4], selector);
        assert_eq!(sent.gas_limit(), if i == 0 { 4_500_000 } else { 5_000_000 });
        // The record holds what the receipt says the execution cost.
        assert_eq!(gas_used, Some(receipt.gas_used));
        assert_eq!(
            effective_gas_price.map(u128::from),
            Some(receipt.effective_gas_price)
        );
        assert_eq!(executed.gas_used, receipt.gas_used);
        assert_eq!(
            executed.gas_cost_wei,
            receipt.gas_used as u128 * receipt.effective_gas_price
        );
        // Seven venues were named; each sale that filled took the wake's amount of WETH.
        let mask = woken_mask.expect("the helper emitted Woken");
        assert!(mask < 1 << 7);
        let weth_after = IERC20::new(WETH, &provider)
            .balanceOf(keeper_address)
            .call()
            .await
            .unwrap();
        let usdc_after = IERC20::new(USDC, &provider)
            .balanceOf(keeper_address)
            .call()
            .await
            .unwrap();
        let sold = wake_amount * U256::from(mask.count_ones());
        if i == 0 {
            assert_eq!(weth_before - weth_after, sold);
            assert!(usdc_after - usdc_before >= U256::from(85_000u64 * mask.count_ones() as u64));
        } else {
            // The trade back between the sales and the rebalance moves the same two balances.
            assert_ne!(weth_before - weth_after, U256::ZERO);
        }
        println!(
            "{kind}: woken mask {mask:07b}, gas used {}, WETH sold in the sales {sold}, WETH {weth_before} -> {weth_after}, USDC {usdc_before} -> {usdc_after}",
            receipt.gas_used,
        );
        assert_eq!(
            on_chain.nonce().call().await.unwrap(),
            U256::from(nonce + 1)
        );
        assert_eq!(
            on_chain.tickUpper().call().await.unwrap().as_i32(),
            woken.tick_upper
        );
    }

    // What the product page reads.
    let stats: Value = reqwest::get(format!("{}/stats", running.api))
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    println!("stats: {stats}");
    assert_eq!(
        (
            stats["total"].as_u64(),
            stats["executed"].as_u64(),
            stats["refused"].as_u64()
        ),
        (Some(6), Some(5), Some(1))
    );
    assert_eq!(stats["executedByKeeper"], 5);
    assert_eq!(stats["pending"], 0);
    assert!(stats["medianBlocksWaited"].as_u64().unwrap() >= 1);
    assert!(
        stats["p90BlocksWaited"].as_u64().unwrap() >= stats["medianBlocksWaited"].as_u64().unwrap()
    );
    assert!(stats["gasUsed"].as_u64().unwrap() > 3_000_000);
    assert!(stats["gasCostEth"].as_str().unwrap().starts_with("0.0"));
    running.stop().await;
}

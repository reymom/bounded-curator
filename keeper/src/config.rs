//! Configuration: a TOML file, then `KEEPER_<KEY>` environment variables over it.

use std::{
    net::SocketAddr,
    path::{Path, PathBuf},
};

use alloy::primitives::{address, Address, U256};
use anyhow::{bail, Context, Result};
use serde::Deserialize;

use crate::{intent::Via, machine::Route, wake::WakeLimits};

/// Anvil's chain id: the only one the `direct` route runs on.
pub const LOCAL_CHAIN_ID: u64 = 31337;

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Config {
    /// Where the HTTP API listens.
    #[serde(default = "default_listen")]
    pub listen: SocketAddr,
    /// The node the keeper reads from. Also where the `public` and `direct` routes send.
    pub rpc_url: String,
    /// Titan's builder RPC, for `eth_sendBundle`.
    #[serde(default = "default_titan_url")]
    pub titan_url: String,
    /// Must be the RPC's chain id; the keeper refuses to start otherwise.
    pub chain_id: u64,
    /// The `CuratedVaultHook` whose intents this keeper holds.
    pub vault: Address,
    /// The vault's `RebalanceHelper`. Without it, intents asking for the trade back are refused.
    #[serde(default)]
    pub helper: Option<Address>,
    #[serde(default = "default_route")]
    pub route: Route,
    /// A Foundry (web3 secret storage) keystore file holding the keeper's key.
    pub keystore: PathBuf,
    /// A file holding the keystore's password.
    pub password_file: PathBuf,
    /// Priority fee per gas, in gwei.
    #[serde(default = "default_priority_fee_gwei")]
    pub priority_fee_gwei: f64,
    /// Max fee per gas, in gwei. Nothing is sent while the base fee is above it.
    #[serde(default = "default_max_fee_gwei")]
    pub max_fee_gwei: f64,
    /// Gas limit of a plain `rebalance` or `tryRebalance`. Limits are fixed per kind of call: a
    /// rebalance cannot be estimated on a state without a reference.
    #[serde(default = "default_gas_limit")]
    pub gas_limit: u64,
    /// Gas limit of `tradeBackAndRebalance`.
    #[serde(default = "default_gas_limit")]
    pub gas_limit_trade_back: u64,
    /// Gas limit of `wakeAndRebalance`. Live, nine sales and the reads used about 3.4M.
    #[serde(default = "default_gas_limit_wake")]
    pub gas_limit_wake: u64,
    /// Gas limit of `wakeTradeBackAndRebalance`.
    #[serde(default = "default_gas_limit_wake_trade_back")]
    pub gas_limit_wake_trade_back: u64,
    /// How often the keeper looks for a new block, in milliseconds.
    #[serde(default = "default_poll_interval_ms")]
    pub poll_interval_ms: u64,
    /// The intents file (JSON lines).
    #[serde(default = "default_store")]
    pub store: PathBuf,
    /// `public` route: least number of blocks between two attempts of one intent. Each refused one pays gas.
    #[serde(default = "default_public_retry_blocks")]
    pub public_retry_blocks: u64,
    /// Most currency0 the keeper pays in a helper trade, whatever an intent asks. Zero: none.
    #[serde(default)]
    pub helper_max_amount0_in: U256,
    /// The same for currency1.
    #[serde(default)]
    pub helper_max_amount1_in: U256,
    /// The makers a wake sells to. A request may name fewer. Empty: no wakes.
    /// The default is the seven mainnet WETH/USDC venues whose quotes came fresh in the live probes.
    #[serde(default = "default_wake_venues")]
    pub wake_venues: Vec<Address>,
    /// True to sell the reference's base token (WETH) in a wake, false its quote token (USDC).
    #[serde(default = "default_wake_sell_base")]
    pub wake_sell_base: bool,
    /// What a wake sells to each maker, in the sold token's smallest unit. A request may lower it.
    /// The default is 0.00005 WETH.
    #[serde(default = "default_wake_amount")]
    pub wake_amount: U256,
    /// The least the keeper accepts from each maker for `wake_amount`. A request may raise it.
    /// The default is 0.085 USDC, a floor of 1,700 USDC per WETH: set it from the market before use.
    #[serde(default = "default_wake_min_amount_out")]
    pub wake_min_amount_out: U256,
}

fn default_listen() -> SocketAddr {
    ([127, 0, 0, 1], 8787).into()
}
fn default_titan_url() -> String {
    "https://rpc.titanbuilder.xyz".into()
}
fn default_route() -> Route {
    Route::Titan
}
fn default_priority_fee_gwei() -> f64 {
    0.3
}
fn default_max_fee_gwei() -> f64 {
    1.0
}
fn default_gas_limit() -> u64 {
    3_000_000
}
fn default_gas_limit_wake() -> u64 {
    4_500_000
}
fn default_gas_limit_wake_trade_back() -> u64 {
    5_000_000
}
fn default_wake_venues() -> Vec<Address> {
    vec![
        address!("77047Af6CD8f7f84d96A020a2833d24916b75FDE"), // Stelaxis
        address!("4367985A63063fc970b009c6E599e9225181f551"), // Goliath
        address!("B09AAA8933626d7E4C48D65dAd2D77021CFBCA9a"), // Bebop
        address!("CF211B4dD0D2be5C173Ea57Bcf938FC61d1d3bd3"), // El Zorro
        address!("99Ab7c1C5eab47801F7937075998527a550fbA8a"), // Metric
        address!("71e790dd841c8A9061487cb3E78C288E75cE0B3d"), // Kipseli
        address!("00000003f1ec2379e79F58E12EC6C4F51Ee92149"), // Tempest
    ]
}
fn default_wake_sell_base() -> bool {
    true
}
fn default_wake_amount() -> U256 {
    U256::from(50_000_000_000_000u64)
}
fn default_wake_min_amount_out() -> U256 {
    U256::from(85_000u64)
}
fn default_poll_interval_ms() -> u64 {
    2_000
}
fn default_store() -> PathBuf {
    "keeper-intents.jsonl".into()
}
fn default_public_retry_blocks() -> u64 {
    5
}

/// Every key of the file, for the environment overrides.
const KEYS: &[&str] = &[
    "listen",
    "rpc_url",
    "titan_url",
    "chain_id",
    "vault",
    "helper",
    "route",
    "keystore",
    "password_file",
    "priority_fee_gwei",
    "max_fee_gwei",
    "gas_limit",
    "gas_limit_trade_back",
    "gas_limit_wake",
    "gas_limit_wake_trade_back",
    "poll_interval_ms",
    "store",
    "public_retry_blocks",
    "helper_max_amount0_in",
    "helper_max_amount1_in",
    "wake_venues",
    "wake_sell_base",
    "wake_amount",
    "wake_min_amount_out",
];
/// Keys whose value is a number in the file.
const NUMERIC: &[&str] = &[
    "chain_id",
    "priority_fee_gwei",
    "max_fee_gwei",
    "gas_limit",
    "gas_limit_trade_back",
    "gas_limit_wake",
    "gas_limit_wake_trade_back",
    "poll_interval_ms",
    "public_retry_blocks",
];

impl Config {
    /// Reads `path` when given, then applies the process environment.
    pub fn load(path: Option<&Path>) -> Result<Self> {
        let text = match path {
            Some(path) => std::fs::read_to_string(path)
                .with_context(|| format!("reading {}", path.display()))?,
            None => String::new(),
        };
        Self::parse(&text, |key| std::env::var(key).ok())
    }

    /// `env` looks a variable up; `KEEPER_RPC_URL` overrides `rpc_url`, and so on for every key.
    pub fn parse(text: &str, env: impl Fn(&str) -> Option<String>) -> Result<Self> {
        let mut table: toml::Table = text.parse().context("parsing the configuration")?;
        for key in KEYS {
            let Some(value) = env(&format!("KEEPER_{}", key.to_uppercase())) else {
                continue;
            };
            let name = format!("KEEPER_{}", key.to_uppercase());
            let value = if *key == "wake_venues" {
                // Comma-separated; empty for none.
                let venues = value.split(',').map(str::trim).filter(|v| !v.is_empty());
                toml::Value::Array(venues.map(|v| toml::Value::String(v.into())).collect())
            } else if *key == "wake_sell_base" {
                toml::Value::Boolean(value.parse().with_context(|| name.clone())?)
            } else if NUMERIC.contains(key) {
                let number = if let Ok(integer) = value.parse::<i64>() {
                    toml::Value::Integer(integer)
                } else {
                    toml::Value::Float(
                        value
                            .parse()
                            .with_context(|| format!("KEEPER_{}", key.to_uppercase()))?,
                    )
                };
                number
            } else {
                toml::Value::String(value)
            };
            table.insert((*key).into(), value);
        }
        let mut config: Config = table.try_into().context("reading the configuration")?;
        config.keystore = expand_home(&config.keystore);
        config.password_file = expand_home(&config.password_file);
        config.store = expand_home(&config.store);
        config.validate()?;
        Ok(config)
    }

    fn validate(&self) -> Result<()> {
        if self.route == Route::Direct && self.chain_id != LOCAL_CHAIN_ID {
            bail!(
                "the direct route is for a local anvil (chain id {LOCAL_CHAIN_ID}); chain id {} needs titan or public",
                self.chain_id
            );
        }
        if !(self.priority_fee_gwei >= 0.0 && self.max_fee_gwei > 0.0) {
            bail!("fees must be positive");
        }
        if self.priority_fee_gwei > self.max_fee_gwei {
            bail!("priority_fee_gwei is above max_fee_gwei");
        }
        let limits = [
            self.gas_limit,
            self.gas_limit_trade_back,
            self.gas_limit_wake,
            self.gas_limit_wake_trade_back,
        ];
        if limits.contains(&0) || self.poll_interval_ms == 0 {
            bail!("gas limits and poll_interval_ms must be positive");
        }
        if self.wake_venues.len() > 64 {
            bail!("a wake names at most 64 venues");
        }
        Ok(())
    }

    pub fn priority_fee_wei(&self) -> u128 {
        gwei_to_wei(self.priority_fee_gwei)
    }

    pub fn max_fee_wei(&self) -> u128 {
        gwei_to_wei(self.max_fee_gwei)
    }

    /// The most the keeper does in a wake.
    pub fn wake_limits(&self) -> WakeLimits {
        WakeLimits {
            venues: self.wake_venues.clone(),
            sell_base: self.wake_sell_base,
            amount: self.wake_amount,
            min_amount_out: self.wake_min_amount_out,
        }
    }

    /// The gas limit of the transaction that carries an intent sent `via`.
    pub fn gas_limit_for(&self, via: &Via) -> u64 {
        match via {
            Via::Rebalance => self.gas_limit,
            Via::TradeBack { .. } => self.gas_limit_trade_back,
            Via::Wake { .. } => self.gas_limit_wake,
            Via::WakeTradeBack { .. } => self.gas_limit_wake_trade_back,
        }
    }
}

fn gwei_to_wei(gwei: f64) -> u128 {
    (gwei * 1e9).round() as u128
}

fn expand_home(path: &Path) -> PathBuf {
    match (path.strip_prefix("~"), std::env::var_os("HOME")) {
        (Ok(rest), Some(home)) => PathBuf::from(home).join(rest),
        _ => path.to_path_buf(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const FILE: &str = r#"
        rpc_url = "http://127.0.0.1:8545"
        chain_id = 1
        vault = "0xe5ABae01875D8Ad08336C09371E3A77d8D912800"
        keystore = "~/.foundry/keystores/uhi11-hookathon"
        password_file = "/run/secrets/keystore.pass"
    "#;

    #[test]
    fn defaults_fill_what_the_file_leaves_out() {
        let config = Config::parse(FILE, |_| None).unwrap();
        assert_eq!(config.route, Route::Titan);
        assert_eq!(config.titan_url, "https://rpc.titanbuilder.xyz");
        assert_eq!(config.listen, "127.0.0.1:8787".parse().unwrap());
        assert_eq!(config.helper, None);
        assert_eq!(config.priority_fee_wei(), 300_000_000);
        assert_eq!(config.max_fee_wei(), 1_000_000_000);
        assert_eq!(config.gas_limit, 3_000_000);
        assert_eq!(config.helper_max_amount0_in, U256::ZERO);
        assert!(!config.keystore.starts_with("~"));
        assert!(config
            .keystore
            .ends_with(".foundry/keystores/uhi11-hookathon"));
    }

    #[test]
    fn environment_overrides_the_file() {
        let env = |key: &str| match key {
            "KEEPER_RPC_URL" => Some("http://node:8545".to_string()),
            "KEEPER_CHAIN_ID" => Some("31337".to_string()),
            "KEEPER_ROUTE" => Some("direct".to_string()),
            "KEEPER_MAX_FEE_GWEI" => Some("2.5".to_string()),
            "KEEPER_PRIORITY_FEE_GWEI" => Some("1".to_string()),
            "KEEPER_HELPER" => Some("0x00000000000000000000000000000000000000aa".to_string()),
            "KEEPER_HELPER_MAX_AMOUNT1_IN" => Some("1000000000000000000".to_string()),
            _ => None,
        };
        let config = Config::parse(FILE, env).unwrap();
        assert_eq!(config.rpc_url, "http://node:8545");
        assert_eq!(config.chain_id, 31337);
        assert_eq!(config.route, Route::Direct);
        assert_eq!(config.max_fee_wei(), 2_500_000_000);
        assert_eq!(config.priority_fee_wei(), 1_000_000_000);
        assert!(config.helper.is_some());
        assert_eq!(
            config.helper_max_amount1_in,
            U256::from(10).pow(U256::from(18))
        );
    }

    #[test]
    fn the_environment_alone_is_enough() {
        let env = |key: &str| match key {
            "KEEPER_RPC_URL" => Some("http://node:8545".to_string()),
            "KEEPER_CHAIN_ID" => Some("1".to_string()),
            "KEEPER_VAULT" => Some("0xe5ABae01875D8Ad08336C09371E3A77d8D912800".to_string()),
            "KEEPER_KEYSTORE" => Some("/k".to_string()),
            "KEEPER_PASSWORD_FILE" => Some("/p".to_string()),
            _ => None,
        };
        assert!(Config::parse("", env).is_ok());
        assert!(Config::parse("", |_| None).is_err());
    }

    #[test]
    fn gas_limits_follow_the_kind_of_call() {
        let config = Config::parse(&format!("{FILE}\ngas_limit_wake = 4000000"), |key| {
            (key == "KEEPER_GAS_LIMIT_TRADE_BACK").then(|| "2000000".to_string())
        })
        .unwrap();
        let wake = Via::Wake {
            venues: None,
            amount: None,
            min_amount_out: None,
        };
        let trade_back = Via::TradeBack {
            target_deviation_bps: 0,
            max_amount0_in: None,
            max_amount1_in: None,
        };
        let both = Via::WakeTradeBack {
            venues: None,
            amount: None,
            min_amount_out: None,
            target_deviation_bps: 0,
            max_amount0_in: None,
            max_amount1_in: None,
        };
        assert_eq!(config.gas_limit_for(&Via::Rebalance), 3_000_000);
        assert_eq!(config.gas_limit_for(&trade_back), 2_000_000);
        assert_eq!(config.gas_limit_for(&wake), 4_000_000);
        assert_eq!(config.gas_limit_for(&both), 5_000_000);
        assert!(Config::parse(&format!("{FILE}\ngas_limit_wake = 0"), |_| None).is_err());
    }

    #[test]
    fn the_wake_defaults_to_dust_of_weth_to_seven_makers() {
        let limits = Config::parse(FILE, |_| None).unwrap().wake_limits();
        assert_eq!(limits.venues.len(), 7);
        assert!(limits.sell_base);
        // 0.00005 WETH for at least 0.085 USDC: 1,700 USDC per WETH.
        assert_eq!(limits.amount, U256::from(50_000_000_000_000u64));
        assert_eq!(limits.min_amount_out, U256::from(85_000u64));
        assert!(limits.enabled());

        let env = |key: &str| {
            match key {
            "KEEPER_WAKE_VENUES" => Some(
                "0x77047Af6CD8f7f84d96A020a2833d24916b75FDE, 0x4367985A63063fc970b009c6E599e9225181f551".to_string(),
            ),
            "KEEPER_WAKE_SELL_BASE" => Some("false".to_string()),
            "KEEPER_WAKE_AMOUNT" => Some("100000".to_string()),
            "KEEPER_WAKE_MIN_AMOUNT_OUT" => Some("50000000000000".to_string()),
            _ => None,
        }
        };
        let limits = Config::parse(FILE, env).unwrap().wake_limits();
        assert_eq!(limits.venues.len(), 2);
        assert!(!limits.sell_base);
        assert_eq!(limits.amount, U256::from(100_000u64));
        let none =
            Config::parse(FILE, |key| (key == "KEEPER_WAKE_VENUES").then(String::new)).unwrap();
        assert!(!none.wake_limits().enabled());
    }

    #[test]
    fn direct_route_is_local_only() {
        let error = Config::parse(&format!("{FILE}\nroute = \"direct\""), |_| None).unwrap_err();
        assert!(error.to_string().contains("direct route"), "{error}");
        let local = FILE.replace("chain_id = 1", "chain_id = 31337");
        assert!(Config::parse(&format!("{local}\nroute = \"direct\""), |_| None).is_ok());
    }

    #[test]
    fn unknown_keys_and_inverted_fees_are_refused() {
        assert!(Config::parse(&format!("{FILE}\nrpc = \"x\""), |_| None).is_err());
        assert!(Config::parse(&format!("{FILE}\npriority_fee_gwei = 2.0"), |_| None).is_err());
    }
}

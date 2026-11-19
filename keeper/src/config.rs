//! Configuration: a TOML file, then `KEEPER_<KEY>` environment variables over it.

use std::{
    net::SocketAddr,
    path::{Path, PathBuf},
};

use alloy::primitives::{Address, U256};
use anyhow::{bail, Context, Result};
use serde::Deserialize;

use crate::machine::Route;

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
    /// Gas limit of every transaction. Fixed: a rebalance cannot be estimated on a state without a reference.
    #[serde(default = "default_gas_limit")]
    pub gas_limit: u64,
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
    "poll_interval_ms",
    "store",
    "public_retry_blocks",
    "helper_max_amount0_in",
    "helper_max_amount1_in",
];
/// Keys whose value is a number in the file.
const NUMERIC: &[&str] = &[
    "chain_id",
    "priority_fee_gwei",
    "max_fee_gwei",
    "gas_limit",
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
            let value = if NUMERIC.contains(key) {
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
        if self.gas_limit == 0 || self.poll_interval_ms == 0 {
            bail!("gas_limit and poll_interval_ms must be positive");
        }
        Ok(())
    }

    pub fn priority_fee_wei(&self) -> u128 {
        gwei_to_wei(self.priority_fee_gwei)
    }

    pub fn max_fee_wei(&self) -> u128 {
        gwei_to_wei(self.max_fee_gwei)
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

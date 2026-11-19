use std::{
    path::PathBuf,
    sync::{Arc, RwLock},
};

use anyhow::{bail, Context, Result};
use keeper::{api, chain::Chain, config::Config, keeper::Keeper, signer, store::Store};
use tracing::info;

const USAGE: &str = "usage: keeper [--config <file.toml>]

Every key of the file can also be given as KEEPER_<KEY> in the environment, which wins.
Without --config, ./keeper.toml is read when it exists.";

#[tokio::main]
async fn main() -> Result<()> {
    let mut config_path: Option<PathBuf> = None;
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--config" | "-c" => config_path = Some(args.next().context(USAGE)?.into()),
            "--help" | "-h" => {
                println!("{USAGE}");
                return Ok(());
            }
            other => bail!("unknown argument {other}\n{USAGE}"),
        }
    }
    if config_path.is_none() && std::path::Path::new("keeper.toml").exists() {
        config_path = Some("keeper.toml".into());
    }

    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "keeper=info".into()),
        )
        .init();

    let config = Arc::new(Config::load(config_path.as_deref())?);
    let signer = signer::load(&config.keystore, &config.password_file)?;
    let chain = Chain::new(&config, signer)?;
    chain.check_deployment().await?;
    let store = Arc::new(Store::open(&config.store)?);
    let health = Arc::new(RwLock::new(Default::default()));

    info!(
        keeper = %chain.keeper(),
        vault = %config.vault,
        chain_id = config.chain_id,
        route = ?config.route,
        pending = store.pending().len(),
        "starting"
    );

    let state = api::AppState {
        config: config.clone(),
        chain: chain.clone(),
        store: store.clone(),
        health: health.clone(),
    };
    let listener = tokio::net::TcpListener::bind(config.listen)
        .await
        .with_context(|| format!("binding {}", config.listen))?;
    info!(listen = %listener.local_addr()?, "API up");

    let looping = tokio::spawn(
        Keeper {
            config,
            chain,
            store,
            health,
        }
        .run(),
    );
    axum::serve(listener, api::router(state))
        .with_graceful_shutdown(async {
            let _ = tokio::signal::ctrl_c().await;
        })
        .await?;
    looping.abort();
    Ok(())
}

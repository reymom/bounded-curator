//! The HTTP API: hand an intent in, ask what became of it.

use std::sync::{Arc, RwLock};

use alloy::primitives::B256;
use axum::{
    extract::{Path, Query, State},
    http::StatusCode,
    response::{IntoResponse, Response},
    routing::get,
    Json, Router,
};
use serde::Deserialize;
use serde_json::json;

use crate::{
    chain::Chain,
    config::Config,
    intent::{recover, Record, Submission},
    keeper::{now, Health},
    stats::Stats,
    store::Store,
};

#[derive(Clone)]
pub struct AppState {
    pub config: Arc<Config>,
    pub chain: Chain,
    pub store: Arc<Store>,
    pub health: Arc<RwLock<Health>>,
}

pub fn router(state: AppState) -> Router {
    Router::new()
        .route("/health", get(health))
        .route("/stats", get(stats))
        .route("/intents", get(list).post(submit))
        .route("/intents/{hash}", get(status))
        .with_state(state)
}

#[derive(Debug)]
pub enum ApiError {
    /// The request is wrong and will stay wrong.
    Rejected(String),
    NotFound,
    /// The node did not answer.
    Upstream(String),
    Internal(String),
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let (code, message) = match self {
            ApiError::Rejected(message) => (StatusCode::BAD_REQUEST, message),
            ApiError::NotFound => (StatusCode::NOT_FOUND, "no such intent".into()),
            ApiError::Upstream(message) => (StatusCode::BAD_GATEWAY, message),
            ApiError::Internal(message) => (StatusCode::INTERNAL_SERVER_ERROR, message),
        };
        (code, Json(json!({ "error": message }))).into_response()
    }
}

fn upstream(error: anyhow::Error) -> ApiError {
    ApiError::Upstream(format!("{error:#}"))
}

fn rejected(message: impl Into<String>) -> ApiError {
    ApiError::Rejected(message.into())
}

async fn health(State(state): State<AppState>) -> Json<serde_json::Value> {
    let health = state.health.read().unwrap().clone();
    Json(json!({
        "ok": health.last_error.is_none() && health.last_tick_at.is_some(),
        "chainId": state.chain.chain_id(),
        "vault": state.chain.vault(),
        "keeper": state.chain.keeper(),
        "route": state.config.route,
        "helper": state.config.helper,
        "wake": state.chain.wake_limits(),
        "pending": state.store.pending().len(),
        "loop": health,
    }))
}

/// Counts, waits and cost over every intent the keeper holds.
async fn stats(State(state): State<AppState>) -> Json<Stats> {
    Json(crate::stats::stats(&state.store.list()))
}

#[derive(Debug, Deserialize)]
struct ListQuery {
    /// `pending`, `executed`, `refused` or `expired`.
    status: Option<String>,
}

async fn list(State(state): State<AppState>, Query(query): Query<ListQuery>) -> Json<Vec<Record>> {
    let mut records = state.store.list();
    if let Some(status) = query.status {
        records.retain(|record| record.status.name() == status);
    }
    Json(records)
}

async fn status(
    State(state): State<AppState>,
    Path(hash): Path<String>,
) -> Result<Json<Record>, ApiError> {
    let hash: B256 = hash
        .parse()
        .map_err(|_| rejected("the hash is not 32 bytes of hex"))?;
    state.store.get(&hash).map(Json).ok_or(ApiError::NotFound)
}

/// Accepts an intent the vault would take from its curator: the right vault, a digest the vault
/// agrees with, the current curator's signature, a nonce not yet spent and a deadline not yet passed.
async fn submit(
    State(state): State<AppState>,
    Json(submission): Json<Submission>,
) -> Result<Response, ApiError> {
    let record = accept(&state, submission).await?;
    match state
        .store
        .insert(record.clone())
        .map_err(|e| ApiError::Internal(format!("{e:#}")))?
    {
        Some(held) => Ok((StatusCode::OK, Json(held)).into_response()),
        None => {
            tracing::info!(intent = %record.hash, nonce = %record.intent.nonce, deadline = record.intent.deadline,
                via = record.via.name(), "accepted");
            Ok((StatusCode::CREATED, Json(record)).into_response())
        }
    }
}

async fn accept(state: &AppState, submission: Submission) -> Result<Record, ApiError> {
    let chain = &state.chain;
    if submission.vault != chain.vault() {
        return Err(rejected(format!(
            "this keeper serves the vault {}",
            chain.vault()
        )));
    }
    let intent = submission
        .intent
        .to_sol()
        .map_err(|e| rejected(e.to_string()))?;
    let hash = submission
        .intent
        .digest(chain.chain_id(), chain.vault())
        .map_err(|e| rejected(e.to_string()))?;
    if let Some(held) = state.store.get(&hash) {
        return Ok(held);
    }
    if submission.via.uses_helper() && !chain.has_helper() {
        return Err(rejected("this keeper has no helper configured"));
    }
    if let Some((_, max0, max1)) = submission.via.trade_back() {
        if chain.trade_amounts(max0, max1) == Default::default() {
            return Err(rejected(
                "the keeper's helper caps leave nothing to trade with",
            ));
        }
    }
    // A wake may narrow the keeper's: fewer venues, a smaller amount, a higher floor.
    if let Some(request) = submission.via.wake() {
        chain.wake_limits().resolve(&request).map_err(rejected)?;
    }

    // The vault's own hash of the same fields: a mismatch means this is not the vault's domain.
    let on_chain = chain.hash_intent(&intent).await.map_err(upstream)?;
    if on_chain != hash {
        return Err(ApiError::Internal(format!(
            "the vault hashes this intent to {on_chain}, the keeper to {hash}"
        )));
    }

    let curator = chain.curator().await.map_err(upstream)?;
    let signed_by_curator = match recover(hash, &submission.signature) {
        Some(signer) if signer == curator => true,
        // The curator may be a contract (ERC-1271), as the vault allows.
        _ => {
            chain.has_code(curator).await.map_err(upstream)?
                && chain
                    .is_valid_contract_signature(curator, hash, &submission.signature)
                    .await
                    .map_err(upstream)?
        }
    };
    if !signed_by_curator {
        return Err(rejected(format!(
            "InvalidSignature: not signed by the vault's curator {curator}"
        )));
    }

    let vault_nonce = chain.vault_nonce().await.map_err(upstream)?;
    if submission.intent.nonce < vault_nonce {
        return Err(rejected(format!(
            "InvalidNonce: the vault is at nonce {vault_nonce}, the intent was signed for {}",
            submission.intent.nonce
        )));
    }
    let head = chain.head().await.map_err(upstream)?;
    if head.timestamp >= submission.intent.deadline {
        return Err(rejected(format!(
            "Expired: the deadline {} is not after the latest block's time {}",
            submission.intent.deadline, head.timestamp
        )));
    }
    Ok(Record::new(hash, submission, now(), head.number))
}

//! The keeper's key, from a keystore file. Nothing here logs, prints or stores the key or the
//! password; the only thing that leaves is the signer.

use std::path::Path;

use alloy::signers::local::PrivateKeySigner;
use anyhow::{anyhow, Context, Result};

/// Decrypts a Foundry keystore (web3 secret storage, as `cast wallet import` writes it) with the
/// password in `password_file`. A trailing line break in the password file is not part of the password.
pub fn load(keystore: &Path, password_file: &Path) -> Result<PrivateKeySigner> {
    let password = std::fs::read_to_string(password_file)
        .with_context(|| format!("reading the password file {}", password_file.display()))?;
    let password = password.trim_end_matches(['\r', '\n']);
    // The library's error can quote nothing secret, but say only what failed and where.
    PrivateKeySigner::decrypt_keystore(keystore, password).map_err(|_| {
        anyhow!(
            "could not decrypt the keystore {} with the given password",
            keystore.display()
        )
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloy::primitives::{address, hex};

    /// A keystore written by `cast wallet import --unsafe-password` for anvil's second development
    /// key, which is public.
    const KEYSTORE: &str = include_str!("../tests/data/anvil1.keystore.json");

    #[test]
    fn decrypts_a_foundry_keystore() {
        let dir = tempfile::tempdir().unwrap();
        let keystore = dir.path().join("keeper");
        let password = dir.path().join("pass");
        std::fs::write(&keystore, KEYSTORE).unwrap();
        std::fs::write(&password, "keeper-test\n").unwrap();

        let signer = load(&keystore, &password).unwrap();
        assert_eq!(
            signer.address(),
            address!("70997970C51812dc3A010C7d01b50e0d17dc79C8")
        );
        assert_eq!(
            signer.to_bytes().as_slice(),
            hex!("59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d")
        );
    }

    #[test]
    fn a_wrong_password_says_nothing_about_it() {
        let dir = tempfile::tempdir().unwrap();
        let keystore = dir.path().join("keeper");
        let password = dir.path().join("pass");
        std::fs::write(&keystore, KEYSTORE).unwrap();
        std::fs::write(&password, "not-the-password").unwrap();
        let error = load(&keystore, &password).unwrap_err().to_string();
        assert!(!error.contains("not-the-password"), "{error}");
        assert!(error.contains("could not decrypt"));
    }
}

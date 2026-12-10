//! ORDER 1488-m96k. `vault_bootstrap` in a build WITHOUT the `vault` feature.
//!
//! The vault-free helpers come from `vault_shared` under the same path as in
//! a vault build. The Vault operations a generic caller reaches answer the
//! way the module's own `cfg(not(feature = "vault"))` items always have: a
//! fallible call fails with [`NO_VAULT`], and the keyring probe reports it
//! could not ask. Nothing here pretends to have stored or read a credential.
//!
//! @trace order:1488-m96k, spec:tillandsias-vault

use std::path::Path;

pub(crate) use crate::vault_shared::*;

/// The one answer every Vault operation gives in this build.
pub(crate) const NO_VAULT: &str = "built without the vault feature: no Vault backend";

pub async fn ensure_mirror_identity_provisioned(
    _project: &str,
    _enclave_subnet: &str,
    _debug: bool,
) -> Result<String, String> {
    Err(NO_VAULT.into())
}

pub async fn mint_approle_auto_auth_for_container(
    _role: &str,
    _container_instance: &str,
    _owning_container: Option<&str>,
    _debug: bool,
) -> Result<String, String> {
    Err(NO_VAULT.into())
}

pub async fn mint_host_approle_document(
    _role: &str,
    _dest: &Path,
    _debug: bool,
) -> Result<(), String> {
    Err(NO_VAULT.into())
}

pub async fn provision_host_push_identity_for_launch(
    _host: &str,
    _enclave_subnet: &str,
    _debug: bool,
) -> Result<String, String> {
    Err(NO_VAULT.into())
}

pub async fn provision_lane_signer_approle_for_launch(
    _mirror_id: &str,
    _debug: bool,
) -> Result<String, String> {
    Err(NO_VAULT.into())
}

pub async fn read_mirror_host_ca_public_key(_debug: bool) -> Result<String, String> {
    Err(NO_VAULT.into())
}

pub(crate) fn read_provider_api_key(_provider: ProviderId, _debug: bool) -> Result<String, String> {
    Err(NO_VAULT.into())
}

pub(crate) fn vault_kv_get_via_exec(
    _secret_path: &str,
    _field: &str,
    _debug: bool,
) -> Result<String, String> {
    Err(NO_VAULT.into())
}

/// No keyring client is compiled in, so the keyring cannot be asked: the
/// reset announces `Unverified:KEEP` and deletes nothing.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn probe_keyring_share() -> KeyringShare {
    KeyringShare::Unreachable
}

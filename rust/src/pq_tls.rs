//! Post-quantum key exchange for every handshake the node makes or takes.
//!
//! aws-lc-rs with ML-KEM-1024 first (CNSA 2.0), so two Arkavo ends (this app
//! and the tdf-iroh-s3 backend) settle on it with no extra round trip. The
//! X25519MLKEM768 hybrid comes next, then classical groups so a peer or relay
//! that has not moved yet still connects. Handed to the iroh endpoint, which
//! uses it for QUIC, relay and DNS-over-HTTPS connections.

use rustls::crypto::{CryptoProvider, SupportedKxGroup, aws_lc_rs};

/// Key-exchange groups, most preferred first.
pub(crate) const KX_GROUPS: &[&dyn SupportedKxGroup] = &[
    aws_lc_rs::kx_group::MLKEM1024,
    aws_lc_rs::kx_group::X25519MLKEM768,
    aws_lc_rs::kx_group::X25519,
    aws_lc_rs::kx_group::SECP384R1,
    aws_lc_rs::kx_group::SECP256R1,
];

/// The aws-lc-rs provider with [`KX_GROUPS`].
pub(crate) fn provider() -> CryptoProvider {
    CryptoProvider {
        kx_groups: KX_GROUPS.to_vec(),
        ..aws_lc_rs::default_provider()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rustls::NamedGroup;

    #[test]
    fn mlkem1024_leads_then_the_hybrid() {
        let names: Vec<NamedGroup> = provider().kx_groups.iter().map(|g| g.name()).collect();
        assert_eq!(
            names[..2],
            [NamedGroup::MLKEM1024, NamedGroup::X25519MLKEM768]
        );
    }
}

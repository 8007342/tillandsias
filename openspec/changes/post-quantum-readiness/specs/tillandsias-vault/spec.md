## ADDED Requirements

### Requirement: The secret store's TLS listener offers a hybrid PQ group

The enclave secret store SHALL offer an ML-KEM hybrid key-exchange group on its TLS listener (X25519MLKEM768, or SecP384r1MLKEM1024 where CNSA 2.0 applies). Since HashiCorp Vault Community has no PQ listener groups, the store SHALL be evaluated on OpenBao 2.7+ (`tls_key_exchange_preferences`), under order 2933-l4ll.

#### Scenario: a hybrid handshake to the store
- **WHEN** an enclave client that offers X25519MLKEM768 connects to the secret store
- **THEN** the negotiated group is X25519MLKEM768

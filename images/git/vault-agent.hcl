# @trace spec:tillandsias-vault, spec:git-mirror-service
#
# Long-running git-mirror Vault authentication. The AppRole files are copied
# from one Podman secret to tmpfs by vault-agent-bootstrap; neither credential
# enters argv, environment variables, logs, or the client-token sink.

exit_after_auth = false
pid_file = "/tmp/tillandsias-vault-agent.pid"

vault {
  address = "https://vault:8200"
  ca_cert = "/etc/tillandsias/ca.crt"
}

auto_auth {
  # ORDER 2568-k3yk: one failed login ends the Agent, so a dead SecretID is
  # never retried inside the process. vault-agent-bootstrap counts the
  # restarts and stops below Vault's AppRole lockout threshold (5 in 15m).
  # Renewal failures still retry in-process; only logins exit.
  method "approle" {
    exit_on_err = true
    mount_path = "auth/approle"
    config = {
      role_id_file_path = "/tmp/tillandsias-vault-role-id"
      secret_id_file_path = "/tmp/tillandsias-vault-secret-id"

      # Re-authentication after the client token reaches max_ttl needs the
      # same launch-scoped SecretID. The host destroys its accessor when the
      # Tillandsias session shuts down.
      remove_secret_id_file_after_reading = false
    }
  }

  sink "file" {
    config = {
      path = "/tmp/tillandsias-vault-token"
      mode = 0400
    }
  }
}

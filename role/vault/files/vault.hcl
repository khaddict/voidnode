ui = true
max_lease_ttl = "17532h"

storage "file" {
  path = "/opt/vault/data"
}

listener "tcp" {
  address       = "0.0.0.0:8200"
  tls_cert_file = "/etc/ssl/certs/vault.{{ domain }}.cert.pem"
  tls_key_file  = "/etc/ssl/private/vault.{{ domain }}.key.pem"

  telemetry {
    unauthenticated_metrics_access = true
  }
}

telemetry {
  prometheus_retention_time = "24h"
  disable_hostname           = true
}

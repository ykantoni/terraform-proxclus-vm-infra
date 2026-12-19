# Single-node OpenBao, run on the Proxmox host by `just bao-up`. It lives outside
# the cluster so secrets survive `just destroy`.
ui            = false
disable_mlock = true
cluster_addr  = "https://127.0.0.1:8201"

listener "tcp" {
  address       = "0.0.0.0:8200"
  tls_cert_file = "/openbao/tls/tls.crt"
  tls_key_file  = "/openbao/tls/tls.key"
}

storage "raft" {
  path    = "/openbao/file"
  node_id = "jupiter"
}

audit "file" "default" {
  options {
    file_path = "/openbao/logs/audit.log"
  }
}

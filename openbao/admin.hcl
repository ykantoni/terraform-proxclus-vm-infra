# Human administration, granted to the `admin` userpass account. Root tokens
# are revoked at the end of `just bao-init`.
path "*" {
  capabilities = ["create", "read", "update", "patch", "delete", "list", "sudo"]
}

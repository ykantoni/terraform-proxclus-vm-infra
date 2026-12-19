# What the cluster's External Secrets Operator may read. Add a path per app.
path "secret/data/postgres" {
  capabilities = ["read"]
}

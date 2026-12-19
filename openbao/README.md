# OpenBao

Single-node [OpenBao](https://openbao.org/) in Docker Compose on the Proxmox
host (`compose.yaml`). It
runs outside the cluster, so secrets survive `just destroy`. k8s-infra's External
Secrets Operator copies them into Kubernetes Secrets; the apps repo holds only
paths.

Data, TLS files and the audit log live in `/var/lib/openbao`, not in Git.

## Prerequisites

Docker with the Compose plugin, and your user in the `docker` group. `sudo` is
still needed for the root-owned `/var/lib/openbao`.

```bash
sudo apt install docker-compose
```

## First-time setup

`just apply` does this by itself when OpenBao is uninitialized: it starts the
container, runs `bao-init`, logs in, and runs `bao-seed-postgres`, then waits for
Enter so you can save what it printed. Without a terminal it only warns; run
`just bao-bootstrap` from one. Initialization stays out of Tofu because its output
must never reach state, and until it runs, anyone on the LAN who reaches OpenBao
could initialize it first.

The admin session it opens lasts 1 hour, long enough for `just bao-k8s` after the
cluster is up.

Put the unseal key and admin password in a password manager, off this host.
**Losing the unseal key loses every secret, backups included.**

## Changing `compose.yaml` or `config.hcl`

The next `just apply` recreates the container. Data stays on the host, but
OpenBao comes back sealed, so run `just bao-unseal`.

## Removing it

`just destroy` leaves OpenBao running, on purpose. To remove it and permanently
delete every secret, the certificate and the audit log:

```bash
just bao-backup    # after bao-login; the only way back, with the unseal key
just bao-destroy   # asks you to type the container name
```

The next `just apply` starts a new, uninitialized OpenBao with a new certificate,
so `just bao-init` and k8s-infra's `just apply` are needed again.

## After a host or container restart

OpenBao starts sealed. Running apps keep working, since their Secrets are already
in the cluster, but syncs stop until:

```bash
just bao-unseal
```

## After rebuilding the cluster

The new cluster has a new CA, so OpenBao must be told. Run after `just apply`:

```bash
just bao-login
just bao-k8s
```

## Adding an app's secret

1. `docker exec -it openbao bao kv put secret/<app> KEY=value`
2. Add its path to `external-secrets.hcl`, then run `just bao-k8s`.
3. Add its namespace to k8s-infra's `external_secrets_namespaces`.
4. Add an `ExternalSecret` to the apps repo.

## Backups

`just bao-backup` writes a snapshot to your home directory. Copy it off this
host: OpenBao has one node, on the same hardware as the cluster. Snapshots are
useless without the unseal key.

## Exposure

- The container listens on `192.168.1.15:8200` with TLS, so it's reachable from
  the LAN. Logins are still required, and the UI is off.
- Root on this host can read everything, as it already can the VMs. This adds
  central control and rebuild survival, not protection from the host.
- The TLS certificate is self-signed, lasts 10 years and is not secret.
- Root tokens are revoked at the end of `bao-init`. To make a new one, use
  `bao operator generate-root` with the unseal key.
- Terraform deliberately doesn't read these secrets: anything it reads ends up
  in plaintext in its state.

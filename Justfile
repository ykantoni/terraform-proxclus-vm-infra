# Task runner for the VM layer. Run `just --list` to see all recipes.

# OpenTofu by default. For Terraform: `TF=terraform just <recipe>` or
# `just tf=terraform <recipe>`. After changing tools, run `just switch` once.
tf := env("TF", "tofu")

# OpenBao, run as a container on this host. See openbao/README.md.
bao_name := "openbao"
bao_ip := "192.168.1.15"
bao_port := "8200"
bao_data := "/var/lib/openbao"
k8s_api := "https://192.168.1.99:6443"
kubeconfig := "../terraform-proxclus-k8s-infra/.kube/config"
bao := "docker exec -i " + bao_name + " bao"
bao_vars := "bao_name=" + bao_name + " bao_ip=" + bao_ip + " bao_port=" + bao_port + " bao_data=" + bao_data + " kubeconfig=" + kubeconfig

plan:
    {{tf}} plan

# Install providers for the selected tool.
init:
    {{tf}} init -input=false

# Run once after changing tools. State written by tofu records
# registry.opentofu.org providers; left in place, Terraform would install those
# unpinned, ignoring versions.tf. tofu needs only the init.
switch:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "{{tf}}" = terraform ]; then
      providers=$(terraform state pull | grep -oE 'registry\.opentofu\.org/[a-z0-9-]+/[a-z0-9-]+' | sort -u || true)
      for p in $providers; do
        terraform state replace-provider -auto-approve "$p" "registry.terraform.io/${p#registry.opentofu.org/}"
      done
    fi
    {{tf}} init -input=false

apply: && bao-bootstrap
    {{tf}} apply -auto-approve

# Destroy the VMs. Destroy terraform-proxclus-k8s-infra first.
destroy:
    {{tf}} destroy -auto-approve

fmt:
    {{tf}} fmt -recursive

# Build both Proxmox VM templates: the plain one (vm_id 9000) common nodes
# clone from, and the NVIDIA one (vm_id 9001) GPU-tagged nodes clone from.
t-create:
    /usr/bin/bash -c "pushd vm-templates && sudo ./qemu-iscsi-2c.sh && sudo ./nvidia-qemu-iscsi-2c.sh && popd"

# Destroy both templates.
t-destroy:
    sudo /usr/sbin/qm destroy 9000
    sudo /usr/sbin/qm destroy 9001

# Start OpenBao, creating its directories and TLS certificate on first run. The
# cert is self-signed and acts as its own CA: there is no CA key to protect.
# Docker Compose is a prerequisite for building the infrastructure.
bao-up:
    #!/usr/bin/env bash
    set -euo pipefail
    if ! docker compose version >/dev/null 2>&1; then
      echo "Docker Compose is required: sudo apt install docker-compose" >&2
      exit 1
    fi
    sudo mkdir -p {{bao_data}}/data {{bao_data}}/logs {{bao_data}}/tls
    if ! sudo test -f {{bao_data}}/tls/tls.crt; then
      sudo openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
        -subj "/CN=openbao" -addext "subjectAltName=IP:{{bao_ip}},IP:127.0.0.1" \
        -keyout {{bao_data}}/tls/tls.key -out {{bao_data}}/tls/tls.crt 2>/dev/null
      sudo chmod 644 {{bao_data}}/tls/tls.crt
      sudo chmod 600 {{bao_data}}/tls/tls.key
    fi
    # The image runs as uid 100 and can't chown its own mounts.
    sudo chown -R 100:1000 {{bao_data}}
    BAO_NAME={{bao_name}} BAO_IP={{bao_ip}} BAO_PORT={{bao_port}} BAO_DATA={{bao_data}} \
      docker compose -f openbao/compose.yaml up -d --quiet-pull

# Permanently delete OpenBao: the container and all its secrets, certificate and
# audit log. Asks first. Afterwards `just apply` starts a new, uninitialized one.
bao-destroy:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "This deletes {{bao_data}} and every secret in it. Take a 'just bao-backup' first."
    read -r -p "Type {{bao_name}} to confirm: " answer
    if [ "$answer" != "{{bao_name}}" ]; then
      echo "Aborted; nothing changed."
      exit 1
    fi
    BAO_NAME={{bao_name}} BAO_IP={{bao_ip}} BAO_PORT={{bao_port}} BAO_DATA={{bao_data}} \
      docker compose -f openbao/compose.yaml down
    sudo rm -rf {{bao_data}}
    # Otherwise apply believes OpenBao is still up and won't start it again.
    if {{tf}} state list 2>/dev/null | grep -qx terraform_data.openbao; then
      {{tf}} state rm terraform_data.openbao
    fi

# Wait until OpenBao's API answers. It reports status even while sealed.
_bao-wait:
    #!/usr/bin/env bash
    set -euo pipefail
    for _ in {1..30}; do
      # `bao status` exits non-zero while sealed, so only its output counts.
      status=$({{bao}} status -format=json 2>/dev/null || true)
      jq -e 'has("initialized")' <<<"$status" >/dev/null 2>&1 && exit 0
      sleep 1
    done
    echo "OpenBao did not answer within 30s." >&2
    exit 1

# Run by `apply`: set up OpenBao the first time, and do nothing after that. Needs
# a terminal, so the unseal key can't end up unnoticed in a log.
bao-bootstrap: bao-up _bao-wait
    #!/usr/bin/env bash
    set -euo pipefail
    status=$({{bao}} status -format=json || true)
    if [ "$(jq -r .initialized <<<"$status")" = true ]; then
      if [ "$(jq -r .sealed <<<"$status")" = true ]; then
        echo "OpenBao is sealed; ESO can't sync until you run: just bao-unseal"
      fi
      exit 0
    fi
    if [ ! -t 0 ]; then
      echo "WARNING: OpenBao is uninitialized. Run in a terminal: just bao-bootstrap" >&2
      exit 0
    fi
    {{just_executable()}} {{bao_vars}} bao-init
    {{just_executable()}} {{bao_vars}} bao-seed-postgres
    read -r -p "Save the unseal key and admin password above, then press Enter: "

# First-time setup. Prints the unseal key and admin password once, and stores
# neither: put both in a password manager. Leaves an admin session open.
bao-init: bao-up _bao-wait
    #!/usr/bin/env bash
    set -euo pipefail
    status=$({{bao}} status -format=json || true)
    if [ "$(jq -r .initialized <<<"$status")" = true ]; then
      echo "OpenBao is already initialized."
      exit 0
    fi

    init=$({{bao}} operator init -key-shares=1 -key-threshold=1 -format=json)
    key=$(jq -r '.unseal_keys_b64[0]' <<<"$init")
    # Printed before anything else can fail: without it the data is unrecoverable.
    echo "OpenBao initialized. Save these now; they are not stored anywhere:"
    echo "  unseal key:     $key"

    {{bao}} operator unseal "$key" >/dev/null
    for _ in {1..30}; do
      jq -r .root_token <<<"$init" | {{bao}} login -no-print - 2>/dev/null && break
      sleep 1
    done
    {{bao}} secrets enable -path=secret -version=2 kv >/dev/null

    password=$(openssl rand -base64 24 | tr -d '/+=')
    {{bao}} policy write admin - < openbao/admin.hcl >/dev/null
    {{bao}} auth enable userpass >/dev/null
    printf %s "$password" | {{bao}} write auth/userpass/users/admin token_policies=admin token_ttl=1h password=- >/dev/null
    {{bao}} token revoke -self >/dev/null
    echo "  admin password: $password"
    printf %s "$password" | {{bao}} login -no-print -method=userpass username=admin password=-

# Needed after every restart of OpenBao or this host. Prompts for the unseal key.
bao-unseal: bao-up
    docker exec -it {{bao_name}} bao operator unseal

# Start an admin session for the bao-* recipes below. Prompts for the password.
bao-login:
    docker exec -it {{bao_name}} bao login -no-print -method=userpass username=admin

# Let the cluster's External Secrets Operator read its paths. Re-run after every
# rebuild: the new cluster has a new CA. Needs `just bao-login`.
bao-k8s:
    #!/usr/bin/env bash
    set -euo pipefail
    {{bao}} auth list -format=json | jq -e '."kubernetes/"' >/dev/null || {{bao}} auth enable kubernetes >/dev/null
    kubectl --kubeconfig "{{kubeconfig}}" config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' \
      | base64 -d | {{bao}} write auth/kubernetes/config kubernetes_host={{k8s_api}} disable_local_ca_jwt=true kubernetes_ca_cert=- >/dev/null
    {{bao}} policy write external-secrets - < openbao/external-secrets.hcl >/dev/null
    {{bao}} write auth/kubernetes/role/external-secrets \
      bound_service_account_names=external-secrets \
      bound_service_account_namespaces=external-secrets \
      token_policies=external-secrets token_ttl=1h >/dev/null
    echo "OpenBao accepts the cluster at {{k8s_api}}."

# Store postgres credentials once: taken from the live Secret if there is one, so
# they keep matching the database, otherwise generated. Needs `just bao-login`.
bao-seed-postgres:
    #!/usr/bin/env bash
    set -euo pipefail
    if {{bao}} kv get secret/postgres >/dev/null 2>&1; then
      echo "secret/postgres already exists; left unchanged."
      exit 0
    fi
    live=$(kubectl --kubeconfig "{{kubeconfig}}" --request-timeout=10s -n postgres-primary \
      get secret postgres-primary-credentials -o json 2>/dev/null | jq -c '.data | map_values(@base64d)' || true)
    if [ -z "$live" ]; then
      live=$(jq -nc --arg pw "$(openssl rand -base64 24 | tr -d '/+=')" \
        '{POSTGRES_DB: "app", POSTGRES_USER: "pgadmin", POSTGRES_PASSWORD: $pw}')
    fi
    printf %s "$live" | {{bao}} kv put secret/postgres - >/dev/null
    echo "Stored secret/postgres."

# Write a raft snapshot to the home directory; copy it off this host afterwards.
# Needs `just bao-login`.
bao-backup:
    #!/usr/bin/env bash
    set -euo pipefail
    file="$HOME/openbao-$(date +%Y%m%d-%H%M%S).snap"
    umask 077
    {{bao}} operator raft snapshot save /tmp/openbao.snap
    docker exec {{bao_name}} cat /tmp/openbao.snap > "$file"
    docker exec {{bao_name}} rm /tmp/openbao.snap
    echo "Wrote $file"

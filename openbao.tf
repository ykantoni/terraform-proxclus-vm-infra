# Starts OpenBao on this host. Deliberately no destroy provisioner: `tofu
# destroy` only forgets this resource, so secrets survive a cluster rebuild.
# Stops at bao-up on purpose: `bao-init` output must never reach state.
resource "terraform_data" "openbao" {
  triggers_replace = [
    filesha256("${path.module}/openbao/compose.yaml"),
    filesha256("${path.module}/openbao/config.hcl"),
  ]

  provisioner "local-exec" {
    command     = "just bao-up"
    working_dir = path.module
  }
}

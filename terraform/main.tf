# Capa 1 (plataforma Konnect) como código. Reemplaza a scripts/bootstrap-konnect.sh.
# Capa 2 (runtime del data plane) = docker-compose.yml. Capa 3 (config del gateway) = decK.

# Control plane híbrido: Konnect guarda la configuración; los data planes corren donde tú quieras.
resource "konnect_gateway_control_plane" "poc" {
  name         = var.control_plane_name
  description  = "PoC canary release con decK (gestionado por Terraform)"
  cluster_type = "CLUSTER_TYPE_CONTROL_PLANE" # híbrido
  auth_type    = "pinned_client_certs"        # solo entran DPs cuyo certificado esté registrado
  labels = {
    poc        = "canary"
    managed-by = "terraform"
  }
}

# Llave y certificado del data plane (mTLS hacia el control plane).
resource "tls_private_key" "dp" {
  algorithm   = "ECDSA"
  ecdsa_curve = "P384"
}

resource "tls_self_signed_cert" "dp" {
  private_key_pem       = tls_private_key.dp.private_key_pem
  validity_period_hours = var.cert_validity_days * 24
  early_renewal_hours   = 30 * 24 # a 30 días del vencimiento, terraform apply lo renueva

  subject {
    common_name = "kong-dp-${var.control_plane_name}"
  }

  allowed_uses = ["digital_signature", "client_auth", "server_auth"]
}

# "Pinea" el certificado en el control plane.
resource "konnect_gateway_data_plane_client_certificate" "dp" {
  control_plane_id = konnect_gateway_control_plane.poc.id
  cert             = tls_self_signed_cert.dp.cert_pem
  title            = "kong-dp-${var.control_plane_name}-local"
}

locals {
  repo_root   = abspath("${path.module}/..")
  cp_endpoint = replace(konnect_gateway_control_plane.poc.config.control_plane_endpoint, "/^https?:///", "")
  tp_endpoint = replace(konnect_gateway_control_plane.poc.config.telemetry_endpoint, "/^https?:///", "")
}

# Archivos que consume docker compose (los ignora git).
resource "local_file" "dp_cert" {
  filename        = "${local.repo_root}/certs/tls.crt"
  content         = tls_self_signed_cert.dp.cert_pem
  file_permission = "0644"
}

resource "local_sensitive_file" "dp_key" {
  filename        = "${local.repo_root}/certs/tls.key"
  content         = tls_private_key.dp.private_key_pem
  file_permission = "0600"
}

resource "local_file" "dotenv" {
  filename        = "${local.repo_root}/.env"
  file_permission = "0644"
  content         = <<-EOT
    # Generado por Terraform (terraform/). No contiene secretos.
    KONG_VERSION=${var.kong_version}
    KONNECT_CP_NAME=${konnect_gateway_control_plane.poc.name}
    KONNECT_CP_ENDPOINT=${local.cp_endpoint}
    KONNECT_TP_ENDPOINT=${local.tp_endpoint}
  EOT
}

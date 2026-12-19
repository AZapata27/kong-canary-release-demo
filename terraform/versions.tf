terraform {
  required_version = ">= 1.6"

  required_providers {
    # Provider oficial de Kong para Konnect (control planes, certificados, teams, portales...).
    konnect = {
      source  = "kong/konnect"
      version = "3.32.0"
    }
    # Genera la llave y el certificado del data plane sin necesitar openssl.
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.4"
    }
    # Escribe certs/ y .env para que docker compose los use.
    local = {
      source  = "hashicorp/local"
      version = "~> 2.9"
    }
  }
}

# El token NO va aquí: el provider lo lee de la variable de entorno KONNECT_TOKEN.
provider "konnect" {
  server_url = "https://${var.konnect_region}.api.konghq.com"
}

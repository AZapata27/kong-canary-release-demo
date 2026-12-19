variable "konnect_region" {
  description = "Región del org de Konnect (us, eu, au, me, in)."
  type        = string
  default     = "us"
}

variable "control_plane_name" {
  description = "Nombre del control plane híbrido. Debe coincidir con KONNECT_CP_NAME del workflow de decK."
  type        = string
  default     = "poc-canary"
}

variable "kong_version" {
  description = "Versión de la imagen kong/kong-gateway del data plane local."
  type        = string
  default     = "3.15"
}

variable "cert_validity_days" {
  description = "Vigencia del certificado del data plane."
  type        = number
  default     = 365
}

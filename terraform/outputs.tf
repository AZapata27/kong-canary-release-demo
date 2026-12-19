output "control_plane_id" {
  value = konnect_gateway_control_plane.poc.id
}

output "control_plane_endpoint" {
  value = local.cp_endpoint
}

output "telemetry_endpoint" {
  value = local.tp_endpoint
}

output "siguiente_paso" {
  value = "cd .. ; docker compose up -d ; .\\scripts\\traffic.ps1"
}

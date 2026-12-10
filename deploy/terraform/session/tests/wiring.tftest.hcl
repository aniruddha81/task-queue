# terraform -chdir=deploy/terraform/session test
# Runs the session stack against mocked providers (no cloud, no credentials) and checks
# how the role map is wired: who calls whom, rollout order, and who receives which secret.

# Mocked values must look real where the providers validate them (IPs).
mock_provider "aws" {
  mock_resource "aws_eip" {
    defaults = { public_ip = "203.0.113.10" }
  }
}
mock_provider "aws" {
  alias = "hyd"
  mock_resource "aws_eip" {
    defaults = { public_ip = "203.0.113.20" }
  }
}
mock_provider "tls" {
  mock_resource "tls_private_key" {
    defaults = { public_key_openssh = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDUfbG4woN/g5pR/N+lzr/v+sy+hvgOT+M9VGmA1IgyB6bXSr4NL4PJHaqd/zM5xdo4jqXEO0gZIvLFiX/JG60y77v5OQDwGabFSWpcn18fXNiKhJJW8KgQHC85LuZKhRY0+CypF/gwvASH9GiLUKm34TH5CuaJHqKzdDDnCF1lOWgEUVBZVJzV9Ut6ibJl1Kd725P00Q5a0P0DvKmCdQVVIARHjCzuleAYLHlS60284KDZqW0smPf+EhSUXXs2ZDg75oFeqgA8ABrjFlhkGymH4PZGohLBGkFLa8wus40XxC3TjaqLjrAqZUq1f9GHTRN0U7Z3YPFyiJ47k5VtCESj mock" }
  }
}
mock_provider "random" {}
mock_provider "wireguard" {}

override_data {
  target = data.terraform_remote_state.persistent
  values = {
    outputs = {
      budget_name            = "tq"
      budget_action_role_arn = "arn:aws:iam::123456789012:role/tq-budget-action"
      alert_email            = "ops@example.com"
      mail_from              = "Task Queue <jobs@tq.example>"
      ses_smtp_relay         = "email-smtp.ap-south-1.amazonaws.com:587"
      ses_smtp_user          = "AKIATEST"
      ses_smtp_password      = "ses-secret"
    }
  }
}

run "aws_only" { # the default role map: AWS only (Dec 2026)
  command = apply

  assert {
    condition     = [for v in jsondecode(aws_ssm_parameter.topology.value).vms : v.name] == ["pg-a", "wit", "ops-a", "svc-a", "work-a"]
    error_message = "rollout order: data, ops, the service VMs one at a time, workers"
  }
  assert {
    condition     = [for v in jsondecode(aws_ssm_parameter.topology.value).vms : v.stage] == ["data", "data", "app", "app", "app"]
    error_message = "only database VMs are in the data stage"
  }
  assert {
    condition     = strcontains(aws_ssm_parameter.file["svc-a/tq.env"].value, "AUTH_URL='https://svc-a:8083'")
    error_message = "the gateway calls auth on its own VM"
  }
  assert {
    condition     = strcontains(aws_ssm_parameter.file["svc-a/tq.env"].value, "JWKS_URL='https://svc-a:8083/.well-known/jwks.json'")
    error_message = "jobs fetches the signing keys from auth"
  }
  assert {
    condition     = jsondecode(aws_ssm_parameter.topology.value).fqdn == "tq.aniruddha81.tech"
    error_message = "rollout.sh smoke-tests through the public name"
  }
  assert {
    condition     = strcontains(aws_ssm_parameter.file["svc-a/tq.env"].value, "ACME_DOMAIN='tq.aniruddha81.tech'")
    error_message = "the gateway gets a certificate for the public name"
  }
  assert {
    condition     = strcontains(aws_ssm_parameter.file["svc-a/tq.env"].value, "PUBLIC_ORIGIN='https://tq.aniruddha81.tech'")
    error_message = "the dashboard accepts cookie writes from the public name"
  }
  assert {
    condition     = strcontains(aws_ssm_parameter.file["work-a/tq.env"].value, "DISPATCHERS='https://svc-a:8081'")
    error_message = "the worker calls the dispatcher"
  }
  assert {
    condition     = !strcontains(aws_ssm_parameter.file["work-a/tq.env"].value, "DB_URL") && !strcontains(aws_ssm_parameter.file["work-a/tq.env"].value, "PASSWORD")
    error_message = "workers never receive database credentials"
  }
  assert {
    condition     = !strcontains(aws_ssm_parameter.file["ops-a/tq.env"].value, "JWT_PRIVATE_KEY") && !strcontains(aws_ssm_parameter.file["work-a/tq.env"].value, "JWT_PRIVATE_KEY")
    error_message = "only auth's VMs hold the signing key"
  }
  assert {
    condition = (strcontains(aws_ssm_parameter.file["work-a/tq.env"].value, "SMTP_PASS='ses-secret'")
      && strcontains(aws_ssm_parameter.file["work-a/tq.env"].value, "MAIL_FROM='Task Queue <jobs@tq.example>'")
    && !strcontains(aws_ssm_parameter.file["svc-a/tq.env"].value, "ses-secret") && !strcontains(aws_ssm_parameter.file["ops-a/tq.env"].value, "ses-secret"))
    error_message = "the worker can send through SES, and only workers hold its password"
  }
  assert {
    condition     = keys(module.hyderabad.ids) == ["wit"]
    error_message = "the witness lives in Hyderabad"
  }
  assert {
    condition     = strcontains(aws_ssm_parameter.file["pg-a/tq.env"].value, "ETCD_INITIAL_CLUSTER='pg-a=http://10.99.0.13:2380,wit=http://10.99.0.31:2380'")
    error_message = "two etcd members, one per region, by mesh IP (a container's /etc/hosts is a copy from when it started)"
  }
  assert {
    condition     = strcontains(aws_ssm_parameter.file["wit/tq.env"].value, "ETCD_BOOTSTRAP='false'") && strcontains(aws_ssm_parameter.file["pg-a/tq.env"].value, "ETCD_BOOTSTRAP='false'")
    error_message = "in a running session, a member with no data only joins; it never founds a cluster"
  }
  assert {
    condition     = strcontains(aws_ssm_parameter.file["svc-a/tq.env"].value, "@pg-a:5432/jobs?target_session_attrs=read-write&connect_timeout=3&")
    error_message = "services find the database by mesh name"
  }
  assert {
    condition     = !strcontains(aws_ssm_parameter.file["wit/tq.env"].value, "PASSWORD") && !contains(keys(aws_ssm_parameter.file), "wit/certs/postgres.key")
    error_message = "the witness holds no database secret"
  }
  assert {
    condition     = contains(keys(aws_ssm_parameter.file), "ops-a/prometheus.yml") && !contains(keys(aws_ssm_parameter.file), "svc-a/prometheus.yml")
    error_message = "only the ops VM gets the Prometheus config"
  }
  assert {
    condition     = toset([for k in keys(aws_ssm_parameter.file) : k if startswith(k, "work-a/certs/")]) == toset(["work-a/certs/ca.crt", "work-a/certs/worker.crt", "work-a/certs/worker.key"])
    error_message = "a VM gets only its own roles' keys"
  }
}

run "fresh_session" { # make up on an empty state
  command = plan
  variables {
    etcd_bootstrap = true
  }

  assert {
    condition     = strcontains(aws_ssm_parameter.file["wit/tq.env"].value, "ETCD_BOOTSTRAP='true'")
    error_message = "a fresh session's etcd members found the cluster together"
  }
}

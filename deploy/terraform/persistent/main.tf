# Persistent stack: applied once (make bootstrap), kept across cloud sessions. It holds
# what must outlive VMs: the release record, CI's OIDC trust, SES, and the budget guardrail.
# The public name is a DNS-only A record at Cloudflare, outside Terraform. Nothing here costs more than
# about $2 a month. The state bucket itself is made by `make bootstrap` (AWS CLI), so the
# bucket never manages its own state.

terraform {
  required_version = ">= 1.11"
  backend "s3" {
    key          = "persistent.tfstate"
    region       = "ap-south-1"
    encrypt      = true
    use_lockfile = true
    # bucket = tq-tfstate-<account id>, passed by make bootstrap
  }
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
}

variable "github_repo_with_ids" {
  description = "owner@owner_id/repo@repo_id, as GitHub's OIDC subject claim spells it"
  default     = "aniruddha81@53252451/task-queue@1409923352"
}

variable "alert_email" {
  default = "ar.roy564@gmail.com"
}

variable "mail_name" {
  description = "Display name on email.send mail"
  default     = "Task Queue"
}

variable "mail_address" {
  description = "Sender of email.send mail; SES verifies its whole domain"
  default     = "jobs@aniruddha81.tech"
}

variable "aws_monthly_limit" {
  description = "USD per month, credits excluded. At 100% the budget action stops every session EC2 instance."
  default     = 120
}

provider "aws" {
  region = "ap-south-1"
  default_tags { tags = { project = "tq", stack = "persistent" } }
}

data "aws_caller_identity" "me" {}

locals {
  # GitHub's OIDC subject for jobs that use the `cloud` environment. GitHub now names the
  # owner and repository with their immutable IDs too (owner@id/repo@id), so a renamed or
  # re-created repository can't inherit this trust. The environment's protection rule
  # (deployment branches: release only) is what limits it to `release`.
  github_subject = "repo:${var.github_repo_with_ids}:environment:cloud"
  mail_domain    = split("@", var.mail_address)[1]
}

# ---------- Release record: which commit is live. VMs read `current` at every boot. ----------

resource "aws_ssm_parameter" "release" {
  for_each = toset(["current", "previous", "target"])
  name     = "/tq/release/${each.key}"
  type     = "String"
  value    = "none"
  lifecycle { ignore_changes = [value] } # written by rollout.sh
}

# ---------- CI: GitHub OIDC, no stored secrets ----------

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

resource "aws_iam_role" "github_release" {
  name = "tq-github-release"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub" = local.github_subject
        }
      }
    }]
  })
}

# Deploy only: run commands on session instances, read the topology, write the release record.
resource "aws_iam_role_policy" "github_release" {
  role = aws_iam_role.github_release.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Action    = "ssm:SendCommand"
        Resource  = "arn:aws:ec2:*:${data.aws_caller_identity.me.account_id}:instance/*"
        Condition = { StringEquals = { "ssm:resourceTag/stack" = "session" } }
      },
      {
        Effect   = "Allow"
        Action   = "ssm:SendCommand"
        Resource = "arn:aws:ssm:*::document/AWS-RunShellScript"
      },
      {
        Effect   = "Allow"
        Action   = ["ssm:GetCommandInvocation", "ec2:DescribeInstances"]
        Resource = "*"
      },
      {
        # experiment.yml stops and starts a session VM under the probe
        Effect    = "Allow"
        Action    = ["ec2:StopInstances", "ec2:StartInstances"]
        Resource  = "arn:aws:ec2:*:${data.aws_caller_identity.me.account_id}:instance/*"
        Condition = { StringEquals = { "aws:ResourceTag/stack" = "session" } }
      },
      {
        Effect = "Allow"
        Action = ["ssm:GetParameter", "ssm:PutParameter"]
        Resource = [
          "arn:aws:ssm:ap-south-1:${data.aws_caller_identity.me.account_id}:parameter/tq/release/*",
          "arn:aws:ssm:ap-south-1:${data.aws_caller_identity.me.account_id}:parameter/tq/ci/*",
        ]
      },
    ]
  })
}

# The external probe (probe.yml: every 15 minutes, and on demand for experiments) signs in as
# the smoke user. Its environment, `probe`, gets a role that can read that password and nothing
# else, so the scheduled runs on main never need the deploy role.
resource "aws_iam_role" "github_probe" {
  name = "tq-github-probe"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub" = "repo:${var.github_repo_with_ids}:environment:probe"
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "github_probe" {
  role = aws_iam_role.github_probe.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "ssm:GetParameter"
      Resource = "arn:aws:ssm:ap-south-1:${data.aws_caller_identity.me.account_id}:parameter/tq/ci/smoke-password"
    }]
  })
}

# ---------- Budget guardrail: credits excluded, so it measures what would really be billed ----------

resource "aws_budgets_budget" "tq" {
  name         = "tq"
  budget_type  = "COST"
  limit_amount = var.aws_monthly_limit
  limit_unit   = "USD"
  time_unit    = "MONTHLY"
  cost_types {
    include_credit = false
    include_refund = false
  }
  dynamic "notification" {
    for_each = [25, 50, 80]
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      notification_type          = "ACTUAL"
      subscriber_email_addresses = [var.alert_email]
    }
  }
}

# The session stack attaches the stop-instances action (it knows the instance IDs).
resource "aws_iam_role" "budget_action" {
  name = "tq-budget-action"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = "budgets.amazonaws.com" }, Action = "sts:AssumeRole" }]
  })
}

resource "aws_iam_role_policy_attachment" "budget_action" {
  role       = aws_iam_role.budget_action.name
  policy_arn = "arn:aws:iam::aws:policy/AWSBudgetsActions_RolePolicyForResourceAdministrationWithSSM"
}

# ---------- Email: SES sends email.send jobs to real recipients ----------
# The domain's DNS lives outside Terraform: add `mail_dns_records` there by hand, once. Until
# they verify, SES refuses to send, and the worker fails the job for good on SES's 554. The
# account's production access (out of the sandbox, granted Oct 2026) was requested by hand, once.

resource "aws_sesv2_email_identity" "mail" {
  email_identity = local.mail_domain # Easy DKIM: three CNAMEs, SES rotates the keys
}

# Bounces return to mail.<domain> rather than amazonses.com, so SPF aligns with From (DMARC).
resource "aws_sesv2_email_identity_mail_from_attributes" "mail" {
  email_identity         = aws_sesv2_email_identity.mail.email_identity
  mail_from_domain       = "mail.${local.mail_domain}"
  behavior_on_mx_failure = "USE_DEFAULT_VALUE"
}

# SMTP credentials are an IAM user's access key. It may send only as the one sender.
resource "aws_iam_user" "ses_smtp" {
  name = "tq-ses-smtp"
}

resource "aws_iam_user_policy" "ses_smtp" {
  user = aws_iam_user.ses_smtp.name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow", Action = "ses:SendRawEmail", Resource = "*" # any recipient; the condition pins the sender
      Condition = { StringEquals = { "ses:FromAddress" = var.mail_address } }
    }]
  })
}

resource "aws_iam_access_key" "ses_smtp" {
  user = aws_iam_user.ses_smtp.name
}

# ---------- Outputs: read by the session stack, and set as GitHub variables by make bootstrap ----------

output "aws_role_arn" { value = aws_iam_role.github_release.arn }
output "aws_probe_role_arn" { value = aws_iam_role.github_probe.arn }
output "budget_name" { value = aws_budgets_budget.tq.name }
output "budget_action_role_arn" { value = aws_iam_role.budget_action.arn }
output "alert_email" { value = var.alert_email }
output "mail_from" { value = "${var.mail_name} <${var.mail_address}>" }
output "ses_smtp_relay" { value = "email-smtp.ap-south-1.amazonaws.com:587" }
output "ses_smtp_user" { value = aws_iam_access_key.ses_smtp.id }
output "ses_smtp_password" {
  value     = aws_iam_access_key.ses_smtp.ses_smtp_password_v4
  sensitive = true
}
output "mail_dns_records" {
  description = "Add these at the domain's DNS host"
  value = concat(
    [for t in aws_sesv2_email_identity.mail.dkim_signing_attributes[0].tokens :
    "CNAME  ${t}._domainkey.${local.mail_domain}  ${t}.dkim.amazonses.com"],
    [
      "MX     mail.${local.mail_domain}  10 feedback-smtp.ap-south-1.amazonses.com",
      "TXT    mail.${local.mail_domain}  \"v=spf1 include:amazonses.com ~all\"",
      "TXT    _dmarc.${local.mail_domain}  \"v=DMARC1; p=none;\"",
    ],
  )
}

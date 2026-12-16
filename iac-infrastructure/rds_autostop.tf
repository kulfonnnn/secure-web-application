# AWS po 7 dniach sam uruchamia zatrzymaną bazę RDS.
# Lambda co 15 minut sprawdza, czy tak się stało, i zatrzymuje ją z powrotem (jeśli EC2 nie działają).

locals {
  autostop_name = "${var.project}-rds-autostop"
}

data "archive_file" "rds_autostop" {
  type        = "zip"
  source_file = "${path.module}/lambda/rds_autostop.py"
  output_path = "${path.module}/lambda/rds_autostop.zip"
}

resource "aws_cloudwatch_log_group" "rds_autostop" {
  name              = "/aws/lambda/${local.autostop_name}"
  retention_in_days = 14
}

# --- Uprawnienia ---
data "aws_iam_policy_document" "rds_autostop_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "rds_autostop" {
  statement {
    sid       = "StopDatabase"
    actions   = ["rds:StopDBInstance"]
    resources = ["arn:aws:rds:${var.region}:${local.account_id}:db:${module.rds.instance_id}"]
  }
  statement {
    sid       = "ReadState"
    actions   = ["rds:DescribeDBInstances", "rds:DescribeEvents", "ec2:DescribeInstances"]
    resources = ["*"]
  }
  statement {
    sid       = "WriteLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.rds_autostop.arn}:*"]
  }
}

resource "aws_iam_role" "rds_autostop" {
  name               = local.autostop_name
  assume_role_policy = data.aws_iam_policy_document.rds_autostop_assume.json
}

resource "aws_iam_role_policy" "rds_autostop" {
  name   = local.autostop_name
  role   = aws_iam_role.rds_autostop.id
  policy = data.aws_iam_policy_document.rds_autostop.json
}

# --- Funkcja ---
resource "aws_lambda_function" "rds_autostop" {
  function_name    = local.autostop_name
  role             = aws_iam_role.rds_autostop.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "rds_autostop.handler"
  filename         = data.archive_file.rds_autostop.output_path
  source_code_hash = data.archive_file.rds_autostop.output_base64sha256
  memory_size      = 128
  timeout          = 30

  environment {
    variables = {
      DB_INSTANCE_ID = module.rds.instance_id
      PROJECT        = var.project
    }
  }

  depends_on = [aws_iam_role_policy.rds_autostop, aws_cloudwatch_log_group.rds_autostop]
}

# --- Harmonogram ---
resource "aws_cloudwatch_event_rule" "rds_autostop" {
  name                = local.autostop_name
  schedule_expression = "rate(15 minutes)"
}

resource "aws_cloudwatch_event_target" "rds_autostop" {
  rule = aws_cloudwatch_event_rule.rds_autostop.name
  arn  = aws_lambda_function.rds_autostop.arn
}

resource "aws_lambda_permission" "rds_autostop" {
  statement_id  = "AllowEventBridge"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.rds_autostop.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.rds_autostop.arn
}

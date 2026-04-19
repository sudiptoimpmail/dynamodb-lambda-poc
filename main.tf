# ─────────────────────────────────────────────────────────────
# POC 6 — DynamoDB + Lambda CRUD via API Gateway (no VPC)
# ─────────────────────────────────────────────────────────────
# Standalone. ~30-second deploy. ~$0/hr (everything is free tier).
#
# Layout:
#   1. Variables + provider
#   2. DynamoDB table (carts) with GSI + TTL
#   3. Lambda (Python 3.12) with IAM role scoped to this table
#   4. API Gateway HTTP API with 5 routes pointing at the Lambda
#   5. Outputs (API URL, table name)
#
# No VPC. No NAT. No load balancers. DynamoDB, Lambda, and API
# Gateway are all "regional" services that work without a VPC.
# ─────────────────────────────────────────────────────────────

terraform {
  required_version = ">= 1.5"
  required_providers {
    aws     = { source = "hashicorp/aws",     version = "~> 5.0" }
    archive = { source = "hashicorp/archive", version = "~> 2.4" }
  }
}

provider "aws" {
  region = var.aws_region
}

# ─── Variables ────────────────────────────────────────────────
variable "env"        { default = "poc6" }
variable "aws_region" { default = "us-east-2" }

# ═════════════════════════════════════════════════════════════
# DYNAMODB TABLE — shopping cart
#
# Schema:
#   PK (userId)    — partition key, string
#   SK (cartId)    — sort key, string  (e.g. "active", "saved-1")
#   updatedAt      — string (used as range key on the GSI)
#   expiresAt      — number (Unix epoch seconds), enables TTL
#   items          — list of item objects (free-form, schemaless)
#   total          — number
#
# Access patterns this schema supports:
#   1. Get one cart                   → GetItem(userId, cartId)
#   2. List all carts for a user      → Query(userId)
#   3. List user's carts newest-first → Query GSI(userId, updatedAt DESC)
#   4. Auto-delete after 7 days       → TTL on expiresAt
#
# What it does NOT support (intentional — DynamoDB is access-pattern-driven):
#   - Find all carts containing item X    → would need full table scan
#   - Sum total spending across all users → would need full table scan
# These are jobs for analytics tools (Athena over S3 export), not OLTP.
# ═════════════════════════════════════════════════════════════
resource "aws_dynamodb_table" "carts" {
  name         = "${var.env}-carts"
  billing_mode = "PAY_PER_REQUEST"   # serverless; pay per read/write unit

  hash_key  = "userId"
  range_key = "cartId"

  # Only declare attributes used in keys (PK/SK/GSI). Other attributes
  # like 'items' or 'total' are schemaless — add them per-item as you like.
  attribute {
    name = "userId"
    type = "S"
  }
  attribute {
    name = "cartId"
    type = "S"
  }
  attribute {
    name = "updatedAt"
    type = "S"
  }

  # GSI — same partition key (userId) but different sort key (updatedAt).
  # Lets you query "all carts for this user, newest first".
  # GSIs cost extra writes (every PutItem writes to base + each GSI).
  global_secondary_index {
    name            = "userId-updatedAt-index"
    hash_key        = "userId"
    range_key       = "updatedAt"
    projection_type = "ALL"            # copy all attributes into the index
  }

  # TTL: items with expiresAt in the past are auto-deleted (within ~48hrs).
  # Eventually consistent — don't rely on it for security/compliance deletes.
  ttl {
    attribute_name = "expiresAt"
    enabled        = true
  }

  # Crucial for POCs — set to false so terraform destroy works
  deletion_protection_enabled = false

  point_in_time_recovery {
    enabled = false   # POC; production should be true ($)
  }

  tags = { Name = "${var.env}-carts" }
}

# ═════════════════════════════════════════════════════════════
# LAMBDA — single function handles all CRUD
# Python 3.12 runtime. boto3 is included; no requirements.txt.
# ═════════════════════════════════════════════════════════════

# Package the Lambda code into a zip at plan time.
data "archive_file" "lambda" {
  type        = "zip"
  source_dir  = "${path.module}/lambda"
  output_path = "${path.module}/lambda.zip"
}

# IAM role that Lambda assumes when running
resource "aws_iam_role" "lambda" {
  name = "${var.env}-lambda"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# CloudWatch Logs permission
resource "aws_iam_role_policy_attachment" "lambda_logs" {
  role       = aws_iam_role.lambda.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

# DynamoDB permission — scoped to the carts table + its GSI only.
# Note the second resource ARN (table-arn/index/*) — without it, the
# Lambda can read/write items but CANNOT query the GSI.
resource "aws_iam_role_policy" "lambda_dynamodb" {
  name = "lambda-dynamodb"
  role = aws_iam_role.lambda.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "dynamodb:GetItem",
        "dynamodb:PutItem",
        "dynamodb:UpdateItem",
        "dynamodb:DeleteItem",
        "dynamodb:Query",
        "dynamodb:BatchWriteItem",
      ]
      Resource = [
        aws_dynamodb_table.carts.arn,
        "${aws_dynamodb_table.carts.arn}/index/*",
      ]
    }]
  })
}

resource "aws_lambda_function" "carts" {
  function_name    = "${var.env}-carts"
  runtime          = "python3.12"
  handler          = "handler.handler"      # file.function
  role             = aws_iam_role.lambda.arn
  filename         = data.archive_file.lambda.output_path
  source_code_hash = data.archive_file.lambda.output_base64sha256
  timeout          = 10
  memory_size      = 256

  environment {
    variables = {
      TABLE_NAME = aws_dynamodb_table.carts.name
    }
  }
}

# Pre-create log group so we control retention
resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/${aws_lambda_function.carts.function_name}"
  retention_in_days = 1
}

# ═════════════════════════════════════════════════════════════
# API GATEWAY HTTP API — front door for the Lambda
# 5 routes, all going to the same Lambda (it dispatches internally).
# No auth on this POC — production would add a JWT authorizer
# (see POC 3 for that pattern).
# ═════════════════════════════════════════════════════════════
resource "aws_apigatewayv2_api" "main" {
  name          = "${var.env}-api"
  protocol_type = "HTTP"
}

resource "aws_apigatewayv2_stage" "main" {
  api_id      = aws_apigatewayv2_api.main.id
  name        = "$default"
  auto_deploy = true

  default_route_settings {
    throttling_rate_limit  = 1000
    throttling_burst_limit = 2000
  }
}

# Tell API GW how to invoke our Lambda
resource "aws_apigatewayv2_integration" "lambda" {
  api_id                 = aws_apigatewayv2_api.main.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.carts.invoke_arn
  payload_format_version = "2.0"
}

# Permission for API GW to invoke the Lambda (one-time grant)
resource "aws_lambda_permission" "apigw" {
  statement_id  = "AllowAPIGW"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.carts.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.main.execution_arn}/*/*"
}

# ─── Routes (5) ───────────────────────────────────────────────
locals {
  routes = {
    list_carts  = "GET /carts/{userId}"
    get_cart    = "GET /carts/{userId}/{cartId}"
    put_cart    = "PUT /carts/{userId}/{cartId}"
    add_item    = "POST /carts/{userId}/{cartId}/items"
    delete_cart = "DELETE /carts/{userId}/{cartId}"
  }
}

resource "aws_apigatewayv2_route" "routes" {
  for_each  = local.routes
  api_id    = aws_apigatewayv2_api.main.id
  route_key = each.value
  target    = "integrations/${aws_apigatewayv2_integration.lambda.id}"
}

# ═════════════════════════════════════════════════════════════
# OUTPUTS
# ═════════════════════════════════════════════════════════════
output "api_url" {
  description = "Base URL — append /carts/{userId} etc."
  value       = aws_apigatewayv2_stage.main.invoke_url
}

output "table_name" {
  value = aws_dynamodb_table.carts.name
}

output "lambda_name" {
  value = aws_lambda_function.carts.function_name
}

output "log_group" {
  description = "Tail with: aws logs tail <name> --follow"
  value       = aws_cloudwatch_log_group.lambda.name
}

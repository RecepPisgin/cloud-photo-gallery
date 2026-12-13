# ---------------------------------------------------------------------------
# AWS: private object storage, event-driven function and database
# ---------------------------------------------------------------------------

data "aws_caller_identity" "current" {}

# ---------------------------------------------------------------------------
# Object storage: private S3 bucket for uploaded photos
# ---------------------------------------------------------------------------

resource "aws_s3_bucket" "uploads" {
  bucket        = "${var.project}-uploads-${local.suffix}"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "uploads" {
  bucket                  = aws_s3_bucket.uploads.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "uploads" {
  bucket = aws_s3_bucket.uploads.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# The browser uploads directly to S3 with a short-lived presigned URL.
resource "aws_s3_bucket_cors_configuration" "uploads" {
  bucket = aws_s3_bucket.uploads.id

  cors_rule {
    allowed_methods = ["PUT", "GET"]
    allowed_origins = [local.frontend_origin, "http://localhost:5500"]
    allowed_headers = ["*"]
    expose_headers  = ["ETag"]
    max_age_seconds = 3000
  }
}

# ---------------------------------------------------------------------------
# Database: DynamoDB (on-demand)
# ---------------------------------------------------------------------------

resource "aws_dynamodb_table" "photos" {
  name         = "${var.project}-photos-${local.suffix}"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "userId"
  range_key    = "photoId"

  attribute {
    name = "userId"
    type = "S"
  }

  attribute {
    name = "photoId"
    type = "S"
  }
}

# ---------------------------------------------------------------------------
# Serverless function: Lambda triggered by S3 uploads (not by HTTP)
# ---------------------------------------------------------------------------

data "archive_file" "process_upload" {
  type        = "zip"
  source_dir  = "${path.module}/../../app/lambda/process-upload"
  output_path = "${path.module}/.build/process-upload.zip"
}

resource "aws_iam_role" "lambda" {
  name = "${var.project}-lambda-${local.suffix}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_cloudwatch_log_group" "process_upload" {
  name              = "/aws/lambda/${var.project}-process-upload"
  retention_in_days = 7
}

resource "aws_iam_role_policy" "lambda" {
  name = "process-upload"
  role = aws_iam_role.lambda.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.process_upload.arn}:*"
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject"]
        Resource = "${aws_s3_bucket.uploads.arn}/uploads/*"
      },
      {
        Effect   = "Allow"
        Action   = ["dynamodb:UpdateItem"]
        Resource = aws_dynamodb_table.photos.arn
      }
    ]
  })
}

resource "aws_lambda_function" "process_upload" {
  function_name    = "${var.project}-process-upload"
  role             = aws_iam_role.lambda.arn
  handler          = "index.handler"
  runtime          = "nodejs22.x"
  filename         = data.archive_file.process_upload.output_path
  source_code_hash = data.archive_file.process_upload.output_base64sha256
  timeout          = 15
  memory_size      = 128

  environment {
    variables = {
      TABLE_NAME = aws_dynamodb_table.photos.name
    }
  }

  depends_on = [
    aws_cloudwatch_log_group.process_upload,
    aws_iam_role_policy.lambda,
  ]
}

resource "aws_lambda_permission" "allow_s3" {
  statement_id   = "AllowS3Invoke"
  action         = "lambda:InvokeFunction"
  function_name  = aws_lambda_function.process_upload.function_name
  principal      = "s3.amazonaws.com"
  source_arn     = aws_s3_bucket.uploads.arn
  source_account = data.aws_caller_identity.current.account_id
}

resource "aws_s3_bucket_notification" "uploads" {
  bucket = aws_s3_bucket.uploads.id

  lambda_function {
    lambda_function_arn = aws_lambda_function.process_upload.arn
    events              = ["s3:ObjectCreated:*"]
    filter_prefix       = "uploads/"
  }

  depends_on = [aws_lambda_permission.allow_s3]
}

# ---------------------------------------------------------------------------
# Programmatic identity for the Azure-hosted API (least privilege).
# Its access key is written to Azure Key Vault, never to code or settings.
# ---------------------------------------------------------------------------

resource "aws_iam_user" "api" {
  name = "${var.project}-api-${local.suffix}"
}

resource "aws_iam_user_policy" "api" {
  name = "photo-gallery-api"
  user = aws_iam_user.api.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["dynamodb:PutItem", "dynamodb:GetItem", "dynamodb:Query", "dynamodb:DeleteItem"]
        Resource = aws_dynamodb_table.photos.arn
      },
      {
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:GetObject", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.uploads.arn}/uploads/*"
      }
    ]
  })
}

resource "aws_iam_access_key" "api" {
  user = aws_iam_user.api.name
}

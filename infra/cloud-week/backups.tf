# Copies of the database dumps. Private, deleted after 14 days, and `terraform destroy`
# removes the bucket with whatever is still in it. S3 encrypts every object by default.
resource "aws_s3_bucket" "backups" {
  bucket_prefix = "shopops-cloud-week-"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "backups" {
  bucket = aws_s3_bucket.backups.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "backups" {
  bucket = aws_s3_bucket.backups.id

  rule {
    id     = "expire-copies"
    status = "Enabled"

    filter {
      prefix = "db-backups/"
    }

    expiration {
      days = 14
    }
  }
}

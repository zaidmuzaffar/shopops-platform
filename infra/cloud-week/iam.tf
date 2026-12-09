# The instance's role: Session Manager for the shell, its own backup copies and its three
# parameters. AWS's Session Manager policy also allows reading other parameters in the
# account, so none are kept there during the week.
resource "aws_iam_role" "instance" {
  name = "shopops-cloud-week-instance"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "session_manager" {
  role       = aws_iam_role.instance.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

locals {
  sealing_key_arns = [aws_ssm_parameter.sealing_crt.arn, aws_ssm_parameter.sealing_key.arn]
}

# Reading three parameters but writing only two takes separate statements.
resource "aws_iam_role_policy" "instance" {
  name = "backups-and-parameters"
  role = aws_iam_role.instance.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ListBackups"
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = aws_s3_bucket.backups.arn
      },
      {
        Sid      = "ReadWriteBackups"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject"]
        Resource = "${aws_s3_bucket.backups.arn}/db-backups/*"
      },
      {
        Sid      = "ReadParameters"
        Effect   = "Allow"
        Action   = "ssm:GetParameter"
        Resource = concat(local.sealing_key_arns, [aws_ssm_parameter.duckdns_token.arn])
      },
      {
        Sid      = "SaveSealingKey"
        Effect   = "Allow"
        Action   = "ssm:PutParameter"
        Resource = local.sealing_key_arns
      },
    ]
  })
}

resource "aws_iam_instance_profile" "instance" {
  name = "shopops-cloud-week-instance"
  role = aws_iam_role.instance.name
}

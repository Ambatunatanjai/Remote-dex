# Instance role: enough to (a) bootstrap via SSM + scripts bundle and
# (b) manage its own backups. Nothing else. In particular the guest holds NO
# EC2 provisioning rights, so it cannot replace itself or touch other hosts.

data "aws_iam_policy_document" "instance" {
  statement {
    sid = "BackupBucketAccess"

    actions = [
      "s3:ListBucket",
    ]
    resources = [aws_s3_bucket.backups.arn]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["backups/*", "scripts/*"]
    }
  }

  statement {
    sid = "BackupObjectAccess"

    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
    ]
    resources = [
      "${aws_s3_bucket.backups.arn}/backups/*",
      "${aws_s3_bucket.backups.arn}/scripts/*",
    ]
  }

  statement {
    sid = "ReadPennyParameters"

    actions = [
      "ssm:GetParameter",
      "ssm:GetParameters",
    ]
    resources = [
      "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter/penny-rdp/*",
    ]
  }
}

resource "aws_iam_role" "instance" {
  name               = "penny-rdp-instance"
  assume_role_policy = data.aws_iam_policy_document.instance_assume.json

  tags = {
    Name = "penny-rdp-instance"
  }
}

data "aws_iam_policy_document" "instance_assume" {
  statement {
    sid     = "EC2AssumeRole"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "instance" {
  name   = "penny-rdp-instance"
  role   = aws_iam_role.instance.id
  policy = data.aws_iam_policy_document.instance.json
}

# AWS Systems Manager managed instance (lets the workflow trigger an on-demand
# backup via SSM SendCommand instead of opening SSH/RDP administration paths).
resource "aws_iam_role_policy_attachment" "ssm_managed" {
  role       = aws_iam_role.instance.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "instance" {
  name = "penny-rdp-instance"
  role = aws_iam_role.instance.name
}

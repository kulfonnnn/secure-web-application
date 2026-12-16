# Dostęp GitHub Actions (cd.yml) do AWS bez stałych kluczy: logowanie przez OIDC
# oraz klucz publiczny Cosign, którym EC2 sprawdzają podpis obrazu.

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

# --- Kto może użyć roli: tylko to repozytorium i tylko branch main ---
data "aws_iam_policy_document" "github_cd_assume" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = [var.github_oidc_subject]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

# --- Co może rola: tylko wysłać obraz, jego podpis i numer wersji ---
# Bez dostępu do config/cosign.pub: inaczej przejęty pipeline mógłby podmienić klucz i ominąć weryfikację podpisu.
data "aws_iam_policy_document" "github_cd" {
  statement {
    sid     = "UploadRelease"
    actions = ["s3:PutObject"]
    resources = [
      "arn:aws:s3:::${local.names.deploy_bucket}/images/bsiaw-web-*",
      "arn:aws:s3:::${local.names.deploy_bucket}/config/release.txt",
    ]
  }
}

resource "aws_iam_role" "github_cd" {
  name               = "${var.project}-github-actions-cd"
  assume_role_policy = data.aws_iam_policy_document.github_cd_assume.json
}

resource "aws_iam_role_policy" "github_cd" {
  name   = "cd-s3-deploy"
  role   = aws_iam_role.github_cd.id
  policy = data.aws_iam_policy_document.github_cd.json
}

# --- Klucz publiczny do weryfikacji podpisu obrazu ---
resource "aws_s3_object" "cosign_pub" {
  bucket       = module.deploy.bucket_name
  key          = "config/cosign.pub"
  content_type = "text/plain"
  # Zamiana CRLF na LF: ta sama treść niezależnie od systemu, na którym działa Terraform
  content = replace(file("${path.module}/../deploy/cosign.pub"), "\r\n", "\n")
}

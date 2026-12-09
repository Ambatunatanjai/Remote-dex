# Partial S3 backend configuration.
# The workflow (.github/workflows/penny-rdp.yml) supplies the real values via
# -backend-config (bucket/key/region/encrypt) from repository variables, so no
# account-specific values are committed here. Example local init:
#
#   terraform init -backend-config="bucket=my-tfstate-bucket" \
#                  -backend-config="key=penny-rdp/terraform.tfstate" \
#                  -backend-config="region=us-east-1" \
#                  -backend-config="encrypt=true"
terraform {
  backend "s3" {}
}

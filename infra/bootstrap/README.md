# State bucket bootstrap

A tiny Terraform root that creates the S3 bucket the main stack stores its state in: versioning, AES256 encryption, public access block, TLS-only bucket policy, and a lifecycle rule that expires old state versions after 90 days.

```sh
cd infra/bootstrap
terraform init
terraform apply -var bucket_name=fargate-queue-tfstate-<ACCOUNT_ID> -var region=us-east-1
terraform output -raw backend_config   # the exact init command for infra/, per environment
```

This root keeps local state (`terraform.tfstate`, ignored by git). It manages one bucket, so losing the file is recoverable with `terraform import aws_s3_bucket.state <bucket>` and the rest. The application stack then locks state with the S3 native lockfile (`use_lockfile=true`, Terraform 1.10+), so no DynamoDB table is needed. Destroying the bucket requires emptying every object version first.

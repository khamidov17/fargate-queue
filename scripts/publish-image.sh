#!/usr/bin/env bash
set -euo pipefail
registry="$(aws sts get-caller-identity --query Account --output text).dkr.ecr.${AWS_REGION}.amazonaws.com"
repo="$registry/$ECR_REPOSITORY"
aws ecr get-login-password | docker login --username AWS --password-stdin "$registry"
# ECR repositories use immutable tags. Reuse the original digest on reruns.
if ! aws ecr describe-images --repository-name "$ECR_REPOSITORY" --image-ids "imageTag=$GITHUB_SHA" >/dev/null; then
  docker build --platform linux/amd64 --tag "$repo:$GITHUB_SHA" .
  docker push "$repo:$GITHUB_SHA"
fi
digest=$(aws ecr describe-images --repository-name "$ECR_REPOSITORY" --image-ids "imageTag=$GITHUB_SHA" --query 'imageDetails[0].imageDigest' --output text)
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]
echo "image=$repo@$digest" >> "$GITHUB_OUTPUT"

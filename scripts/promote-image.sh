#!/usr/bin/env bash
# Move the exact tested manifest and its layers between isolated AWS environments.
set -euo pipefail
mode=${1:?expected export or import}
bundle=${2:?expected artifact directory}
registry="$(aws sts get-caller-identity --query Account --output text).dkr.ecr.${AWS_REGION}.amazonaws.com"
repo="$registry/$ECR_REPOSITORY"
aws ecr get-login-password | skopeo login --username AWS --password-stdin "$registry"

case "$mode" in
  export)
    [[ "${IMAGE:?}" == "$repo@"* ]]
    digest=${IMAGE#*@}
    mkdir -p "$bundle"
    skopeo copy --all --preserve-digests "docker://$IMAGE" "dir:$bundle/image"
    printf '%s\n' "$digest" > "$bundle/digest"
    ;;
  import)
    read -r digest < "$bundle/digest"
    ;;
  *) exit 2 ;;
esac

[[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]]
manifest_hash=$(sha256sum "$bundle/image/manifest.json" | cut -d' ' -f1)
[[ "sha256:$manifest_hash" == "$digest" ]]
if [[ "$mode" == import ]]; then
  # An immutable SHA tag can already exist after a successful copy followed by a failed rollout.
  current=$(aws ecr batch-get-image --repository-name "$ECR_REPOSITORY" --image-ids "imageTag=$GITHUB_SHA" --query 'images[0].imageId.imageDigest' --output text)
  if [[ "$current" == None ]]; then
    skopeo copy --all --preserve-digests "dir:$bundle/image" "docker://$repo:$GITHUB_SHA"
  fi
  remote=$(aws ecr describe-images --repository-name "$ECR_REPOSITORY" --image-ids "imageTag=$GITHUB_SHA" --query 'imageDetails[0].imageDigest' --output text)
  [[ "$remote" == "$digest" ]]
  echo "image=$repo@$digest" >> "$GITHUB_OUTPUT"
fi

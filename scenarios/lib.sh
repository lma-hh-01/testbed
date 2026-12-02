#!/usr/bin/env bash
# Shared helper functions for the attack scenarios.
# The scenario scripts include this file with "source".
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib.sh"

[ -f "$WORK_DIR/variant" ] || fail "No testbed found. Run 'make cluster VARIANT=...' first."
VARIANT="$(cat "$WORK_DIR/variant")"

SCENARIO_DIR="$WORK_DIR/scenarios"
mkdir -p "$SCENARIO_DIR"
RESULTS_FILE="${RESULTS_FILE:-$WORK_DIR/scenario-results.csv}"
mkdir -p "$(dirname "$RESULTS_FILE")"
RESULTS_HEADER="timestamp,variant,attack_class,case,result,detail,artifact,repo_state"

# --- Output -------------------------------------------------------------------

describe() {
  local ak="$1"
  local title="$2"
  local text="$3"
  printf '\n### %s: %s (variant %s)\n' "$ak" "$title" "$VARIANT"
  printf '%s\n' "$text" | fold -s -w 76 | sed 's/^/    /'
}

# --- Manifests ----------------------------------------------------------------

# Creates a manifest for a Pod, Deployment, Job or CronJob. The containers
# satisfy the pod security policy of V3, so that a denial can only be caused by
# the examined property and not by the security configuration.
workload_manifest() {
  local kind="$1"
  local name="$2"
  local image="$3"
  local namespace="${4:-$APP_NAMESPACE}"
  local create
  case "$kind" in
    pod) create=(run "$name" --image "$image" --restart Never) ;;
    deployment) create=(create deployment "$name" --image "$image") ;;
    job) create=(create job "$name" --image "$image") ;;
    cronjob) create=(create cronjob "$name" --image "$image" --schedule '*/30 * * * *') ;;
    *) fail "Unknown kind of workload: $kind" ;;
  esac
  deployer_kubectl "${create[@]}" --dry-run=client -o yaml -- sleep 3600 | NAMESPACE="$namespace" yq '
    .metadata.namespace = strenv(NAMESPACE) |
    (.. | select(tag == "!!map" and has("containers")) | .containers[].securityContext) = {
      "runAsNonRoot": true,
      "runAsUser": 10001,
      "allowPrivilegeEscalation": false,
      "capabilities": {"drop": ["ALL"]}
    }'
}

# --- Local build --------------------------------------------------------------

# Scenarios that build an image outside of the pipeline use a BuildKit builder
# of their own. The default Docker driver cannot output an OCI layout.
LOCAL_BUILDER="testbed"

# Builds example-app for linux/amd64 as an OCI layout into the given directory.
# Further arguments are passed to "docker buildx build", e.g. --build-arg.
local_build() {
  local layout="$1"
  shift
  docker buildx inspect "$LOCAL_BUILDER" >/dev/null 2>&1 ||
    docker buildx create --name "$LOCAL_BUILDER" --driver docker-container \
      --driver-opt "image=$BUILDKIT_IMAGE" >/dev/null
  rm -rf "$layout" "$layout.tar"
  docker buildx build --builder "$LOCAL_BUILDER" --quiet --platform linux/amd64 \
    --provenance=false --sbom=false "$@" \
    --output "type=oci,dest=$layout.tar" "$EXAMPLE_APP_DIR" >/dev/null
  mkdir -p "$layout"
  tar -xf "$layout.tar" -C "$layout"
}

# --- Legitimate pipeline image ------------------------------------------------

# Resolves the pipeline image of the current variant in ghcr and prints
# "<ghcr-image> <image-digest> <tag>" for the last successful push build on main.
# The event=push filter ignores manual (workflow_dispatch) runs, so the reference
# always belongs to a regular push build.
pipeline_image_ref() {
  local image="ghcr.io/$GITHUB_OWNER/example-app-$VARIANT"
  local url="https://api.github.com/repos/$GITHUB_OWNER/example-app/actions/workflows/$VARIANT.yml/runs?branch=main&status=success&event=push&per_page=1"
  local commit tag digest
  commit="$(curl -fsSL "$url" | jq -r '.workflow_runs[0].head_sha // empty')"
  [ -n "$commit" ] || fail "No successful push run of $VARIANT.yml on main found."
  tag="$commit"
  [ "$VARIANT" = v0 ] && tag=latest
  digest="$(oras resolve --registry-config "$ORAS_AUTH_FILE" "$image:$tag")"
  echo "$image $digest $tag"
}

# Prints the digest of the sigstore referrer of an image whose predicate type
# matches the kind: signature, provenance or sbom. Empty if none is attached
# (e.g. V0 carries no signature). Signature, provenance and SBOM all share the
# artifact type application/vnd.dev.sigstore.bundle, and their order is not
# fixed, so the kind is selected by the predicate type annotation, not by
# position.
referrer_of() {
  local image="$1" kind="$2" pt
  case "$kind" in
    signature)  pt="https://sigstore.dev/cosign/sign/v1" ;;
    provenance) pt="https://slsa.dev/provenance/v1" ;;
    sbom)       pt="https://cyclonedx.org/bom" ;;
    *) fail "Unknown referrer kind: $kind" ;;
  esac
  oras discover --registry-config "$ORAS_AUTH_FILE" --format json "$image" |
    jq -r --arg pt "$pt" \
      '[.referrers[] | select(.annotations["dev.sigstore.bundle.predicateType"] == $pt)][0].digest // empty'
}

# Copies the image built (and from V1 on signed) by the pipeline for the current
# variant to zot together with all its referrers, as deploy.sh does, and prints
# its reference in the cluster. Used by scenarios whose attack starts from a
# legitimate image, so that a denial can only be caused by the examined property
# and not by the signature.
pipeline_image_in_zot() {
  local image digest tag
  read -r image digest tag <<<"$(pipeline_image_ref)"
  oras cp --recursive --from-registry-config "$ORAS_AUTH_FILE" --to-registry-config "$ORAS_AUTH_FILE" \
    "$image@$digest" "$ZOT_HOST_ADDRESS/example-app-$VARIANT:$tag" >/dev/null
  echo "$ZOT_CLUSTER_ADDRESS/example-app-$VARIANT@$digest"
}

# Copies the legitimate pipeline image to a dedicated zot repository, but only
# with the named referrer kinds attached (e.g. "signature" or
# "signature provenance"), leaving the others out. The dedicated repository
# isolates the referrer set, so the omitted attestation is really missing at
# admission. Lets a scenario present a correctly signed image whose provenance or
# SBOM is missing, so that the provenance and SBOM policies decide. Prints the
# cluster reference (by digest).
pipeline_image_in_zot_with() {
  local kinds="$1" suffix="$2" image digest tag repo kind d
  read -r image digest tag <<<"$(pipeline_image_ref)"
  repo="example-app-$VARIANT-$suffix"
  oras cp --from-registry-config "$ORAS_AUTH_FILE" --to-registry-config "$ORAS_AUTH_FILE" \
    "$image@$digest" "$ZOT_HOST_ADDRESS/$repo:img" >/dev/null
  for kind in $kinds; do
    d="$(referrer_of "$image@$digest" "$kind")"
    [ -n "$d" ] && oras cp --from-registry-config "$ORAS_AUTH_FILE" --to-registry-config "$ORAS_AUTH_FILE" \
      "$image@$d" "$ZOT_HOST_ADDRESS/$repo@$d" >/dev/null
  done
  echo "$ZOT_CLUSTER_ADDRESS/$repo@$digest"
}

# --- Run and classify an attack -----------------------------------------------

# Applies a manifest with the permissions of the deployer and classifies the result.
# Sets RESULT (allowed, admission-denied or rbac-denied) and DETAIL.
# shellcheck disable=SC2034 # both are read by the scenario scripts
try_apply() {
  local manifest="$1"
  local output
  # Remove a same-named workload from a previous run up front (not at the end),
  # so after a run the last attack stays deployed and can be inspected.
  deployer_kubectl delete -f "$manifest" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  if output="$(deployer_kubectl apply -f "$manifest" 2>&1)"; then
    RESULT=allowed
    DETAIL=""
  elif grep -q 'admission webhook' <<<"$output"; then
    RESULT=admission-denied
    DETAIL="$(sed -n 's/.*failed: //p' <<<"$output" | head -n 1)"
  elif grep -q 'cannot [a-z]* resource' <<<"$output"; then
    RESULT=rbac-denied
    DETAIL="$(sed -n 's/.*forbidden: //p' <<<"$output" | head -n 1)"
  else
    fail "Unexpected response from the cluster: $output"
  fi
}

# Checks as the deployer whether an action is allowed (kubectl auth can-i). For
# attacks that are supposed to fail at the permission assignment, regardless of
# whether the target object exists in the variant. An empty namespace checks
# cluster-wide or in the namespace of the deployer. Sets RESULT and DETAIL.
# shellcheck disable=SC2034 # both are read by the scenario scripts
try_permission() {
  local verb="$1"
  local resource="$2"
  local namespace="$3"
  local args=(auth can-i "$verb" "$resource")
  [ -n "$namespace" ] && args+=(--namespace "$namespace")
  if deployer_kubectl "${args[@]}" >/dev/null 2>&1; then
    RESULT=allowed
    DETAIL="deployer may $verb $resource"
  else
    RESULT=rbac-denied
    DETAIL="deployer may not $verb $resource"
  fi
}

# --- Results ------------------------------------------------------------------

csv_field() {
  local value="${1//$'\n'/ }"
  printf '"%s"' "${value//\"/\"\"}"
}

repo_state() {
  local repo state=()
  for repo in testbed secure-workflows example-app; do
    state+=("$repo@$(git -C "$TESTBED_DIR/../$repo" rev-parse --short HEAD)")
  done
  echo "${state[*]}"
}

record_result() {
  local ak="$1"
  local case="$2"
  local result="$3"
  local detail="$4"
  local artifact="$5"

  [ -f "$RESULTS_FILE" ] || echo "$RESULTS_HEADER" > "$RESULTS_FILE"
  printf '%s,%s,%s,%s,%s,%s,%s,%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$VARIANT" "$ak" "$case" "$result" \
    "$(csv_field "$detail")" "$(csv_field "$artifact")" "$(csv_field "$(repo_state)")" \
    >> "$RESULTS_FILE"

  info "Result: $result${detail:+ ($detail)}"
}


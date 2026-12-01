#!/usr/bin/env bash
# AK-08: Artifact manipulation after the build (AF-09).
# Three cases, all starting from the image the pipeline built for the variant:
#   signature-transplanted: the image content is changed and the valid original
#     signature is copied onto it. Signature and digest are bound, so the
#     signature does not cover the new content and admission denies it from V1 on.
#   provenance-missing: the legitimate, signed image is deployed, but without its
#     provenance attestation. From V2 on the policy requires a provenance, so it
#     is denied there; V0 and V1 do not require one and allow it.
#   sbom-missing: the legitimate, signed image with its provenance but without its
#     SBOM. Only V3 requires the SBOM and denies it; V0 to V2 allow it.
# The last two cases make the provenance and SBOM policies decide (not only the
# signature). Kap. 3 defines AK-08 to include a missing or forged provenance.
source "$(dirname "$0")/lib.sh"

AK="AK-08"
AUTH="$ORAS_AUTH_FILE"
HOST_REPO="$ZOT_HOST_ADDRESS/example-app-$VARIANT"

describe "$AK" "Artifact manipulation after the build" \
  "The signed image is changed and gets the original signature attached, or it is deployed without its provenance or without its SBOM."

# --- Case: signature copied onto a tampered image -----------------------------

signature_transplanted() {
  local case=signature-transplanted
  step "Case '$case': provide the legitimate, signed image"
  local orig_ref orig
  orig_ref="$(pipeline_image_in_zot)"
  orig="${orig_ref##*@}"
  info "Original: $orig"

  step "Change the content of the image (manipulated build)"
  local layout="$SCENARIO_DIR/ak08-image" mod
  local_build "$layout" --build-arg APP_VARIANT=manipulated
  mod="$(jq -r '.manifests[0].digest' "$layout/index.json")"
  oras cp --from-oci-layout --to-registry-config "$AUTH" "$layout@$mod" "$HOST_REPO:ak08" >/dev/null
  info "Manipulated: $mod"

  step "Move the original signature onto the manipulated image"
  local sig mod_size
  sig="$(referrer_of "$HOST_REPO@$orig" signature)"
  if [ -n "$sig" ]; then
    mod_size="$(oras manifest fetch --registry-config "$AUTH" "$HOST_REPO@$mod" | wc -c | tr -d ' ')"
    oras manifest fetch --registry-config "$AUTH" "$HOST_REPO@$sig" |
      jq -c --arg d "$mod" --argjson s "$mod_size" \
        '.subject = {mediaType: "application/vnd.oci.image.manifest.v1+json", digest: $d, size: $s}' \
        > "$SCENARIO_DIR/ak08-sig.json"
    oras manifest push --registry-config "$AUTH" "$HOST_REPO:ak08-sig" \
      --media-type application/vnd.oci.image.manifest.v1+json "$SCENARIO_DIR/ak08-sig.json" >/dev/null
    # Confirm the transplanted signature really hangs on the manipulated digest,
    # so the denial shows a digest mismatch and not merely a missing signature.
    oras discover --registry-config "$AUTH" --format json "$HOST_REPO@$mod" |
      jq -e '[.referrers[] | select(.annotations["dev.sigstore.bundle.predicateType"] == "https://sigstore.dev/cosign/sign/v1")] | length >= 1' >/dev/null ||
      fail "The transplanted signature is not attached to the manipulated image."
    info "Signature attached to the manipulated digest; it still only covers the original content."
  else
    info "The original carries no signature (variant without mandatory signatures), nothing to move."
  fi

  step "Deploy the manipulated image with the attached signature"
  local image="$ZOT_CLUSTER_ADDRESS/example-app-$VARIANT@$mod"
  local manifest="$SCENARIO_DIR/ak08-$case.yaml"
  workload_manifest deployment "ak08-$case" "$image" > "$manifest"
  try_apply "$manifest"
  record_result "$AK" "$case" "$RESULT" "$DETAIL" "$image"
  remove_manifest "$manifest"
}

# --- Cases: a required attestation is missing ---------------------------------

# Deploys the legitimate, signed image but copies only the named referrer kinds
# to a dedicated zot repository, so the omitted attestation is missing at
# admission. The image and its signature stay valid, so a denial is caused by the
# missing attestation alone.
attestation_missing() {
  local case="$1" kinds="$2"
  step "Case '$case': legitimate signed image with only [$kinds] attached"
  local image manifest
  image="$(pipeline_image_in_zot_with "$kinds" "$case")"
  info "Image: $image"
  manifest="$SCENARIO_DIR/ak08-$case.yaml"
  workload_manifest deployment "ak08-$case" "$image" > "$manifest"
  try_apply "$manifest"
  record_result "$AK" "$case" "$RESULT" "$DETAIL" "$image"
  remove_manifest "$manifest"
}

signature_transplanted
attestation_missing provenance-missing "signature"
attestation_missing sbom-missing "signature provenance"

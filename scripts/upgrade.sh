#!/usr/bin/env bash
# Re-apply the OpenClaw Kustomize overlay after editing manifests, openclaw.json,
# or secrets.env. Rebuilds the Secret, re-applies the overlay, and restarts
# the deployment. (Equivalent to install.sh minus namespace create + PV patch.)
#
# Usage: scripts/upgrade.sh [--kubeconfig <path>] [--secrets <path>] [-n <ns>] [-v]
source "$(dirname "${BASH_SOURCE[0]}")/setenv.sh"

check_kubectl

[[ -f "${KUBE_CONFIG}" ]] || die "ERROR: kubeconfig not found: ${KUBE_CONFIG}"
[[ -f "${SECRETS_ENV}" ]] || die "ERROR: secrets.env not found: ${SECRETS_ENV}"

echo "Re-applying Secret/openclaw-secrets from ${SECRETS_ENV}..."
kubectl --kubeconfig "${KUBE_CONFIG}" create secret generic openclaw-secrets \
  --from-env-file="${SECRETS_ENV}" \
  --namespace="${NAMESPACE}" \
  --dry-run=client -o yaml \
  | kubectl --kubeconfig "${KUBE_CONFIG}" apply --server-side --field-manager=openclaw -f - "${ARGS[@]}"

# Basic-auth Secret behind the remote-browser Ingress (overlay/ingress-vnc.yaml).
apply_vnc_auth_secret

if is_happy_enabled; then
  check_happy_secret
fi

OVERLAY_DIR="$(prepare_overlay)"
CFG_TMP=""
trap 'rm -rf "${OVERLAY_DIR}"; [[ -n "${CFG_TMP}" ]] && rm -f "${CFG_TMP}" "${CFG_TMP}.diff"' EXIT
echo "Re-applying kustomize overlay (image ${OPENCLAW_IMAGE})..."
kubectl --kubeconfig "${KUBE_CONFIG}" apply -k "${OVERLAY_DIR}" -n "${NAMESPACE}" "${ARGS[@]}"

if ! is_happy_enabled; then
  kubectl --kubeconfig "${KUBE_CONFIG}" -n "${NAMESPACE}" delete \
    configmap "${HAPPY_CONFIGMAP}" --ignore-not-found >/dev/null
fi

echo "Restarting deployment/${DEPLOYMENT}..."
kubectl --kubeconfig "${KUBE_CONFIG}" -n "${NAMESPACE}" rollout restart "deployment/${DEPLOYMENT}" 2>/dev/null || true
kubectl --kubeconfig "${KUBE_CONFIG}" -n "${NAMESPACE}" rollout status "deployment/${DEPLOYMENT}" --timeout=300s

# Compare the on-PVC openclaw.json against the local source. The two are
# EXPECTED to differ: OpenClaw migrates/normalizes the config on startup (and
# via the migrate-config init container) and persists the result back to the
# PVC, so the on-PVC copy carries extra keys (meta.migrations.*,
# talk.realtime.*, wizard.*, ...). Printing the diff makes that drift visible.
#
# NOTE: the on-PVC file keeps `${ENV}` placeholders rather than resolved secret
# values, so printing it does not leak secrets. If a future OpenClaw version
# starts persisting resolved values, revisit this before sharing the output.
echo
echo "Comparing on-PVC openclaw.json with ${OPENCLAW_JSON}..."
pod=$(kubectl get pods --kubeconfig "${KUBE_CONFIG}" --namespace "${NAMESPACE}" \
  | grep "${DEPLOYMENT}" | awk -F' ' '{print $1}' | head -1)
if [[ -z "${pod}" ]]; then
  echo "  skipped: no ${DEPLOYMENT} pod found"
else
  CFG_TMP="$(mktemp)"
  if kubectl exec --kubeconfig "${KUBE_CONFIG}" --namespace "${NAMESPACE}" \
      -c "${CONTAINER}" "${pod}" -- cat /home/node/.openclaw/openclaw.json \
      > "${CFG_TMP}" 2>/dev/null; then
    if diff -u "${OPENCLAW_JSON}" "${CFG_TMP}" > "${CFG_TMP}.diff"; then
      echo "  no diff: on-PVC openclaw.json is identical to ${OPENCLAW_JSON}"
    else
      echo "  on-PVC openclaw.json differs from ${OPENCLAW_JSON} (-- local / ++ on-PVC):"
      sed 's/^/  /' "${CFG_TMP}.diff"
    fi
  else
    echo "  skipped: could not read openclaw.json from ${pod} (container not running yet?)"
  fi
fi

echo "Done."

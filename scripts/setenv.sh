#!/usr/bin/env bash
# Shared environment for freechat-openclaw deployment scripts.
#
# Sources configs/k8s/deploy.env for non-secret parameters, then applies
# CLI flag overrides. Exposes the variables consumed by the other scripts:
#   NAMESPACE, KUBE_CONFIG, KUSTOMIZE_DIR, SECRETS_ENV,
#   DEPLOYMENT, CONTAINER, INGRESS_*, CERT_MANAGER_*, LETSENCRYPT_EMAIL, CLUSTER_ISSUER
#
# Flags (accepted by every script that sources this file):
#   --kubeconfig <path>   Override kubeconfig (default: configs/k8s/kube-private.conf)
#   --secrets <path>      Override secrets.env path
#   -n|--namespace <ns>   Override namespace
#   -p|--project <name>   Override Deployment name / pod grep target (default: openclaw)
#   --happy / --no-happy  Enable or disable optional Happy integration (overrides deploy.env)
#   -v|--verbose          set -ex
# Any other args are collected into ARGS[] and passed through to kubectl/helm.

PROJECT_PATH=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CONFIG_DIR="${PROJECT_PATH}/configs/k8s"

# Paths (deploy.env may override with repo-relative values; normalized below)
DEPLOY_ENV="${CONFIG_DIR}/deploy.env"
SECRETS_ENV="${CONFIG_DIR}/secrets.env"
KUSTOMIZE_DIR="${CONFIG_DIR}/overlay"
KUBE_CONFIG="${CONFIG_DIR}/kube-private.conf"

# Defaults (used if deploy.env is absent).
# NOTE: DEPLOYMENT and CONFIGMAP are the post-namePrefix resource names
# (overlay kustomization.yaml uses namePrefix: freechat-, so base `openclaw`
# -> `freechat-openclaw` and `openclaw-config` -> `freechat-openclaw-config`).
# If you change namePrefix, update these (or override via -p / deploy.env).
DEPLOYMENT="freechat-openclaw"
CONFIGMAP="freechat-openclaw-config"
CONTAINER="gateway"
OPENCLAW_NAMESPACE="fun-freechat"
INGRESS_CLASS="nginx"
INGRESS_HOST="openclaw.jiangsier.xyz"
TLS_SECRET="openclaw.jiangsier.xyz-tls"
CLUSTER_ISSUER="freechat-letsencrypt-http01"
CERT_MANAGER_NAMESPACE="cert-manager"
CERT_MANAGER_VERSION="v1.16.1"
LETSENCRYPT_EMAIL=""

# Optional Happy Agent integration (disabled by default for standalone OpenClaw).
# Set HAPPY_ENABLED=true in configs/k8s/deploy.env (or pass --happy) to inject
# happy-publish CLI, its workspace skill, and HAPPY_API_URL into the deployment.
HAPPY_ENABLED="false"
HAPPY_API_URL="http://freechat-happy:24780"
HAPPY_CONFIGMAP="freechat-happy-publish"
HAPPY_DIR="${CONFIG_DIR}/happy"

# Source non-secret params (exports via `set -a`).
if [[ -f "${DEPLOY_ENV}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${DEPLOY_ENV}"
  set +a
fi

NAMESPACE="${OPENCLAW_NAMESPACE}"

# Normalize repo-relative paths to absolute.
[[ "${KUBE_CONFIG}"   != /* ]] && KUBE_CONFIG="${PROJECT_PATH}/${KUBE_CONFIG}"
[[ "${KUSTOMIZE_DIR}" != /* ]] && KUSTOMIZE_DIR="${PROJECT_PATH}/${KUSTOMIZE_DIR}"
[[ "${SECRETS_ENV}"   != /* ]] && SECRETS_ENV="${PROJECT_PATH}/${SECRETS_ENV}"
[[ "${HAPPY_DIR}"     != /* ]] && HAPPY_DIR="${PROJECT_PATH}/${HAPPY_DIR}"

is_happy_enabled() {
  case "${HAPPY_ENABLED,,}" in
    true|1|yes|on) return 0 ;;
    *)             return 1 ;;
  esac
}

# Container images (repo:tag) from deploy.env. Defaults are fallbacks only; the
# manifests pin their own tags (gateway in configs/k8s/overlay/deployment-patch.yaml,
# chromium in configs/k8s/base/deployment.yaml). The scripts override them at
# apply/render time via the kustomize `images:` transformer (see prepare_overlay),
# which matches by image NAME wherever it is defined (base or overlay).
OPENCLAW_IMAGE="${OPENCLAW_IMAGE:-ghcr.io/openclaw/openclaw:2026.6.9}"
CHROMIUM_IMAGE="${CHROMIUM_IMAGE:-selenium/standalone-chrome:158.0}"
OPENCLAW_REPO="${OPENCLAW_IMAGE%:*}"
OPENCLAW_TAG="${OPENCLAW_IMAGE##*:}"
CHROMIUM_REPO="${CHROMIUM_IMAGE%:*}"
CHROMIUM_TAG="${CHROMIUM_IMAGE##*:}"

# OpenClaw runtime config is decoupled from the k8s ConfigMap: the real config
# is plain JSON at OPENCLAW_JSON (gitignored, alongside the other sensitive files
# in configs/k8s/). The TRACKED configs/k8s/overlay/openclaw-config-cm.yaml is a
# non-sensitive ConfigMap patch placeholder (`data.openclaw.json: "{}"`) -- visible
# to git. merge_openclaw_config (below) writes the real config into a TEMP patch
# that prepare_overlay's wrapper injects ON TOP of that placeholder, so the tracked
# file is never dirtied with real config at runtime (kustomize applies the overlay's
# patches first, then the wrapper's, so the real config wins).
OPENCLAW_JSON="${CONFIG_DIR}/openclaw.json"

# Per-agent workspace seeds: every ${CONFIG_DIR}/workspace-<agent-id>/ directory
# (gitignored -- it holds persona files like SOUL.md/USER.md/IDENTITY.md, which
# are private) is injected into the ConfigMap as keys named
# "<agent-id>.<filename>". init-config in base/deployment.yaml copies each into
# ~/.openclaw/workspace-<agent-id>/<filename>, so a fresh deployment reproduces
# a customized agent instead of letting OpenClaw seed its stock templates.
# Only *.md files are picked up, which is what lets init-config tell these keys
# apart from the default agent's own `AGENTS.md` and from `openclaw.json` (see
# the `/config/*.*.md` glob there).
WORKSPACE_SEED_GLOB="${CONFIG_DIR}/workspace-*"

# merge_openclaw_config <out>: render a temp ConfigMap strategic-merge patch at
# <out> carrying the private data: data.openclaw.json (the real config from
# OPENCLAW_JSON, as a `|-` block) plus one key per workspace seed file found
# under WORKSPACE_SEED_GLOB (as `|+` blocks, so they stay byte-exact). Content
# is indented 4 spaces -- matches the hand-edited format.
# prepare_overlay injects this temp patch via the wrapper kustomization so it
# overrides the tracked placeholder's `openclaw.json: "{}"` and adds the seed
# keys on top. Called from prepare_overlay so install/upgrade/render (and
# sync-base via render) all stay in sync. Dies loudly if openclaw.json is
# missing; having no seed dir is fine (seeding is optional), and the number of
# seeded files is reported on stderr when there is one.
merge_openclaw_config() {
  local out="$1"
  [[ -f "${OPENCLAW_JSON}" ]] || die "ERROR: openclaw.json missing: ${OPENCLAW_JSON}
  Put your real runtime config (plain JSON; \${ENV} substitution ok) there. It is gitignored."
  python3 - "${OPENCLAW_JSON}" "${WORKSPACE_SEED_GLOB}" "${out}" <<'PY'
import glob, os, sys
src, seed_glob, out = sys.argv[1:4]

def block(text, keep):
    # Indent content by 4 spaces like the hand-edited manifests. Blank lines
    # stay empty (no trailing whitespace).
    # keep=True (seed files) emits the text verbatim under `|+`, so the file
    # seeded into the workspace is byte-identical to the source; keep=False
    # (openclaw.json) strips trailing newlines under `|-`, as before.
    if not keep:
        text = text.rstrip("\n")
    lines = text.split("\n")
    if text.endswith("\n"):
        lines = lines[:-1]
    return "".join((("    " + l) if l.strip() else l) + "\n" for l in lines), \
        ("|+" if keep else "|-")

entries = [("openclaw.json", open(src).read(), False)]

seed_dirs = sorted(d for d in glob.glob(seed_glob) if os.path.isdir(d))
for d in seed_dirs:
    agent = os.path.basename(d)[len("workspace-"):]
    if not agent:
        continue
    for f in sorted(glob.glob(os.path.join(d, "*.md"))):
        entries.append(("{}.{}".format(agent, os.path.basename(f)),
                        open(f).read(), True))

doc = ["apiVersion: v1\n", "kind: ConfigMap\n", "metadata:\n",
       "  name: openclaw-config\n", "  labels:\n", "    app: openclaw\n",
       "data:\n"]
for key, text, keep in entries:
    body, style = block(text, keep)
    doc.append("  {}: {}\n".format(key, style))
    doc.append(body)
open(out, "w").write("".join(doc))

seeded = len(entries) - 1
if seeded:
    # stderr: prepare_overlay's stdout is captured by callers as the temp dir.
    print("  workspace seeds: {} file(s) from {}".format(
        seeded, ", ".join(os.path.basename(d) for d in seed_dirs)),
        file=sys.stderr)
PY
}

# prepare_overlay: emit a temp kustomization.yaml that references the real
# overlay dir (so its relative ../base and patch paths still resolve) and adds
# an `images:` transformer with the tags from deploy.env. Prints the temp dir
# path on stdout. The caller MUST `rm -rf` it (typically via `trap ... EXIT`).
# This keeps version bumps in deploy.env without editing tracked manifests.
prepare_overlay() {
  local tmp rel happy_rel happy_resources happy_patches
  tmp="$(mktemp -d)"
  # Render the real openclaw.json into a temp ConfigMap patch in the temp dir.
  # The wrapper kustomization below injects it on top of the tracked placeholder
  # patch (overlay/openclaw-config-cm.yaml, `openclaw.json: "{}"`): kustomize
  # builds the overlay's patches first, then the wrapper's, so the real config
  # overrides the placeholder. The tracked file is never written at runtime.
  merge_openclaw_config "${tmp}/openclaw-config-cm.yaml"
  # kustomize forbids absolute paths in resources: -- use a relative path from
  # the temp kustomization to the real overlay dir. The overlay's own ../base
  # and patch paths still resolve correctly (kustomize resolves them relative
  # to the overlay, not the wrapper).
  rel="$(realpath --relative-to="${tmp}" "${KUSTOMIZE_DIR}")"

  happy_resources=""
  happy_patches=""
  if is_happy_enabled; then
    happy_rel="$(realpath --relative-to="${tmp}" "${HAPPY_DIR}")"
    cat > "${tmp}/happy-deployment-patch.yaml" <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${DEPLOYMENT}
spec:
  template:
    spec:
      containers:
        - name: ${CONTAINER}
          env:
            - name: HAPPY_API_URL
              value: "${HAPPY_API_URL}"
      volumes:
        - name: happy-publish-config
          configMap:
            name: ${HAPPY_CONFIGMAP}
EOF
    cp "${HAPPY_DIR}/init-patch.yaml" "${tmp}/happy-init-patch.yaml"
    happy_resources="  - ${happy_rel}"
    happy_patches="$(cat <<EOF
  - path: happy-deployment-patch.yaml
  - path: happy-init-patch.yaml
    target:
      kind: Deployment
      name: ${DEPLOYMENT}
EOF
)"
    echo "  happy integration: enabled (HAPPY_API_URL=${HAPPY_API_URL})" >&2
  fi

  cat > "${tmp}/kustomization.yaml" <<EOF
# Auto-generated by scripts/setenv.sh (prepare_overlay). Do not edit.
# Wraps the real overlay (brings its tracked patches, incl. the
# openclaw-config-cm.yaml PLACEHOLDER) + a real openclaw.json patch that
# OVERRIDES the placeholder's data.openclaw.json + an images: transformer
# whose tags come from configs/k8s/deploy.env (OPENCLAW_IMAGE / CHROMIUM_IMAGE).
# When HAPPY_ENABLED=true, also attaches configs/k8s/happy/* resources/patches.
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ${rel}
${happy_resources}
patches:
  - path: openclaw-config-cm.yaml
${happy_patches}
images:
  - name: ghcr.io/openclaw/openclaw
    newName: ${OPENCLAW_REPO}
    newTag: "${OPENCLAW_TAG}"
  - name: selenium/standalone-chrome
    newName: ${CHROMIUM_REPO}
    newTag: "${CHROMIUM_TAG}"
EOF
  printf '%s\n' "${tmp}"
}

ARGS=()
while [[ $# -gt 0 ]]; do
  case $1 in
    --kubeconfig) KUBE_CONFIG="$2"; shift 2 ;;
    --secrets)    SECRETS_ENV="$2"; shift 2 ;;
    -n|--namespace) NAMESPACE="$2"; shift 2 ;;
    -p|--project)   DEPLOYMENT="$2"; shift 2 ;;
    --happy)        HAPPY_ENABLED="true"; shift ;;
    --no-happy)     HAPPY_ENABLED="false"; shift ;;
    -v|--verbose)   set -ex ;;
    *) ARGS+=("$1"); shift ;;
  esac
done

die() { echo "$*" >&2; echo >&2; exit 1; }

check_kubectl() { command -v kubectl &>/dev/null || die "ERROR: kubectl not found in PATH."; }
check_helm()    { command -v helm    &>/dev/null || die "ERROR: helm not found in PATH."; }
check_docker()  { command -v docker  &>/dev/null || die "ERROR: docker not found in PATH."; }

# check_happy_secret: non-fatal warning when HAPPY_ENABLED=true but
# HAPPY_API_TOKEN is missing from secrets.env.
check_happy_secret() {
  local tok
  tok="$(grep -m1 '^HAPPY_API_TOKEN=' "${SECRETS_ENV}" 2>/dev/null | cut -d= -f2-)"
  if [[ -z "${tok}" ]]; then
    echo "WARNING: HAPPY_ENABLED=true, but HAPPY_API_TOKEN is not set in ${SECRETS_ENV}." >&2
    echo "         happy-publish will fail to authenticate until HAPPY_API_TOKEN is added." >&2
  fi
}

# apply_vnc_auth_secret: build Secret/openclaw-vnc-auth holding an htpasswd
# blob under the key "auth" (the format ingress-nginx's basic auth expects).
# Credentials come from VNC_AUTH_USER / VNC_AUTH_PASSWORD in secrets.env, so the
# hash never enters git. Skipped with a warning if they are unset, so the main
# deployment still applies when remote-browser access is not configured.
# The name is deliberately unprefixed: it is created here rather than through
# Kustomize, and overlay/ingress-vnc.yaml references it by literal name in an
# annotation (annotations are not rewritten by namePrefix).
apply_vnc_auth_secret() {
  local user pass hash tmp
  user="$(grep -m1 '^VNC_AUTH_USER=' "${SECRETS_ENV}" 2>/dev/null | cut -d= -f2-)"
  pass="$(grep -m1 '^VNC_AUTH_PASSWORD=' "${SECRETS_ENV}" 2>/dev/null | cut -d= -f2-)"
  if [[ -z "${user}" || -z "${pass}" ]]; then
    echo "WARNING: VNC_AUTH_USER/VNC_AUTH_PASSWORD not set in ${SECRETS_ENV}." >&2
    echo "         Skipping Secret/openclaw-vnc-auth; the remote browser will 503 until they are added." >&2
    return 0
  fi
  hash="$(openssl passwd -apr1 "${pass}")" || die "ERROR: openssl passwd failed."
  tmp="$(mktemp)"
  printf '%s:%s\n' "${user}" "${hash}" > "${tmp}"
  kubectl --kubeconfig "${KUBE_CONFIG}" create secret generic openclaw-vnc-auth \
    --from-file=auth="${tmp}" \
    --namespace="${NAMESPACE}" \
    --dry-run=client -o yaml \
    | kubectl --kubeconfig "${KUBE_CONFIG}" apply --server-side --field-manager=openclaw -f - "${ARGS[@]}"
  rm -f "${tmp}"
}

# Scripts for OpenClaw (Kustomize deployment)

Deployment wrapper for [OpenClaw](https://github.com/openclaw/openclaw) on Kubernetes, using the
official [Kustomize manifests](https://docs.openclaw.ai/install/kubernetes) (the deprecated
`serhanekicii/openclaw-helm` chart is no longer used).

## Layout

```
configs/k8s/
├── base/                       # vendored official manifests (tracked; local: pvc.yaml excluded,
│                               #         + chromium native sidecar in deployment.yaml)
├── overlay/                    # private overlay (tracked)
│   ├── kustomization.yaml
│   ├── ingress.yaml            # public /voice ingress + TLS
│   ├── deployment-patch.yaml   # image, voice port, envFrom, claimName, init
│   ├── service-patch.yaml      # voice:3334 port
│   ├── pvc.yaml                # standalone PVC `freechat-openclaw` (applied by install.sh if missing)
│   └── openclaw-config-cm.yaml # TRACKED ConfigMap patch placeholder (`openclaw.json: "{}"`; non-sensitive)
├── happy/                      # OPTIONAL Happy Agent integration (disabled by default; enable via HAPPY_ENABLED=true)
│   ├── kustomization.yaml
│   ├── happy-publish-cm.yaml   # `happy-publish` CLI + workspace Skill
│   └── init-patch.yaml         # inserts `init-happy-publish` after `init-config`
├── openclaw.json               # REAL runtime config, plain JSON (gitignored)
├── workspace-<agent-id>/       # per-agent workspace seeds, e.g. persona files (gitignored)
├── deploy.env                  # non-secret params + image tags (gitignored)
├── secrets.env                 # KEY=value secrets (gitignored)
└── kube-private.conf           # kubeconfig (gitignored)
scripts/                        # install/upgrade/render/uninstall/restart + pod helpers + sync-base
```

The base deployment locally carries a **Chrome native sidecar** for browser automation, declared as
`initContainers` + `restartPolicy: Always` so it starts before the gateway, auto-restarts on crash,
and terminates last (K8s native sidecar pattern, GA in 1.33; sidecars support all three probes). It
runs **headed** Google Chrome stable on a virtual display: the image
(`selenium/standalone-chrome`, real Google Chrome + Xvfb) is launched with its entrypoint replaced by
a bare `google-chrome` under `Xvfb`, exposing CDP on `127.0.0.1:9222`. OpenClaw attaches to that
endpoint (`browser.profiles.default.cdpUrl` with `attachOnly: true`), so the sidecar -- not
`browser.headless` -- decides headed vs headless. The Chrome profile persists on the data PVC
(`--user-data-dir=/home/node/.openclaw/chromium-profile` = subPath `chromium-profile/` of
`freechat-openclaw`, pre-created by `init-config` as uid 1000; the mount uses `subPath` so chrome
stays confined to its own profile dir), so site logins survive pod restarts. `$HOME` is pointed at an
ephemeral `/tmp` dir instead: Chrome only writes regenerable caches there (~3MB of fontconfig/mesa
data), and it *must* be writable because a read-only `$HOME` makes crashpad die at startup with
`chrome_crashpad_handler: --database is required`. Browser caches also stay on the ephemeral `/tmp`
emptyDir (`--disk-cache-dir`). Four details worth knowing when editing this container:
`--disable-dev-shm-usage` is required (a container's `/dev/shm` is only 64MB, otherwise tabs crash
with "Aw, Snap"); `--no-sandbox` is **required** here, because Chrome's sandbox cannot work under this
securityContext -- `allowPrivilegeEscalation: false` sets `PR_SET_NO_NEW_PRIVS` (blocking the setuid
helper) and `seccompProfile: RuntimeDefault` blocks the unprivileged user-namespace fallback, so
Chrome dies with "Zygote process exited prematurely"; the "unsupported command-line flag" infobar it
causes is cosmetic, and enabling the sandbox for real would need a custom seccomp profile; the Xvfb
screen size is both the noVNC desktop and the viewport OpenClaw automates against, so changing it
changes page screenshots; and the probes are `exec`+`wget` against `127.0.0.1` rather than `httpGet`,
because Chrome binds CDP to loopback only while a kubelet httpGet probe targets the pod IP -- an
httpGet probe here fails 18 times and the sidecar is killed after 90s even though Chrome is healthy.
The startup script also removes `/tmp/.X99-lock` before starting Xvfb: `/tmp` is an emptyDir that
outlives container restarts, so a stale lock from the previous run would otherwise abort Xvfb with
"Server is already active for display 99".
Three init containers run before it:
`fix-filesystem-permissions` (root) creates the on-PVC directory layout and chowns everything to
1000:1000; `init-config` (uid 1000) seeds `openclaw.json`/`AGENTS.md` from the ConfigMap; then
`migrate-config` runs `openclaw doctor --fix` so OpenClaw's config migrations are applied and
persisted *before* the gateway starts. Without it the migrations would run during gateway startup
and trip the config-guard ("resolved config values changed during startup"), crash-looping the
gateway. `doctor --fix` loads the whole plugin registry, so that container needs a 2Gi memory
limit -- it is OOMKilled at 1Gi. The
overlay adds (on top of the official base): the
voice port 3334 + `/voice` ingress, `envFrom` the `openclaw-secrets` Secret, and reuses the existing
data PVC `freechat-openclaw` (claimName patched in `deployment-patch.yaml`). The privileged
`init-permissions` container was dropped in favor of `fsGroup: 1000` per official hardening. Gateway
and chrome image tags come from `deploy.env` (`OPENCLAW_IMAGE` / `CHROMIUM_IMAGE`) via a Kustomize
`images:` transformer, so version bumps don't touch tracked manifests.

**Accepted risk** (decision, not an oversight): without the sandbox, a malicious page that exploits a
Chrome renderer bug can read the browser profile (cookies, saved passwords, session tokens) and reach
the pod's loopback services -- notably the gateway control API on :18789 and CDP on :9222, both
verified reachable from this container. This is accepted because the sidecar mounts only
`chromium-profile` and not the rest of `~/.openclaw`, runs as uid 1000 with no capabilities, a
read-only root FS and an active seccomp filter, and would still need a second bug to escape the
container. Revisit it if the browser starts browsing untrusted sites regularly; enabling the sandbox
needs either `allowPrivilegeEscalation: true` on this container or a custom seccomp profile allowing
unprivileged user namespaces.

### Data preservation

The Deployment mounts the existing PVC **`freechat-openclaw`** (the legacy Helm release's data PVC,
which carries `helm.sh/resource-policy: keep` and survives `helm uninstall`). `scripts/install.sh`
creates that PVC only if it is missing (from `configs/k8s/overlay/pvc.yaml`); on a migrated install
the existing PVC — with all `~/.openclaw` data — is reused untouched. The `init-config` container
overwrites `openclaw.json` from the ConfigMap each start (matching the legacy `CONFIG_MODE=overwrite`);
runtime state (paired devices, sessions) lives in SQLite on the PVC and is never touched.

`AGENTS.md` is the opposite: `init-config` seeds it **only when the file is missing**, and OpenClaw
never refreshes a workspace `AGENTS.md` it considers customized -- which is anything that is neither
the current stock template nor a retired stock hash (`isGeneratedTemplateContent`). So editing
`data.AGENTS.md` in `configs/k8s/base/configmap.yaml` affects fresh workspaces only; an existing
`~/.openclaw/workspace/AGENTS.md` on the PVC keeps its old text until you replace it by hand.

### Custom agent personas (`workspace-<agent-id>/`)

A customized agent's persona lives in its workspace as `SOUL.md`, `USER.md`, `IDENTITY.md` and
`AGENTS.md`. None of that is in the ConfigMap by default, so a **fresh deployment would lose it**:
OpenClaw seeds a new workspace with its own stock templates, and the agent would come back as a
generic assistant with none of its persona. To make a persona reproducible, keep its files in a
gitignored directory named after the agent:

```
configs/k8s/workspace-english-teacher/{AGENTS.md,SOUL.md,USER.md,IDENTITY.md}
```

`merge_openclaw_config` injects every `*.md` under `configs/k8s/workspace-<agent-id>/` into the
ConfigMap as keys named `<agent-id>.<filename>`, and the `init-config` container copies each one into
`~/.openclaw/workspace-<agent-id>/`. The convention assumes the agent's workspace is
`~/.openclaw/workspace-<agent-id>`, which is how the `english-teacher` agent is configured.

- **Private by design**: these files hold persona and personal details, so they are gitignored and
  travel with `openclaw.json`/`secrets.env`/`deploy.env` when you deploy elsewhere. The tracked
  `overlay/openclaw-config-cm.yaml` placeholder stays clean.
- **Only when missing**: like the default `AGENTS.md`, a seed is never copied over an existing file,
  so edits made on the PVC always win. Drop the file on the PVC (or restore it from the seed dir) to
  re-seed.
- **Byte-exact**: the content is injected with the `|+` block style, so the seeded file is identical
  to the source (verified by md5 against the live workspace).
- To capture a persona from a running deployment, copy the files out of the pod, e.g.
  `kubectl exec <pod> -c gateway -- cat /home/node/.openclaw/workspace-english-teacher/SOUL.md`.

## Setup

1. Place the kubeconfig at `configs/k8s/kube-private.conf`.
2. Fill `configs/k8s/deploy.env` (namespace, ingress host, cert-manager version, **Let's Encrypt email**).
3. Fill `configs/k8s/secrets.env` with `KEY=value` lines for every runtime env var
   (`OPENCLAW_GATEWAY_TOKEN`, provider API keys, Telegram/Twilio tokens, phone numbers, etc.).
   These are loaded into `Secret/openclaw-secrets` and consumed via `envFrom`.
   The remote-browser feature adds three keys (see "Remote browser access" below):

   | Key | Consumed by | Layer |
   | --- | --- | --- |
   | `VNC_PASSWORD` | `x11vnc` in the chromium sidecar | VNC server auth |
   | `VNC_AUTH_USER` | `apply_vnc_auth_secret` (setenv.sh) | ingress basic auth |
   | `VNC_AUTH_PASSWORD` | `apply_vnc_auth_secret` (setenv.sh) | ingress basic auth |
   | `HAPPY_API_TOKEN` | `happy-publish` CLI (optional, for Happy Artifact delivery) | Bearer auth to `freechat-happy:24780` |

4. Put the real `openclaw.json` at `configs/k8s/openclaw.json` (plain JSON; `${ENV}`
   substitution from the Secret is supported). The tracked
   `configs/k8s/overlay/openclaw-config-cm.yaml` is a non-sensitive placeholder
   (`openclaw.json: "{}"`); the scripts inject the real config as a temp patch on top
   of it at install/upgrade/render time (see `merge_openclaw_config` in
   `scripts/setenv.sh`), so the placeholder stays clean and visible to git. Edit
   `openclaw.json`, never the placeholder content (keep it `"{}"`).

   **Do not nest placeholders in `secrets.env`.** `envFrom: secretRef` does no shell
   expansion, so `PHONE=+${_PHONE}` becomes the *literal* string `+${_PHONE}` — and
   that is what OpenClaw then substitutes into the config. Values that must match a
   format fail validation: `voice-call`'s `allowFrom` requires E.164
   (`^\+[1-9]\d{1,14}$`), and an unresolved placeholder there makes `doctor --fix` exit
   non-zero, which fails the `migrate-config` init container and leaves the pod stuck in
   `Init` with no application logs to explain why. Write the whole value out instead
   (`PHONE=+15551234567`). Note this surfaced only when a stricter OpenClaw version
   arrived — the broken value had been sitting in the config unnoticed until then.

All of these are gitignored — they never leave your machine.

## Cluster prerequisites (optional, for the public /voice ingress)

```bash
scripts/install-in.sh   # ingress-nginx (namespace ingress-default)
scripts/install-cm.sh   # cert-manager + Let's Encrypt ClusterIssuer (needs LETSENCRYPT_EMAIL)
```

## Lifecycle

```bash
scripts/install.sh     # apply Secret + overlay, rollout
scripts/upgrade.sh     # re-apply after editing manifests/secrets, rollout
scripts/render.sh      # kubectl kustomize (print manifests, no apply)
scripts/restart.sh     # rollout restart
scripts/uninstall.sh   # delete workloads + Secret; keeps PVC + namespace
```

Pod helpers (target the `gateway` container, port 18789):

```bash
scripts/pod-logs.sh      # tail gateway logs
scripts/pod-shell.sh     # interactive bash in gateway
scripts/pod-connect.sh   # background port-forward 18789 (auto-reconnect)
scripts/pod-cp.sh <a> <b>          # upload file into gateway
scripts/pod-cp.sh -d <a> <b>       # download file from gateway
```

Common flags for all scripts: `--kubeconfig <path>`, `-n|--namespace <ns>`, `-p|--project <name>`
(Deployment name, default `openclaw`), `--happy` / `--no-happy` (override `HAPPY_ENABLED`), `-v|--verbose`.

## Remote browser access (noVNC)

The chromium sidecar can be viewed and driven from a browser: `x11vnc` mirrors the
Xvfb display, and noVNC (bundled with the image) serves a browser-based VNC client over
a WebSocket. Visit `https://openclaw-browser.jiangsier.xyz` -- you get the same desktop
OpenClaw drives, with working mouse and keyboard.

Access is layered, and each layer is independent:

| Layer | Where | Backed by |
| --- | --- | --- |
| TLS | `overlay/ingress-vnc.yaml`, `ingress-vnc-ws.yaml` | cert-manager, Let's Encrypt |
| HTTP basic auth | `ingress-vnc.yaml` (pages only) | `Secret/openclaw-vnc-auth`, built by `apply_vnc_auth_secret` from `VNC_AUTH_USER` / `VNC_AUTH_PASSWORD` |
| VNC password | `x11vnc` in the sidecar | `VNC_PASSWORD` |

`x11vnc` binds loopback only, so the raw VNC port is never reachable -- only the noVNC
WebSocket on :6080 is, and only through the Ingress.

**The `/websockify` path deliberately has no basic auth** (`ingress-vnc-ws.yaml`).
Browsers do not send HTTP Basic auth credentials on a WebSocket handshake -- the
WebSocket API cannot set custom headers, and Chrome/Firefox do not reuse the auth
cache for the upgrade request. With auth on that path the browser gets
`GET /websockify 401`: `vnc.html` loads, but the client can never connect and never
reaches the VNC password prompt. The session is still protected by TLS plus the
x11vnc password, which is requested by the RFB handshake itself. Annotations are
per-Ingress, which is why this needs a second Ingress rather than a second path --
ingress-nginx applies them per Ingress, and doing so does not weaken the auth on the
pages (verified: `/websockify` returns 101, `/vnc.html` still returns 401).

**Classic VNC auth only uses the first 8 characters of `VNC_PASSWORD`** (DES
challenge-response). Pasting the whole value works, but only those 8 are significant
-- make them strong.

Operational notes:

- The VNC Ingress is deliberately **separate** from `ingress.yaml`. The basic-auth
  annotation applies to every path in its Ingress, so merging them would also protect
  `/voice` -- and the Twilio webhook cannot present credentials.
- `ingress-vnc.yaml` hardcodes the host. Changing it means editing that file *and* the
  DNS record, the same way `INGRESS_HOST` works for the main Ingress.
- Do not add `nginx.ingress.kubernetes.io/configuration-snippet` for WebSocket support:
  ingress-nginx has handled the `Upgrade`/`Connection` headers automatically since
  v0.24, and this cluster's admission webhook rejects snippets anyway.
- This grants full control of a browser that is logged into your accounts. Consider
  adding `nginx.ingress.kubernetes.io/whitelist-source-range` if you have a fixed IP.
- To rotate credentials: change the values in `secrets.env` and re-run
  `scripts/upgrade.sh` (it rebuilds both `Secret/openclaw-secrets` and
  `Secret/openclaw-vnc-auth`). `VNC_PASSWORD` only takes effect once the pod restarts.

## Notes for operators

- **Optional Happy Agent integration (`HAPPY_ENABLED`, disabled by default)**: OpenClaw runs
  completely standalone without any Happy resources, env vars, or skills unless explicitly enabled.
  When connecting to an in-cluster `freechat-happy` node, OpenClaw's ACP bridge only forwards
  text/thinking chunks and rejects per-session MCP servers, so `message(action="send", media=...)`
  cannot deliver attachments back to Happy clients. To enable Artifact file delivery:
  1. Set `HAPPY_ENABLED=true` (and optionally override `HAPPY_API_URL=http://freechat-happy:24780`)
     in `configs/k8s/deploy.env` (or pass `--happy` on the command line).
  2. Set `HAPPY_API_TOKEN` in `configs/k8s/secrets.env` to match your `freechat-happy` token.
  3. Run `scripts/install.sh` or `scripts/upgrade.sh` — `configs/k8s/happy/` is attached automatically,
     seeding `/home/node/.openclaw/workspace/bin/happy-publish` (in `$PATH`) and
     `workspace/skills/happy-publish/SKILL.md` so OpenClaw publishes files as clickable
     `[<title>](happy://artifacts/<id>)` cards. Setting `HAPPY_ENABLED=false` and re-running
     `scripts/upgrade.sh` removes `ConfigMap/freechat-happy-publish` and reverts to standalone mode.
- The gateway Control UI (18789) is **not** exposed publicly; use `scripts/pod-connect.sh` or
  `kubectl port-forward svc/freechat-openclaw 18789:18789`. Only `https://<INGRESS_HOST>/voice/webhook`
  is public (for the voice-call plugin).
- To upgrade OpenClaw or the chromium sidecar, edit `OPENCLAW_IMAGE` / `CHROMIUM_IMAGE`
  in `configs/k8s/deploy.env`. The scripts feed the tag into a Kustomize `images:`
  transformer at apply/render time, so tracked manifests are never modified for bumps.
- To change the public host/TLS, edit both `configs/k8s/overlay/ingress.yaml` and `INGRESS_HOST`
  in `deploy.env`.

## Migrating from the legacy Helm deployment

If you previously deployed with the deprecated chart, uninstall the legacy releases first:

```bash
helm --kubeconfig configs/k8s/kube-private.conf uninstall freechat-openclaw -n fun-freechat
helm --kubeconfig configs/k8s/kube-private.conf uninstall freechat-openclaw-in -n ingress-default
# keep cert-manager if already present; otherwise scripts/install-cm.sh
```

`helm uninstall` deletes the legacy Deployment/Service/Ingress/ConfigMap but **keeps the
`freechat-openclaw` PVC** (it carries `helm.sh/resource-policy: keep`), so your `~/.openclaw`
data survives. `scripts/install.sh` then reuses that PVC and recreates the workloads with the
same legacy names (via the `namePrefix: freechat-` in the overlay).

> **Must uninstall first.** The new Deployment uses the selector `app: openclaw` (official base),
> while the legacy used `app.kubernetes.io/name: freechat-openclaw`. Deployment selectors are
> immutable, so applying over the legacy Deployment in place would fail. Uninstalling first
> (above) deletes the legacy Deployment so the new one is created fresh.

The legacy `values-private.yaml` has been split into `deploy.env` + `secrets.env` +
`openclaw.json` (the real runtime config, injected as a temp patch on top of
the tracked `overlay/openclaw-config-cm.yaml` placeholder at apply time) — the retired `configs/helm/`
directory and Helm-render scratch files have been removed.

### Naming differences from the legacy (no functional impact)

- Service port 18789 is named `gateway` (official base) vs legacy `http` — referenced only by
  number, never by name.
- The main container is named `gateway` (official base) vs legacy `main` — the `pod-*` scripts
  target `gateway` (set `CONTAINER` in `deploy.env` to override).
- The `init-skills` container is not included; ClawHub skills already installed on the PVC
  persist. Re-add an init-skills step if you need to install/upgrade skills at startup.

## Syncing the base from upstream

The manifests under `configs/k8s/base/` are vendored from the official
`openclaw` repo (`scripts/k8s/manifests/`). They do **not** auto-update — run
this to inherit upstream Kubernetes improvements (new probes, securityContext
tightening, new resources like NetworkPolicy/PDB, etc.):

```bash
scripts/sync-base.sh                     # from the sibling ../openclaw checkout
scripts/sync-base.sh --source <path>/scripts/k8s/manifests   # explicit path
```

It copies the upstream manifests into `configs/k8s/base/`, re-applies the automated local
customization (excluding `pvc.yaml` so the existing data PVC is reused), and runs `render.sh` to
validate. Two files carry **manual** customizations — syncing overwrites them, so re-apply them by
hand before committing (the script warns): in `base/deployment.yaml`, the chromium native sidecar
block (marked `# LOCAL CUSTOMIZATION`) and the per-agent workspace seeding loop in `init-config`; and
in `base/configmap.yaml`, the merged `data.AGENTS.md`. New resources upstream adds are preserved; if
an upstream rename breaks an overlay patch, `render.sh` fails loudly and you
edit `configs/k8s/overlay/*-patch.yaml` to match. Review with
`git diff configs/k8s/base` and commit.

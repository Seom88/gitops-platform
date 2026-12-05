# Dev Container security considerations

These are review notes, not approved changes. The current setup is intentionally useful for local development; this document records security tradeoffs and possible mitigations for later review.

## Clipboard and the host Wayland socket

The devcontainer bind-mounts the host Wayland socket so the coding agent can use `wl-copy`. A Wayland socket is a connection to the compositor, not a clipboard-only capability. A process in the container may be able to access more desktop functionality than clipboard operations. Marking a socket mount read-only does not restrict protocol requests over the socket.

**Historical note:** an earlier revision of this document evaluated whether the OpenCode workflow could copy via OSC 52 without mounting the host socket, and whether OpenCode's `wl-paste` image reads needed separate consideration. OpenCode is no longer part of the image. The replacement coding agent (omp, oh-my-pi) supports the clipboard natively in-process via `wl-clipboard`/`xclip` (both installed in the image), so no agent-specific clipboard env or bridge is needed. The socket exposure tradeoff below still applies to any process in the container.

**Tradeoff:** removing the socket reduces host desktop exposure, but may break clipboard integration. A bridge adds a component to maintain and must be reviewed for its own access controls.

## Environment variables and `.env`

The repository `.env` is used by host-side commands as well as being passed to the devcontainer with `--env-file`. Passing it as an env file makes its variables available to processes inside the container; mounting `/dev/null` over `/workspace/.env` does not undo variables already injected into the process environment.

**Possible direction:** separate host-only values from values the container genuinely needs, and pass only the latter into the container. Preserve the host workflows that require Git, kubeconfig, or other local commands; do not simply remove `.env` support.

**Applied (2026-12-04):** `--env-file` no longer receives the repo `.env`. `container-env.sh` (host-side, `initializeCommand`) generates `.devcontainer/local-config/container-env` (gitignored) with only `GIT_USER_NAME`/`GIT_USER_EMAIL`, and that generated file is the single `.env`-derived bridge the container receives; provider credentials live in omp's volume config or wizard sign-in. The `/dev/null` masks on `/workspace/.env` and `/workspace/kubeconfig` remain as a file-level backstop.

**omp permission layer (2026-12-04):** container-side, omp's own approval system is enforced through the committed project layer `.omp/config.yml` (above the wizard-default global config on the `gitops-omp` volume): `approvalMode: write`, restricted folders `~/.ssh` / `~/.kubeconfigs` / cloud credential dirs, `eval: deny`, deny bash patterns, and a judge-gated interceptor over sensitive read targets. This gates omp tool calls only — `git`/`kubectl` subprocesses still use the mounted key and staged kubeconfigs; the file-level masks and non-mounts above remain the OS-level backstop.

## SSH credentials

The private SSH key is bind-mounted read-only. Read-only prevents modification through that mount, but processes in the container can still read the key contents.

**Possible direction:** use the host SSH agent instead of mounting the private key. This avoids exposing the key file, but the container can still request signatures while it has access to the agent socket. Treat agent access as sensitive and limit its scope accordingly.

## Kubernetes credentials

Broad access to a development cluster is an intentional workflow requirement. The important boundary is preventing production credentials, especially admin credentials, from being selected or copied into the development credential staging area.

**Possible direction:** strengthen the production-credential detection so it does not rely only on source file paths, and keep production and development staging clearly separated. Review the service-account token handling separately, including whether it is exposed in process arguments during kubeconfig generation.

## Deferred review

- Confirm the actual host compositor, terminal, and agent clipboard behavior before changing the Wayland integration.
- Validate every proposed mitigation against the existing host-side and container-side workflows.
- No runtime rebuild or credential-flow test has been performed for these notes.

# Docker Image Update Checker

## Project Architecture & Technical Specification

- Project type: Lightweight Docker image update monitoring tool
- Implementation: Bash
- Target platform: Raspberry Pi 4B
- Operating system: Raspberry Pi OS
- Container runtime: Docker Engine / Docker Compose
- Execution: systemd service and timer
- Primary purpose: Detect newer images for currently running containers and notify the administrator
- Scope: Monitoring and notification only — no automated updates
- Document revision: 2.5 (systemd integration and installation lifecycle implemented; see Appendix A)

---

### 1. Project Overview

The goal is to develop a lightweight, self-contained Bash script that periodically checks whether newer Docker images are available for currently running containers.

The script should identify available updates by comparing the locally running image against the corresponding image currently published in its registry.

If updates are available, the administrator should receive a consolidated notification.

The checker must work independently of Docker Compose project configuration and should automatically discover running containers.

#### 1.1 Fundamental principle: monitoring only

The checker must never:
- Pull Docker images.
- Update Docker images.
- Stop or restart containers.
- Create or remove containers.
- Modify Docker networks or volumes.
- Modify Docker Compose configurations.
- Execute upgrade scripts or aliases.
- Perform any other Docker resource modifications.

Its only responsibilities are:
1. Discover running containers.
2. Inspect their local image information.
3. Query the corresponding registries.
4. Compare image versions.
5. Generate a report.
6. Send notifications.

All actual updates remain a deliberate manual operation performed by the administrator.

#### 1.2 Design goals

- Lightweight and suitable for a Raspberry Pi 4B.
- Bash-based, without requiring Python or another runtime.
- Minimal external dependencies.
- Support for different container registries.
- Support for authenticated and anonymous registries.
- Correct handling of multi-platform images.
- Secure credential handling.
- Reliable error handling.
- Consolidated notifications.
- Easy configuration and maintenance.
- No dependency on external monitoring services.

---

### 2. Target Environment

#### 2.1 Hardware and operating system

| Component               | Configuration        |
|-------------------------|----------------------|
| Hardware                | Raspberry Pi 4B      |
| Operating system        | Raspberry Pi OS      |
| Container runtime       | Docker               |
| Container orchestration | Docker Compose       |
| Linux user              | `coder`              |
| Docker base directory   | `/home/coder/Docker` |

#### 2.2 Current Docker Compose projects

The following Compose projects are currently deployed.

**Pi-hole**
```plain
/home/coder/Docker/Pi-hole/
├── docker-compose.yml
├── etc-pihole/
│   ├── adlists.list
│   ├── cli_pw
│   ├── config_backups/
│   ├── dhcp.leases
│   ├── dnsmasq.conf
│   ├── gravity_backups/
│   ├── gravity.db
│   ├── gravity_old.db
│   ├── hosts/
│   ├── listsCache/
│   ├── logrotate
│   ├── migration_backup/
│   ├── pihole-FTL.db
│   ├── pihole-FTL.db-shm
│   ├── pihole-FTL.db-wal
│   ├── pihole-tmp.db
│   ├── pihole.toml
│   ├── pihole.toml.lock
│   ├── tls_ca.crt
│   ├── tls.crt
│   ├── tls.pem
│   └── versions
└── upgrade-container
```

**Fail2Ban-UI**
```plain
/home/coder/Docker/fail2ban-ui/
├── config/
│   ├── fail2ban-ui.db
│   ├── fail2ban-ui.db-shm
│   └── fail2ban-ui.db-wal
├── docker-compose.yml
└── upgrade-container
```

The checker must not access or modify the application data directories. In particular, the SQLite databases, configuration files, certificates, and other persistent application data must remain untouched.

The directory structures above are environmental context, not hardcoded dependencies. The checker must discover containers dynamically.

---

### 3. Dependencies

#### 3.1 Runtime dependencies

The implementation should use the following tools:

| Dependency              | Purpose                                                                                                                   |
|-------------------------|---------------------------------------------------------------------------------------------------------------------------|
| Bash                    | Main application logic                                                                                                    |
| Docker CLI              | Container and local image inspection                                                                                      |
| curl                    | Registry API requests and notifications                                                                                   |
| jq                      | JSON parsing and processing                                                                                               |
| flock                   | Prevent overlapping executions                                                                                            |
| sha256sum               | Compute a manifest digest when a registry omits `Docker-Content-Digest` (supplied by `coreutils`)                         |
| mktemp, stat, rm, mkdir | Temporary files, permission checks, and cleanup (supplied by `coreutils`)                                                 |
| sleep, base64, timeout  | Retry backoff, encoding of helper-supplied credentials, and a time limit for credential helpers (supplied by `coreutils`) |

`flock` is normally supplied by the `util-linux` package.

No Python runtime, additional Docker containers, third-party monitoring services, or large external frameworks should be required.

#### 3.2 Dependency philosophy

The project should remain self-contained.

All application logic should reside in one Bash script, with configuration stored separately.

Testing tools may be additional development dependencies but must not be required on the production Raspberry Pi.

---

### 4. Container Discovery

#### 4.1 Dynamic discovery

The checker must automatically discover all currently running Docker containers.

Use read-only Docker CLI commands:
```bash
docker ps
docker inspect
docker image inspect
docker info
```
`docker info` is used only to detect the Docker image store type (see Section 6.1).

Discovery uses `docker ps --quiet --no-trunc`, `docker inspect --type container -- <id>`, and `docker image inspect -- <image id>`. Each inspection is a separate call, so one failing container cannot affect the others. The JSON output is parsed with `jq`, using one narrow filter per field (no complex programs), and image inspection results are cached per image ID.

Do **not** hardcode container names, image names, Compose projects, or directories.

Only currently running containers are in scope. Stopped containers should be ignored.

#### 4.2 Required container information

For every discovered container, retrieve:
- Container ID.
- Container name.
- Configured image reference.
- Actual local image ID: the image the container was created from, as reported by `docker inspect` (`.Image`). It must never be resolved from the tag, because the tag may have been moved by a later `docker pull` or `docker compose pull` without the container being recreated.
- Local image `RepoDigests`, obtained by inspecting that image ID.
- Local image operating system.
- Local image architecture.
- Local image variant, if available.
- Docker Compose project name, if available.
- Docker Compose service name, if available.
- Docker Compose working directory, if available.
- Docker Compose configuration file information, if available.

#### 4.3 Docker Compose metadata

Compose metadata should be obtained through Docker labels.

**Relevant labels:**
```plain
com.docker.compose.project
com.docker.compose.service
com.docker.compose.project.working_dir
com.docker.compose.project.config_files
```

This information is useful for notifications, allowing the administrator to identify the affected project and navigate to its directory.

The checker does not need to execute Docker Compose commands or parse Compose YAML files.

Observed on the target (Compose v5.8.0):
- The Compose project name need not match the directory name: project `pi-hole` lives in `/home/coder/Docker/Pi-hole`. Reports must show the label values and never derive the project from the directory.
- `com.docker.compose.project.config_files` may contain more than one file (comma-separated) when a project uses several Compose files. It is stored and reported verbatim.
- The label `com.docker.compose.image` is also collected, for the reason given in Section 6.5.

#### 4.4 Multiple containers using the same image

Multiple containers may use the same image reference.

The checker should deduplicate registry requests by normalized image reference. The deduplicated unit is the registry fetch, not the comparison.

For example, if three running containers use: 
```plain
nginx:latest
```
the registry should only be queried once.

The fetched remote data should then be reused for all three containers.

The comparison itself is still performed per container, using that container's own local image ID, `RepoDigests`, and platform. Two containers may use the same image reference but hold different local images (for example after a re-pull) or different platforms, and must be evaluated independently.

#### 4.5 Exclusions
Optional exclusions should be configurable.

Possible exclusion criteria:
- Container name.
- Image reference.

Excluded containers should receive the `SKIPPED` status.

Implemented rules:
- `EXCLUDED_CONTAINERS` matches the container name exactly, without the leading `/` that Docker adds.
- `EXCLUDED_IMAGES` matches on the **normalized** image reference (Section 5.2). Both the configured entries and each container's image reference are reduced to the canonical form `registry/repository[:tag][@digest]` before comparison. So `nginx` excludes a container configured with `docker.io/library/nginx:latest` or `index.docker.io/nginx`, but not one using `nginx:1.27`, and `GHCR.IO/user/app:2.0` matches `ghcr.io/user/app:2.0`. An entry without a tag means `:latest`; excluding all tags of a repository is not supported.
- Invalid `EXCLUDED_IMAGES` entries, and entries that are image IDs, are configuration errors (exit code `2`), so a typo can never silently exclude nothing.
- Both lists are whitespace-separated and are never glob-expanded; `*` is an ordinary character.
- Excluded containers are inspected (so the report can name them) but their images are not inspected and no registry is contacted. The skip reason names the configuration key.

---

### 5. Registry Support and Image Reference Normalization

#### 5.1 Supported registries

The checker should support:
- Docker Hub.
- Generic Docker Registry HTTP API v2 registries.
- OCI-compatible registries where their API behavior is compatible.

Examples include:
```plain
docker.io
ghcr.io
lscr.io
registry.example.com
```

#### 5.2 Image reference normalization

Docker image references must be normalized before registry requests are performed.

Examples:

| Original reference                  | Registry   | Repository           | Tag    |
|-------------------------------------|------------|----------------------|--------|
| pihole/pihole:latest                | Docker Hub | pihole/pihole        | latest |
| nginx:1.27                          | Docker Hub | library/nginx        | 1.27   |
| ghcr.io/user/app:2.0                | GHCR       | user/app             | 2.0    |
| lscr.io/linuxserver/fail2ban:latest | LSCR       | linuxserver/fail2ban | latest |
| registry.example.com/app:v1         | Custom     | app                  | v1     |

Important normalization rules:
- References without an explicit registry hostname default to Docker Hub.
- Single-component Docker Hub repositories use the library/ namespace.
- References without a tag default to latest, unless they are digest-pinned.
- Registry hostnames may include ports.
- The colon separating a tag must not be confused with a registry port.
- Digest-pinned references must be handled separately.
- `docker.io`, `index.docker.io`, and `registry-1.docker.io` all denote Docker Hub. Registry API requests for Docker Hub use `registry-1.docker.io`.
- The first path component is a registry hostname only if it contains a `.` or a `:`, or is exactly `localhost`. Otherwise, it is part of the repository path on Docker Hub.
- References of the form `name:tag@sha256:...` contain a digest and are treated as digest-pinned.
- Malformed references result in `CHECK_FAILED` with a clear error, never in a guessed normalization.

Implemented details (Stage 3):
- The canonical form is `registry/repository[:tag][@digest]`, with Docker Hub always written as `docker.io` (for example `docker.io/library/nginx:latest`). The registry host is lowercased.
- The reference is split in this order: digest (`@`), then tag (only a colon in the last path component), then registry host, then repository. At most one `@` is allowed.
- A registry port must be 1 to 65535 and at most 5 digits (the length is checked before any arithmetic, because bash arithmetic wraps on huge numbers); leading zeros are removed, so `localhost:00080` and `localhost:80` are identical. IPv6 hosts in brackets (`[::1]:5000`) are supported.
- Repository path components consist of lowercase letters and digits, separated by single `.`, `_`, `__`, or runs of `-`. Uppercase characters make the reference malformed. Tags are at most 128 characters (`[A-Za-z0-9_][A-Za-z0-9_.-]*`). Digests must be `algorithm:hex` with at least 32 hex digits.
- A bare image ID is `sha256:` plus 12 to 64 hex digits, or 12 to 64 hex digits alone (Docker records the string the user typed). A repository name consisting solely of 12 or more hex digits is therefore ambiguous and is treated as an image ID.
- The result carries a kind (`tag`, `digest`, or `id`), the registry, the API host (`registry-1.docker.io` for Docker Hub), the repository, the tag, the digest, and the canonical text. A reference with both a tag and a digest keeps both and is treated as digest-pinned.

#### 5.3 Digest-pinned images

Example:
```plain
nginx@sha256:abcdef...
```

Digest-pinned references are immutable.

The recommended initial behavior is to mark these as: `SKIPPED`,  with an explanation that the image is pinned to a digest and is not being tracked through a mutable tag.

A separate tag-tracking policy could be introduced later if needed.

The same `SKIPPED` treatment applies to a container whose configured image reference is a bare image ID (for example `sha256:...`), because there is no repository or tag to query.

#### 5.4 Local-only images

An image with no `RepoDigests` (locally built, loaded from a tar archive, or otherwise lacking a registry pull record) cannot be compared with a registry.

Such containers are marked `SKIPPED`, with the reason stated in the report (for example: "no registry digest recorded; image appears to be locally built or loaded"). They are never reported as `UP_TO_DATE`.

Implemented in Stage 3, in this order for each container: normalization (malformed: `CHECK_FAILED`), exclusions, digest-pinned and image-ID skips (neither triggers an image inspection), image inspection, and finally the local-only skip described above. The skip reasons are: "image is pinned to a digest and is not tracked through a mutable tag", "container was created from an image ID; there is no repository or tag to check", and "no registry digest recorded; image appears to be locally built or loaded".

---

### 6. Image Comparison Logic

This is one of the most important technical aspects of the project.

A naive comparison of local and remote manifest digests would produce incorrect results for multi-platform images. In addition, the meaning of the local image ID depends on which Docker image store the Engine uses, so no single fixed comparison is correct on every installation.

#### 6.1 The important distinction

The local image ID is not the same kind of digest on every Docker installation:

| Image store                                                                                            | The local image ID is generally...                                     |
|--------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------|
| Classic graph-driver store (for example overlay2)                                                      | The digest of the image configuration JSON                             |
| contained image store (the default for fresh installs of recent Docker Engine releases, 29 and later) | The digest of the image's manifest or index (the top-level descriptor) |

Consequences:
- Comparing the local image ID directly with a registry manifest or index digest is incorrect on the classic store.
- Comparing the local image ID with a remote config digest is incorrect on the containerd store, and would report every image as `UPDATE_AVAILABLE`.
- The local image's `RepoDigests` field records the registry digest(s) the image was pulled by. It is meaningful on both stores and is the basis of the first comparison layer below.

The checker must therefore detect the image store type at startup (read-only, through `docker info`, for example by the presence of the `io.containerd.snapshotter.v1` driver status), log it at INFO level, and select the comparison path accordingly. The target Raspberry Pi (Docker Engine 29.10.0) has been verified to use the containerd image store (see Section 18.7); its field semantics are still to be confirmed against the real images before Stage 5.

#### 6.2 Correct comparison procedure (layered)

Registry fetches are performed once per unique normalized image reference and cached for the duration of the run (Section 4.4). The comparison is then performed per container, using that container's own local image ID, `RepoDigests`, and platform.

**Step 1 — Remote top-level digest (once per unique reference)**
1. Send a `HEAD` request for the manifest of the configured tag, with `Accept` headers for:
   - Docker schema 2 manifests.
   - Docker manifest lists.
   - OCI image manifests.
   - OCI image indexes.
2. Record the `Docker-Content-Digest` response header as the remote top-level digest.
3. If the registry omits that header, fall back to a `GET` and compute the SHA-256 of the raw response bytes (never of re-serialized JSON).

**Step 2 — Fast comparison (per container, independent of the image store)**
4. If the remote top-level digest equals a digest in the local image's `RepoDigests` for the same repository: `UP_TO_DATE`. No further registry requests are needed.

**Step 3 — Detailed comparison (only when Step 2 did not match)**
5. Retrieve the top-level manifest with `GET` and determine whether it is a single-platform manifest or a multi-platform index / manifest list.
6. If it is an index or manifest list, select the descriptor matching the actual local image platform (Section 6.3). Zero matches or more than one match: `CHECK_FAILED`.
7. Retrieve the selected platform-specific manifest and extract its `config.digest`.
8. Classic image store: compare the config digest with the local image ID. Equal: `UP_TO_DATE` (the tag or index changed, but the image for this platform did not). Different: `UPDATE_AVAILABLE`.
9. containerd image store: the local image ID is the top-level digest and says nothing about the platform image, so it cannot be compared with the config digest. For a container created by Docker Compose, the label `com.docker.compose.image` holds the digest of the platform manifest (verified, Section 6.5). If that label is a valid digest and equals the remote platform manifest digest (or, for robustness, the remote config digest): `UP_TO_DATE` (the index changed, but the image for this platform did not). If the label is a valid digest and equals neither: `UPDATE_AVAILABLE`, determined precisely. If there is no usable label: `UPDATE_AVAILABLE` at top-level granularity (the tag points to a different index; the platform image may be unchanged).
10. If the image store type could not be determined: only a matching label can prove `UP_TO_DATE`; otherwise `CHECK_FAILED`.

Images without `RepoDigests` are handled by Section 5.4 (`SKIPPED`).

#### 6.3 Platform selection

Use the actual local image platform as the primary reference. Obtain it by inspecting the container's image ID, not the tag.

Relevant information:
```plain
OS
Architecture
Variant
```

For example:
```plain
linux / arm64
linux / arm / v7
linux / amd64
```

Do not rely exclusively on `uname -m`.

A Raspberry Pi running a 64-bit operating system may still run an ARMv7 container.

The actual image platform is therefore more reliable than the host architecture.

Matching rules:
- Compare OS, architecture, and variant after normalizing both the local platform and each remote descriptor platform in the same way as container platform matching conventionally does: for `arm64`, variant `v8` is equivalent to no variant; for `arm`, an absent variant is treated as `v7`. The exact normalization table must be implemented in one function and covered by unit tests.
- The local image's `Variant` field may be absent entirely: on the target, `pihole/pihole` has no `Variant` key (Go-template access failed with "map has no entry for key"), while `swissmakers/fail2ban-ui` reports `v8`. The field must be read with an empty default (for example `jq '.Variant // ""'`). The Go template `{{index . "Variant"}}` is not suitable: for an absent key it prints the literal text `<no value>`, which must never be mistaken for a variant and never treated as required.
- Ignore descriptors that are not runnable images: platform `unknown/unknown`, or descriptors annotated as attestation manifests (`vnd.docker.reference.type: attestation-manifest`). Buildx provenance and SBOM attestations would otherwise cause false "ambiguous" results.
- After normalization and filtering, exactly one descriptor must match. Zero matches is `CHECK_FAILED` (no matching platform). More than one is `CHECK_FAILED` (ambiguous platform selection).

#### 6.4 Result determination

| Comparison                                                                                                            | Result                                           |
|-----------------------------------------------------------------------------------------------------------------------|--------------------------------------------------|
| Remote top-level digest is in the local `RepoDigests`                                                                 | UP_TO_DATE                                       |
| Top-level digests differ; classic store; remote platform config digest equals local image ID                          | UP_TO_DATE                                       |
| Top-level digests differ; classic store; remote platform config digest differs from local image ID                    | UPDATE_AVAILABLE                                 |
| Top-level digests differ; containerd store; Compose label equals the remote platform manifest digest or config digest | UP_TO_DATE                                       |
| Top-level digests differ; containerd store; Compose label is a valid digest and equals neither                        | UPDATE_AVAILABLE (precise)                       |
| Top-level digests differ; containerd store; no usable Compose label                                                   | UPDATE_AVAILABLE (coarse, top-level granularity) |
| Top-level digests differ; image store unknown; Compose label equals the remote platform manifest or config digest     | UP_TO_DATE                                       |
| Top-level digests differ; image store unknown; any other case                                                         | CHECK_FAILED                                     |
| No matching platform descriptor                                                                                       | CHECK_FAILED                                     |
| Ambiguous platform selection                                                                                          | CHECK_FAILED                                     |
| Registry request fails (including HTTP 404 for a pulled image)                                                        | CHECK_FAILED                                     |
| Digest-pinned image or bare image ID reference                                                                        | SKIPPED                                          |
| No `RepoDigests` (local-only image)                                                                                   | SKIPPED                                          |
| Excluded by configuration                                                                                             | SKIPPED                                          |

The checker must never guess when it cannot reliably determine the correct platform manifest.

#### 6.5 Important limitations

A changed image configuration digest indicates a different image configuration, but does not guarantee compatibility with the existing Compose configuration.

Likewise, a changed manifest or index digest does not necessarily mean that the actual platform-specific image configuration changed.

On the classic image store, the comparison is specifically intended to identify whether the image configuration used by the running container differs from the configuration currently published for the same tag and platform.

On the containerd image store, the comparison has top-level granularity: an index that was republished for other reasons (for example a different platform was rebuilt, or attestations were added) can be reported as `UPDATE_AVAILABLE` even though the image for the local platform is unchanged. This limitation must be stated in the report text for such results. A possible later refinement is to fetch the previously pulled manifest by its local digest and compare platform config digests, accepting that the registry may no longer serve old digests.

**Verified on the target (2026-11-22).** For the Pi-hole container, `com.docker.compose.image` is `sha256:13089e5c…`. The registry's index for `pihole/pihole:latest` lists exactly that digest as its `linux/arm64` image manifest (its config digest is `sha256:64c81b3c…`, which is different). So on the containerd store the label holds the **platform manifest digest** of the image the container was created from, while `.Image` holds the top-level (index) digest. A manifest digest is a content hash of the per-platform image, so equality with the registry's platform manifest digest proves the container runs exactly the published image. The label is therefore used to confirm that an image is unchanged when only the index changed; it can never by itself cause an update to be reported, because Layer 1 runs first. If the label is absent (containers not managed by Compose) or differs, the result falls back to the coarse top-level comparison or the precise `UPDATE_AVAILABLE` as described in Section 6.2. The label is compared with the config digest as well, to remain correct if another Compose version stores that instead. Whether the label holds the manifest digest for images that are not multi-platform is not yet verified (open item in Section 18.7).

#### 6.6 Registry request economy

The `HEAD`-first design (Step 1) means that in the common case (nothing changed) only one lightweight request per unique image reference is needed. This also limits exposure to registry rate limits such as Docker Hub's pull limits. `HEAD` requests are reportedly not counted against those limits, but the implementation must not depend on that behavior and must handle HTTP 429 as described in Section 12.3.



#### 6.7 Implementation notes (Stage 5)

**Image store.** `docker info --format '{{json .DriverStatus}}'` is read once per run. A result containing `io.containerd.snapshotter.v1` means the containerd image store, a result starting with `[[` means a classic graph-driver store, anything else (or a failing command, which is only a warning) means `unknown`. The result is logged at INFO level.

**Platform normalization** (one function, used for the local and the remote platform): lower case; `x86_64` to `amd64`, `aarch64` to `arm64`, `i386` to `386`; `armhf` means `arm/v7`, `armel` means `arm/v6`; a numeric variant `7` means `v7`; `arm64` with `v8` and `amd64` with `v1` have no variant; `arm` without a variant means `v7`.

**Resolution.** Step 1 (one `HEAD` per unique normalized reference) gives the top-level digest. It falls back to `GET` when the registry answers `405` or `501`, or omits a usable `Docker-Content-Digest`; then the digest is the SHA-256 of the raw body bytes. Step 3 is performed only when asked for (Stage 6, on a mismatch): `GET` of the tag's manifest; if it is an image index, the entry for the container's platform is selected, and the platform manifest is fetched by digest and its `config.digest` read. A single-platform manifest is its own platform manifest (its platform is not verified, because that would need the config blob).
- The kind is decided by structure (`manifests` array versus `config.digest`), not by the declared media type, because some registries omit it. OCI image indexes and Docker manifest lists are handled identically.
- Selection ignores entries whose platform is `unknown/unknown` and entries annotated `vnd.docker.reference.type: attestation-manifest`. Exactly one distinct digest must match; none is `CHECK_FAILED` ("the registry has no image for platform ..."), several different ones are `CHECK_FAILED` ("ambiguous platform selection"); identical duplicates are accepted.
- Integrity: a manifest fetched by digest must hash to that digest, and a `Docker-Content-Digest` header must match the body (for `sha256`). A mismatch is `CHECK_FAILED`.
- Limits against broken or hostile registries: a manifest must not be empty or larger than 4 MiB, and an index must not have more than 256 entries.
- All results, including failures, are cached per normalized reference (and per reference and platform), so containers sharing an image cost one set of requests. If the tag moves between the `HEAD` and the `GET`, the newer digest is used.
- In the main flow, only Step 1 runs (for every container still `PENDING`); a failure marks only that container `CHECK_FAILED`. The comparison itself is Stage 6.


#### 6.8 Implementation notes (Stage 6)

`compare_container` implements Section 6.2 exactly as described above and records, for each container, the status, a basis (`digest`, `platform`, `config`, or `index`), the local and remote digests that were compared, and a reason text for reports. Only containers that are still `PENDING` after Step 1 are compared; skipped and failed ones are untouched.
- `RepoDigests` entries are matched by repository: each entry's name is normalized (Section 5.2) and must have the container's registry and repository; an entry recorded for another repository is ignored.
- Layer 1 needs one `HEAD` request per image. Step 3 (two `GET` requests: the manifest of the tag and the platform manifest) is made only for images whose top-level digest differs, and its results are shared by containers with the same image and platform.
- Updates being available is not a failure: the run still exits with code `0`. A container that could not be compared makes the run exit with code `1`.
- The log shows one INFO line per update (image, reason, shortened local and registry digests), one DEBUG line per up-to-date container, and the summary `Containers: N discovered, U up to date, A updates available, S skipped, F failed`.

---

### 7. Registry Authentication

#### 7.1 Authentication requirements

The checker must support:
- Anonymous registry access.
- Basic authentication where supported.
- Bearer-token authentication.
- Docker Hub authentication.
- Private registries.

The implementation should follow the standard Registry HTTP API v2 authentication challenge mechanism.

#### 7.2 Docker authentication configuration

Recommended primary authentication source:
```plain
/home/coder/.docker/config.json
```

Use the existing Docker authentication configuration and credential helpers where possible.

This avoids maintaining duplicate registry credentials.

Docker configuration may contain:
- Base64-encoded authentication information.
- A global credential store.
- Registry-specific credential helpers.

Important: Base64 encoding is not encryption.

On a headless Raspberry Pi OS system a credential helper is usually not installed, so `config.json` typically contains base64-encoded `auth` entries. The file must therefore be protected (mode `0600`, owned by `coder`).

Docker Hub credentials are stored under the key `https://index.docker.io/v1/`, not under `registry-1.docker.io` or `docker.io`. The credential lookup must map Docker Hub references to that key. Credential-helper programs (`docker-credential-*`) receive the server URL on standard input, never as a command-line argument.

#### 7.3 Bearer-token authentication

When a registry responds with an authentication challenge:
1. Parse the `WWW-Authenticate` header.
2. Extract the authentication realm.
3. Extract the service, if provided.
4. Extract the required repository scope.
5. Request a bearer token.
6. Retry the registry request with the token.

Tokens should be cached during a single execution where useful.

A registry may redirect requests to another host (for example a front end in front of another registry or a CDN), so the authentication challenge may be issued by the final host. (Observed: a HEAD request for a manifest on `lscr.io` is not redirected.) Redirects must be followed with a bounded redirect count, and credentials must never be forwarded to a different host than the one they were configured for.

#### 7.4 Security requirements
- Never log passwords.
- Never log bearer tokens.
- Never expose any secret in process command-line arguments or request URLs passed on the command line. This covers registry credentials, bearer tokens, SMTP passwords, and the Telegram bot token. Secrets are supplied to `curl` only through a protected configuration file (`curl -K`, mode `0600`, created with `mktemp`, removed by the exit trap) or standard input.
- Never disable TLS certificate verification.
- Handle credential-helper output as sensitive data.
- Do not accidentally use root's Docker credentials when running as `coder`.

Optional dedicated credentials for exceptional registries may be supported, but should be protected appropriately.

#### 7.5 Implementation notes (Stage 4)

**Request mechanism.** Every HTTP request goes through one function. `curl` is always started as `curl -q -K <file>`: the URL, all headers (including any `Authorization` header), and all options are in a configuration file created by `mktemp` (mode `0600`, independent of the umask) in the private work directory and removed right after the request. The response header and body files are created by `mktemp` as well, because a token response is a secret. Options: `silent`, `show-error`, `location` with `max-redirs = 5`, `proto = "=https"` and `proto-redir = "=https"`, `connect-timeout` and `max-time` equal to `REGISTRY_TIMEOUT`, and a write-out of the HTTP status and the effective URL. TLS verification is never disabled. Only HTTPS is supported: a plain-HTTP registry (including an insecure local registry) is reported as a failed check.

**Credential sources, in order.**
1. The optional dedicated file named by `REGISTRY_AUTH_FILE`. It uses the same JSON format as Docker's `config.json`, must be an absolute path, and must not be accessible by group or others (otherwise startup fails with exit code `2`).
2. The Docker configuration: `$DOCKER_CONFIG/config.json` if `DOCKER_CONFIG` is set, otherwise `$HOME/.docker/config.json`. A file that is not owned by the current user (for example root's) is ignored with a warning; a file readable by group or others is used, with a warning.

Within each file, Docker's order applies: `credHelpers` for the registry, then the global `credsStore`, then `auths`. A helper that is missing or fails produces a warning and falls through to the next source, because a configuration copied from a desktop often names a helper that a headless system lacks. Helper names are validated (`[A-Za-z0-9_.-]+`), the server name is passed on standard input (`https://index.docker.io/v1/` for Docker Hub, the bare host otherwise), and each helper call is limited to `REGISTRY_TIMEOUT` seconds. Identity tokens (`<token>`) are not supported. An `auths` entry must decode to `user:password`.

**Authentication flow.** The first request is anonymous (or uses a cached token). On HTTP 401 the checker reads the `WWW-Authenticate` header of the final response (preferring `Bearer` over `Basic`), obtains a bearer token from the realm (HTTPS only), caches it per registry and scope for the rest of the run, and repeats the request once. Credentials are never sent proactively. They are used for the token request, or for a `Basic` challenge. They are sent to a token endpoint only if its host is the registry host, shares the registry's registrable domain (last two labels), or is `auth.docker.io` for Docker Hub; otherwise the token is requested anonymously and a warning is logged. A second 401 ends the attempt ("rejected the credentials"), so there is no request loop.

**Redirects.** `curl` removes a custom `Authorization` header when a redirect leads to another host (verified with the integration test), so a token obtained for the original host would never reach the host it was redirected to. When a request ends on a different host, the checker remembers that host for the registry and sends all later requests there directly, so the challenge, the token and the request belong to one host. Credentials configured for the original host are not sent to the redirect target's token endpoint (unless the domain rule above allows it).

**Retries (Section 12.3).** Transport failures and HTTP 429, 500, 502, 503, and 504 are retried at most `REGISTRY_RETRIES` times. The delay is `1 * 2^attempt` seconds, at most 30; an integer `Retry-After` header (at most 60 seconds) takes precedence. Status 401 (after the one authentication attempt), 403, 404, and all other statuses are not retried. Only HTTP 200 counts as success. The environment variable `DOCKER_IMAGE_CHECK_RETRY_BASE` (default `1`; `0` disables waiting) exists for testing.

---

### 8. Notification System

The checker should generate one consolidated report after completing all image checks.

#### 8.1 Result statuses

The report must use these exact statuses:

| Status             | Meaning                                                   |
|--------------------|-----------------------------------------------------------|
| `UP_TO_DATE`       | Local image matches the current remote image              |
| `UPDATE_AVAILABLE` | A different remote image configuration is available       |
| `CHECK_FAILED`     | The checker could not reliably determine the remote state |
| `SKIPPED`          | The image was intentionally excluded from checking        |

A failed check must never be reported as up to date.

#### 8.2 Email notifications

Email is a required notification channel.

Use `curl` with SMTP support.

No local mail transfer agent should be necessary.

Configurable parameters:
```plain
SMTP_HOST
SMTP_PORT
SMTP_SECURITY
SMTP_USERNAME
SMTP_PASSWORD
EMAIL_FROM
EMAIL_TO
```

Support:
- STARTTLS, typically port `587`.
- Implicit TLS, typically port `465`.
- Port 25 only when explicitly appropriate.

`SMTP_SECURITY` accepts exactly these values:

| Value      | Behavior                                                                                                                       |
|------------|--------------------------------------------------------------------------------------------------------------------------------|
| `starttls` | Connect in plain text and upgrade with STARTTLS; TLS is required (`--ssl-reqd`)                                                |
| `tls`      | Implicit TLS (`smtps://`)                                                                                                      |
| `none`     | No encryption; permitted only when explicitly configured, and SMTP credentials must not be sent over an unencrypted connection |

TLS certificate verification must remain enabled.

#### 8.3 SMTP credential protection

The SMTP password must not appear in process arguments.

Use a temporary curl configuration file with restrictive permissions: `0600`

The temporary file must:
- Be created securely.
- Contain only the necessary credentials.
- Be removed promptly.
- Never be printed or logged.
- Be cleaned up through an exit trap.

#### 8.4 Telegram notifications

Telegram support is optional.

Use the official Telegram Bot API over HTTPS.

Configurable parameters:
```plain
TELEGRAM_ENABLED
TELEGRAM_BOT_TOKEN
TELEGRAM_CHAT_ID
```

The message should provide a readable summary.

Handle Telegram's message-length limit (4096 characters per message) by splitting long reports at container-entry boundaries.

Never log the bot token.

The Bot API places the token in the request URL path. The request URL must therefore be passed to `curl` through a protected configuration file (the same mechanism as Section 8.3), never as a command-line argument.

#### 8.5 Independent notification delivery

Email and Telegram delivery must be independent.

If email delivery fails, Telegram should still be attempted.

If Telegram delivery fails, email should still be attempted.

#### 8.6 Notification policy

Support the following policies:

| Policy            | Behavior                                         |
|-------------------|--------------------------------------------------|
| always            | Send a report on every execution                 |
| updates           | Notify only if updates are available             |
| updates-or-errors | Notify if updates are available or checks failed |

Recommended default: `updates-or-errors`

This avoids unnecessary daily notifications while ensuring that registry failures are not silently ignored.

The "always" policy allows daily confirmation that everything is up to date.

Note that `updates-or-errors` is silent when everything is current, so silence is ambiguous: it can mean "healthy" or "the timer is not running". An occasional heartbeat (for example a periodic `always` run) may be considered later; it is not part of the initial scope.

#### 8.7 Report content

A notification should include:
- Execution timestamp.
- Container name.
- Compose project.
- Compose service.
- Image reference.
- Result status.
- Local and remote digests where useful.
- Error details, if applicable.
- Skip reason, for `SKIPPED` entries.
- Compose project directory for manual follow-up.

Example (all values are illustrative):
```plain
Docker Image Update Report
==========================

Date: 2026-11-21 06:05:00

UPDATE_AVAILABLE
----------------

Container: pihole
Project: pihole
Service: pihole
Image: pihole/pihole:latest

Local digest:
sha256:aaaaaaaa...

Remote digest:
sha256:bbbbbbbb...

Project directory:
/home/coder/Docker/Pi-hole

UP_TO_DATE
----------

Container: fail2ban-ui
Project: fail2ban-ui
Service: fail2ban-ui
Image: ghcr.io/example/fail2ban-ui:latest

CHECK_FAILED
------------

Container: example
Image: ghcr.io/example/app:latest

Error:
Registry authentication failed.

Summary
=======

Updates available: 1
Up to date: 1
Failed checks: 1
Skipped: 0
```

The report should make it clear which containers need manual attention.

#### 8.8 Implementation notes (Stage 7)

**Content.** The report follows the structure of Section 8.7 with these deliberate refinements:
- Groups appear in the order `UPDATE_AVAILABLE`, `CHECK_FAILED`, `UP_TO_DATE`, `SKIPPED`, so that everything that needs attention comes first. Within a group, containers are sorted by name (plain byte order). Empty groups are omitted; the summary is always present.
- A `Host:` line follows the date, so reports from several machines can be told apart. Update and failure entries also list the Compose file(s) next to the project directory, because a project can use several files.
- An update entry states what was compared (`Compared:`: image digest, platform image manifest, image configuration, or image index digest), a reason, and the local and remote digests in full. Skipped entries show their reason. Failed entries show the error. Up-to-date entries are brief.
- A `RUN ERROR` section appears first when the run could not check anything (Section 12.2), and the summary then shows `Run errors`.
- The report contains facts only. It never suggests or contains commands, in line with Section 9.

**Safety.** The report is built with shell builtins only, into a `0600` file in the private work directory. Every value that originates from Docker or a registry (names, labels, image references, error texts) is reduced to a single line of printable text (control characters become spaces), so a hostile label cannot inject lines or terminal escape sequences. The subject line contains only the host name, counts, and fixed words, for example `[docker-image-check] rpi41: 1 update available, 1 check failed`; it is also reduced to one line. Reports contain no credentials or tokens.

**Policy.** `always` notifies on every run; `updates` when at least one update is available; `updates-or-errors` (the default) when an update is available, a check failed, or a run-level error occurred. Under `updates`, failures are still logged and still produce exit code `1`, but are not notified.

**Output.** The report goes to standard output; the log goes to standard error. The report is written when a notification is due and always in `--dry-run` mode (which also logs what the policy would send), so due reports are also kept in the journal. When nothing is due, standard output stays empty and the log says "nothing to report". Delivery by email and Telegram is added in Stages 8 and 9, which send the report file and the subject prepared here.


#### 8.9 Implementation notes (Stage 8: email)

**When.** Delivery is attempted only in a real run (never with `--dry-run`) when the notification policy says a notification is due. One email is sent per run, however many containers there are. The report is printed to standard output first, so it is in the journal even if delivery fails.

**Message.** A plain-text RFC 5322 message with CRLF line endings (strict servers reject bare LF). Headers: `From`, `To`, `Subject`, `Date`, `Message-ID`, `MIME-Version`, `Content-Type: text/plain; charset=UTF-8`, `Content-Transfer-Encoding`, `Auto-Submitted: auto-generated` (so that automatic replies are not generated), and `X-Mailer`. The body is sent as `7bit` when it is plain ASCII with lines of at most 900 characters, otherwise as `base64` (76-character lines). A subject that is not plain ASCII is sent as an RFC 2047 encoded word. The subject and every header value come from validated or cleaned fields (host name, counts, validated addresses), so a header cannot be injected.

**Addresses.** `EMAIL_FROM` is one plain address; `EMAIL_TO` is one to twenty plain addresses separated by commas or white space. The syntax is deliberately conservative (`local@domain`, no display names, no quoted local parts, no internationalized domains); anything else is a configuration error (exit code `2`). `SMTP_HOST` must be a host name, an IPv4 address, or a bracketed IPv6 address. `SMTP_USERNAME` must not contain a colon.

**Transport.** One `curl -q -K <file>` call. The configuration file (created by `mktemp`, mode `0600`, removed right after the call) contains the `smtp://` or `smtps://` URL, the envelope sender and recipients, the upload file, and `user = "name:password"` when credentials are configured, so the password never appears in the process list. By `SMTP_SECURITY`: `starttls` adds `ssl-reqd` (a server that does not offer STARTTLS is refused; nothing is sent in clear text) and a minimum of TLS 1.2; `tls` uses `smtps://` and TLS 1.2 or newer; `none` is plain SMTP. Certificate verification is never disabled. `SMTP_TIMEOUT` (default 30, 1 to 300 seconds) limits the connection and the whole transfer.

**Retries and failure.** Resolve, connect, timeout, empty-reply, and send/receive errors (curl exit statuses 6, 7, 28, 52, 55, 56) are retried, three attempts in total, with the same bounded backoff as the registry layer. Everything else (login denied, certificate problems, STARTTLS unavailable, rejected recipients) is reported at once, so a wrong password is never retried against the server. A delivery failure is logged at ERROR level (the text of curl's error, never credentials) and gives exit code `4`; if a check failed as well, the exit code is `1` and both are logged (Section 13).

**Testing.** Besides the unit tests with a mock `curl`, `tests/integration_smtp.sh` drives the real `curl` against a local fake SMTP server (STARTTLS, implicit TLS, plain, AUTH PLAIN and LOGIN, a password containing a colon and a quote): delivery, encryption, authentication, CRLF framing, dot-stuffing, base64 bodies, refusal of a server without STARTTLS, wrong password (not retried), untrusted certificate (not retried), refused connection (retried), and an inspection of the process list while a message is in flight.


#### 8.10 Implementation notes (Stage 9: Telegram)

**When, and independence.** Telegram is used only when `TELEGRAM_ENABLED=true`, in a real run, when the notification policy says a notification is due. Email and Telegram are independent (Section 8.5): each is attempted whatever the other one did. **A Telegram failure is logged as a WARNING and never changes the exit code** (decision 18.5): a run whose only problem is Telegram exits with `0`, an email failure still gives `4`, and a check failure still gives `1`.

**Request.** `sendMessage` of the Bot API, as plain text (no `parse_mode`, so nothing needs escaping), with `disable_web_page_preview=true`. The request is one `curl -q -K <file>` call; the configuration file (created by `mktemp`, mode `0600`, removed right after the call) holds the URL, which contains the token, and the form fields. The text is passed with `data-urlencode text@<file>`, which keeps newlines and UTF-8 intact. Only HTTPS is used, with TLS 1.2 or newer and certificate verification always on. The text is the subject line, a blank line, and the report.

**Where the token may go.** Only to `https://api.telegram.org`. For tests, the environment variable `DOCKER_IMAGE_CHECK_TELEGRAM_API` accepts a loopback address (`localhost`, `127.x.x.x`, `[::1]`) and nothing else; any other value makes the delivery fail without sending anything. Before any text is logged, the whole token and its secret half (the part after the colon) are replaced by `<token>`.

**Splitting.** A message may have at most 4096 characters. The text is divided into blocks at blank lines (one block per container entry); a group heading (a line with an underline) stays with the first block that follows it, and the blank line between them is kept, so the layout matches the email. Blocks are packed into messages of at most 4080 bytes (bytes are at least as many as characters, so the character limit always holds). A block that is too long is split at line boundaries, and a single line that is too long is cut at a character boundary, never inside a UTF-8 sequence. When there is more than one message, each starts with a marker such as `[2/3]`, and the delivery pauses one second between messages (Telegram allows about one message per second to the same chat).

**Failures.** Network errors (curl exit statuses 6, 7, 28, 52, 55, 56) and HTTP 429, 500, 502, 503, and 504 are retried, three attempts per message, with the registry layer's bounded backoff; a `retry_after` value from Telegram (at most 60 seconds) takes precedence. Everything else (HTTP 400, 401, 403, a certificate problem) is reported at once. A reply is accepted only with HTTP 200 and `"ok": true`. The warning contains Telegram's own description (at most 200 characters) and, when a long report was split, how many parts went out.

**Testing.** Besides the unit tests with a mock `curl`, `tests/integration_telegram.sh` drives the real `curl` against a local fake Bot API (token check, form parsing, the 4096-character limit, 400, 429, 503, and slow answers): exact text, chat id, and special characters; ordered parts of at most 4096 characters with entries intact; client errors not retried; 429 retried; an untrusted certificate refused; a non-Telegram host refused; and an inspection of the process list while a message is in flight.

---

### 9. Manual Update Workflow

The checker must remain completely independent of the administrator's manual update process.

Currently, both Compose project directories contain an upgrade-container script.

Its contents:
```bash
#!/bin/bash

docker compose pull
docker compose down
docker compose up -d
```

The administrator is considering removing these duplicate scripts and replacing them with a Bash alias in `~/.bashrc`:
```bash
alias upgrade-docker-container='docker compose pull && docker compose down && docker compose up -d'
```

Manual use:
```bash
cd ~/Docker/Pi-hole
upgrade-docker-container
```

Or:
```bash
cd ~/Docker/fail2ban-ui
upgrade-docker-container
```

The `&&` operators ensure that subsequent commands are only executed if the preceding command succeeds.

The checker must not:
- Execute the alias.
- Execute the existing upgrade scripts.
- Require either script to exist.
- Attempt to perform an update itself.

Notifications should simply provide the relevant Compose project directory and image information so that the administrator can decide what to do.

**Important:** Bash aliases defined in `.bashrc` are interactive shell functionality. They must not be assumed to exist in systemd or other non-interactive environments.

---

### 10. Configuration and File Structure

#### 10.1 Proposed installation layout

```plain
/usr/local/bin/
└── docker-image-check.sh

/etc/docker-image-check/
└── config.conf

/etc/systemd/system/
├── docker-image-check.service
└── docker-image-check.timer
```

The script and configuration should be separate.

At runtime the service additionally uses `/run/docker-image-check/` (created by systemd through `RuntimeDirectory=`) for the lock file.

#### 10.2 Configuration parameters

The configuration should cover the following areas.

General
```plain
LOG_LEVEL
NOTIFICATION_POLICY
```

Container exclusions
```plain
EXCLUDED_CONTAINERS
EXCLUDED_IMAGES
```

Registry behavior
```plain
REGISTRY_TIMEOUT
REGISTRY_RETRIES
```

**Registry credentials**

Optional dedicated credentials for registries not covered by Docker's existing authentication configuration.

**Email**
```plain
SMTP_HOST
SMTP_PORT
SMTP_SECURITY
SMTP_USERNAME
SMTP_PASSWORD
EMAIL_FROM
EMAIL_TO
```

**Telegram**
```plain
TELEGRAM_ENABLED
TELEGRAM_BOT_TOKEN
TELEGRAM_CHAT_ID
```

#### 10.3 Configuration security

Credentials must be protected.

Possible ownership models:
- Root-owned configuration readable by the `coder` group.
- Configuration owned by `coder` with permissions `0600`.

**Decision (confirmed):** `/etc/docker-image-check/` is root-owned (`0755`). `config.conf` is owned by `coder:coder` with mode `0600`.

Rationale: the service runs exclusively as `coder`, and membership in the `docker` group is root-equivalent, so a root-owned file readable by the `coder` group would provide no meaningful additional protection.

The script should refuse to start (exit code `2`) if `config.conf` is readable or writable by group or others.

The configuration must never be readable by ordinary unprivileged users if it contains secrets.

#### 10.4 Configuration file format

The configuration file is a plain `KEY=value` file, parsed by the script with a whitelist parser. It is never executed with `source` or `.`, which keeps it consistent with the "never use `eval`" rule.

Rules:
- One `KEY=value` pair per line.
- Blank lines and lines starting with `#` are ignored.
- A value may optionally be enclosed in single or double quotes. No variable expansion, command substitution, or escape processing is performed.
- Only known keys are accepted. An unknown key, a malformed line, or an invalid value is a configuration error (exit code `2`).
- `EXCLUDED_CONTAINERS` and `EXCLUDED_IMAGES` are whitespace-separated lists.
- Allowed values: `NOTIFICATION_POLICY` is `always`, `updates`, or `updates-or-errors`; `LOG_LEVEL` is `DEBUG`, `INFO`, `WARNING`, or `ERROR`; `SMTP_SECURITY` is `starttls`, `tls`, or `none`; `TELEGRAM_ENABLED` is `true` or `false`.
- Keys are upper case. There is no whitespace around `=`, and inline comments are not supported (so `#` is safe inside values such as passwords). Leading whitespace on a line is ignored.
- Unquoted values lose trailing whitespace; quoted values are kept verbatim. The quote character that encloses a value must not appear inside it (use the other quote type if needed).
- Duplicate keys, lines containing a carriage return (Windows line endings), and unterminated quotes are configuration errors.
- Defaults: `LOG_LEVEL=INFO`, `NOTIFICATION_POLICY=updates-or-errors`, `REGISTRY_TIMEOUT=15` (seconds, 1 to 300), `REGISTRY_RETRIES=3` (0 to 10), `SMTP_SECURITY=starttls`, `SMTP_PORT` derived from the security mode (`587`, `465`, `25`), `TELEGRAM_ENABLED=false`.
- Email (`SMTP_HOST`, `EMAIL_FROM`, `EMAIL_TO`) and, when enabled, Telegram settings are required in a normal run. In `--dry-run` mode their absence is logged as a WARNING only. `SMTP_USERNAME` and `SMTP_PASSWORD` must be set together, and must not be combined with `SMTP_SECURITY=none`.
- `TELEGRAM_BOT_TOKEN` must match `<digits>:<letters, digits, _ or ->` and `TELEGRAM_CHAT_ID` must be a numeric ID or `@channelname`, because the token is embedded in a URL path.
- `EXCLUDED_IMAGES` entries must be valid image references and not image IDs (Section 4.5).
- `REGISTRY_AUTH_FILE` (optional) is an absolute path to a Docker-format credentials file with mode `0600` (Section 7.5).
- `SMTP_TIMEOUT` and `TELEGRAM_TIMEOUT` (optional, default `30`) are integers from 1 to 300 seconds (Sections 8.9 and 8.10). Email address and host syntax are validated as described there.


#### 10.5 Installation and removal

The project provides `install.sh` and `uninstall.sh`.

Installation is performed as root and installs:
- `/usr/local/bin/docker-image-check.sh` (`root:root`, mode `0755`).
- `/etc/docker-image-check/` (`root:root`, mode `0755`).
- `/etc/docker-image-check/config.conf` (`coder:coder`, mode `0600`).
- Both systemd unit files under `/etc/systemd/system/` (`root:root`, mode `0644`).

The installer must never overwrite an existing configuration file. If no configuration exists, it installs `config.example` as the initial template and deliberately leaves the timer disabled because the required email settings have not yet been configured. After editing the template, running the installer again enables and starts the timer. An administrator may instead supply a prepared configuration on the first run with `--config FILE`; that explicit configuration is treated as ready and the timer is enabled. Re-running the installer preserves configuration contents while enforcing the required ownership and permissions.

The installer requires the `coder` account, the `docker` group, and `systemctl`. The `coder` account must be a member of the Docker group to access the Docker daemon. Installation does not change group membership.

The uninstaller stops/disables the timer, stops the service, removes the executable and unit files, and reloads systemd. It preserves configuration and credentials by default. Permanent configuration removal requires the explicit `--purge-config` option. A non-empty configuration directory is never recursively removed.

---

### 11. Systemd Integration

The checker should run automatically through a systemd timer.

No cron job is required.

#### 11.1 Service

Proposed service:
```INI
[Unit]
Description=Docker Image Update Checker
Wants=network-online.target docker.service
After=network-online.target docker.service

[Service]
Type=oneshot
User=coder
Environment=HOME=/home/coder
RuntimeDirectory=docker-image-check
ExecStart=/usr/local/bin/docker-image-check.sh
```

Notes on the unit:
- `network-online.target` is required because a `Persistent=true` catch-up run can start right after boot. Without it, early runs could fail with spurious `CHECK_FAILED` results.
- `Wants=` is used instead of `Requires=` for `docker.service`, because `Requires=` would propagate a Docker restart to the checker.
- `RuntimeDirectory=docker-image-check` creates `/run/docker-image-check/`, owned by `coder` and writable even under `ProtectSystem=strict`. The lock file lives there.

Running as `coder` is the recommended approach because it allows access to the user's Docker authentication configuration.

The `coder` account must have access to the Docker socket, typically through the docker group.

**Important:** membership in the Docker group effectively grants root-equivalent privileges. Running the service as `coder` is therefore not a meaningful security boundary against Docker access.

#### 11.2 Timer
Recommended schedule: daily at 06:00.
```INI
[Unit]
Description=Daily Docker Image Update Check

[Timer]
OnCalendar=*-*-* 06:00:00
Persistent=true
RandomizedDelaySec=10m

[Install]
WantedBy=timers.target
```

`Persistent=true` ensures that a missed scheduled execution can be triggered after the system becomes available again.

The randomized delay helps avoid predictable simultaneous requests against registries.

#### 11.3 Service hardening

Apply systemd hardening where compatible:
```INI
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=read-only
```

Additional restrictions may be considered.

However, hardening must not prevent access to:
- Docker socket.
- Docker authentication configuration.
- Credential helper executables.
- Required configuration files.
- Runtime lock files.

The final implementation must be tested under the actual systemd security restrictions.

Under `ProtectSystem=strict` and `ProtectHome=read-only`, the only locations the service needs to write are the runtime directory (`/run/docker-image-check/`, for the lock file) and the private temporary directory provided by `PrivateTmp=true` (for `mktemp` files). The Docker CLI must also be verified to work without writing to `/home/coder/.docker`.


#### 11.4 Installed unit files

The shipped unit files are `systemd/docker-image-check.service` and `systemd/docker-image-check.timer`. The service uses `UMask=0077` and `RuntimeDirectoryMode=0700` in addition to the hardening directives above. It does not set `SuccessExitStatus=3`; a lock collision therefore remains a failed service run, as specified in Section 13. The timer uses the daily 06:00 schedule, `Persistent=true`, and a 10-minute randomized delay.

---

### 12. Logging, Locking, and Error Handling

#### 12.1 Logging

Use journald as the primary logging destination.

The script should write to stdout and stderr.

Example:
```bash
journalctl -u docker-image-check.service
```

Logging levels:
- DEBUG
- INFO
- WARNING
- ERROR
  
Credentials and authentication tokens must never appear in logs.

#### 12.2 Per-container error handling

A failed check for one image must not abort the entire execution.

For example:
- Pi-hole registry check fails.
- Fail2Ban registry check succeeds.
- The checker completes both checks.
- The report contains one failure and one successful result.

Implemented behavior: a container whose `docker inspect` or image inspection fails, or whose inspect output is malformed or incomplete, is recorded as `CHECK_FAILED` with the reason, and the run continues with the remaining containers. The run then ends with exit code `1`. A failure to list containers at all (`docker ps`) is a run-level error: nothing can be checked, so it is recorded, reported (a `RUN ERROR` section, which the notification policy treats as an error), and ends the run with exit code `1`. When a container's name cannot be determined, its first 12 ID characters are used in logs and reports.

#### 12.3 Registry error handling

Handle common HTTP responses explicitly.

| HTTP status | Interpretation                         |
|-------------|----------------------------------------|
| 200         | Request successful                     |
| 401         | Authentication required or failed      |
| 403         | Access forbidden                       |
| 404         | Repository, tag, or manifest not found |
| 429         | Rate limit exceeded                    |
| 5xx         | Registry server error                  |

Network failures and timeouts must also be handled.

Transient failures may use bounded exponential backoff.

Retries must never continue indefinitely.

Implemented as described in Section 7.5.

#### 12.4 Concurrent execution

Use `flock` to prevent multiple checker instances from running simultaneously.

An exclusive, non-blocking lock should be acquired on `/run/docker-image-check/lock` before discovery and registry checks begin.

If another execution is already running, the new execution should terminate with a distinct exit code.

The lock directory is resolved in this order: `DOCKER_IMAGE_CHECK_RUNTIME_DIR` (testing), `RUNTIME_DIRECTORY` (set by systemd for `RuntimeDirectory=`), `/run/docker-image-check` if it exists and is writable, and finally `$XDG_RUNTIME_DIR/docker-image-check` for manual runs by an unprivileged user. The last fallback is not shared with the systemd service, so a WARNING is logged when it is used. `DOCKER_IMAGE_CHECK_CONFIG` similarly overrides the configuration file path.

#### 12.5 Cleanup

Use a cleanup trap to remove temporary files, especially temporary SMTP configuration files.

Temporary files must be created using `mktemp` with restrictive permissions.

---

### 13. Exit Codes

The proposed exit-code scheme:

| Exit code | Meaning                                  |
|-----------|------------------------------------------|
| `0`       | All image checks completed successfully  |
| `1`       | One or more registry/image checks failed |
| `2`       | Configuration or dependency error        |
| `3`       | Another execution is already running     |
| `4`       | Notification delivery failed             |

If both registry checks and notification delivery fail, registry failure should take precedence while both errors are logged.

Email is the required notification channel; Telegram is optional.

**Decision (confirmed):** exit code `4` applies only to failure of the required email channel. A Telegram delivery failure is logged as a WARNING and does not change the exit code.

Exit code `3` causes systemd to mark the unit as failed (see Section 18.7).

Updates being available should not itself count as an execution failure.

An unexpected internal error (a failing command that the script did not anticipate) is logged at ERROR level and ends the run with exit code `1`, so it can never be confused with codes `2`, `3`, or `4`. Termination by signal exits with `129` (HUP), `130` (INT), or `143` (TERM) after cleanup.

---

### 14. Command-Line Interface

A useful initial command-line interface should support:
```bash
docker-image-check.sh
```

Normal execution.
```bash
docker-image-check.sh --dry-run
```

Perform discovery, registry checks, and report generation without sending notifications.

The dry-run mode must still be strictly read-only.

`--help` (or `-h`) prints usage and exits with code `0`. An unknown option prints usage to stderr and exits with code `2`.

Additional options may be introduced if they materially improve usability, but the initial interface should remain simple.

---

### 15. Bash Implementation Architecture

The implementation should be a single modular Bash script.

Suggested functions:
```plain
main
load_config
check_dependencies

discover_containers
inspect_container

normalize_image_reference

get_registry_credentials
get_registry_token

fetch_remote_manifest
resolve_platform_manifest
compare_image_digests
detect_image_store

generate_report

send_email
send_telegram

log_message
curl_protected
cleanup
```

#### 15.1 Coding requirements

- Bash 5 compatible.
- Use `set -Eeuo pipefail` with careful handling of expected failures.
- Quote variable expansions.
- Use arrays instead of constructing command strings.
- Use `jq` for JSON parsing.
- Use `mktemp` for temporary files.
- Use traps for cleanup.
- Never use `eval`.
- Validate external registry responses.
- Avoid parsing human-readable Docker output when structured JSON is available.
- Keep functions focused and testable.
- Do not introduce unnecessary abstractions.

#### 15.2 Script structure

The implementation should separate these responsibilities:
1. Configuration and initialization.
2. Container discovery.
3. Image-reference normalization.
4. Registry authentication.
5. Remote manifest retrieval.
6. Platform resolution.
7. Digest comparison.
8. Report generation.
9. Notification delivery.
10. Cleanup and exit handling.

Although everything resides in one script, the implementation should remain modular and maintainable.

`curl_protected` is the single wrapper through which every `curl` call that carries a secret is made. It writes the secret-bearing options to a `0600` temporary configuration file and invokes `curl -K`.

#### 15.3 Internal data structures and function interfaces

Bash associative arrays cannot be nested, so data is held in parallel associative arrays keyed by a stable identifier.

Per container (key: container ID):
```plain
C_NAME, C_IMAGE_REF, C_NORM_REF, C_IMAGE_ID, C_REPO_DIGESTS,
C_OS, C_ARCH, C_VARIANT,
C_PROJECT, C_SERVICE, C_WORKDIR, C_CONFIGFILES, C_COMPOSE_IMAGE,
C_REF_KIND, C_REGISTRY, C_API_HOST, C_REPOSITORY, C_TAG, C_DIGEST
```

Per unique normalized reference (key: `registry/repository:tag`), the cached remote fetch:
```plain
R_TOP_DIGEST, R_MEDIA_TYPE, R_MANIFEST_FILE, R_ERROR
```

Per platform lookup (key: `registry/repository:tag|os/arch/variant`):
```plain
P_CONFIG_DIGEST, P_ERROR
```

Per container result (key: container ID):
```plain
RES_STATUS, RES_REASON, RES_LOCAL_DIGEST, RES_REMOTE_DIGEST
```

Interface conventions:
- Functions return success or failure through their return code.
- Functions return data through namerefs (`local -n`) or through stdout, and never through undeclared globals.
- `log_message` writes to stderr, so that stdout remains available for data and both streams still reach journald.
- Downloaded manifests are kept in files inside the per-run `mktemp -d` directory and removed by the exit trap.

---

### 16. Testing Strategy

The checker must be tested without pulling images or modifying containers.

Use a mocked Docker executable and mocked HTTP responses.

Bats may be used as an optional development dependency, but it must not be required on the production Raspberry Pi.

#### 16.1 Container discovery

Test:
- No running containers.
- One running container.
- Multiple running containers.
- Missing Compose labels.
- Container disappearing between discovery and inspection.
- Excluded containers.

#### 16.2 Image reference normalization

Test:
- Docker Hub official images.
- Docker Hub user repositories.
- Explicit registry hostnames.
- Registry hostnames with ports.
- Explicit tags.
- Implicit `latest`.
- Digest-pinned references.
- Malformed references.
- Registry aliases (`docker.io`, `index.docker.io`, `registry-1.docker.io`).
- `localhost` and `localhost:port` as registry hostnames.
- `name:tag@sha256:...` references and bare image IDs.

#### 16.3 Image comparison

Test:
- Equal local and remote config digests.
- Different local and remote config digests.
- OCI image indexes.
- Docker manifest lists.
- ARM64 platform selection.
- ARMv7 platform selection.
- Platform variant matching.
- Missing platform descriptors.
- Ambiguous platform selection.
- Image store detection (classic and containerd).
- Fast path: remote top-level digest found in `RepoDigests`.
- Classic store: top-level digests differ but platform config digests are equal (`UP_TO_DATE`).
- containerd store: differing top-level digest (`UPDATE_AVAILABLE`, top-level granularity).
- `arm64` variant normalization (`v8` versus no variant) and `arm` default variant.
- Attestation and `unknown/unknown` descriptors being ignored.
- Images without `RepoDigests` (`SKIPPED`).
- `HEAD` response without `Docker-Content-Digest` (fallback digest computation over the raw body).

#### 16.4 Deduplication

Test that multiple containers using the same normalized image reference cause only one registry lookup.

Test that two containers with the same reference but different local image IDs or platforms share that single registry fetch but receive separate comparison results.

#### 16.5 Authentication

Test:
- Anonymous access.
- Basic authentication.
- Bearer-token challenge.
- Successful token retrieval.
- Invalid credentials.
- Expired token.
- Credential-helper integration.
- Docker Hub credential key mapping (`https://index.docker.io/v1/`).
- A registry that redirects to a different host (a synthetic registry in the tests), including that credentials are not forwarded to the other host.

#### 16.6 HTTP and network failures
Test:
- HTTP 401.
- HTTP 403.
- HTTP 404.
- HTTP 429.
- HTTP 5xx.
- Connection failures.
- DNS failures.
- Request timeouts.
- Malformed JSON.
- Invalid manifests.

Ensure retries are bounded.

#### 16.7 Notifications

Test:
- Email success.
- Email failure.
- Telegram success.
- Telegram failure.
- Email failure does not prevent Telegram.
- Telegram failure does not prevent email.
- All images up to date.
- Updates available.
- Registry errors.
- Notification policies.
- SMTP temporary-file cleanup.
- No secret (registry credentials, bearer tokens, SMTP password, Telegram bot token) appears in any mocked `curl` argument list.
- Telegram message splitting at the 4096-character limit.

#### 16.8 Locking and execution

Test:
- Normal execution.
- Concurrent execution.
- Dry-run.
- Configuration errors.
- Missing dependencies.
- Correct exit codes.
- Lock file created in the runtime directory.
- Refusal to start when the configuration file permissions are too open.

#### 16.9 Read-only guarantee

A particularly important test is ensuring that the checker never executes Docker commands that modify resources.

Mocked Docker command execution should explicitly reject unexpected commands.

Only the intended inspection commands (`ps`, `inspect`, `image inspect`, `info`) should be allowed.

---

### 17. Recommended Development Sequence

Implementation should proceed in logical stages.

| Stage | Scope                                                                                               |
|-------|-----------------------------------------------------------------------------------------------------|
| 1     | Configuration, dependency checks, logging, locking (**complete**, script version 0.1.0-stage1)      |
| 2     | Running container discovery and inspection (**complete**, script version 0.2.0-stage2)              |
| 3     | Image reference normalization (**complete**, script version 0.3.0-stage3)                           |
| 4     | Registry API and authentication (**complete**, script version 0.4.0-stage4)                         |
| 5     | Image store detection, manifest and platform resolution (**complete**, script version 0.5.0-stage5) |
| 6     | Local/remote image comparison (layered, Section 6.2; **complete**, script version 0.6.0-stage6)     |
| 7     | Report generation and notification policy (**complete**, script version 0.7.0-stage7)               |
| 8     | Email notifications (**complete**, script version 0.8.0-stage8)                                     |
| 9     | Optional Telegram notifications (**complete**, script version 0.9.0-stage9)                         |
| 10    | systemd integration (**complete**; service, timer, installer, uninstaller, and integration validation) |
| 11    | Automated tests and security review                                                                 |

Each stage should be completed and tested before proceeding to the next.

The implementation should not begin by writing one large untested script.

---

### 18. Decisions

The recommendations from the architecture review were confirmed and are recorded below as decisions.

#### 18.1 Docker authentication

**Decision:** use the existing Docker authentication configuration of `coder` as the primary credential source, including credential-helper integration where one is installed. Allow optional dedicated credentials for registries that cannot be handled through the existing configuration.

On a headless Raspberry Pi OS system `config.json` typically holds base64 entries, so it must be mode `0600`.

#### 18.2 Execution user

**Decision:** run the systemd service as `coder`.

This provides access to the correct Docker configuration and avoids unnecessary root execution. Docker group membership remains root-equivalent (Section 11.1).

#### 18.3 Default notification policy

**Decision:** `updates-or-errors`.

#### 18.4 Testing framework

**Decision:** use Bats for development tests, if useful. Bats remains an optional development dependency and is not required on the production Raspberry Pi.

#### 18.5 Optional Telegram behavior

**Decision:** a Telegram delivery failure is logged as a WARNING and does not affect the exit code. Only an email failure results in exit code `4`.

#### 18.6 Configuration ownership

**Decision:** `config.conf` is owned by `coder:coder` with mode `0600`, in a root-owned `/etc/docker-image-check/` directory (Section 10.3).

#### 18.7 Remaining open items

1. **Image store on the target Pi.** *Resolved.* `docker info` on the target (Docker Engine 29.10.0, Debian 12 aarch64) reports `Storage Driver: overlayfs` with `driver-type: io.containerd.snapshotter.v1`, so the target uses the **containerd image store**. The containerd comparison path (Section 6.2, step 9) is the production path, and the classic-store path is retained for portability. Verified on both running containers' images: the image ID equals the digest in `RepoDigests` (`swissmakers/fail2ban-ui`, platform `linux/arm64/v8`; `pihole/pihole`, platform `linux/arm64` with no `Variant`). Whether the Pi-hole digest is an index digest or a platform manifest digest is confirmed by the Stage 5 registry lookup.
2. **Exit code 3 and the systemd failed state.** By default, a run that exits with code `3` (lock held) marks the unit as failed, because an overlapping run suggests that the previous run is hung. `SuccessExitStatus=3` is not set. Confirm or change this.

3. **Compose image label semantics.** *Verified for `pihole/pihole`:* the label equals the registry's platform manifest digest (Section 6.5). *Open for `swissmakers/fail2ban-ui` (low risk):* the registry's current index (`sha256:3ef2a36e…`, 2 entries; it is a multi-platform index, not a single-platform manifest) lists `sha256:857c073d…` for `linux/arm64/v8` (config `sha256:f3f929b4…`), and neither equals the container's label (`sha256:8e008489…`), which is expected if the image is outdated. To confirm the label's meaning for this image, inspect the index the Pi actually pulled (`sha256:81696e19…`): `tests/registry_probe.sh --platform linux/arm64/v8 swissmakers/fail2ban-ui@sha256:81696e19ae06d957e9f3f81468e80986f0636d8c98086372070e2bb3fc8b6efc` should show the label's digest as its "Platform manifest digest". (An untagged old digest can be removed from the registry; a 404 then proves nothing.) The comparison accepts a label equal to either the platform manifest or the config digest and a label can only confirm that an image is unchanged, so a different semantics cannot cause a false "up to date".

---

### 19. Final Architectural Principles

The following principles are non-negotiable throughout implementation:
1. Read-only operation: The checker must never modify Docker resources.
2. Dynamic discovery: Running containers must be discovered automatically.
3. Correct digest comparison: Use the layered comparison of Section 6.2: the remote top-level digest against the local `RepoDigests` first, then the remote platform-specific config digest against the local image ID where that is valid for the image store in use.
4. Platform awareness: Use the actual local image platform, not just the host architecture.
5. Registry independence: Do not assume all images come from Docker Hub.
6. Secure authentication: Never expose credentials or tokens, in logs or in process command-line arguments.
7. Reliable reporting: A failed check must never be interpreted as an up-to-date image.
8. Independent notifications: Failure of one notification channel must not prevent another from being attempted.
9. Minimal dependencies: Keep the production runtime lightweight.
10. Manual updates only: All image updates remain under the administrator's control.

---

### 20. Handoff Instructions for the Development

You should treat this document as the project's architecture and requirements specification.

Before writing production code:
1. Review the architecture and identify any technical inconsistencies. **Done** (Appendix A).
2. Confirm the outstanding decisions in Section 18. **Done**, except the open items in Section 18.7.
3. Finalize the configuration format and systemd security model. **Done** (Sections 10.4 and 11).
4. Define the script's internal data structures and function interfaces. **Done at design level** (Section 15.3).
5. Establish the test strategy and mock interfaces. The strategy is updated (Section 16); the mock `docker` and `curl` interfaces are defined during Stage 1.
6. Resolve Section 18.7 item 1 (image store on the target Pi), then begin implementation with Stage 1.

Do not silently change the project's fundamental requirements.

In particular, do not introduce automatic image pulls, container restarts, upgrade scripts, external monitoring services, additional Docker containers, or unnecessary runtime dependencies.

The intended result is a lightweight, reliable, secure, read-only Docker image update checker written in Bash for the Raspberry Pi 4B.

---

### Appendix A. Revision history

**Revision 2 — architecture review**

- Section 6 rewritten as a layered comparison. The local image ID is a config digest only on the classic image store; on the containerd image store (default on recent Docker releases) it is a manifest or index digest. The new procedure checks the remote top-level digest against `RepoDigests` first, then falls back to a platform-specific config digest where valid.
- Platform matching rules made explicit (variant normalization, attestation descriptors ignored).
- Result table extended (local-only images, bare image IDs, image store undetermined).
- Deduplication clarified: registry fetches are deduplicated, comparisons are per container.
- Image reference normalization extended (Docker Hub aliases, `localhost`, `name:tag@digest`).
- Secrets must never appear on command lines, including the Telegram bot token, which is embedded in the Bot API URL.
- Registry redirects (`lscr.io` to `ghcr.io`) and Docker Hub credential key mapping documented.
- systemd unit: added `network-online.target`, `Wants=` for Docker, and `RuntimeDirectory=` for the lock file under `ProtectSystem=strict`.
- Added configuration file format (Section 10.4), data structures and function interfaces (Section 15.3), and `SMTP_SECURITY` values.
- Section 18 converted from recommendations to confirmed decisions; open items listed in Section 18.7.
- Example report uses illustrative image names.
- Test strategy extended to cover all of the above.

**Revision 2.1 — target verification**

- Section 18.7 item 1 partly resolved: the target Raspberry Pi 4B (Debian 12 bookworm, aarch64, Docker Engine 29.10.0, Compose v5.8.0) uses the containerd image store (`overlayfs`, `io.containerd.snapshotter.v1`). The containerd comparison path is the production path.
- Remaining before Stage 5: confirm `RepoDigests`, image ID, and platform field semantics on the two running containers' images.

**Revision 2.2 — first target data**

- Observed on the target: for `swissmakers/fail2ban-ui` the image ID equals the `RepoDigests` digest (consistent with Section 6.1 for the containerd store), platform `linux/arm64/v8`. For `pihole/pihole` the `Variant` field is absent. Section 6.3 now states that `Variant` is optional.

**Revision 2.3 — target verification complete**

- Section 18.7 item 1 resolved: for both running images the image ID equals the `RepoDigests` digest, as Section 6.1 predicts for the containerd store.
- Section 6.3: the Go template `{{index . "Variant"}}` prints `<no value>` for an absent variant, so the `jq` form with an empty default is the specified way to read it.

**Revision 2.4 — Stage 1 implemented**

- Stage 1 delivered: configuration parsing and validation, dependency checks, logging with journald priority prefixes, `flock` locking, temporary-directory cleanup, and exit handling.
- Section 10.4 extended with the precise parsing rules, defaults, and validation ranges that were settled during implementation.
- Section 12.4 documents the runtime-directory resolution order, including the unprivileged-user fallback and the `DOCKER_IMAGE_CHECK_*` overrides used for testing.
- Section 13 defines exit code `1` for unexpected internal errors and the signal exit codes. Section 14 defines `--help` and unknown-option behavior.
- Test mocks defined: `docker` (read-only allow-list, rejects everything else with exit 99) and `curl` (records argv and `-K` config contents separately so tests can prove secrets stay out of argument lists).

**Revision 2.5 — Stage 2 implemented**

- Stage 2 delivered: container discovery, per-container inspection (name, configured image reference, image ID, `RepoDigests`, platform), Compose metadata from labels, and exclusions. Script version 0.2.0-stage2.
- Real labels from the target showed that the Compose project name can differ from the directory name, and that `com.docker.compose.image` differs from the container's image ID. Section 4.3 and 6.5 updated; Section 18.7 item 3 added.
- Section 4.5 and 12.2 record the implemented exclusion and per-container error rules.
- The test suite now covers discovery, isolation of failures, exclusions, and read-only Docker usage (59 tests). The mock `docker` supports per-target fixtures. A Python stand-in for `jq` is used only when real `jq` is absent, so the suite should also be run where real `jq` is installed to validate the jq filters themselves.

**Revision 2.6 — Stage 3 implemented**

- Stage 3 delivered: image reference normalization (Section 5.2), normalized `EXCLUDED_IMAGES` matching (decision confirmed by the administrator), the digest-pinned and image-ID skip rules (5.3), and the local-only skip rule (5.4). Script version 0.3.0-stage3.
- A probe found that registry ports with huge values wrapped around in bash arithmetic and were accepted; ports are now length-checked first (Section 5.2). A random fuzz run of 4,000 references, found no crashes.
- The test runner now reports whether it is using the real `jq` or the Python stand-in (76 tests).

**Revision 2.7 — Stage 4 implemented**

- Stage 4 delivered: the registry HTTP layer, credential lookup, bearer and basic authentication, redirect handling, and bounded retries (Section 7.5). Script version 0.4.0-stage4. New optional configuration key `REGISTRY_AUTH_FILE`; new dependencies `sleep`, `base64`, `timeout`.
- Design correction found by testing against real `curl`: custom `Authorization` headers are dropped on cross-host redirects, so a flow that retried the original URL with a token would fail for `lscr.io` (which redirects to `ghcr.io`). The checker now follows the redirect to the final host and continues there.
- The curl configuration file was first created by shell redirection, so its mode depended on the umask. It is now created by `mktemp` (always `0600`), as are the response files.
- New tests: 121 unit tests, plus `tests/integration_registry.sh` (25 checks of the real `curl` against a local HTTPS registry: authentication flows, retries, redirects, TLS verification, and an inspection of the process list while a request is in flight), and `tests/registry_probe.sh`, a manual tool for checking a real registry.
- The integration test once failed in roughly 50 runs; the failing check was not recorded and the failure did not reproduce in about 55 further runs, including runs under heavy CPU load. The most timing-dependent check (inspection of the process list during a request) now polls for as long as the request runs, and any failing check prints the fake registry's request log. If it recurs, the printed output identifies the cause.

**Revision 2.8 — Stage 5 implemented; live registry observations**

- Stage 5 delivered: image store detection, platform normalization, remote top-level digest (with `GET` fallback and raw-body hashing), image index handling with platform selection, digest verification, caching, and the first step of the main flow (Section 6.7). Script version 0.5.0-stage5. The registry probe gained `--platform`.
- Live observations (probe, 2026-11-22): the top-level digest of `pihole/pihole:latest` on Docker Hub (`sha256:66c798d7…`) equals the image ID and `RepoDigests` entry on the Pi, so on the containerd store the local ID is the index digest and the Layer 1 check reports this image as up to date. The Docker Hub token flow worked with stored credentials.
- Correction: earlier revisions (2.2, 2.7) and the code comments stated that `lscr.io` redirects to `ghcr.io`. That came from memory, not from a check. The probe showed no redirect for a manifest request to `lscr.io`. The redirect handling is kept (it is verified against a synthetic redirecting registry and costs nothing otherwise); the statements in Sections 7.3, 7.5 and 16 were corrected, and the probe now prints the token endpoint host.
- Test additions: 149 unit tests and 30 integration checks (real `curl`, local HTTPS registry with a multi-platform index, attestation entries, and a tampered manifest).

**Revision 2.9 — Stage 6 implemented; Compose label verified**

- Stage 6 delivered: the layered comparison (Section 6.2, 6.4, 6.8). Script version 0.6.0-stage6. The summary line now reports up to date, updates available, skipped, and failed containers.
- The probe on the target disproved the hypothesis of revision 2.5 in one detail and confirmed it in the one that matters: the Compose label `com.docker.compose.image` equals the registry's **platform manifest digest** (not its config digest). The comparison uses it as described in Section 6.5; it accepts either digest and can only confirm, never cause, an update.
- Tests: 168 unit tests and 37 integration checks (real `curl`, local registry). The comparison table is tested for each image store, with a label that matches, differs, is absent, or is invalid, with several or foreign `RepoDigests`, single-platform manifests, and the failure paths. A test-isolation bug (variables leaking between tests) was found and fixed.

**Revision 2.10 — Stage 7 implemented**

- Stage 7 delivered: report generation, the report subject, and the notification policy (Section 8.8). Script version 0.7.0-stage7. A failure to list containers is now a reported run-level error instead of an immediate exit (Section 12.2).
- Live data from the target: `swissmakers/fail2ban-ui:latest` has a newer image than the one the Pi runs; the checker will report a precise `UPDATE_AVAILABLE` for it (registry platform image `857c073d…` against the container's `8e008489…`). `pihole/pihole:latest` is up to date.
- The registry probe now accepts digest-pinned references (to inspect a previously pulled image).
- Tests: 190 unit tests and 39 integration checks. A bug class found in the tests: expected values that depended on trailing newlines being kept or stripped; fixed in the test code only.

**Revision 2.11 — Stage 8 implemented**

- Stage 8 delivered: email delivery with `curl` over SMTP (Section 8.9). Script version 0.8.0-stage8. New optional key `SMTP_TIMEOUT`; stricter validation of `SMTP_HOST`, `EMAIL_FROM`, `EMAIL_TO` (several recipients are now supported) and `SMTP_USERNAME`.
- The exit code now implements Section 13: `4` for a notification failure, with a check failure taking precedence (both logged).
- Tests: 211 unit tests (the mock `curl` now behaves like an SMTP server), and `tests/integration_smtp.sh` with 23 checks of the real `curl` against a local fake SMTP server.

**Revision 2.12 — Stage 9 implemented**

- Stage 9 delivered: Telegram delivery through the Bot API (Section 8.10). Script version 0.9.0-stage9. New optional key `TELEGRAM_TIMEOUT`. Email and Telegram are independent, and a Telegram failure is only a warning (decision 18.5).
- A test with the real `curl` found a layout difference in the first version of the splitter: it joined a group heading to its entry with a single newline and dropped the blank line the email report has. It now keeps the blank line, and a fidelity test checks that the Telegram text equals the report printed to standard output.
- Redaction of the token covers its secret half as well as the whole token, after a test showed that a tool echoing the URL in a slightly different form would not have been caught.
- Tests: 236 unit tests and `tests/integration_telegram.sh` with 17 checks of the real `curl` against a local fake Bot API. The registry (39) and SMTP (23) integration tests are unchanged.


**Revision 2.13 — systemd integration and installation lifecycle**

- Added the systemd oneshot service and persistent daily timer with the specified execution user, runtime directory, and hardening settings.
- Added an installer that preserves existing configuration, installs a template on first installation, and enables the timer only after a configuration already exists.
- Added an uninstaller that preserves configuration by default and requires `--purge-config` for its removal.
- Added systemd unit validation and installer/uninstaller smoke tests.

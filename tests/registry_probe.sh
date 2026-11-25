#!/usr/bin/env bash
#
# Manual probe of the checker's registry layer against a REAL registry.
# It performs one HEAD request for the manifest of an image reference, using
# the same code path as the checker (Docker credentials, token flow, redirects,
# retries), and prints a summary. It NEVER prints tokens or credentials and it
# modifies nothing (no pull, no Docker commands).
#
# Usage: tests/registry_probe.sh [--debug] [--platform OS/ARCH[/VARIANT]] IMAGE_REFERENCE
#
# Without --platform it does one HEAD request and prints the top-level digest.
# With --platform it also resolves that platform's image the way the checker
# does (image index, platform selection, platform manifest, config digest).
# Examples:
#   tests/registry_probe.sh pihole/pihole:latest
#   tests/registry_probe.sh --platform linux/arm64 pihole/pihole:latest
#   tests/registry_probe.sh --debug --platform linux/arm64/v8 swissmakers/fail2ban-ui:latest
#   tests/registry_probe.sh --platform linux/arm64/v8 swissmakers/fail2ban-ui@sha256:<digest>
# A digest reference inspects a specific (for example the previously pulled) image.

set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT=$HERE/../docker-image-check.sh

debug=false
platform=""
while (( $# > 0 )); do
  case $1 in
    --debug)    debug=true; shift ;;
    --platform) platform=${2:-}; shift 2 || break ;;
    *)          break ;;
  esac
done
ref=${1:-}
if [[ -z $ref ]]; then
  sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
fi

# shellcheck disable=SC1090
source "$SCRIPT"
umask 077
export LC_ALL=C
LOG_LEVEL=INFO
if [[ $debug == true ]]; then LOG_LEVEL=DEBUG; fi
REGISTRY_TIMEOUT=${PROBE_TIMEOUT:-15}
REGISTRY_RETRIES=2

if ! parse_image_reference "$ref"; then
  echo "Invalid image reference: $LAST_ERROR" >&2
  exit 2
fi
if [[ $REF_KIND == id ]]; then
  echo "That is an image ID; there is no registry to query." >&2
  exit 2
fi

create_workdir
trap cleanup_workdir EXIT
prepare_registry_auth

p_os="" p_arch="" p_var=""
if [[ -n $platform ]]; then
  IFS=/ read -r p_os p_arch p_var <<<"$platform"
  if [[ -z $p_os || -z $p_arch ]]; then
    echo "Invalid --platform '$platform' (expected OS/ARCH[/VARIANT])" >&2
    exit 2
  fi
fi

# A pseudo container, so that the probe runs exactly the checker's code path.
id=probe
C_NAME[$id]=probe
C_NORM_REF[$id]=$REF_CANON
C_API_HOST[$id]=$REF_API_HOST
C_REGISTRY[$id]=$REF_REGISTRY
C_REPOSITORY[$id]=$REF_REPOSITORY
C_TAG[$id]=${REF_DIGEST:-$REF_TAG}    # the manifest reference: a digest if one was given, else the tag
C_OS[$id]=$p_os
C_ARCH[$id]=$p_arch
C_VARIANT[$id]=$p_var

echo "Image:      $REF_CANON"
echo "Registry:   $REF_REGISTRY (API host $REF_API_HOST)"
echo "Repository: $REF_REPOSITORY"

rc=0
if resolve_top_digest "$id"; then
  echo "Result:     OK (HTTP ${HTTP_STATUS:-200})"
  echo "Digest:     ${C_REMOTE_TOP[$id]}"
  echo "Media type: ${RESP_HDR[content-type]:-<not provided>}"
else
  echo "Result:     FAILED: $LAST_ERROR"
  rc=1
fi

if [[ -n $platform && $rc -eq 0 ]]; then
  echo "Platform:   $platform"
  if resolve_platform "$id"; then
    if [[ -n ${R_KIND[$REF_CANON]:-} ]]; then
      echo "Manifest:   ${R_KIND[$REF_CANON]} (${R_COUNT[$REF_CANON]} entries)"
    else
      echo "Manifest:   (not fetched: the digest came from the HEAD response)"
    fi
    echo "Platform manifest digest: ${C_REMOTE_PLATFORM[$id]}"
    echo "Config digest:            ${C_REMOTE_CONFIG[$id]}"
  else
    echo "Platform resolution FAILED: $LAST_ERROR"
    rc=1
  fi
fi

if [[ -n ${REDIRECT_HOST[$REF_API_HOST]:-} ]]; then
  echo "Redirect:   requests were redirected to ${REDIRECT_HOST[$REF_API_HOST]}"
else
  echo "Redirect:   none"
fi
if [[ -n ${CRED_B64[$REF_REGISTRY]:-} ]]; then
  echo "Credentials: found for $REF_REGISTRY (never displayed)"
else
  echo "Credentials: none; anonymous access"
fi
if (( ${#TOKEN_CACHE[@]} > 0 )); then
  echo "Bearer token: obtained from ${LAST_TOKEN_HOST:-?} (never displayed)"
else
  echo "Bearer token: not needed"
fi
exit "$rc"

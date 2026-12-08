#!/usr/bin/env bash
# Prints the container images a lab ArtifactSet mirrors for a profile, or only those matching a
# pattern. Used to derive lab/rancher-images.core.txt and as an oracle for compare-with-lab.sh.
#
#   lab/lab-images.sh <artifacts.yml> <profile> [grep -E pattern]
set -euo pipefail
manifest="${1:?usage: lab-images.sh <artifacts.yml> <profile> [pattern]}"
profile="${2:?profile}"
pattern="${3:-.}"
P="${profile}" yq -r '
  .spec.images[]
  | select((strenv(P) == "all") or (.profiles | contains(["core"])) or (.profiles | contains([strenv(P)])))
  | .source' "${manifest}" | grep -E -- "${pattern}" | sort -u

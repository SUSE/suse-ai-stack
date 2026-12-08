#!/usr/bin/env bash
# Prints the charts a lab ArtifactSet mirrors for a profile as "<project>/<chart>:<version>"
# (one line per target project), using the lab's own profile selection:
# all, or items listed for "core", or items listed for the profile.
#
#   lab/lab-charts.sh <artifacts.yml> <profile>
set -euo pipefail
manifest="${1:?usage: lab-charts.sh <artifacts.yml> <profile>}"
profile="${2:?profile}"
P="${profile}" yq -r '
  .spec.charts[]
  | select((strenv(P) == "all") or (.profiles | contains(["core"])) or (.profiles | contains([strenv(P)])))
  | (.chart // (.source | split("/") | .[-1])) as $name
  | .version as $version
  | .targets[] | . + "/" + $name + ":" + $version' "${manifest}" | sort -u

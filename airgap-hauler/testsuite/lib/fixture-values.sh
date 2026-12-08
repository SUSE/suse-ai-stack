# shellcheck shell=bash
# fixture_values <blueprint-fixtures-dir> <out-dir>
# Writes one values file per Blueprint component, <out-dir>/<chartRepo>--<chartName>.yaml, taken
# from the lab's Blueprint fixtures (airgap-lab/fixtures/blueprints). The extra-apps component
# discovers images with these values, i.e. exactly what the lab deploys, not the chart defaults.
fixture_values() {
  local dir="$1" out="$2" f count i alias name
  mkdir -p "${out}"
  for f in "${dir}"/*.yaml; do
    [[ -f "${f}" ]] || continue
    [[ "$(yq -r '.kind' "${f}")" == Blueprint ]] || continue
    count="$(yq -r '.spec.components | length' "${f}")"
    for ((i = 0; i < count; i++)); do
      alias="$(I="${i}" yq -r '.spec.components[env(I)].chartRepo' "${f}")"
      name="$(I="${i}" yq -r '.spec.components[env(I)].chartName' "${f}")"
      I="${i}" yq '.spec.components[env(I)].values // {}' "${f}" > "${out}/${alias}--${name}.yaml"
    done
  done
}

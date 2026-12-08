# aif-blueprints-nvidia

* Log in to nvcr.io before building: `./aif-airgap login nvcr.io` with username
  `$oauthtoken` and your NGC API key as password.
* NIM images are tens of GB each. Consider `CHUNK_SIZE=8G`.
* AIF points every NVIDIA ClusterRepo alias at one aggregate mirror
  (`Settings.spec.registryEndpoints.nvidia`), which the install step sets.
* Workloads still reference `nvcr.io/...` images; the generated
  `registries.yaml` redirects them to the mirror on every node.

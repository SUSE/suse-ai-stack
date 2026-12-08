# rke2

Extract the files on each node and install RKE2 with the tarball method:

    ./aif-airgap extract rke2 ./rke2-artifacts
    sudo mkdir -p /etc/rancher/rke2
    sudo cp out/registries.yaml /etc/rancher/rke2/registries.yaml
    sudo INSTALL_RKE2_ARTIFACT_PATH=./rke2-artifacts sh ./rke2-artifacts/rke2-install.sh

The core images come from the mirror via registries.yaml. The tarball install
expects either an images tarball or a registry, and the registry is used here.

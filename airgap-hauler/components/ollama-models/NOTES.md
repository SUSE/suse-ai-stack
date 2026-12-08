# ollama-models

Implements the model cache from the SUSE AI Factory air-gap guide (chapters 2.3, 3.6-3.8, 4):

* Models are pulled on the connected host and stored as `ollama-models.tar` in the haul.
* `install.sh` creates a **ReadWriteMany** PVC and a short-lived loader Pod, and unpacks the
  archive so `models/` sits at the volume root (Ollama reads `/root/.ollama/models`).
* `out/values/ollama-models-values.yaml` is the values snippet for the blueprint's `ollama`
  component: `models.pull: []` (no network calls), `models.run` = your models, existing PVC.
  A model in `run` that is not in the volume makes Ollama try a download, which hangs the pod.
* The PVC must be in the namespace where the blueprint is deployed (`OLLAMA_PVC_NAMESPACE`).
* The NVIDIA Blueprint RAG does not support an existing PVC. Hugging Face and NIM models
  are not handled here: follow NVIDIA's air-gap documentation.

#!/bin/bash
# Copies a smelt run's code out of its volume: smelt-collect.sh <volume claim> <results dir>
# A pod of our own mounts the volume read-only, so this works after smelt has stopped the sandbox.
set -euo pipefail
pvc=$1 out=$2 pod=crashkv-collect-$$ ns=smelt-park
[ ! -e "$out/work" ] || { echo "$out/work exists"; exit 1; }
trap 'kubectl -n $ns delete pod $pod --wait=false >/dev/null 2>&1 || :' EXIT
kubectl -n $ns apply -f - >/dev/null <<Y
apiVersion: v1
kind: Pod
metadata: {name: $pod, labels: {app: crashkv-collect}}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  activeDeadlineSeconds: 600
  tolerations: [{operator: Exists, effect: NoSchedule}]
  containers:
  - name: c
    image: busybox:1.37
    command: [sleep, "600"]
    resources: {limits: {memory: 128Mi}}
    volumeMounts: [{name: w, mountPath: /w, readOnly: true}]
  volumes: [{name: w, persistentVolumeClaim: {claimName: $pvc, readOnly: true}}]
Y
kubectl -n $ns wait --for=condition=Ready "pod/$pod" --timeout=150s >/dev/null || { kubectl -n $ns describe pod "$pod" | tail -8; exit 1; }
mkdir -p "$out"
kubectl -n $ns exec "$pod" -- tar -C /w/crashkv --exclude=./target --exclude=./.git -cf - . > "$out/work.tar"
mkdir "$out/work"; tar -C "$out/work" --no-same-owner -xf "$out/work.tar"; rm "$out/work.tar"

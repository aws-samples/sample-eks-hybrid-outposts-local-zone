# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Network tracing Pod used by validation/traceroute.sh. It is pinned to the node
# that hosts the mesh client, uses the Pod network (not hostNetwork) so packets
# take the same path and SNAT as application traffic, and is kept out of the
# mesh so the sidecar does not intercept TCP traceroute probes.
# ${NODE} and ${IMAGE} are substituted by the script.
apiVersion: v1
kind: Namespace
metadata:
  name: nettrace
  labels:
    istio-injection: disabled
---
apiVersion: v1
kind: Pod
metadata:
  name: nettrace
  namespace: nettrace
  labels:
    app: nettrace
spec:
  nodeName: ${NODE}
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 0
  restartPolicy: Never
  containers:
    - name: nettrace
      image: ${IMAGE}
      imagePullPolicy: IfNotPresent
      command: ["/bin/sleep", "3600"]
      resources:
        requests:
          cpu: 10m
          memory: 32Mi
        limits:
          cpu: 200m
          memory: 128Mi
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
          add: ["NET_RAW"] # raw sockets for ICMP/TCP traceroute and mtr

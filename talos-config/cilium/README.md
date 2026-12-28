# Migracja Flannel -> Cilium (issue #10)

Instalacja przez `helm` z laptopa, poza ArgoCD: ArgoCD sam zależy od CNI.
Procedury etapów 2-3 i rollbacku węzła: komentarz z wynikami labu w issue #10.

## Etap 1: Cilium obok Flannela
```bash
helm upgrade --install cilium cilium --repo https://helm.cilium.io --version 1.20.6 \
  -n kube-system -f values-etap1.yaml
kubectl -n kube-system rollout status ds/cilium
```

Oczekiwane:
- `ds/cilium` 5/5, w `cilium-dbg status` `CNI configuration management disabled`
- w `/etc/cni/net.d` tylko `10-flannel.conflist`, nowe pody nadal z `10.244.x.x`
- `kubectl get ciliumnodes`: 5 węzłów, zakresy z `10.245.0.0/16`, adresy `192.168.101.x`
- urządzenia wybrane przez agenta: tylko karta fizyczna, bez `tailscale0`
- etcd nadal ogłasza `192.168.101.x`, Ceph `HEALTH_OK`

## Wycofanie etapu 1
Tylko dopóki żaden węzeł nie ma etykiety migracji. Nietestowane w labie.
```bash
helm uninstall cilium -n kube-system
```
Interfejsy `cilium_*` i programy eBPF znikają dopiero po restarcie węzła.

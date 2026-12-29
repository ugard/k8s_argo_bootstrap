# Migracja Flannel -> Cilium (issue #10)

Instalacja przez `helm` z laptopa, poza ArgoCD: ArgoCD sam zależy od CNI.
Procedury etapu 3 i rollbacku węzła: komentarz z wynikami labu w issue #10.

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

## Etap 2: migracja węzła (wykonane 2026-12-28 na wszystkich pięciu)
Po jednym węźle. Następny dopiero, gdy Ceph ma `HEALTH_OK`, a etcd 5/5.
```bash
N=<węzeł>; IP=<adres>
ceph() { kubectl -n rook-ceph2 exec deploy/rook-ceph-tools -- ceph "$@"; }
agent() { kubectl -n kube-system get pods -l k8s-app=cilium --field-selector spec.nodeName=$N -o name; }

talosctl -n <inny węzeł> etcd snapshot przed-$N.snapshot   # zawiera sekrety, nie do repo
kubectl apply --server-side -f ciliumnodeconfig.yaml
ceph osd set noout                                         # tylko węzły z OSD
kubectl drain $N --ignore-daemonsets --delete-emptydir-data --timeout=300s
kubectl label node $N io.cilium.migration/cilium-default=true
kubectl -n kube-system delete $(agent)
kubectl -n kube-system rollout status ds/cilium
# musi być 05-cilium.conflist, inaczej nie restartować
kubectl -n kube-system exec $(agent) -c cilium-agent -- ls /host/etc/cni/net.d
talosctl -n $IP reboot --mode=powercycle
```

Po powrocie węzła (`Ready`, agent 1/1), jeszcze przed `uncordon`:
```bash
# pody, które wstały przed Cilium i dostały adres Flannela: skasować, DaemonSet je odtworzy
kubectl get pods -A -o wide --field-selector spec.nodeName=$N | grep '10\.244\.'
kubectl uncordon $N
ceph osd unset noout      # gdy wszystkie OSD są up, a PG active+clean
```

Uwagi z produkcji:
- Wyścig po restarcie dotyczył `cloudflared`, `tun-device-plugin` i `serial-device-plugin`.
  Dopóki działa Flannel, może wrócić przy każdym restarcie węzła.
- Aplikacja, która wstanie przed Postgresem, może zawisnąć (Sonarr): skasować pod.
- Po migracji sprawdzić pody `Pending`: na 83s i k1y kończy się CPU w `requests`.
- i8d wstaje dłużej niż pozostałe, a Jellyfin, Garage, Syncthing i rTorrent nie działają do jego powrotu.

## Hubble: kto z kim gada (wdrożone 2026-12-28)
Od teraz każdy `helm upgrade` ze wszystkimi trzema plikami. Bez `values-hubble.yaml` znikną Hubble UI
i metryki, bez `values-etap3.yaml` Cilium przestanie zarządzać konfiguracją CNI:
```bash
helm upgrade cilium cilium --repo https://helm.cilium.io --version 1.20.6 \
  -n kube-system -f values-etap1.yaml -f values-hubble.yaml -f values-etap3.yaml
```
- na żywo: https://hubble.ugard.win (Authelia)
- historia (retencja Prometheusa, do 10 dni): dashboard „Kto z kim gada (Hubble)” na https://prom.ugard.win,
  źródło w `apps/monitoring/grafana-dashboard-hubble.yaml`
- pody z `hostNetwork` są widoczne jako węzeł (`reserved:kube-apiserver`), nie jako osobne workloady
- metryki na porcie 9965 węzłów są bez logowania, jak node-exporter

## Etap 3: bez Flannela (wykonane 2026-12-29)
Szczegóły i kolejność: issue #10. Od teraz rollback do Flannela to ponowna migracja węzeł po węźle.
1. `helm upgrade` jak wyżej, `kubectl -n kube-system rollout restart ds/cilium`, usunięty `CiliumNodeConfig`
   (`ciliumnodeconfig.yaml` jest już tylko historyczny)
2. na każdym węźle `talosctl patch mc --mode=no-reboot -p '{"cluster":{"network":{"cni":{"name":"none"}}}}'`
3. usunięte `ds/kube-flannel`, `cm/kube-flannel-cfg`, `sa/flannel` oraz ClusterRole i ClusterRoleBinding `flannel`

- nowy węzeł musi mieć w configu `cni.name: none`, inaczej Talos może znów wdrożyć Flannela
- nie usuwać `192.168.0.0/16` z `advertisedSubnets` etcd ani `validSubnets` kubeleta (IPAM `cluster-pool`)
- `flannel.1` i `cni0` znikają dopiero po restarcie węzła (95t zrestartowany)
- zostało: `policyEnforcementMode: default`, `10.244.0.0/16` w Nextcloudzie, metryki i alerty Cilium

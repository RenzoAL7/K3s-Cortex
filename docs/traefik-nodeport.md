# Traefik por NodePort: que el LB sobreviva a un reinicio de firewalld

Estado: **propuesto, sin aplicar**. Cada fase marcada «toca producción» necesita
el OK explícito antes de ejecutarse.

## El problema

El 6 de diciembre de 2026 un `dnf update` reinició `firewalld` en `OCI_VM`.
Todos los sitios dieron 502 durante 2 a 10 minutos, hasta recrear el pod de Traefik.

Traefik recibía el tráfico del LB por `hostPort: 80`. Esas reglas las crea el plugin
CNI `portmap` (cadenas `CNI-HOSTPORT-*` en la tabla `nat`) **una sola vez**, al crear
el sandbox del pod. Si algo vacía la tabla `nat`, nadie las vuelve a crear.
Flannel y kube-proxy, en cambio, reconcilian las suyas: kube-proxy deja la cadena
`KUBE-PROXY-CANARY` en `nat`, `mangle` y `filter`; si desaparece, rehace todas sus reglas.

Datos de la VM (lectura, 2026-12-06): Oracle Linux 9.9, firewalld 1.3.4 con backend
`nftables`, kube-proxy de K3s en modo `iptables` (iptables-nft), Traefik del chart
`40.1.4+up40.1.0`. El LB `lb-rnz-prod-edge` tiene un backend set
(`bs_lb_2026-0711-0202`) con un único backend `10.0.1.232:80` y health check HTTP
`/healthz` **fijado al puerto 80**. Los dos listeners (80 y 443) usan ese backend set.

### Qué filtra de verdad el tráfico del LB

La cadena `filter_FORWARD` de firewalld acepta todo lo que ya pasó por DNAT
(`ct status dnat accept`). Tanto el hostPort como un NodePort hacen DNAT en
`PREROUTING` hacia la IP del pod, así que ese tráfico **nunca pasa por `INPUT`**:
la regla rica de firewalld para el puerto 80 desde `10.0.0.0/24` no es la que lo
permite. El filtro real es la security list de la subred privada
(`security list for private subnet-VCN`), que solo admite TCP/80 desde `10.0.0.0/24`.
Por eso el NodePort se abre en la security list y no hace falta una regla de firewalld.

## Alternativas evaluadas

| Opción | Sobrevive a firewalld | Costo / riesgo | Veredicto |
|---|---|---|---|
| **1. Service NodePort + LB al NodePort** | Sí: kube-proxy rehace sus reglas en segundos | Cambiar backend y health check del LB y una regla de la security list; corte sin caída | **Recomendada** |
| 2. `hostNetwork` para Traefik | Sí: sin NAT, solo la regla permanente de firewalld | Traefik en el netns del host; para el 80 necesita root o bajar `ip_unprivileged_port_start` en todo el host; sus puertos 8080/8443/9100 quedan en las interfaces del host; obliga a seguir con `Recreate` | Descartada |
| 3. Hook systemd que borra el pod de Traefik tras reiniciar firewalld | Solo ante ese disparador | Cada reinicio de firewalld causa un corte de Traefik; no cubre otras formas de vaciar `nat` (`nft flush ruleset`, `nftables.service`, un `iptables -t nat -F`); depende de que `k3s kubectl` responda en ese momento | Mitigación, no arreglo |
| 4. Service con `externalIPs: [10.0.1.232]` puerto 80 | Sí (kube-proxy) | Evita tocar el LB, pero `externalIPs` está desaconsejado (CVE-2020-8554) y es un patrón poco habitual | Descartada |

La opción 1 deja el reenvío en manos de un componente que se reconcilia solo y es el
patrón estándar para un LB de nube delante de Kubernetes. Además permite pasar Traefik
a `RollingUpdate`, así que sus actualizaciones dejan de cortar el tráfico.

En la práctica, el `RollingUpdate` solo no alcanzó: al retirar el pod viejo quedó un 502
(17:32:23 UTC), porque el LB tenía conexiones keep-alive abiertas contra él. Desde el
6 de diciembre, `traefik-config.yaml` agrega un cierre ordenado: 20 s atendiendo tras
SIGTERM y keep-alive de 10 s como máximo. Probado con dos `rollout restart` bajo
tráfico continuo en 4 sitios: 0 errores.

## Cambios en el repositorio

- `infra/oci-vm/traefik-config.yaml` (estado final): Service `NodePort` con
  `externalTrafficPolicy: Local`, `web` en el NodePort fijo `30080`, `websecure` en
  `30443` (fijo, no se abre en OCI), sin `hostPort` y con `RollingUpdate`
  (`maxUnavailable: 0`, `maxSurge: 1`).
- `infra/oci-vm/traefik-config-transicion.yaml` (solo fase 1): lo anterior pero
  conservando `hostPort: 80` y `Recreate`. Se borra al terminar el corte.

`externalTrafficPolicy: Local` es necesario: con `Cluster`, kube-proxy hace SNAT del
tráfico del NodePort, Traefik vería como origen la IP del nodo y no la del LB, dejaría de
confiar en `X-Forwarded-For`/`X-Forwarded-Proto` (solo confía en `10.0.0.0/24`) y las
apps verían `http` en peticiones que llegaron por HTTPS. Con un solo nodo, `Local` no
tiene desventaja: el único endpoint siempre es local.

## Plan de corte

El orden mantiene siempre una entrada válida al LB. Variables usadas en el Mac:

```bash
LB=ocid1.loadbalancer.oc1.iad.aaaaaaaav2izvczeeetlwwzljyocndwv2pxner6fbzqxgk5xgrbioau5mc3q
BS=bs_lb_2026-0711-0202
o() { oci --region us-ashburn-1 "$@"; }
```

En otra terminal, durante todo el corte:

```bash
while true; do printf '%s ' "$(date +%T)"; curl -s -o /dev/null -m 5 -w '%{http_code}\n' https://growpath.renzoaguilar.dev/healthz; sleep 1; done
```

### Fase 1 — añadir el NodePort sin quitar el hostPort (toca producción)

En el Mac, desde la raíz del repositorio:

```bash
scp infra/oci-vm/traefik-config-transicion.yaml OCI_VM:/home/opc/cortex-setup/
```

En la VM:

```bash
sudo cp -a /var/lib/rancher/k3s/server/manifests/traefik-config.yaml \
  /home/opc/cortex-setup/traefik-config-before-nodeport.yaml
sudo install -m 600 -o root -g root /home/opc/cortex-setup/traefik-config-transicion.yaml \
  /var/lib/rancher/k3s/server/manifests/traefik-config.yaml
sudo restorecon -v /var/lib/rancher/k3s/server/manifests/traefik-config.yaml
```

K3s detecta el cambio y lanza el job `helm-install-traefik`. Comprobar:

```bash
sudo /usr/local/bin/k3s kubectl -n kube-system get jobs helm-install-traefik
sudo /usr/local/bin/k3s kubectl -n kube-system get svc traefik \
  -o jsonpath='{.spec.type} {.spec.externalTrafficPolicy} {.spec.ports[*].nodePort}{"\n"}'
# Esperado: NodePort Local 30080 30443
sudo /usr/local/bin/k3s kubectl -n kube-system get pods -l app.kubernetes.io/name=traefik
# Esperado: el mismo pod de antes (solo cambió el Service)
curl -s -o /dev/null -w '%{http_code}\n' http://10.0.1.232:30080/healthz   # 200
curl -s -o /dev/null -w '%{http_code}\n' http://10.0.1.232/healthz         # 200 (hostPort sigue)
```

Si el Deployment cambiara y Traefik se recreara, el corte sería el habitual con
`Recreate` (unos segundos); no se espera porque solo cambia el Service.

### Fase 2 — abrir el NodePort en OCI y mover el LB (toca producción)

**2a. Security list.** En la consola: Networking › VCN › subred `private subnet-VCN`
› `security list for private subnet-VCN` › *Add Ingress Rules*: stateful, origen
`10.0.0.0/24`, TCP, puerto destino `30080`, descripción «LB OCI → Traefik NodePort».

Se recomienda la consola porque `oci network security-list update` reemplaza la
lista completa de reglas: un error ahí puede borrar la regla SSH del bastión y dejar
la VM inaccesible. Comprobar después (solo lectura):

```bash
o network security-list get \
  --security-list-id ocid1.securitylist.oc1.iad.aaaaaaaau5j5mmwufepklqlhwee7zu3kjv5ome5vb3igjkvkxj5z3k3gnajq \
  --query 'data."ingress-security-rules"[].{src:source,p:protocol,puerto:"tcp-options"."destination-port-range"}'
```

**2b. Sonda desde el LB.** Un backend set temporal sin listener: el LB lo comprueba
pero no le envía tráfico. Demuestra que la security list y el NodePort funcionan
desde el LB antes de tocar el backend set real.

```bash
o lb backend-set create --load-balancer-id "$LB" --name bs-sonda-nodeport \
  --policy ROUND_ROBIN --health-checker-protocol HTTP --health-checker-port 30080 \
  --health-checker-url-path /healthz --health-checker-return-code 200 \
  --backends '[{"ipAddress":"10.0.1.232","port":30080,"weight":1}]' \
  --wait-for-state SUCCEEDED
# Esperar ~30 s
o lb backend-set-health get --load-balancer-id "$LB" --backend-set-name bs-sonda-nodeport
# Esperado: "status": "OK". Si no, revisar 2a antes de seguir.
```

**2c. Añadir el backend NodePort al backend set real.** El health check sigue en el
puerto 80; el LB reparte entre `:80` y `:30080`, que llevan al mismo Traefik.

```bash
o lb backend create --load-balancer-id "$LB" --backend-set-name "$BS" \
  --ip-address 10.0.1.232 --port 30080 --weight 1 --wait-for-state SUCCEEDED
```

**2d. Pasar el health check al NodePort.** Se repiten los valores actuales y solo
cambia el puerto:

```bash
o lb health-checker update --load-balancer-id "$LB" --backend-set-name "$BS" \
  --protocol HTTP --port 30080 --url-path /healthz --return-code 200 \
  --interval-in-millis 10000 --timeout-in-millis 3000 --retries 3 \
  --response-body-regex '.*' --wait-for-state SUCCEEDED
o lb backend-set-health get --load-balancer-id "$LB" --backend-set-name "$BS"
```

**2e. Retirar el backend `:80`.** Primero drenar (no recibe conexiones nuevas), esperar
más que el idle timeout de 60 s y borrar:

```bash
o lb backend update --load-balancer-id "$LB" --backend-set-name "$BS" \
  --backend-name 10.0.1.232:80 --drain true --weight 1 --backup false --offline false \
  --wait-for-state SUCCEEDED
sleep 90
o lb backend delete --load-balancer-id "$LB" --backend-set-name "$BS" \
  --backend-name 10.0.1.232:80 --force --wait-for-state SUCCEEDED
o lb backend-set delete --load-balancer-id "$LB" --backend-set-name bs-sonda-nodeport \
  --force --wait-for-state SUCCEEDED
```

Comprobar los sitios públicos (y que no haya bucles de redirección http→https):

```bash
curl --fail https://growpath.renzoaguilar.dev/healthz
curl --fail https://growpath.renzoaguilar.dev/api/release
for h in renzoaguilar.dev lima-rent.renzoaguilar.dev peru-spend-tracker.renzoaguilar.dev; do
  printf '%s ' "$h"; curl -s -o /dev/null -w '%{http_code}\n' "https://$h/"
done
```

### Fase 3 — quitar el hostPort y pasar a RollingUpdate (toca producción)

Con el LB ya en `:30080` durante al menos un día sin incidencias:

```bash
# Mac
scp infra/oci-vm/traefik-config.yaml OCI_VM:/home/opc/cortex-setup/traefik-config.yaml
# VM
sudo install -m 600 -o root -g root /home/opc/cortex-setup/traefik-config.yaml \
  /var/lib/rancher/k3s/server/manifests/traefik-config.yaml
sudo restorecon -v /var/lib/rancher/k3s/server/manifests/traefik-config.yaml
sudo /usr/local/bin/k3s kubectl -n kube-system rollout status deploy/traefik
sudo iptables-save -t nat | grep -- '--dports 80'   # sin salida: ya no hay hostPort
```

El Deployment cambia (sin `hostPort`) y la nueva estrategia arranca el pod nuevo
antes de parar el viejo: no debería haber errores en el bucle de `curl`.

Limpieza opcional, pasada una semana (deja de existir la vuelta atrás rápida al `:80`):

- Quitar en la consola las dos reglas TCP/80 desde `10.0.0.0/24` (están duplicadas)
  de la security list privada y las dos de egreso TCP/80 hacia `10.0.1.0/24` de la
  security list pública (el egreso «all» ya cubre el tráfico del LB).
- Quitar la regla rica de firewalld del puerto 80, que no filtraba nada:

  ```bash
  sudo firewall-cmd --remove-rich-rule='rule family=ipv4 source address=10.0.0.0/24 port port=80 protocol=tcp accept'
  sudo firewall-cmd --permanent --remove-rich-rule='rule family=ipv4 source address=10.0.0.0/24 port port=80 protocol=tcp accept'
  ```

- Borrar `infra/oci-vm/traefik-config-transicion.yaml` del repositorio.

### Fase 4 — probar el arreglo (toca producción, en horario de poco tráfico)

Con el bucle de `curl` corriendo en el Mac, en la VM:

```bash
sudo iptables-save -t nat | grep -c 'kube-system/traefik:web'
sudo systemctl restart firewalld
for i in $(seq 1 12); do printf '%s ' "$(date +%T)"; sudo iptables-save -t nat | grep -c 'kube-system/traefik:web'; sleep 5; done
```

Esperado: el contador vuelve al valor inicial en segundos (o nunca baja, si este
reinicio no vacía `nat`), y el bucle de `curl` muestra a lo sumo algún error suelto.
Si las reglas no vuelven en un par de minutos, `sudo systemctl restart k3s` obliga a
kube-proxy a rehacerlas (los pods siguen corriendo durante el reinicio de K3s).

## Volver atrás

| Si falla en… | Cómo volver |
|---|---|
| Fase 1 | En la VM, reinstalar `/home/opc/cortex-setup/traefik-config-before-nodeport.yaml` en `manifests/traefik-config.yaml` (con `install` y `restorecon`). El Service vuelve a `ClusterIP`; el LB nunca dejó de usar `:80`. |
| Fase 2 | Mientras exista el hostPort: crear de nuevo el backend `10.0.1.232:80` (`o lb backend create … --port 80`), devolver el health check a `--port 80` con el mismo comando de 2d y borrar el backend `10.0.1.232:30080`. Borrar `bs-sonda-nodeport` si quedó. |
| Fase 3 | Reinstalar `traefik-config-transicion.yaml`: vuelve el `hostPort: 80` con `Recreate` (corte de unos segundos al recrear Traefik). Luego, si hace falta, la vuelta atrás de la fase 2. |
| Fase 4 | `sudo systemctl restart k3s`. Si el NodePort no se recupera nunca tras reiniciar firewalld, la mitigación inmediata es la fase 2 a la inversa (el hostPort ya no existe tras la fase 3: reinstalar primero `traefik-config-transicion.yaml`). |

## Instalación desde cero

`infra/oci-vm/install-k3s.sh` instala `traefik-config.yaml`, que ya es el estado
final. Una VM nueva necesita en OCI el backend `IP:30080`, el health check en el
puerto 30080 y la regla de la security list TCP/30080 desde `10.0.0.0/24`.

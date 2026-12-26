# GitOps activo

## Estado actual

Verificado el 6 de diciembre de 2026 con `kubectl -n argocd get applications` en la VM:
las 8 Applications están `Synced` / `Healthy`, todas desde `RenzoAL7/K3s-Cortex`
(rama `main`). `brinke-prod` se retiró el 21 de diciembre de 2026.
`incident-lab-prod` se registró después de esa verificación y no sincroniza hasta su primera
publicación, que crea `apps/incident-lab`.

| Application | Origen | Sync automático |
|---|---|---|
| `cortex-root` | `clusters/rnz-prod` | prune + selfHeal |
| `gpath-prod` | `apps/gpath/overlays/growth` | prune + selfHeal |
| `peru-budget-prod` | `apps/peru-budget-data-platform/overlays/2ocpu` | prune + selfHeal |
| `portafolio-prod` | `apps/portafolio/overlays/prod` | prune + selfHeal |
| `terradock-public` | `apps/terradock/overlays/ip` | prune + selfHeal |
| `lima-rent-prod` | `apps/lima-rent-mlops/overlays/prod` | prune + selfHeal |
| `cloud-quiz-prod` | `apps/cloud-quiz/overlays/prod` | prune + selfHeal |
| `incident-lab-prod` | `apps/incident-lab/overlays/prod` | prune + selfHeal |
| `argocd-config` | `infra/argocd` | solo selfHeal (sin prune) |

`cortex-root` se crea a mano desde `bootstrap/root-application.yaml` y registra las
otras 9 (`clusters/rnz-prod/kustomization.yaml`). Si se reconstruye la VM, aplicar
ese archivo trae todo de vuelta.

Todas menos `argocd-config` tienen el finalizer de Argo CD: **borrar `cortex-root`
borraría todas las aplicaciones y sus recursos**. `argocd-config` no tiene finalizer
ni prune, y sus parches llevan `Delete=false,Prune=false`, así que retirarla nunca
borra Argo CD.

Es una observación puntual, no una garantía de disponibilidad.

## Activación inicial de GPath

Verificado el 7 de septiembre de 2026 a las 16:24 UTC en `OCI_VM`:

- Argo CD v3.5.2 ya estaba instalado. Se registró `gpath-prod` usando
  `clusters/rnz-prod/gpath-application.yaml`; no fue necesario reinstalarlo.
- Application `gpath-prod`: `Synced` / `Healthy`, namespace destino `gpath`.
- Origen: `RenzoAL7/K3s-Cortex`, rama `main`, overlay `apps/gpath/overlays/growth`.
- Primera sincronización automática completada contra
  `e760505c75d8306866da52161a4cc4b1f943ad7a`, tras la promoción revisada en PR #14.
- Web y API: dos réplicas cada una, imágenes GHCR fijadas por digest. Se sustituyeron
  las imágenes demo importadas manualmente en containerd.
- Smoke público aprobado: web y API con build `12f7b19`, modo `demo`.
- Ingress `gpath` y `gpath-lb-health`: dirección publicada `193.122.221.201`.

Son observaciones puntuales, no una garantía de disponibilidad. Los datos siguen
siendo doce ofertas ficticias. En esa fecha no se activó la Application raíz; se
activó el 9 de noviembre de 2026.

## Publicar un cambio

```text
PR en GPath → revisión y merge del propietario
  → CI: pruebas y publicación de web + API
  → PR automática de promoción en Cortex con ambos digests
  → revisión y merge del propietario
  → Argo CD sincroniza GPath → comprobar la web pública
```

La configuración habilita `prune` y `selfHeal`: Argo compara lo declarado en Git
con los recursos de GPath. No hay merge automático. Una PR abierta de interfaz
no cambia la web pública y una compilación correcta no demuestra un despliegue.

Para volver a una versión anterior, preparar una PR que revierta la promoción
de ambos digests en Cortex. Revisarla, fusionarla y repetir las comprobaciones.
La reversión y la recuperación frente a cambios manuales no se ensayaron en vivo
durante esta activación.

## Por qué el Ingress ya aparece Healthy

Traefik recibe tráfico por el LB OCI existente, pero su Service no es de tipo
`LoadBalancer` (hoy es `NodePort`, antes `ClusterIP`). No hay una dirección externa
del Service que publicar en el estado del Ingress; sin este ajuste Argo mostraba
`Progressing` aunque la web respondía.

`infra/oci-vm/traefik-config.yaml` desactiva `publishedService` y configura
`providers.kubernetesIngress.ingressEndpoint.ip` con la IP real del LB,
`193.122.221.201`. Traefik ahora publica esa dirección. No se sobrescribió la
evaluación de salud de Argo ni se inventó un estado Healthy. Si cambia la IP del
LB, actualizar esta configuración también.

El archivo se instala en la VM como
`/var/lib/rancher/k3s/server/manifests/traefik-config.yaml`. Hoy todos los Ingress
publican `193.122.221.201`.

Esta configuración de Traefik y el bootstrap son pasos de plataforma manuales
versionados: **no están reconciliados por la Application de GPath**. El LB y el
firewall tampoco los administra Argo. Es una VM única, no alta disponibilidad.
Con el hostPort, actualizar Traefik con `Recreate` interrumpía brevemente el tráfico;
tras el corte a NodePort ([Traefik por NodePort](traefik-nodeport.md)) usa `RollingUpdate`.

## Comprobar sin modificar recursos

Dentro de la VM (`kubectl` sin sudo, ver
[primer despliegue](primer-despliegue.md#kubectl-sin-sudo)):

```bash
kubectl -n argocd get applications
kubectl -n gpath get deployments,pods,services,ingress
kubectl -n argocd get application gpath-prod \
  -o jsonpath='{.status.sync.revision}{"\n"}{.status.operationState.phase}{"\n"}'
```

Desde el repo GPath en el Mac:

```bash
SMOKE_BASE_URL=https://growpath.renzoaguilar.dev node scripts/smoke.mjs
```

El health check `/healthz` del LB verifica la web. El smoke también comprueba la
API y la coincidencia del build de ambos contenedores. Argo CD permanece privado;
no se abrió un endpoint administrativo público para esta activación.

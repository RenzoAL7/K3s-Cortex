# Demo pública: OCI Load Balancer → Traefik

Este documento registra la exposición inicial. Desde el 7 de septiembre de 2026,
GPath usa Argo CD y el overlay `growth` con imágenes por digest. Consulta
[GitOps activo](gitops-activo.md); no reapliques `public-demo` sobre la aplicación
gestionada por Argo CD, porque volvería a las imágenes locales antiguas.

## Configuración

> **Cambio propuesto (diciembre 2026, sin aplicar):** el LB pasa de `10.0.1.232:80`
> (hostPort) a `10.0.1.232:30080` (NodePort), porque las reglas del hostPort se
> perdían al reiniciar `firewalld` y todos los sitios daban 502. El repositorio ya
> contiene el estado final; el corte por fases y la vuelta atrás están en
> [Traefik por NodePort](traefik-nodeport.md). Hasta completarlo, la VM sigue con la
> configuración descrita en «Antes del NodePort».

El balanceador existente `lb-rnz-prod-edge` conserva sus listeners 80/443 y su
certificado de origen. Su único backend set (`bs_lb_2026-0711-0202`) apunta a
`10.0.1.232:30080`, con health check HTTP `/healthz` en el puerto 30080, esperando 200.

`infra/oci-vm/traefik-config.yaml` define el Service de Traefik como `NodePort`
(`service.spec.type`, compatible con el chart instalado 40.1.4+up40.1.0;
`service.type` era ignorado por esta versión), con `web` en el NodePort fijo `30080`
y `externalTrafficPolicy: Local` para que Traefik vea la IP del LB y siga confiando en
sus cabeceras `X-Forwarded-*` (`trustedIPs: 10.0.0.0/24`). kube-proxy mantiene las
reglas del NodePort y las rehace si algo vacía la tabla `nat`.

El tráfico que entra por DNAT (NodePort, y antes hostPort) no pasa por la cadena
`INPUT` de firewalld: su `filter_FORWARD` acepta todo lo que ya tiene DNAT. El filtro
real es la security list de la subred privada, que permite TCP/30080 solo desde
`10.0.0.0/24`, la subred del LB. La VM permanece privada; no se abre Kubernetes ni
Argo CD al público. `websecure` tiene el NodePort fijo `30443`, sin abrir en OCI.

Sin hostPort, Traefik usa `RollingUpdate` (`maxUnavailable: 0`, `maxSurge: 1`): el pod
nuevo arranca antes de retirar el viejo, así que actualizar Traefik no corta el tráfico.
Sigue siendo una VM única: no hay alta disponibilidad.

### Antes del NodePort

Hasta el corte, el backend era `10.0.1.232:80`, con health check en el puerto 80. El
entrypoint web exponía `hostPort: 80` con estrategia `Recreate`, para que dos pods no
compitieran por el mismo puerto. Esas reglas las crea el plugin CNI `portmap` solo al
crear el pod; un reinicio de `firewalld` las borraba y había que recrear el pod de
Traefik (`kubectl -n kube-system delete pod -l app.kubernetes.io/name=traefik`).

Cloudflare → TLS al LB OCI → HTTP privado a Traefik → web/API.
El último tramo privado no usa TLS; no afirmar cifrado extremo a extremo.

`apps/gpath/overlays/public-demo` usa las imágenes demo importadas y el host
`gpath.tech`. El Ingress de salud acepta únicamente `/healthz` sin exigir Host;
comprueba la web, no la disponibilidad completa de la API. Las pruebas públicas
de `/api/release` complementan ese health check.

## Reproducir los cambios del clúster

En el Mac, copiar la configuración de Traefik a la VM y luego instalarla en
`/var/lib/rancher/k3s/server/manifests/traefik-config.yaml`. Para una VM ya instalada,
guardar primero una copia de la configuración anterior. Aplicar el overlay:

```bash
kubectl kustomize apps/gpath/overlays/public-demo | ssh OCI_VM \
  'sudo /usr/local/bin/k3s kubectl apply -f -'
```

En OCI, el backend set existente usa el backend `10.0.1.232:30080` y el health check
HTTP en el puerto 30080, ruta `/healthz`, respuesta 200; la security list de la subred
privada admite TCP/30080 desde `10.0.0.0/24`. No crear un segundo balanceador. Los
comandos exactos están en [Traefik por NodePort](traefik-nodeport.md).

La regla rica de firewalld para el puerto 80 desde `10.0.0.0/24`, creada en la
exposición inicial, no filtraba el tráfico del hostPort (ver arriba). Se retira en la
limpieza del corte a NodePort; no hace falta una regla equivalente para el 30080.

## Comprobar y revertir

Verificado el 7 de septiembre de 2026 a las 01:05 UTC: los dos health checks del
backend indicaron `OK`. El smoke test de web y API sobre `https://gpath.tech` pasó.

```bash
curl --fail https://growpath.renzoaguilar.dev/healthz
curl --fail https://growpath.renzoaguilar.dev/api/release
# gpath.tech responde 301 hacia growpath.renzoaguilar.dev
curl -sI https://gpath.tech/ | grep -iE '^(HTTP|location)'
```

Para volver a acceso privado: aplicar `growth-demo`, volver el Service de Traefik a
`ClusterIP` (quitando `ports.web.nodePort`) y retirar la regla TCP/30080 de la security
list. Esto dejará deliberadamente sin servicio al LB público.
El respaldo previo de Traefik está en la VM en
`/home/opc/cortex-setup/traefik-config-before-public.yaml`; tenía el campo antiguo
`service.type`, por lo que debe corregirse a `service.spec.type` al reutilizarlo.

La exposición inicial no activaba GitOps. Ese paso se completó después de revisar
las PRs y publicar los digests reales; el registro actual está en `gitops-activo.md`.

## Webhook de GitHub para Argo CD

Argo CD sincroniza en segundos cuando GitHub avisa de un push a este repositorio.
`infra/argocd/webhook.yaml` publica solo `POST https://renzoaguilar.dev/api/webhook`
hacia `argocd-server`; la interfaz y la API de Argo CD siguen sin acceso público.
Si el webhook falla, `timeout.reconciliation: 60s` en `argocd-cm` hace que Argo CD
revise los repositorios cada minuto. La Application `argocd-config` administra ambos.

El secreto que valida cada entrega no está en Git. Para crearlo o rotarlo:

1. Generar un valor aleatorio y guardarlo en `argocd-secret` con la clave
   `webhook.github.secret` (`kubectl -n argocd patch secret argocd-secret`).
2. Poner el mismo valor en el webhook del repositorio en GitHub
   (Settings › Webhooks), con content type `application/json` y solo el evento `push`.

Sin el secreto, Argo CD aceptaría avisos sin firma; con él, rechaza los que no coinciden.
